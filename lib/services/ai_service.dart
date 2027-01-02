import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import '../models/question.dart';
import '../models/app_settings.dart';
import 'api_endpoint.dart';
import 'device_service.dart';
import '../utils/app_constants.dart';
import '../utils/answer_normalizer.dart' as answer_norm;
import '../utils/math_symbol_normalizer.dart';
import '../utils/subjective_grader.dart';
import 'database_service.dart';
import 'debug_log_service.dart';

/// v1.0.2 设计审查修复：分块解析结果显性化。
/// 断网/401/超时/格式错误不再伪装成「解析完成，共 0 道题目」
class _AiStreamTerminalException implements Exception {
  final int statusCode;
  final String message;

  const _AiStreamTerminalException(this.statusCode, this.message);
}

class AIParseResult {
  final List<Question> questions;
  final int failedChunks;
  final List<String> errors; // 每个失败块一行原因（如「第 3 块：AI服务返回错误 (401)」）

  AIParseResult(this.questions, this.failedChunks, this.errors);
}

/// 导入解析的取消令牌。
///
/// 「取消」只置位，不强行掐断 HTTP 连接（Dart 的 http 没有中断能力）：解析侧
/// 在每个请求/重试/拆块检查点读取 [isCancelled]，并让在途请求与 [whenCancelled]
/// 赛跑——取消后立刻返回，且不再发起新的重试或拆块请求。
class AIParseCancellationToken {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  /// 取消时完成（在途请求用它提前放弃等待）。
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }
}

/// 单次导入的重试预算：网络异常/限流时重试 + 拆块曾把请求数放大到失控
/// （单块最坏 3+6+12=21 次 × 60s 超时）。首次尝试不计数——否则块数多于
/// 预算时（40 块 ≈ 8 万字符）后段题会因「没余额」被整块丢弃；只有重试
/// 才消耗名额，耗尽后退化为「不再重试」，首次请求仍照常发。
class _ParseBudget {
  _ParseBudget(this.maxRequests);

  final int maxRequests;
  int used = 0;

  bool get exhausted => used >= maxRequests;

  /// 占用一次重试名额；预算耗尽返回 false。
  bool take() {
    if (exhausted) return false;
    used++;
    return true;
  }
}

/// 导入进度：拆块后总块数会变，按「叶子块」推进，避免进度倒退或卡在中间。
///
/// v1.32：块内细化——块落在重试阶梯里时（单块最长要等几分钟），
/// 进度条此前只在整块完成时跳一次，看起来像卡死在 93%。
/// 现在每个在途块按「第几次尝试」贡献 0~0.9 的小数进度，
/// 界面按 `value/total` 渲染，重试期间也能看到它在走。
class _ParseProgress {
  _ParseProgress(this.total);

  int total;
  int done = 0;

  /// 在途块槽位 → 已进行比例（恒 < 1；块完成后随 done 一并清除）。
  final Map<int, double> _inFlight = {};
  int _nextSlot = 0;

  int newSlot() => _nextSlot++;

  void setSlot(int slot, double fraction) {
    _inFlight[slot] = fraction.clamp(0.0, 0.9);
  }

  void clearSlot(int slot) => _inFlight.remove(slot);

  /// 已完成块数 + 在途块的部分进度。
  double get value => done + _inFlight.values.fold(0.0, (a, b) => a + b);

  void emit(void Function(double done, int total)? onProgress) =>
      onProgress?.call(value, total);
}

/// 多模态作答判分结果（支持「独立视觉模型转写 → 主模型判分」与「主模型直判」双通道）。
class MultimodalGradeResult {
  const MultimodalGradeResult({
    this.transcription = '',
    this.rawFeedback = '',
    this.header,
    this.usedIndependentVision = false,
    this.error,
  });

  final String transcription;
  final String rawFeedback;
  final AiGradeHeader? header;
  final bool usedIndependentVision;
  final String? error;

  bool get isOk => error == null && rawFeedback.trim().isNotEmpty;
}

class AIService {
  final AppSettings _settings;
  final DatabaseService _db = DatabaseService.instance;

  /// HTTP 客户端。默认自建；**测试可注入**——流式分支要走 `send()` 拿
  /// `StreamedResponse`，用 `package:http/testing.dart` 的 `MockClient.streaming`
  /// 才能覆盖「服务商不支持流式」「非 200」这些兼容分支。
  final http.Client _client;

  /// [_client] 是否由本服务创建。
  ///
  /// 只有自建的才在 [dispose] 里 close：注入进来的 client 归调用方所有
  /// （测试的 MockClient、上层可共享的连接池都可能被别处继续使用），
  /// 无条件关闭会把别人的 client 一并关掉——此后所有请求都会抛
  /// "Client is already closed"，且症状出现在离现场很远的调用点。
  /// 例：AppState._initAIService() 会用同一个注入 client 反复重建 AIService。
  final bool _ownsClient;

  // 余额与消耗追踪
  int _totalTokensUsed = 0;
  int get totalTokensUsed => _totalTokensUsed;
  double? _cachedBalance;
  DateTime? _balanceCacheTime;
  double? get cachedBalance => _cachedBalance;
  static const _balanceCacheDuration = Duration(minutes: 5);

  AIService(
    this._settings, {
    http.Client? client,
    this.importRequestBudget = defaultImportRequestBudget,
    this.retryDelay = _defaultRetryDelay,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null;

  /// 单次导入的重试预算（见 [_ParseBudget]）。
  static const int defaultImportRequestBudget = 40;

  /// 本次导入允许的最大重试次数（测试可调小）。
  final int importRequestBudget;

  /// 重试退避（默认 2s/4s；测试注入零延迟，避免慢测）。
  final Duration Function(int attempt) retryDelay;

  static Duration _defaultRetryDelay(int attempt) =>
      Duration(seconds: attempt * 2);

  String get _cancelledMessage => '已取消导入';

  String get _budgetExhaustedMessage =>
      '导入重试次数已达上限（$importRequestBudget 次），已停止继续重试；部分题目可能未解析，请拆分文档后重试';

  static bool _isCancelled(AIParseCancellationToken? token) =>
      token?.isCancelled ?? false;

  /// 等待 [delay]，但取消时立刻结束等待。
  Future<void> _waitOrCancel(
      Duration delay, AIParseCancellationToken? token) async {
    if (_isCancelled(token)) return;
    if (token == null) {
      await Future<void>.delayed(delay);
      return;
    }
    await Future.any<Object?>([
      Future<void>.delayed(delay).then<Object?>((_) => null),
      token.whenCancelled.then<Object?>((_) => null),
    ]);
  }

  /// 等响应，但取消令牌先完成时返回 null（在途响应不再使用、也没有后续请求）。
  Future<http.Response?> _postWithCancel(
      Future<http.Response> request, AIParseCancellationToken? token) async {
    if (token == null) return request;
    if (token.isCancelled) return null;
    final raced = await Future.any<Object?>([
      request.then<Object?>((r) => r),
      token.whenCancelled.then<Object?>((_) => null),
    ]);
    if (token.isCancelled) return null;
    return raced as http.Response;
  }

  void _advanceProgress(
    _ParseProgress? progress,
    void Function(double done, int total)? onProgress, {
    int? slot,
  }) {
    if (progress == null) return;
    // 该块完成：先撤掉在途部分进度，再按整数块推进，避免重复计数。
    if (slot != null) progress.clearSlot(slot);
    progress.done++;
    progress.emit(onProgress);
  }

  /// 使用 AI 从原始文本中批量解析题目。
  /// 返回 [AIParseResult]（成功题目 + 失败分块原因），调用方据此显性提示。
  /// v1.27 提速：题目边界感知切块（题干/答案不会被切断）+
  /// [parseConcurrency] 路并发（块间互不依赖，网络等待时间重叠）
  /// v1.32：3 → 5（实测 5 路较 3 路省 29%：23.9s → 17.1s）。再高会让
  /// 网关限流（429）反而变慢，且 40 次请求预算下收益递减。
  static const int parseConcurrency = 5;
  
  Future<AIParseResult> parseQuestionsFromRawText(
    String rawText,
    int bankId,
    void Function(double done, int total)? onProgress, {
    AIParseCancellationToken? cancelToken,
    void Function(String message)? onStatus,
  }) async {
    // 题目边界感知切块：每块都是完整的题目集合，不会把题干与答案切开。
    // v1.27 截断修复：块上限 2000 字——此前 7000 字一块时输出 JSON 过长，
    // 撞模型 max_tokens 上限被截断，全块报「响应不是合法 JSON」（日志实证：
    // 失败块输出全部在 ~11000 字符≈ 8K token 处截断）。
    final chunks = splitTextIntoQuestionChunks(rawText);
    final allQuestions = <Question>[];
    final errors = <String>[];
    final now = DateTime.now().toIso8601String();
    // 拆块会改变总块数，进度按「叶子块」推进；预算由所有并发 worker 共享。
    final progress = _ParseProgress(chunks.length);
    final budget = _ParseBudget(importRequestBudget);
    // F5 章节：在分块前检测文档里的章节标题，并按分块位置分配章节
    final chunkChapters = detectChapterPerChunk(rawText, chunks);
    final importStart = DateTime.now();
    DebugLogService.instance.log('IMPORT',
        'start: bankId=$bankId rawChars=${rawText.length} chunks=${chunks.length} budget=$importRequestBudget concurrency=$parseConcurrency');

    // 立刻上报一次 0/N：扫描件在 OCR 阶段会停在 90%，若等第一块回来才更新，
    // 界面会一直显示「识别文字 (11/11 页)」+ 90%，看起来像卡死。
    progress.emit(onProgress);

    if (_isCancelled(cancelToken)) {
      progress.emit(onProgress);
      return AIParseResult(allQuestions, 0, [_cancelledMessage]);
    }

    // 并发受限的 worker 池：结果按块号收集（错误上报顺序稳定）
    final results =
        List<(List<Question>, String?)?>.filled(chunks.length, null);
    var next = 0;
    String? permanentError;
    Future<void> worker() async {
      while (true) {
        if (_isCancelled(cancelToken) || permanentError != null) return;
        final i = next++;
        if (i >= chunks.length) return;
        final r = await _parseChunkWithAI(
          chunks[i],
          bankId,
          now,
          progress: progress,
          onProgress: onProgress,
          cancelToken: cancelToken,
          budget: budget,
          label: '第 ${i + 1}/${chunks.length} 块',
          onStatus: onStatus,
        );
        results[i] = r;
        if (r.$2 != null && r.$2!.contains(_permanentMarker)) {
          permanentError ??= r.$2;
        }
      }
    }

    final workers = min(parseConcurrency, max(1, chunks.length));
    await Future.wait(List.generate(workers, (_) => worker()));

    for (var i = 0; i < chunks.length; i++) {
      final r = results[i];
      if (r == null) continue;
      // F5 章节：把本块所在章节附加到所有题目上
      final chapter = i < chunkChapters.length ? chunkChapters[i] : null;
      final questions = chapter != null
          ? r.$1.map((q) => q.copyWith(chapter: chapter)).toList()
          : r.$1;
      allQuestions.addAll(questions);
      if (r.$2 != null) {
        // 内部降级标记不展示给用户。
        errors.add('第 ${i + 1} 块：${r.$2!.replaceAll(_tokenLimitMarker, '').replaceAll(_truncatedOutputMarker, '').replaceAll(_permanentMarker, '').replaceAll(_missingQuestionsMarker, '')}');
      }
    }

    onProgress?.call(progress.total.toDouble(), progress.total);
    final elapsed = DateTime.now().difference(importStart).inMilliseconds;
    DebugLogService.instance.log('IMPORT',
        'done: questions=${allQuestions.length} errors=${errors.length} budgetUsed=${budget.used}/${budget.maxRequests} elapsedMs=$elapsed');
    if (errors.isNotEmpty) {
      for (final e in errors) {
        DebugLogService.instance.log('IMPORT', 'chunk error: $e');
      }
    }
    return AIParseResult(allQuestions, errors.length, errors);
  }

  /// 题目起始行判定（与 DocParserService._isQuestionLine 同口径，
  /// 另兼容【第N题】等括号变体）：边界切块的唯一依据。
  /// 提升为静态公开：便于单测直接验证切块正确性；
  /// PDF 图归属（前置图挂下一题）也复用同一口径。
  static final RegExp questionStartPattern = RegExp(
      r'^\s*(?:\d+[\.、．\)）]|第\s*\d+\s*题|[（\(]\s*\d+\s*[）\)]|【\s*第?\s*\d+\s*题\s*】)');

  static bool isQuestionStart(String line) =>
      questionStartPattern.hasMatch(line);

  /// 结构化题块标记（题库导出的 docx 常见，例如学习通导出格式）：
  /// 每道题是 `【题型】单选题 / 【题干】… / A. … / 【答案】B` 的多行块，
  /// 全篇没有任何行首题号——只靠 [questionStartPattern] 会一行都匹配不上，
  /// 切块退化成按段落盲切，把题干/选项/答案切开。
  static final RegExp _typeMarkerPattern = RegExp(r'^\s*【\s*题型\s*】');
  static final RegExp _stemMarkerPattern = RegExp(r'^\s*【\s*题干\s*】');

  /// 配伍选择题（B 型题）共用选项块起始标识，如：
  /// `[1~4 题共用选项]`、`（1-4题共用备选答案）`、`【1～4题共用选项】`、`共用选项：`。
  static final RegExp _sharedOptionHeaderPattern = RegExp(
    r'^\s*(?:[\[【（(]\s*(\d+)\s*[-~～—至到]\s*(\d+)\s*题?\s*共用(?:备选)?(?:选项|答案)\s*[\]】）)]|'
    r'(\d+)\s*[-~～—至到]\s*(\d+)\s*题\s*共用(?:备选)?(?:选项|答案)|'
    r'共用(?:备选)?(?:选项|答案)\s*[:：]?)\s*$',
  );

  /// 提取共用选项头声明的题号区间 `(start, end)`，未声明数字区间时返回 null。
  static (int, int)? _parseSharedOptionRange(String line) {
    final m = _sharedOptionHeaderPattern.firstMatch(line);
    if (m == null) return null;
    final s1 = int.tryParse(m.group(1) ?? m.group(3) ?? '');
    final s2 = int.tryParse(m.group(2) ?? m.group(4) ?? '');
    if (s1 != null && s2 != null && s2 >= s1) return (s1, s2);
    return null;
  }

  /// 提取行首题号（如 `1. 真溶液` → 1），用于判断该题是否落在当前配伍题区间内。
  static int? _extractLeadingQuestionNo(String line) {
    final m = RegExp(
      r'^\s*(?:(\d+)[\.、．\)）]|第\s*(\d+)\s*题|[（(]\s*(\d+)\s*[）)]|【\s*第?\s*(\d+)\s*题\s*】)',
    ).firstMatch(line);
    if (m == null) return null;
    return int.tryParse(m.group(1) ?? m.group(2) ?? m.group(3) ?? m.group(4) ?? '');
  }

  /// 题块起始判定：题号行照旧；`【题型】` 与配伍共用选项头一律是新块开始；
  /// `【题干】` 只在「当前块为空」或「当前块已有题干」时算新题开始。
  static bool _isQuestionBlockStart(String line, String curBlock) {
    if (_sharedOptionHeaderPattern.hasMatch(line)) return true;
    if (isQuestionStart(line)) return true;
    if (_typeMarkerPattern.hasMatch(line)) return true;
    if (_stemMarkerPattern.hasMatch(line)) {
      return curBlock.trim().isEmpty || curBlock.contains('【题干】');
    }
    return false;
  }

  /// 统计文本里的题目块数（与切块同口径）：
  /// 用于校验模型是否漏输出——块内应有 N 题、模型只回 M 题时触发拆半重试。
  @visibleForTesting
  static int countQuestionBlocks(String text) {
    final lines = text.split('\n');
    var count = 0;
    final cur = StringBuffer();
    for (final line in lines) {
      if (_sharedOptionHeaderPattern.hasMatch(line)) {
        cur.clear();
        cur.writeln(line);
        continue;
      }
      if (_isQuestionBlockStart(line, cur.toString())) {
        count++;
        cur.clear();
        cur.writeln(line);
      } else if (cur.isNotEmpty) {
        cur.writeln(line);
      }
    }
    return count;
  }
  
  /// 题目边界感知切块（v1.27 提速 + 防切断）：
  /// 1. 按题目起始行把文本分成完整题目块（题干+选项+答案+解析永不拆散）；
  /// 2. 完整块贪心装箱到 [maxChars] 内，切点永远落在题目与题目之间；
  /// 3. 单个题目块超过 maxChars（大题/长解析）独占一块；
  /// 4. 首个题目之前的文档头（标题/大题说明）并入第一块，保留上下文；
  /// 5. 无任何题目起始行时退回旧的按段切块（兼容无题号文档）。
  @visibleForTesting
  static List<String> splitTextIntoQuestionChunks(String text,
      {int maxChars = 2000}) {
    final lines = text.split('\n');
  
    // 1. 按题目起始行分组为完整题目块；记录首题之前的文档头。
    // 配伍题（B 型题）的 `[X~Y 题共用选项]` 及其 A~E 选项与对应 X..Y 小题保持在
    // 同一个原子块内，防止切块时把共用选项和小题硬生生拆到相邻两块导致丢选项。
    final blocks = <String>[];
    final header = StringBuffer();
    final cur = StringBuffer();
    (int, int)? activeSharedRange;
    var activeSharedHasSubQ = false;
    var rangelessSharedSawOwnOption = false;
    final chapterHeaderPattern = RegExp(
      r'^\s*(?:第[一二三四五六七八九十百千万\d]+[章节篇部分卷]|'
      r'[一二三四五六七八九十]+[、.．]\s*(?:单选|多选|判断|填空|名词|简答|问答|计算|配伍|病例|共用|综合|A\d|B\d))',
    );
    final ownOptionLinePattern = RegExp(r'^\s*[A-Ha-h][\.、．\)）]\s*\S');
    for (final line in lines) {
      final isSharedHeader = _sharedOptionHeaderPattern.hasMatch(line);
      if (isSharedHeader) {
        final s = cur.toString().trim();
        if (s.isNotEmpty) blocks.add(s);
        cur.clear();
        cur.writeln(line);
        activeSharedRange = _parseSharedOptionRange(line);
        activeSharedHasSubQ = false;
        rangelessSharedSawOwnOption = false;
        continue;
      }
      final inRangelessShared = activeSharedRange == null &&
          cur.isNotEmpty &&
          _sharedOptionHeaderPattern.hasMatch(cur.toString().split('\n').first);
      if (inRangelessShared) {
        if (chapterHeaderPattern.hasMatch(line)) {
          // 遇到新大题/章节标题：结束无区间共用选项块，且绝不落入 header 分支
          final s = cur.toString().trim();
          if (s.isNotEmpty) blocks.add(s);
          cur.clear();
          activeSharedHasSubQ = false;
          rangelessSharedSawOwnOption = false;
          cur.writeln(line);
          continue;
        } else if (isQuestionStart(line)) {
          if (rangelessSharedSawOwnOption || cur.length >= maxChars) {
            // 小题已自带独立选项或块已达上限：结束无区间块并开启新块
            final s = cur.toString().trim();
            if (s.isNotEmpty) blocks.add(s);
            cur.clear();
            activeSharedHasSubQ = false;
            rangelessSharedSawOwnOption = false;
            cur.writeln(line);
            continue;
          } else {
            activeSharedHasSubQ = true;
            cur.writeln(line);
            continue;
          }
        } else if (cur.length >= maxChars * 2) {
          // 极端超长安全兜底：避免无界膨胀，同时防止在普通 maxChars 处剥离答案/解析
          final s = cur.toString().trim();
          if (s.isNotEmpty) blocks.add(s);
          cur.clear();
          activeSharedHasSubQ = false;
          rangelessSharedSawOwnOption = false;
          cur.writeln(line);
          continue;
        } else {
          if (activeSharedHasSubQ && ownOptionLinePattern.hasMatch(line)) {
            rangelessSharedSawOwnOption = true;
          }
          cur.writeln(line);
          continue;
        }
      }
      if (activeSharedRange != null && isQuestionStart(line)) {
        final qNo = _extractLeadingQuestionNo(line);
        if (qNo != null &&
            qNo >= activeSharedRange.$1 &&
            qNo <= activeSharedRange.$2) {
          activeSharedHasSubQ = true;
          cur.writeln(line);
          continue;
        }
        // 超出本组题号范围：结束配伍题原子块，照常开启新题块
        activeSharedRange = null;
        activeSharedHasSubQ = false;
      }
      if (_isQuestionBlockStart(line, cur.toString())) {
        activeSharedRange = null;
        activeSharedHasSubQ = false;
        rangelessSharedSawOwnOption = false;
        final s = cur.toString().trim();
        if (s.isNotEmpty) blocks.add(s);
        cur.clear();
        cur.writeln(line);
      } else if (cur.isEmpty && blocks.isEmpty) {
        header.writeln(line); // 首题之前：文档标题/大题说明等上下文。不单独成块。
      } else {
        cur.writeln(line);
      }
    }
    final tail = cur.toString().trim();
    if (tail.isNotEmpty) blocks.add(tail);
  
    // 无题目起始行：退回按段切块（旧行为，兼容无题号文档）
    if (blocks.isEmpty) {
      return _splitTextIntoChunks(text, maxChars: maxChars);
    }
  
    // 2. 完整块贪心装箱；单块超限也独占一块（不切碎）。
    final chunks = <String>[];
    var buf = '';
    var headerPending = header.toString().trim();
    for (final block in blocks) {
      var candidate = buf.isEmpty ? block : '$buf\n\n$block';
      // 文档头并入第一块（如「三、判断题」之类的大题说明是解析上下文）
      if (headerPending.isNotEmpty && chunks.isEmpty && buf.isEmpty) {
        candidate = '$headerPending\n\n$block';
      }
      if (candidate.length > maxChars && buf.isNotEmpty) {
        chunks.add(buf);
        buf = block;
      } else {
        buf = candidate;
        if (chunks.isEmpty) headerPending = ''; // 文档头已随第一块消耗。
      }
    }
    if (buf.trim().isNotEmpty) chunks.add(buf.trim());
    if (headerPending.isNotEmpty) chunks.insert(0, headerPending);
    return chunks;
  }
  
  /// 将文本按段落分块（无题号文档的退路；题目边界文档请用上面的边界切块）。
  /// v1.27 截断修复：上限同改 2000 字，防输出 JSON 撞模型输出上限被截断。
  /// v1.32 丢题修复：块尾若正好把「答案/解析」行切到下一块，把这几行吸回本块——
  /// 无题号文档里答案行通常在最后一题的选项之后，切走就再也对不上题了
  /// （实测 120 题文档因此丢 2 题）。
  static List<String> _splitTextIntoChunks(String text, {int maxChars = 2000}) {
    final paragraphs = text.split('\n');
    final chunks = <String>[];
    var i = 0;
    while (i < paragraphs.length) {
      final buf = StringBuffer();
      while (i < paragraphs.length &&
          buf.length + paragraphs[i].length + 1 <= maxChars) {
        buf.writeln(paragraphs[i]);
        i++;
      }
      // 块尾吸附：紧随其后的答案/解析行属于本块最后一题。
      while (i < paragraphs.length &&
          _isAnswerLine(paragraphs[i]) &&
          buf.length < maxChars * 1.25) {
        buf.writeln(paragraphs[i]);
        i++;
      }
      if (buf.length == 0) {
        // 单段就超过上限：独占一块，别把它切断。
        buf.writeln(paragraphs[i]);
        i++;
      }
      final s = buf.toString().trim();
      if (s.isNotEmpty) chunks.add(s);
    }
    return chunks;
  }

  // ════════════════════════════════════════════════════════════
  // F5 章节检测：从原始文本中识别章节标题，并按分块位置分配章节
  // ════════════════════════════════════════════════════════════

  /// 识别一行是否为章节标题（不是题目行）。
  /// 匹配：「第一章」「第 1 章」「Chapter 1」「一、」「1.」（短行）等
  static final RegExp _chapterPattern = RegExp(
    r'^\s*(?:'
    r'第\s*[一二三四五六七八九十百千\d]+\s*[章节篇部]'   // 第一章 / 第1节
    r'|Chapter\s+\d+'                                     // Chapter 1
    r'|[一二三四五六七八九十]+[、．。]'                   // 一、
    r'|\d+[\.、]\s{0,2}[^\d]'                            // 1. 非数字开头（短标题）
    r')\s*.{0,40}$',                                      // 后跟最多40字
    caseSensitive: false,
  );

  /// 判断一行是否看起来像章节标题（短、非题目行）。
  static bool _isChapterHeading(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.length > 60) return false;
    if (isQuestionStart(trimmed)) return false; // 题号行不是章节
    return _chapterPattern.hasMatch(trimmed);
  }

  /// 从原始文本中提取所有章节标题（按出现顺序）。
  /// 供导入预览：有章节时询问用户是否按章节分。
  static List<String> detectChapters(String rawText) {
    final seen = <String>[];
    for (final line in rawText.split('\n')) {
      if (_isChapterHeading(line)) {
        final title = line.trim();
        if (!seen.contains(title)) seen.add(title);
      }
    }
    return seen;
  }

  /// 对每个分块，找到它在原始文本中出现前最近的章节标题。
  /// 返回与 [chunks] 等长的列表，无对应章节时为 null。
  static List<String?> detectChapterPerChunk(String rawText, List<String> chunks) {
    if (chunks.isEmpty) return [];

    // 1. 扫描原始文本，记录每个章节标题在文本中的起始偏移
    final lines = rawText.split('\n');
    // (offset, title)
    final headings = <(int, String)>[];
    var offset = 0;
    for (final line in lines) {
      if (_isChapterHeading(line)) {
        headings.add((offset, line.trim()));
      }
      offset += line.length + 1; // +1 for '\n'
    }
    if (headings.isEmpty) return List.filled(chunks.length, null);

    // 2. 对每个分块，在原始文本中定位，然后找最近的前置章节标题
    final result = <String?>[];
    var searchFrom = 0;
    for (final chunk in chunks) {
      // 优先选取本块中具有区分度的非标签、非短选项首行（跳过纯【题型】/共用选项头行及 "A. 是" 等高频短项），
      // 定位完成后尽量将 searchFrom 推进至本块末尾行之后，避免下一块误命中本块内部短文本。
      final nonEmptyLines = chunk
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      final boilerplateLine = RegExp(r'^【\s*题型\s*】');
      final shortOptionLine = RegExp(r'^[A-Ha-h][\.、．\)）]\s*.{0,6}$');
      var probeIdx = nonEmptyLines.indexWhere(
        (l) =>
            !boilerplateLine.hasMatch(l) &&
            !_sharedOptionHeaderPattern.hasMatch(l) &&
            !shortOptionLine.hasMatch(l),
      );
      if (probeIdx < 0) {
        probeIdx = nonEmptyLines.indexWhere(
          (l) =>
              !boilerplateLine.hasMatch(l) &&
              !_sharedOptionHeaderPattern.hasMatch(l),
        );
      }
      if (probeIdx < 0 && nonEmptyLines.isNotEmpty) probeIdx = 0;
      final probeLine =
          probeIdx >= 0 ? nonEmptyLines[probeIdx] : chunk.trim();
      final probe =
          probeLine.length > 50 ? probeLine.substring(0, 50) : probeLine;
      final pos = probe.isNotEmpty ? rawText.indexOf(probe, searchFrom) : -1;
      final chunkOffset = pos >= 0 ? pos : searchFrom;
      if (pos >= 0) {
        var nextSearchFrom = pos + probe.length;
        // 仅在 probeIdx 之后的非标签行里找 tailProbe，防止回落到块首【题型】行误跨章节
        if (probeIdx >= 0 && probeIdx + 1 < nonEmptyLines.length) {
          final tailCandidates = nonEmptyLines.sublist(probeIdx + 1);
          final tailIdx = tailCandidates.lastIndexWhere(
            (l) =>
                !boilerplateLine.hasMatch(l) &&
                !_sharedOptionHeaderPattern.hasMatch(l) &&
                !shortOptionLine.hasMatch(l) &&
                l.length >= 4,
          );
          if (tailIdx >= 0) {
            final tailLine = tailCandidates[tailIdx];
            final tailProbe =
                tailLine.length > 50 ? tailLine.substring(0, 50) : tailLine;
            if (tailProbe.isNotEmpty && tailProbe != probe) {
              final tailPos = rawText.indexOf(tailProbe, nextSearchFrom);
              if (tailPos >= 0) {
                nextSearchFrom = tailPos + tailProbe.length;
              }
            }
          }
        }
        searchFrom = nextSearchFrom;
      }

      // 找 chunkOffset 之前最近的章节标题
      String? chapter;
      for (final (hOffset, hTitle) in headings) {
        if (hOffset <= chunkOffset) {
          chapter = hTitle;
        } else {
          break;
        }
      }
      result.add(chapter);
    }
    return result;
  }
  /// v1.33：冒号可选——题库导出格式常见 `【答案】B`（无冒号），要求冒号会让
  /// 块尾答案吸附整个失效，块边界于是停在「选项之后、答案之前」。
  static bool _isAnswerLine(String line) =>
      RegExp(r'^\s*【?\s*(?:正确答案|参考答案|答案|解析)\s*】?\s*[:：]?')
          .hasMatch(line);

  /// v1.27 输出上限逐级降级：不同模型/中转站的输出上限差异很大（
  /// DeepSeek 8K、OpenAI 系 16K、不少中转站只给 4096/2048）——请求带超过模型上限的
  /// max_tokens 会被接口直接 400 拒绝，换模型时逐档降级重试避免撞墙。
  static const List<int> _maxTokensFallbacks = [8192, 4096, 2048];
  
  /// 内部标记：错误属于「超过模型输出上限」（HTTP 400 请求 max_tokens 过大，可降档重试）。
  static const String _tokenLimitMarker = '|TOKEN_LIMIT';

  /// 内部标记：HTTP 200 输出被截断（finish_reason=length，说明单块题量超出当前 max_tokens，
  /// 必须直接拆半重试，绝不能反向把 max_tokens 往下降档）。
  static const String _truncatedOutputMarker = '|TRUNCATED_OUTPUT';

  /// 内部标记：终态错误（Key 无效 401 / 余额不足 402），重试无益
  static const String _permanentMarker = '|PERMANENT';

  /// 内部标记：模型返回题数少于块内应有题数（漏题），可拆半重试。
  static const String _missingQuestionsMarker = '|MISSING_QUESTIONS';

  /// 整块失败后最多对半拆几层（2 层 = 一块最多变 4 小块）。
  static const int _chunkSplitDepth = 2;

  /// 小于这个长度就不再拆（再拆也切不出完整题目）。
  static const int _chunkSplitMinChars = 400;

  /// 用 AI 解析一个文本块中的题目。
  ///
  /// v1.30：整块失败且块还够长时，**对半拆开递归重试**。
  /// v1.31 修复：只对「撞输出上限」和「200 + 空响应」拆半——网络异常/429/5xx
  /// 拆半只会成倍放大请求且两半同样失败；同时拆块与重试都受总请求预算约束。
  /// v1.34：题数校验发现模型漏题（少返回）时也走拆半重试。
  Future<(List<Question>, String?)> _parseChunkWithAI(
    String chunk,
    int bankId,
    String now, {
    int depth = 0,
    _ParseProgress? progress,
    void Function(double done, int total)? onProgress,
    AIParseCancellationToken? cancelToken,
    _ParseBudget? budget,
    String? label,
    void Function(String message)? onStatus,
  }) async {
    // 本块在进度条上的槽位：在途时贡献小数进度，完成/失败时撤掉再按整块 +1。
    final slot = progress?.newSlot();
    if (_isCancelled(cancelToken)) {
      _advanceProgress(progress, onProgress, slot: slot);
      return (<Question>[], _cancelledMessage);
    }
    var attempts = 0;
    var result = await _parseChunkOnceWithRetries(
      chunk,
      bankId,
      now,
      cancelToken: cancelToken,
      budget: budget,
      label: label,
      onStatus: onStatus,
      onAttempt: () {
        // 1 - 0.75^n：第 1 次尝试 ≈25%，之后每次逼近 90% 但不会越过整块。
        // 单块重试最长要等好几分钟，这条曲线保证每 60s 都有可见位移。
        attempts++;
        if (progress != null && slot != null) {
          progress.setSlot(slot, 1 - pow(0.75, attempts).toDouble());
          progress.emit(onProgress);
        }
      },
    );
    if (result.$2 == null) {
      // v1.34 确定性护栏：块内题数 vs 模型返回题数。
      // 实测 DeepSeek 对 5 题末块偶发只回 4 题，字节级相同输入也会漂移；
      // 这类静默漏题不再当成功，走下面的拆半重试路径。
      final expected = countQuestionBlocks(chunk);
      if (expected > 0 &&
          result.$1.length < expected &&
          depth < _chunkSplitDepth &&
          chunk.length >= _chunkSplitMinChars) {
        final missing = expected - result.$1.length;
        DebugLogService.instance.log('PIPE:DECODE',
            '题数校验：块内应有 $expected 题，模型只返回 ${result.$1.length} 题（少 $missing），拆半重试');
        result = (result.$1, 'AI 漏输出 $missing 题，已拆半重试$_missingQuestionsMarker');
      } else {
        _advanceProgress(progress, onProgress, slot: slot);
        return result;
      }
    }

    final err = result.$2!;
    if (_isCancelled(cancelToken)) {
      _advanceProgress(progress, onProgress, slot: slot);
      return (<Question>[], _cancelledMessage);
    }
    // Key 无效 / 余额不足：拆了也没用，别白烧请求。
    // 网络异常/429/5xx 拆半同样没意义：两半会以相同原因失败，只是把
    // 请求数成倍放大（旧实现对除 401/402/404 外所有错误都拆，断网时
    // 单块最坏 3+6+12=21 次请求 × 60s 超时）。
    final splittable = err.contains('空响应') ||
        err.contains(_tokenLimitMarker) ||
        err.contains(_truncatedOutputMarker) ||
        err.contains(_missingQuestionsMarker);
    if (err.contains(_permanentMarker) ||
        !splittable ||
        depth >= _chunkSplitDepth ||
        chunk.length < _chunkSplitMinChars) {
      _advanceProgress(progress, onProgress, slot: slot);
      return result;
    }
    final halves = splitChunkInHalf(chunk);
    if (halves == null) {
      _advanceProgress(progress, onProgress, slot: slot);
      return result;
    }

    // 拆半后两半各算一个进度单位（父块名额换成两个子块名额）。
    DebugLogService.instance.log('IMPORT',
        'chunk split: label=$label depth=$depth reason=${err.contains(_truncatedOutputMarker) ? "truncated" : err.contains(_tokenLimitMarker) ? "tokenLimit" : err.contains("空响应") ? "emptyResponse" : "missingQ"} chunkChars=${chunk.length}');
    // 父块的在途小数进度先撤掉，否则会和两个子块叠着算，把进度顶过 100%。
    if (progress != null && slot != null) progress.clearSlot(slot);
    progress?.total += 1;
    final left = await _parseChunkWithAI(halves.$1, bankId, now,
        depth: depth + 1,
        progress: progress,
        onProgress: onProgress,
        cancelToken: cancelToken,
        budget: budget,
        label: label == null ? null : '$label 前半',
        onStatus: onStatus);
    final right = await _parseChunkWithAI(halves.$2, bankId, now,
        depth: depth + 1,
        progress: progress,
        onProgress: onProgress,
        cancelToken: cancelToken,
        budget: budget,
        label: label == null ? null : '$label 后半',
        onStatus: onStatus);
    final merged = <Question>[...left.$1, ...right.$1];
    final reasons = [left.$2, right.$2].whereType<String>().toList();
    if (reasons.isEmpty) return (merged, null);
    // 拆半失败或召回少于拆半前已抢救到的题目时，回落保留拆半前已拿到的题目，绝不倒丢。
    if (merged.length < result.$1.length) {
      return (result.$1, reasons.join('；'));
    }
    // 保住已救回的部分，失败原因合并成一条（两半都失败时也给出人话）。
    return (merged, reasons.join('；'));
  }

  /// 单块解析的重试骨架：输出上限逐档降级 + 每档 3 次退避重试。
  ///
  /// 空响应额外加一次「关掉 response_format」重试——部分网关/中转站在 json 模式下
  /// 会返回 200 + 空 content，换普通模式往往能拿到内容（再由 _extractJson 兜围栏）。
  Future<(List<Question>, String?)> _parseChunkOnceWithRetries(
    String chunk,
    int bankId,
    String now, {
    AIParseCancellationToken? cancelToken,
    _ParseBudget? budget,
    String? label,
    void Function(String message)? onStatus,
    void Function()? onAttempt,
  }) async {
    for (var i = 0; i < _maxTokensFallbacks.length; i++) {
      final mt = _maxTokensFallbacks[i];
      // 每档最多试 3 次：空响应/限流/瞬时错误都值得再试（0s / 2s / 4s 退避）。
      // 终态错误（401/402）与「撞输出上限」不重试——前者重试无益，后者换档位
      (List<Question>, String?) result = (<Question>[], '未尝试');
      var jsonMode = true;
      for (var attempt = 0; attempt < 3; attempt++) {
        if (_isCancelled(cancelToken)) {
          return (<Question>[], _cancelledMessage);
        }
        if (attempt > 0) {
          await _waitOrCancel(retryDelay(attempt), cancelToken);
          if (_isCancelled(cancelToken)) {
            return (<Question>[], _cancelledMessage);
          }
        }
        // 只有重试消耗预算：首次尝试必须放行，否则块数超过预算时后段题
        // 会整块被丢弃。耗尽后退化为「不再重试」，不影响首次请求。
        if (attempt > 0 && budget != null && !budget.take()) {
          DebugLogService.instance.log('IMPORT',
              'budget exhausted: label=$label attempt=$attempt budgetUsed=${budget.used}/${budget.maxRequests}');
          return (<Question>[], _budgetExhaustedMessage);
        }
        // 让界面知道「在等模型」而不是卡死：显示块号 + 第几次尝试，
        // 同时把块内尝试进度喂给进度条（重试期间也会一点点往前走）。
        onAttempt?.call();
        if (onStatus != null && label != null) {
          onStatus('$label · 第 ${attempt + 1}/3 次尝试');
        }
        result = await _parseChunkOnce(chunk, bankId, now,
            maxTokens: mt, jsonMode: jsonMode, cancelToken: cancelToken);
        if (_isCancelled(cancelToken)) {
          return (<Question>[], _cancelledMessage);
        }
        if (result.$2 == null) return result;
        final err = result.$2!;
        if (err.contains(_tokenLimitMarker) ||
            err.contains(_truncatedOutputMarker) ||
            err.contains(_permanentMarker)) {
          break;
        }
        // 空响应：关掉 json 模式再试（仍占用本档的重试次数，够用且可预测）。
        if (jsonMode && err.contains('空响应')) {
          jsonMode = false;
          if (onStatus != null && label != null) {
            onStatus('$label · 空响应，关闭 JSON 模式重试');
          }
        }
      }
      final err = result.$2!;
      if (err.contains(_permanentMarker) ||
          err.contains(_truncatedOutputMarker) ||
          !err.contains(_tokenLimitMarker)) {
        // 终态错误 / finish_reason=length 截断（直接回上层拆半，不反向降 max_tokens）/ 已重试耗尽
        return result;
      }
      if (i < _maxTokensFallbacks.length - 1) {
        // v1.27：超过模型输出上限——自动降级重试（用户换模型/中转站也兼容）。
        await _waitOrCancel(retryDelay(1) ~/ 2, cancelToken);
        if (_isCancelled(cancelToken)) {
          return (<Question>[], _cancelledMessage);
        }
      }
    }
    // 保留 TOKEN_LIMIT 标记：所有档位都撞输出上限时，拆小块仍有救回价值
    // （拆块逻辑据此判定，聚合错误时标记会被统一剥掉）。
    return (<Question>[], 'AI请求失败: 输出上限降级重试全部失败$_tokenLimitMarker');
  }

  /// 把一个超长块切成两半：优先切在「下一题起始行」上，保持题目完整。
  @visibleForTesting
  static (String, String)? splitChunkInHalf(String chunk) {
    // 太短的块拆开只会把题号和题干撕开，没有救回价值。
    if (chunk.length < 40) return null;
    final mid = chunk.length ~/ 2;
    final boundary = RegExp(
        r'\n(?=\s*(?:\d+[\.、．\)）]|第\s*\d+\s*题|[（\(]\s*\d+\s*[）\)]|【\s*第?\s*\d+\s*题\s*】|【\s*题型\s*】|'
        r'[\[【（(]?\s*\d+\s*[-~～—至到]\s*\d+\s*题?\s*共用|'
        r'(?:以下|下列|本组)?共用(?:备选)?(?:选项|答案|题干)))');
    final chapterHeaderPattern = RegExp(
      r'^\s*(?:第[一二三四五六七八九十百千万\d]+[章节篇部分卷]|'
      r'[一二三四五六七八九十]+[、.．]\s*(?:单选|多选|判断|填空|名词|简答|问答|计算|配伍|病例|共用|综合|A\d|B\d))',
    );
    final ownOptionLinePattern = RegExp(r'^\s*[A-Ha-h][\.、．\)）]\s*\S');
    // 标注每个位置是否处于配伍共用选项原子区间内，避免把共用选项和对应小题拆开；
    // 上界止于新分组/新题行之前的 `\n` 之前（offset - 1），保证组间合法 `\n` 可被切分。
    final protectedRanges = <(int, int)>[];
    final lines = chunk.split('\n');
    var offset = 0;
    var activeStart = -1;
    (int, int)? activeRange;
    var activeSharedHasSubQ = false;
    var rangelessSharedSawOwnOption = false;
    for (final line in lines) {
      final lineEnd = offset + line.length;
      if (_sharedOptionHeaderPattern.hasMatch(line)) {
        if (activeStart >= 0) {
          protectedRanges.add((activeStart, offset > activeStart ? offset - 1 : activeStart));
        }
        activeStart = offset;
        activeRange = _parseSharedOptionRange(line);
        activeSharedHasSubQ = false;
        rangelessSharedSawOwnOption = false;
      } else if (activeStart >= 0 && activeRange == null && chapterHeaderPattern.hasMatch(line)) {
        protectedRanges.add((activeStart, offset > activeStart ? offset - 1 : activeStart));
        activeStart = -1;
        activeSharedHasSubQ = false;
        rangelessSharedSawOwnOption = false;
      } else if (activeStart >= 0 && isQuestionStart(line)) {
        if (activeRange != null) {
          final qNo = _extractLeadingQuestionNo(line);
          if (qNo == null || qNo < activeRange.$1 || qNo > activeRange.$2) {
            protectedRanges.add((activeStart, offset > activeStart ? offset - 1 : activeStart));
            activeStart = -1;
            activeRange = null;
            activeSharedHasSubQ = false;
            rangelessSharedSawOwnOption = false;
          } else {
            activeSharedHasSubQ = true;
          }
        } else {
          if (rangelessSharedSawOwnOption) {
            protectedRanges.add((activeStart, offset > activeStart ? offset - 1 : activeStart));
            activeStart = -1;
            activeSharedHasSubQ = false;
            rangelessSharedSawOwnOption = false;
          } else {
            activeSharedHasSubQ = true;
          }
        }
      } else if (activeStart >= 0 &&
          activeRange == null &&
          activeSharedHasSubQ &&
          ownOptionLinePattern.hasMatch(line)) {
        rangelessSharedSawOwnOption = true;
      }
      offset = lineEnd + 1;
    }
    if (activeStart >= 0) protectedRanges.add((activeStart, chunk.length));
    bool inProtected(int pos) =>
        protectedRanges.any((r) => pos > r.$1 && pos < r.$2);

    var cut = -1;
    for (final m in boundary.allMatches(chunk)) {
      if (m.start < chunk.length * 0.2) continue;
      if (inProtected(m.start)) continue;
      cut = m.start;
      if (m.start >= mid) break;
    }
    if (cut < 0) {
      final nl = chunk.indexOf('\n', mid);
      final candidate = nl >= 0 ? nl : mid;
      if (inProtected(candidate)) return null;
      cut = candidate;
    }
    if (cut <= 0 || cut >= chunk.length - 1) return null;
    final a = chunk.substring(0, cut).trim();
    final b = chunk.substring(cut).trim();
    if (a.isEmpty || b.isEmpty) return null;
    return (a, b);
  }
  
  /// 判定错误响应是否为「超过模型输出上限」（max_tokens 超出模型支持）：
  /// 兼容 OpenAI 兼容接口常见错误文案，供降级重试判定（单测可直接调用）。
  @visibleForTesting
  static bool isTokenLimitError(String body) {
    final s = body.toLowerCase();
    return s.contains('max_tokens') ||
        (s.contains('maximum') && s.contains('token')) ||
        s.contains('too many tokens') ||
        (s.contains('exceed') && s.contains('token'));
  }

  /// 安全提取 OpenAI 兼容响应里的首个 choice 内容文本（避免 `choices: []` 抛 RangeError，
  /// 并兼容 `content` 为文本块 `List` 的供应商）。
  static String? _extractChoiceContent(dynamic data) {
    if (data is! Map) return null;
    final choices = data['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices[0];
    if (first is! Map) return null;
    final msg = first['message'];
    if (msg is! Map) return null;
    final content = msg['content'];
    if (content is String) return content;
    if (content is List) {
      final buf = StringBuffer();
      for (final part in content) {
        if (part is Map && part['text'] is String) {
          buf.write(part['text']);
        } else if (part is String) {
          buf.write(part);
        }
      }
      return buf.isEmpty ? null : buf.toString();
    }
    return null;
  }

  static String? _extractFinishReason(dynamic data) {
    if (data is! Map) return null;
    final choices = data['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices[0];
    if (first is! Map) return null;
    final reason = first['finish_reason'];
    return reason is String ? reason : null;
  }

  /// 单次解析一个文本块。失败返回带原因的错误串，不再静默吞掉。
  /// [maxTokens]：本次请求的输出上限（超模型上限会被接口拒绝，
  /// 由调用方按降级序列重试）。
  Future<(List<Question>, String?)> _parseChunkOnce(
      String chunk, int bankId, String now,
      {int maxTokens = 8192,
      bool jsonMode = true,
      AIParseCancellationToken? cancelToken}) async {
    final prompt = '''你是一个专业的题目解析器。请从以下文本中提取所有题目，返回严格的 JSON 格式。

文本内容：
$chunk

每道题返回以下 JSON 结构：
{
  "questions": [
    {
      "title": "题目题干（逐字照抄原文；可去题号，但原文中的括号标注必须原样保留，如开头的(共用题干题)、结尾的(2016/2018 初级士))",
      "options": ["选项A内容", "选项B内容", ...],
      "correct_answer": "A/B/C/D/对/错/填空答案",
      "question_type": "single_choice/multi_choice/true_false/fill_blank/ming_jie/jian_da/jie_da",
      "analysis": "如果原文有解析则提取，否则留空",
      "knowledge_point": "该题所属的知识点或章节，如'函数极限''近代史''牛顿定律'"
    }
  ]
}

规则：
1. 单选题：question_type="single_choice"，options 至少2个，correct_answer 如 "A"
2. 多选题：question_type="multi_choice"，correct_answer 用逗号分隔如 "A,C"
3. 判断题：question_type="true_false"，options 为空 []，correct_answer 为 "对" 或 "错"
4. 填空题：question_type="fill_blank"，options 为空 []，correct_answer 为正确答案文本（多空用中文分号；分隔）
5. 名词解释：question_type="ming_jie"，options 为空 []，correct_answer 为完整释义段落
6. 简答题：question_type="jian_da"，options 为空 []，correct_answer 为参考答案段落
7. 问答题：question_type="jie_da"，options 为空 []，correct_answer 为参考答案段落
8. knowledge_point 命名规范：用教材章节式命名（如"函数极限""近代史""电磁学"），不加学科前缀，控制在10字以内
9. 原文中的解析内容请保留到 analysis 字段。
10. 只返回 JSON，不要任何其他文字。
11. 控制输出长度：题干/选项/答案如实提取即可，不要添加原文没有的冗余描述
12. 文中形如 {{img:N}} 的图片占位符必须原样保留在对应题目的对应字段（题干/选项/解析）的对应位置，不得删改、翻译、重排或补全
13. 题干与选项必须逐字照抄原文，不得改写、缩写、合并或省略任何内容；括号里的年份/级别/考试标签（如"(2016/2018 初级士)"、开头的"(共用题干题)"）属于题干正文，必须原样保留
14. 每一道题都必须输出，一道都不能少；即使题干很短、看起来不完整，也原样输出，不得跳过、合并或并入上一题
15. 配伍选择题（B 型题，如「[1~4 题共用选项]」「共用备选答案」，先列出 A~E 选项再列出多道简短小题如「1. 真溶液（A）。」）：必须将前面共用的全部 A~E 选项完整复制到组内**每一道小题**的 options 数组中，每道小题均设为 question_type="single_choice"（多选答案则 "multi_choice"），绝不可留空 options 或误判为填空题；题干括号内若已嵌答案字母，提取到 correct_answer 并将括号置空（如 "真溶液（）。"）
16. 数学公式与乱码规范：严禁输出私用区乱码方块字符；若原文含数学公式/希腊字母/矩阵/行列式/推导符号，请统一还原为标准 Unicode（λ, α, β, γ, Λ, ∴, ∵, ⇒, ⇔, ≠, ∈, ×）或用 \$...\$ 包裹的 LaTeX（如 \$\\frac{a}{b}\$、\$\\sqrt{x}\$、\$\\begin{pmatrix}1 & 2 \\\\ 3 & 4\\end{pmatrix}\$）。**JSON 转义铁律：所有反斜杠在 JSON 字符串内必须双写为 `\\`（如 `\\frac`、`\\times`、`\\begin`、`\\right`、`\\theta`）**。单值/单公式计算题用 "calc"；多步推导、证明题（「证明…」）或包含 (1)(2) 多问的高数/线代题统一设为 "jie_da"（简答/问答自评），方便用户对照标准解答。
17. 从右向左语言（RTL）规范：遇到阿拉伯语、希伯来语、波斯语等 RTL 题目时，严格按原文逻辑顺序保留，绝不倒序重排字符或数字；阿拉伯语选项标识（أ / ب / ج / د）依次映射进 options 数组，correct_answer 统一输出为 A / B / C / D。

请直接返回 JSON：''';

    try {
      final requestBody = jsonEncode({
        'model': _settings.model,
        'messages': [
          {
            'role': 'system',
            'content': '你是一个精确的 JSON 格式题目解析器。只返回合法 JSON，不返回任何其他内容。'
          },
          {'role': 'user', 'content': prompt},
        ],
        'temperature': 0.1,
        // v1.27 截断修复：默认放宽到 8192；超模型上限时由降级序列重试。
        'max_tokens': maxTokens,
        // 部分网关在 json 模式下会回 200 + 空 content，空响应重试时会关掉它。
        if (jsonMode) 'response_format': {'type': 'json_object'},
      });
      final response = await _postWithCancel(
        _client.post(
          ApiEndpoint.resolve(_settings.apiEndpoint),
          headers: await _headers(),
          body: requestBody,
        ).timeout(const Duration(seconds: 60)),
        cancelToken,
      );
      if (response == null) {
        return (<Question>[], _cancelledMessage);
      }

      if (response.statusCode == 200) {
        final logger = DebugLogService.instance;
        final rawBytes = response.bodyBytes;
        logger.logRawResponse(_settings.apiEndpoint, response.statusCode, rawBytes.length);
        final decoded = utf8.decode(rawBytes, allowMalformed: true);
        logger.logUtf8Decode(rawBytes.length, decoded.length, decoded);
        final data = jsonDecode(decoded);
        final content = _extractChoiceContent(data) ?? '';
        // 空内容（null/空串/只剩 ``` 围栏）：多为服务端瞬时空响应（限流、
        // 余额临界、内容过滤）。此前空串会一路走到 jsonDecode('') 炸出
        // "Unexpected end of input"——用户看到的是一堆异常堆栈，完全看不懂
        if (_isBlankContent(content)) {
          return (<Question>[], 'AI 返回了空响应（可能是限流或账户余额不足）');
        }
        logger.log('PIPE:DECODE', 'contentLen=${content.length}  parsing questions...');
        _trackUsage(data);

        // v1.32：输出撞 max_tokens 时 finish_reason=length。旧实现靠「抢修」
        // 只保住前部题目、却把整块当成功——实测 120 题文档因此只拿回 71 题。
        // 现在带 TOKEN_LIMIT 标记返回，让上层拆半重试（拆开后每块都短，能完整输出）。
        final finishReason = _extractFinishReason(data) ?? '';
        if (finishReason == 'length') {
          Map<String, dynamic>? salvaged;
          try {
            salvaged = _extractJson(content);
          } catch (_) {
            salvaged = repairTruncatedJson(content);
          }
          final qs = salvaged == null
              ? <Question>[]
              : repairSharedOptionsFromChunk(
                  chunk,
                  _questionsFromJson(salvaged, bankId, now),
                );
          DebugLogService.instance
              .log('PIPE:DECODE', 'finish_reason=length 已抢救 ${qs.length} 题，转拆半重试');
          return (qs, 'AI 输出被截断（输出上限）$_truncatedOutputMarker');
        }

        // 解析 JSON 响应（容忍 ```json 围栏等常见模型输出格式）；
        // v1.27 截断修复：输出撞 max_tokens 被截断时，抢修到最后一个完整题目对象，
        // 挽救前部完整部分，不再整块作废。
        Map<String, dynamic> parsed;
        try {
          parsed = _extractJson(content);
        } catch (e) {
          final repaired = repairTruncatedJson(content);
          if (repaired == null) {
            // 不把原始异常串（带 ^ 定位符）抛给用户——它看起来像程序崩溃
            return (<Question>[], 'AI 解析生成失败：响应不是合法 JSON'
                '（可能被截断或返回了异常内容，已尝试抢修仍失败）');
          }
          parsed = repaired;
          logger.log('PIPE:DECODE',
              '输出被截断已抢修：挽救前部完整题目（原错：$e）');
        }
        final questionsList = parsed['questions'] as List?;
        if (questionsList == null) {
          return (<Question>[], 'AI 解析生成失败：响应缺少 questions 字段');
        }

        return (
          repairSharedOptionsFromChunk(
            chunk,
            _questionsFromJson(parsed, bankId, now),
          ),
          null,
        );
      } else {
        // v1.27：识别「输出上限」类错误（用户换模型/中转站上限低时出现），
        // 加内部标记供降级重试；其余错误如实上报。
        final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
        if (isTokenLimitError(bodyText)) {
          return (<Question>[], 'AI服务返回错误 (${response.statusCode})$_tokenLimitMarker');
        }
        // 401/402 是终态错误（Key 无效/余额不足），重试无益——
        // 打标记让重试层直接放行报错；其余状态码在统一前缀后给人话
        final code = response.statusCode;
        final permanent =
            (code == 401 || code == 402 || code == 404) ? _permanentMarker : '';
        final friendly = switch (code) {
          401 => 'API Key 无效或无权限，请在设置里核对',
          402 => '账户余额不足，请充值或更换 API Key',
          404 => 'API 地址不对，接口不存在——请检查地址是否填到完整路径',
          429 => '请求过于频繁，稍后再试',
          >= 500 => 'AI 服务暂时不可用，稍后再试',
          _ => '未知错误',
        };
        return (<Question>[], 'AI服务返回错误 ($code)：$friendly$permanent');
      }
    } catch (e) {
      return (<Question>[], 'AI请求失败: $e');
    }
  }

  /// 空内容判定：null / 空白 / 只剩 ``` 围栏，都算「服务端没给东西」
  static bool _isBlankContent(String? s) =>
      s == null || _stripFence(s).trim().isEmpty;

  /// 装配题目（文本切题与视觉切题共用同一套字段清洗与题型判定）
  List<Question> _questionsFromJson(
      Map<String, dynamic> parsed, int bankId, String now) {
    final questionsList = parsed['questions'] as List? ?? const [];
    final out = <Question>[];
    for (final raw in questionsList) {
      if (raw is! Map) continue;
      var title = _cleanTitle((raw['title'] ?? '').toString());
      final rawOpts = (raw['options'] as List?)
              ?.map((o) => o.toString().trim())
              .where((o) => o.isNotEmpty)
              .toList() ??
          [];
      var opts = _cleanOptionList(rawOpts);
      // v1.30：PDF/扫描件常把选项并进题干，或模型干脆给空 options——
      // 先尝试从题干里把「A. …… B. ……」拆回选项，再判题型。
      // 不补这一步，带字母答案的选择题会被判成填空题（真机反馈）。
      if (opts.isEmpty) {
        final inline = _splitInlineOptions(title);
        if (inline != null) {
          title = inline.$1;
          opts = inline.$2;
        }
      }
      final rawAiType =
          (raw['question_type'] ?? '').toString().trim().toLowerCase();
      final isExplicitNonChoice = rawAiType == 'fill_blank' ||
          rawAiType == 'calc' ||
          rawAiType == 'cloze' ||
          rawAiType == 'image_occlusion' ||
          rawAiType == 'ming_jie' ||
          rawAiType == 'jian_da' ||
          rawAiType == 'jie_da';
      var answer = _cleanAnswerText((raw['correct_answer'] ?? '').toString());
      if (opts.isNotEmpty || !isExplicitNonChoice) {
        answer = _normalizeChoiceAnswer(answer);
      }
      // v1.32：无选项且答案是判断题写法（√/×/正确/错误/是/否）→ 归一成 对/错，
      // 否则 UI 只提交「对/错」、判分永远不相等。
      if (opts.isEmpty && !isExplicitNonChoice) {
        final tf = normalizeTrueFalseAnswer(answer);
        if (tf != null) answer = tf;
      }
      // v1.33：题干为空 = 模型对「只剩选项/答案的残片」硬造出来的条目，
      // 入库后是一条点不开的空题，直接丢弃并留日志（切块修好后不该再出现）。
      if (title.isEmpty) {
        DebugLogService.instance.log('PIPE:DECODE',
            '丢弃空题干条目（options=${opts.length} answer=$answer）');
        continue;
      }
      final detectedType = _detectType(raw, answer: answer, options: opts);
      final normalizedAnswer = (detectedType == 'single_choice' ||
              detectedType == 'multi_choice')
          ? answer.toUpperCase()
          : answer;
      final cleanTitle =
          MathSymbolNormalizer.normalize(repairCorruptedLatexControlChars(title));
      final cleanOpts = [
        for (final o in opts)
          MathSymbolNormalizer.normalize(repairCorruptedLatexControlChars(o)),
      ];
      final cleanAnswer = MathSymbolNormalizer.normalize(
          repairCorruptedLatexControlChars(normalizedAnswer));
      final cleanAnalysis = _nullIfEmpty(
        MathSymbolNormalizer.normalize(repairCorruptedLatexControlChars(
            raw['analysis']?.toString().trim() ?? '')),
      );
      out.add(Question(
        bankId: bankId,
        title: cleanTitle,
        options: cleanOpts,
        correctAnswer: cleanAnswer,
        analysis: cleanAnalysis,
        questionType: detectedType,
        knowledgePoint: _nullIfEmpty(raw['knowledge_point']?.toString().trim()),
        createdAt: now,
      ));
    }
    return out;
  }

  /// B 型配伍选择题本地兜底修复：
  /// 即使模型忽略提示词仍漏掉共用选项（输出 options=[]、答案 A/B/C/D），
  /// 直接从原文分块中抽取 `[X~Y 题共用选项]` 后的 A~H 选项列表并自动回填到
  /// 对应小题，同时把题型修正为 single_choice / multi_choice。
  @visibleForTesting
  static List<Question> repairSharedOptionsFromChunk(
    String chunk,
    List<Question> parsed,
  ) {
    if (parsed.isEmpty || chunk.trim().isEmpty) return parsed;
    final groups = _extractSharedOptionGroups(chunk);
    if (groups.isEmpty) return parsed;

    String normStem(String s) => _cleanTitle(s)
        .replaceAll(RegExp(r'[（(]\s*[A-Ha-h,，、\s]*[）)]'), '')
        .replaceAll(RegExp(r'[\s。．.,，、；;:：?？!！_\-]+'), '')
        .toLowerCase();

    return parsed.map((q) {
      if (q.options.isNotEmpty) return q;
      final qStem = normStem(q.title);
      _SharedOptionGroup? matched;
      if (qStem.isNotEmpty) {
        for (final g in groups) {
          if (g.stems.any((st) =>
              st == qStem ||
              (st.length >= 2 &&
                  qStem.length >= 2 &&
                  (st.contains(qStem) || qStem.contains(st))))) {
            matched = g;
            break;
          }
        }
      }
      // 块内只有一个共用选项组且答案是选项字母时兜底命中该组
      if (matched == null &&
          groups.length == 1 &&
          RegExp(r'^[A-H](?:[,，、\s]*[A-H])*$')
              .hasMatch(q.correctAnswer.trim().toUpperCase())) {
        matched = groups.first;
      }
      if (matched == null) return q;

      var ans = q.correctAnswer.trim().toUpperCase();
      var title = q.title;
      // 若答案为空但题干括号中嵌有答案字母（如「真溶液（A）。」），顺带抽出
      if (ans.isEmpty) {
        final embedded =
            RegExp(r'[（(]\s*([A-Ha-h]{1,6})\s*[）)]').firstMatch(title);
        if (embedded != null) {
          ans = embedded.group(1)!.toUpperCase();
          title = title.replaceRange(embedded.start, embedded.end, '（）');
        }
      }
      final letters = ans
          .split(RegExp(r'[,，、\s]+'))
          .where((e) => RegExp(r'^[A-H]$').hasMatch(e))
          .toList();
      final nextType = letters.length > 1 ||
              (ans.length > 1 && RegExp(r'^[A-H]+$').hasMatch(ans))
          ? 'multi_choice'
          : 'single_choice';
      return q.copyWith(
        title: title,
        options: matched.options,
        correctAnswer: ans.isEmpty ? q.correctAnswer : ans,
        questionType: nextType,
      );
    }).toList();
  }

  /// 从文本分块抽取全部配伍共用选项组（前置 A~H 选项 + 紧跟的小题题干）。
  static List<_SharedOptionGroup> _extractSharedOptionGroups(String chunk) {
    final lines = chunk.split('\n');
    final groups = <_SharedOptionGroup>[];
    final optLineRe = RegExp(r'^\s*[（(]?([A-H])[）)]?[\.．、\s]+(.+)$');
    var i = 0;
    while (i < lines.length) {
      if (!_sharedOptionHeaderPattern.hasMatch(lines[i])) {
        i++;
        continue;
      }
      final range = _parseSharedOptionRange(lines[i]);
      i++;
      final opts = <String>[];
      // 收集紧随其后的 A..H 选项（支持一行多选项，如 `A. xx  B. yy`）
      while (i < lines.length) {
        final line = lines[i].trim();
        if (line.isEmpty) {
          i++;
          continue;
        }
        if (_sharedOptionHeaderPattern.hasMatch(line) || isQuestionStart(line)) {
          break;
        }
        final inlineMatches =
            RegExp(r'(?:^|\s)[（(]?([A-H])[）)]?[\.．、]\s*').allMatches(line).toList();
        if (inlineMatches.length >= 2) {
          for (var k = 0; k < inlineMatches.length; k++) {
            final start = inlineMatches[k].end;
            final end =
                k + 1 < inlineMatches.length ? inlineMatches[k + 1].start : line.length;
            final text = line.substring(start, end).trim();
            if (text.isNotEmpty) opts.add(text);
          }
          i++;
          continue;
        }
        final m = optLineRe.firstMatch(line);
        if (m != null) {
          final text = m.group(2)!.trim();
          if (text.isNotEmpty) opts.add(text);
          i++;
          continue;
        }
        // 非选项行：若已收到选项则进入小题区
        if (opts.isNotEmpty) break;
        i++;
      }
      if (opts.length < 2) continue;

      final stems = <String>[];
      while (i < lines.length) {
        final line = lines[i].trim();
        if (line.isEmpty) {
          i++;
          continue;
        }
        if (_sharedOptionHeaderPattern.hasMatch(line)) break;
        if (isQuestionStart(line)) {
          final qNo = _extractLeadingQuestionNo(line);
          if (range != null &&
              qNo != null &&
              (qNo < range.$1 || qNo > range.$2)) {
            break;
          }
          final clean = _cleanTitle(line)
              .replaceAll(RegExp(r'[（(]\s*[A-Ha-h,，、\s]*[）)]'), '')
              .replaceAll(RegExp(r'[\s。．.,，、；;:：?？!！_\-]+'), '')
              .toLowerCase();
          if (clean.isNotEmpty) stems.add(clean);
          i++;
          continue;
        }
        // 遇到新的大题标题或新的选项起始，结束本组
        if (optLineRe.hasMatch(line)) break;
        i++;
      }
      groups.add(_SharedOptionGroup(options: opts, stems: stems));
    }
    return groups;
  }

  /// 题干清洗：剥掉模型偶尔抄回来的结构标记（`【题干】`/`【题型】X`）与行首题号。
  /// 切块改成按 `【题型】/【题干】` 分块后，模型更容易把标记带进 title——
  /// 不剥掉会让同一道题的题干与标准答案对不上（题干一致率虚降）。
  @visibleForTesting
  static String cleanParsedTitle(String raw) => _cleanTitle(raw);

  static String _cleanTitle(String raw) {
    var t = raw.trim();
    if (t.isEmpty) return t;
    t = t.replaceFirst(RegExp(r'^\s*【\s*(?:题干|题型|答案|解析)\s*】\s*'), '');
    t = t.replaceFirst(
        RegExp(r'^\s*(?:\d+\s*[\.、．\)）]|[（(]\s*\d+\s*[）)]|第\s*\d+\s*题[:：]?)\s*'),
        '');
    return t.trim();
  }

  /// 常见拉丁学名属名缩写白名单（如 E. coli / S. aureus），防止被误当选项字母剥除，
  /// 同时不影响 "A. apple" / "B. decrease" / "C. mitosis" 等普通英文选项的正常剥离。
  static final RegExp _knownLatinBinomial = RegExp(
    r'^\s*[A-Z]\.\s*(?:coli|aureus|pylori|tuberculosis|aeruginosa|pneumoniae|'
    r'subtilis|difficile|pallidum|gonorrhoeae|albicans|influenzae|enteritidis|'
    r'typhi|cholerae|pestis|anthracis|botulinum|tetani|perfringens|diphtheriae|'
    r'pertussis|meningitidis|epidermidis|faecalis|pyogenes|mutans|salivarius|'
    r'trachomatis|burgdorferi|fragilis|melanogaster|elegans|cerevisiae|thaliana)\b',
  );

  static final RegExp _generalLatinBinomial =
      RegExp(r'^\s*[A-Z]\.\s+[a-z][a-z\-]+\b');

  static bool _matchesExpectedPrefix(String raw, int expectedIndex) {
    if (expectedIndex < 0 || expectedIndex >= 26) return false;
    final expected = String.fromCharCode(65 + expectedIndex);
    return RegExp('^\\s*[（(]?\\s*$expected\\s*[）)]\\s*', caseSensitive: false)
            .hasMatch(raw) ||
        RegExp('^\\s*$expected\\s*[\\.．、\\)）]\\s*').hasMatch(raw);
  }

  /// 整组选项清洗：结合整组前缀一致性与已知拉丁双名守卫，
  /// 既能完整剥离 "A. apple / B. decrease"，又能保护未加前缀选项列表里的任意拉丁学名。
  static List<String> _cleanOptionList(List<String> rawOpts) {
    var prefixedCount = 0;
    for (var i = 0; i < rawOpts.length; i++) {
      if (_matchesExpectedPrefix(rawOpts[i], i)) prefixedCount++;
    }
    final opts = <String>[];
    for (var i = 0; i < rawOpts.length; i++) {
      final raw = rawOpts[i];
      if (prefixedCount == 1 &&
          rawOpts.length >= 2 &&
          _matchesExpectedPrefix(raw, i) &&
          _generalLatinBinomial.hasMatch(raw)) {
        opts.add(raw.trim());
        continue;
      }
      final cleaned = _cleanOptionText(raw, expectedIndex: i);
      if (cleaned.isNotEmpty) opts.add(cleaned);
    }
    return opts;
  }

  /// 选项文本清洗：剥掉「A. / (A) / A、」这类标签，并在撞到 `【答案】/【解析】`
  /// 时截断（模型偶尔把块尾的答案行并进最后一个选项）。
  @visibleForTesting
  static String cleanParsedOption(String raw, {int? expectedIndex}) =>
      _cleanOptionText(raw, expectedIndex: expectedIndex);

  static String _cleanOptionText(String raw, {int? expectedIndex}) {
    var t = raw.trim();
    if (t.isEmpty) return t;
    final cut = RegExp(r'【\s*(?:答案|正确答案|参考答案|解析)\s*】').firstMatch(t);
    if (cut != null && cut.start > 0) t = t.substring(0, cut.start).trim();
    if (expectedIndex != null) {
      if (expectedIndex >= 0 && expectedIndex < 26) {
        final expected = String.fromCharCode(65 + expectedIndex);
        t = t.replaceFirst(
          RegExp('^\\s*[（(]?\\s*$expected\\s*[）)]\\s*', caseSensitive: false),
          '',
        );
        if (!_knownLatinBinomial.hasMatch(t)) {
          t = t.replaceFirst(
            RegExp('^\\s*$expected\\s*[\\.．、\\)）]\\s*'),
            '',
          );
        }
      }
      return t.trim();
    }
    t = t.replaceFirst(RegExp(r'^\s*[（(]?\s*[A-Ha-h]\s*[）)]\s*'), '');
    // 独立调用未传选项下标时，避免误剥拉丁学名属名缩写（如 "E. coli"、"S. aureus"）
    if (!_generalLatinBinomial.hasMatch(t)) {
      t = t.replaceFirst(RegExp(r'^\s*[A-H]\s*[\.．、]\s*'), '');
    }
    return t.trim();
  }

  /// 答案文本清洗：`【答案】B` / `答案：B` / `正确答案是B` 先剥标记再归一，
  /// 否则整串会被当成文本答案，与标准答案永远不相等。
  @visibleForTesting
  static String cleanParsedAnswer(String raw) => _cleanAnswerText(raw);

  static String _cleanAnswerText(String raw) {
    var t = raw.trim();
    if (t.isEmpty) return t;
    t = t.replaceFirst(
        RegExp(r'^\s*【?\s*(?:正确答案|参考答案|答案)\s*】?\s*[:：]?\s*'), '');
    return t.trim();
  }

  /// 从题干里拆出内联选项：`题干 A. 甲 B. 乙 C. 丙 D. 丁`。
  ///
  /// 标签必须从 A 起连续出现 ≥2 个（否则多半是正文里的字母），
  /// 拆成功返回 (干净题干, 选项列表)，拆不动返回 null。
  @visibleForTesting
  static (String, List<String>)? splitInlineOptions(String title) =>
      _splitInlineOptions(title);

  static (String, List<String>)? _splitInlineOptions(String title) {
    if (title.length < 8) return null;
    final labelRe = RegExp(r'([A-H])[\.、．\)）]\s*');
    final matches = <RegExpMatch>[];
    for (final m in labelRe.allMatches(title)) {
      // 标签前一个字符不能是字母/数字（否则是缩写或编号，不是选项）
      if (m.start > 0 && RegExp(r'[A-Za-z0-9]').hasMatch(title[m.start - 1])) {
        continue;
      }
      matches.add(m);
    }
    if (matches.length < 2) return null;
    for (var i = 0; i < matches.length; i++) {
      if (matches[i].group(1) != String.fromCharCode(65 + i)) return null;
    }
    final head = title.substring(0, matches.first.start).trim();
    if (head.isEmpty) return null;
    final opts = <String>[];
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].end;
      final end = i + 1 < matches.length ? matches[i + 1].start : title.length;
      final text = title.substring(start, end).trim();
      if (text.isEmpty) return null;
      opts.add(text);
    }
    return (head, opts);
  }

  /// 只由选项字母组成的答案归一成 `A,C` 形式（容忍 `A、C`、`A，C`、`A C`）。
  /// 不是纯字母答案（填空/主观题）原样返回，避免误伤文本答案。
  @visibleForTesting
  static String normalizeChoiceAnswer(String raw) => _normalizeChoiceAnswer(raw);

  static String _normalizeChoiceAnswer(String raw) =>
      answer_norm.normalizeChoiceAnswer(raw);

  /// 判断题答案归一：√/✓/正确/是/T/TRUE 与 ×/✗/错误/否/F/FALSE → 对/错。
  /// 不是判断题写法时返回 null（不做任何改写）。
  @visibleForTesting
  static String? normalizeTrueFalseAnswer(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return null;
    if (RegExp(r'^(?:对|正确|是|√|✓|T|TRUE|Y|YES)$', caseSensitive: false)
        .hasMatch(t)) {
      return '对';
    }
    if (RegExp(r'^(?:错|错误|否|×|✗|X|F|FALSE|N|NO)$', caseSensitive: false)
        .hasMatch(t)) {
      return '错';
    }
    return null;
  }


  // ════════════════════════════════════════════════════════════
  // 视觉切题（扫描版/图片字 PDF）
  //
  // 动机：真实题库里有大量扫描版 PDF——字是"画在图片里的"（每页就是一张
  // 整页位图，PDFium 抽字为 0），文字切题无从下手。这类页面直接把页图
  // 交给视觉模型切题，识别+切题一步到位；失败口径与文本切题完全一致。
  // 换图不换信任模型：仍是用户自己的 Key（BYOK）直连模型服务商。
  // ════════════════════════════════════════════════════════════

  /// 视觉切题提示词：把一页「题库文档」扫描图切题入库——只提取，不出题
  static const String _visionPrompt = '''
你是一个专业的题目解析器。下面是一张题库文档（扫描件）的页面图片，请把页面上的所有题目切出来，返回严格的 JSON，只返回 JSON，不要任何其他文字。

要求：
1. **内容提取**：逐字提取题干、选项、答案、解析，不要改写、补写或翻译
   - 题号可省略（无论是"一、二、三"还是"1、2、3"）
   - 页面底部的页码、页眉页脚不是题目内容，要跳过

2. **答案处理**（重要）：
   - 如果页面上明确给出了答案（如"答案：C"、选项后标注"√"、页面边缘的答案速查表），就提取到 correct_answer
   - 如果页面上**没有答案**（只有题干和选项），就把 correct_answer 留空（空字符串 ""），不要猜测

3. **JSON 结构**：{"questions":[{"title","options","correct_answer","question_type","analysis","knowledge_point"}]}
   - question_type 取值：single_choice / multi_choice / true_false / fill_blank / ming_jie / jian_da / jie_da
   - options 只存选项内容（不含 "A." "B." 等前缀）
   - 多选答案用逗号分隔如 "A,C"
   - analysis 和 knowledge_point 如果页面上没有就留空

4. **特殊情况**：
   - 文中形如 {{img:N}} 的占位符原样保留（若有）
   - 页面上没有题目时返回 {"questions": []}
   - 题干跨多行时，合并成一个完整题干（去掉不必要的换行）
   - 配伍选择题（B 型题 / `[1~4 题共用选项]` / 共用备选答案）：将前面共用的 A~E 选项完整复制到组内每一道小题的 options 数组中，question_type 设为 single_choice（多选则 multi_choice），不得留空 options 或误判为填空题；题干括号中嵌有答案字母（如 `真溶液（A）。`）时提取到 correct_answer 并清空括号内的字母
   - 数学/电工/物理公式、分数、根号、上下标与希腊字母（如 `R₁`、`Z₁`、`φ₁`、`√3`）必须完整保留并转为规范 Unicode 或用 `\$...\$` 包裹的 LaTeX（如 `\$\\\\frac{a}{b}\$`、`\$\\\\lim_{x\\\\to 0}\$`、`\$\\\\int_0^1 x\\\\,dx\$`）；**JSON 字符串中所有反斜杠必须双写为 `\\\\`**，不得漏掉变量字母或符号
''';

  /// 单页视觉切题（供流式导入逐页调用）。
  ///
  /// 与 [parseQuestionsFromPageImages] 同口径（含重试与错误前缀），只是把
  /// 「一页」暴露出来，让调用方可以边渲染边送模型、不整册驻留内存。
  Future<(List<Question>, String?)> parseOnePageImage(
    Uint8List jpeg,
    int bankId,
    String now, {
    AIParseCancellationToken? cancelToken,
    bool preservePermanentMarker = false,
  }) async {
    final r = await _parsePageImageWithRetry(jpeg, bankId, now,
        cancelToken: cancelToken);
    // 与 parseQuestionsFromPageImages 同口径：默认剥离内部哨兵标记；
    // 流式调用方可设 preservePermanentMarker: true 以便遇到 401/402/404 时立即熔断。
    var err = r.$2;
    if (err != null) {
      err = err
          .replaceAll(_tokenLimitMarker, '')
          .replaceAll(_truncatedOutputMarker, '');
      if (!preservePermanentMarker) {
        err = err.replaceAll(_permanentMarker, '');
      }
    }
    return (r.$1, err);
  }

  /// 判断错误信息是否包含终态错误哨兵（供流式扫描 PDF 导入在首错时立即熔断）
  static bool isPermanentErrorMarker(String? err) =>
      err != null && err.contains(_permanentMarker);

  /// 剥离内部错误标记供用户展示
  static String stripInternalMarkers(String err) => err
      .replaceAll(_tokenLimitMarker, '')
      .replaceAll(_truncatedOutputMarker, '')
      .replaceAll(_permanentMarker, '');

  /// 扫描页逐页视觉切题。错误聚合形如「第 N 页：…」，与文本切题的
  /// 「第 N 块」同口径；进度按页回调。
  Future<AIParseResult> parseQuestionsFromPageImages(
    List<Uint8List> pages,
    int bankId,
    void Function(int done, int total)? onProgress, {
    AIParseCancellationToken? cancelToken,
  }) async {
    final allQuestions = <Question>[];
    final errors = <String>[];
    final now = DateTime.now().toIso8601String();
    final budget = _ParseBudget(max(6, pages.length * 2));
    for (var i = 0; i < pages.length; i++) {
      if (_isCancelled(cancelToken)) break;
      final result = await _parsePageImageWithRetry(
        pages[i],
        bankId,
        now,
        cancelToken: cancelToken,
        budget: budget,
      );
      if (_isCancelled(cancelToken)) {
        errors.add(_cancelledMessage);
        break;
      }
      allQuestions.addAll(result.$1);
      final err = result.$2;
      if (err != null) {
        final isPerm = err.contains(_permanentMarker);
        errors.add('第 ${i + 1} 页：'
            '${err.replaceAll(_tokenLimitMarker, '').replaceAll(_truncatedOutputMarker, '').replaceAll(_permanentMarker, '')}');
        if (isPerm) break;
      }
      onProgress?.call(i + 1, pages.length);
    }
    return AIParseResult(allQuestions, errors.length, errors);
  }

  /// 与文本切题同款重试骨架：空响应/限流退避重试 3 次；终态错误（401/402/404/
  /// 模型不支持看图）立即作罢；取消令牌在每个重试检查点生效。
  Future<(List<Question>, String?)> _parsePageImageWithRetry(
      Uint8List jpeg, int bankId, String now,
      {AIParseCancellationToken? cancelToken, _ParseBudget? budget}) async {
    (List<Question>, String?) result = (<Question>[], '未尝试');
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_isCancelled(cancelToken)) {
        return (<Question>[], _cancelledMessage);
      }
      if (attempt > 0) {
        await _waitOrCancel(retryDelay(attempt), cancelToken);
        if (_isCancelled(cancelToken)) {
          return (<Question>[], _cancelledMessage);
        }
        if (budget != null && !budget.take()) {
          return (<Question>[], _budgetExhaustedMessage);
        }
      }
      result = await _parsePageImageOnce(jpeg, bankId, now,
          cancelToken: cancelToken);
      if (_isCancelled(cancelToken)) {
        return (<Question>[], _cancelledMessage);
      }
      if (result.$2 == null) return result;
      if (result.$2!.contains(_permanentMarker)) break;
      // 输出撞上限：同样 max_tokens 重试不会有更多输出，立即返回让上层报失败页
      if (result.$2!.contains(_tokenLimitMarker) ||
          result.$2!.contains(_truncatedOutputMarker)) {
        break;
      }
    }
    return result;
  }

  Future<(List<Question>, String?)> _parsePageImageOnce(
      Uint8List jpeg, int bankId, String now,
      {AIParseCancellationToken? cancelToken}) async {
    try {
      final useVision = _settings.useIndependentVisionModel;
      final endpoint =
          useVision ? _settings.effectiveVisionEndpoint : _settings.apiEndpoint;
      final apiKey =
          useVision ? _settings.effectiveVisionApiKey : _settings.apiKey;
      final model =
          useVision ? _settings.effectiveVisionModel.trim() : _settings.model;
      final b64 = base64Encode(jpeg);
      final response = await _postWithCancel(
        _client.post(
          ApiEndpoint.resolve(endpoint),
          headers: await _headersFor(endpoint, apiKey),
          body: jsonEncode({
            'model': model,
            'messages': [
              {
                'role': 'user',
                'content': [
                  {'type': 'text', 'text': _visionPrompt},
                  {
                    'type': 'image_url',
                    'image_url': {'url': 'data:image/jpeg;base64,$b64'}
                  },
                ],
              },
            ],
            'temperature': 0.1,
            // 视觉模型逐图慢（整页扫描信息量大），超时与输出上限都放宽
            'max_tokens': 8192,
          }),
        ).timeout(const Duration(seconds: 120)),
        cancelToken,
      );
      if (response == null) {
        return (<Question>[], _cancelledMessage);
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = _extractChoiceContent(data) ?? '';
        if (_isBlankContent(content)) {
          return (<Question>[], 'AI 返回了空响应（可能是限流或账户余额不足）');
        }
        _trackUsage(data);
        // v1.32：单页题目撞输出上限时 finish_reason=length——旧实现抢修后
        // 仍当成功，页尾题目静默丢失。带标记返回，让调用方计入失败页。
        final finishReason = _extractFinishReason(data) ?? '';
        if (finishReason == 'length') {
          Map<String, dynamic>? salvaged;
          try {
            salvaged = _extractJson(content);
          } catch (_) {
            salvaged = repairTruncatedJson(content);
          }
          final qs = salvaged == null
              ? <Question>[]
              : _questionsFromJson(salvaged, bankId, now);
          return (qs, '该页输出被截断（题目过多）$_truncatedOutputMarker');
        }
        Map<String, dynamic> parsed;
        try {
          parsed = _extractJson(content);
        } catch (e) {
          final repaired = repairTruncatedJson(content);
          if (repaired == null) {
            return (<Question>[], 'AI 解析生成失败：响应不是合法 JSON'
                '（可能被截断或返回了异常内容，已尝试抢修仍失败）');
          }
          parsed = repaired;
        }
        if (parsed['questions'] is! List) {
          return (<Question>[], 'AI 解析生成失败：响应缺少 questions 字段');
        }
        return (_questionsFromJson(parsed, bankId, now), null);
      }

      final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
      // 模型不支持看图是终态：换模型/先转 DOCX 才有意义，重试无益
      final code = response.statusCode;
      final lower = bodyText.toLowerCase();
      final looksVisionUnsupported = (code == 400 || code == 415 || code == 422) &&
          (lower.contains('image') ||
              lower.contains('vision') ||
              lower.contains('multimodal') ||
              bodyText.contains('图片'));
      if (looksVisionUnsupported) {
        return (<Question>[], '当前模型不支持识别图片：请换支持看图的模型'
            '（如通义 qwen-vl、智谱 glm-4v、GPT-4o 等 OpenAI 兼容视觉模型），'
            '或先用 OCR 工具把扫描件转成 DOCX 再导入$_permanentMarker');
      }
      if (isTokenLimitError(bodyText)) {
        return (<Question>[], 'AI服务返回错误 ($code)$_tokenLimitMarker');
      }
      final permanent =
          (code == 401 || code == 402 || code == 404) ? _permanentMarker : '';
      final friendly = switch (code) {
        401 => 'API Key 无效或无权限，请在设置里核对',
        402 => '账户余额不足，请充值或更换 API Key',
        429 => '请求过于频繁，稍后再试',
        >= 500 => 'AI 服务暂时不可用，稍后再试',
        _ => '未知错误',
      };
      return (<Question>[], 'AI服务返回错误 ($code)：$friendly$permanent');
    } catch (e) {
      return (<Question>[], 'AI请求失败: $e');
    }
  }

  String? _nullIfEmpty(String? s) {
    if (s == null || s.isEmpty) return null;
    return s;
  }

  /// 解析模型返回的 JSON：剥离 ```json ... ``` 围栏与前后噪音再 decode。
  static Map<String, dynamic> _extractJson(String content) {
    return _extractJsonBody(_stripFence(content));
  }
  
  /// 剥 ```json ``` / ``` ``` 围栏
  static String _stripFence(String content) {
    var s = content.trim();
    final fence = RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$', caseSensitive: false);
    final fenceMatch = fence.firstMatch(s);
    if (fenceMatch != null) {
      s = fenceMatch.group(1)!.trim();
    }
    return s;
  }
  
  static final RegExp _latexJsonEscapeHazard = RegExp(
    r'(?:frac|forall|frown|flat|times|theta|vartheta|tau|tanh|text|textrm|textbf|textit|textsf|texttt|tilde|widetilde|tfrac|triangle|therefore|begin|beta|binom|bmod|Big|bigg|Bigg|bigl|bigr|Bigl|Bigr|boldsymbol|boxed|bot|bullet|right|rightarrow|Rightarrow|rho|varrho|rangle|rceil|rfloor|neq|nabla|notin|neg|nexists|nonumber|notag|natural)(?![A-Za-z])',
  );

  /// 在 `jsonDecode` 前修复 LLM 忘记双写反斜杠的 LaTeX JSON 字符串
  /// （如 `"\frac{1}{2}"` / `"\times"` / `"\begin{pmatrix}"` / `"\right"`）。
  @visibleForTesting
  static String repairJsonLatexEscapes(String rawJson) {
    final buf = StringBuffer();
    var inString = false;
    var i = 0;
    final len = rawJson.length;
    while (i < len) {
      final ch = rawJson[i];
      if (!inString) {
        buf.write(ch);
        if (ch == '"') inString = true;
        i++;
        continue;
      }
      if (ch == '"') {
        buf.write(ch);
        inString = false;
        i++;
        continue;
      }
      if (ch == r'\' && i + 1 < len) {
        final next = rawJson[i + 1];
        // 已是双反斜杠 `\\` 或合法 JSON 转义 `\"`, `\/`, `\uXXXX` → 原样保留
        if (next == r'\' || next == '"' || next == '/' || next == 'u') {
          buf.write(ch);
          buf.write(next);
          i += 2;
          continue;
        }
        // \f \t \b \r \n 若后面紧跟已知无歧义 LaTeX 命令词，补成 `\\` 防止被 jsonDecode 吞成控制字符
        if ((next == 'f' ||
                next == 't' ||
                next == 'b' ||
                next == 'r' ||
                next == 'n') &&
            _latexJsonEscapeHazard.matchAsPrefix(rawJson, i + 1) != null) {
          buf.write(r'\\');
          buf.write(next);
          i += 2;
          continue;
        }
        // 其它非 JSON 合法转义（如 `\alpha`, `\sqrt`, `\cdot`, `\lim`）也必须双写
        if (next != 'f' &&
            next != 't' &&
            next != 'b' &&
            next != 'r' &&
            next != 'n') {
          buf.write(r'\\');
          buf.write(next);
          i += 2;
          continue;
        }
        buf.write(ch);
        buf.write(next);
        i += 2;
        continue;
      }
      buf.write(ch);
      i++;
    }
    return buf.toString();
  }

  /// 修复历史或第三方返回 JSON 中已被错误解析成控制字符的 LaTeX 命令
  /// （如 `<FF>rac` → `\frac`、`<BS>egin` → `\begin`、`<TAB>imes` → `\times`、`<CR>ight` → `\right`）。
  @visibleForTesting
  static String repairCorruptedLatexControlChars(String text) {
    if (!text.contains('\f') &&
        !text.contains('\b') &&
        !text.contains('\t') &&
        !text.contains('\r')) {
      return text;
    }
    return text
        .replaceAllMapped(
          RegExp(r'\f(rac|orall|rown|lat)(?![A-Za-z])'),
          (m) => '\\f${m.group(1)}',
        )
        .replaceAllMapped(
          RegExp(
              r'\x08(egin|eta|inom|mod|ig[lr]|ig[gl]r|oldsymbol|oxed|ot|ullet)(?![A-Za-z])'),
          (m) => '\\b${m.group(1)}',
        )
        .replaceAllMapped(
          RegExp(
              r'\t(imes|heta|au|anh|ext|extrm|extbf|extit|extsf|exttt|ilde|frac|riangle|herefore)(?![A-Za-z])'),
          (m) => '\\t${m.group(1)}',
        )
        .replaceAllMapped(
          RegExp(r'\r(ight|ightarrow|ightleftharpoons|ho|angle|ceil|floor)(?![A-Za-z])'),
          (m) => '\\r${m.group(1)}',
        );
  }

  static Map<String, dynamic> _extractJsonBody(String s) {
    // 剥前后花括号外的散落文本。
    final first = s.indexOf('{');
    final last = s.lastIndexOf('}');
    if (first >= 0 && last > first) {
      s = s.substring(first, last + 1);
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(s);
    } on FormatException {
      decoded = jsonDecode(repairJsonLatexEscapes(s));
    }
    return decoded is Map<String, dynamic>
        ? decoded
        : (decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{});
  }
  
  /// v1.27 截断抢修：模型输出撞 max_tokens 被截断时，截到最后一个完整题目对象、
  /// 补上数组与外层对象的闭合，挽救前部完整部分（避免整块作废）。
  /// 结构约定：{"questions": [{...}, {...} ...——从后往前逐个 '}' 尝试闭合，
  /// 最多回溯 30 层；全部失败返回 null（调用方如实上报错误）。
  @visibleForTesting
  static Map<String, dynamic>? repairTruncatedJson(String content) {
    var s = _stripFence(content);
    final first = s.indexOf('{');
    if (first < 0) return null;
    s = s.substring(first);
  
    var end = s.length;
    for (var attempt = 0; attempt < 30; attempt++) {
      final idx = s.lastIndexOf('}', end - 1);
      if (idx <= 0) break;
      end = idx;
      // 去掉切点后的尾随逗号/空白（截在题目对象后的 ',' 处时）
      var candidate =
          s.substring(0, idx + 1).replaceFirst(RegExp(r'[\s,]+$'), '');
      try {
        final decoded = jsonDecode('$candidate]}');
        if (decoded is Map<String, dynamic>) return decoded;
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } on FormatException {
        continue; // 可能截在不完整题目内部：回退到上一个 '}' 再试。
      }
    }
    return null;
  }

  String _detectType(Map q,
          {required String answer, required List<String> options}) =>
      inferQuestionType(
        aiType: (q['question_type']?.toString() ?? '').trim().toLowerCase(),
        answer: answer,
        options: options,
      );

  /// 题型判定的唯一口径（拆出来便于单测）。
  ///
  /// 规则顺序：主观题 > 多选 > 判断 > 模型说填空（但答案像选项字母且有选项 → 单选）
  /// > 有选项即单选 > 无选项但答案是字母也得算单选（v1.30：PDF 丢选项时
  /// 曾被判成填空，判分侧拿「A」比文本答案，永远判错）。
  @visibleForTesting
  static String inferQuestionType({
    required String aiType,
    required String answer,
    required List<String> options,
  }) {
    if (aiType == 'ming_jie' ||
        aiType == 'jian_da' ||
        aiType == 'jie_da' ||
        aiType == 'calc' ||
        aiType == 'cloze' ||
        aiType == 'image_occlusion') {
      return aiType;
    }
    final single = RegExp(r'^[A-H]$').hasMatch(answer);
    final multi = RegExp(r'^[A-H](,[A-H])+$').hasMatch(answer);
    if (aiType == 'multi_choice' || multi) return 'multi_choice';
    if (aiType == 'true_false' || answer == '对' || answer == '错') {
      return 'true_false';
    }
    // 答案是单个选项字母：无论模型说单选还是填空、无论选项有没有被提取出来，
    // 都按单选处理（判分侧只会拿字母去比选项，判成填空必错）。
    if (single) return 'single_choice';
    if (aiType == 'fill_blank') return 'fill_blank';
    if (options.isNotEmpty) return 'single_choice';
    return 'fill_blank';
  }

  /// 获取题目解析（优先使用缓存）
  Future<String> getAnalysis(Question question) async {
    // 先查缓存。v1.0.2 设计审查修复：缓存读取失败降级直连 AI，
    // 不再让异常冒泡卡死 loading
    if (question.id != null) {
      try {
        final cached = await _db.getCachedAnalysis(question.id!);
        if (cached != null && cached.isNotEmpty) {
          return cached;
        }
      } catch (e) {
        DebugLogService.instance.log('AI', '解析缓存读取失败，直连 AI: $e');
      }
    }

    return _generateAndCacheAnalysis(question);
  }

  /// 生成解析并缓存（失败串不入缓存，下次点击可重新请求）
  Future<String> _generateAndCacheAnalysis(Question question,
      {String? bankSubject}) async {
    final analysis =
        await _callAIForAnalysis(question, bankSubject: bankSubject);
    if (question.id != null && analysis.isNotEmpty && !isAiError(analysis)) {
      await _db.cacheAnalysis(question.id!, analysis);
    }
    return analysis;
  }

  // ════════════════════════════════════════════════════════════
  // 流式输出（SSE）
  //
  // 动机：让用户看到 AI 正在生成，而不是对着转圈等十几秒。
  // 三条硬约束（决定了下面前两个方法为什么这么写）：
  //   1. **已保存的解析不流式**——命中 ai_cache 就整段给出，直接展示即可；
  //   2. **不因流式而功能退化**——任何一步失败都要回退到原有的一次性请求，
  //      用户的最终结果与改造前一致，只是少了「边生成边看」；
  //   3. **服务商不可信**——「任意 OpenAI 兼容接口」里有一部分不支持
  //      `stream:true`，或用非标准 SSE（无空格、\r\n、心跳注释、delta 非字符串），
  //      因此解析要宽容、失败要能降级。
  // ════════════════════════════════════════════════════════════

  /// 从一行 SSE 文本里取出增量内容；返回 null 表示这行不含内容
  /// （注释行 / 心跳 / `[DONE]` / 空 delta / 非 JSON）。
  ///
  /// 公开为 `@visibleForTesting`：SSE 的边角情况很多，用纯函数测最划算。
  @visibleForTesting
  static String? deltaFromSseLine(String line) {
    if (!line.startsWith('data:')) return null; // 还含 event:/id:/注释行
    final payload = line.substring(5).trim();
    if (payload.isEmpty || payload == '[DONE]') return null;
    try {
      final data = jsonDecode(payload);
      if (data is! Map) return null;
      final choices = data['choices'];
      if (choices is! List || choices.isEmpty) return null;
      final first = choices[0];
      if (first is! Map) return null;
      final delta = first['delta'];
      if (delta is! Map) return null;
      final content = delta['content'];
      // 类型保护：某些实现把 content 给成数组/对象
      return (content is String && content.isNotEmpty) ? content : null;
    } catch (_) {
      return null; // 半行或非 JSON 噪音
    }
  }

  /// 是否为 SSE 的结束标记（`data: [DONE]`）
  @visibleForTesting
  static bool isSseDoneLine(String line) =>
      line.startsWith('data:') && line.substring(5).trim() == '[DONE]';

  /// 从一行 SSE 里取 token 用量（流式默认不返回 usage，部分服务商会在末尾补上）。
  /// 取不到就返回 null，不影响主流程。
  @visibleForTesting
  static int? usageFromSseLine(String line) {
    if (!line.startsWith('data:')) return null;
    final payload = line.substring(5).trim();
    if (payload.isEmpty || payload == '[DONE]') return null;
    try {
      final data = jsonDecode(payload);
      if (data is! Map) return null;
      final usage = data['usage'];
      if (usage is! Map) return null;
      final total = usage['total_tokens'];
      return total is int ? total : null;
    } catch (_) {
      return null;
    }
  }

  /// 从一次性响应体里取正文（兼容分支复用，与 [_callAI] 的取值口径一致）
  static String? _contentFromChatBody(String body) {
    try {
      final data = jsonDecode(body);
      if (data is! Map) return null;
      final choices = data['choices'];
      if (choices is! List || choices.isEmpty) return null;
      final first = choices[0];
      if (first is! Map) return null;
      final message = first['message'];
      if (message is! Map) return null;
      final content = message['content'];
      return content is String ? content : null;
    } catch (_) {
      return null;
    }
  }

  static const int _maxStreamChars = 256 * 1024;
  static const int _maxNonSseBytes = 4 * 1024 * 1024;

  Future<Uint8List> _readStreamBounded(
    http.ByteStream stream, {
    required int maxBytes,
    required Duration timeout,
  }) async {
    final builder = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(timeout);
    await for (final chunk in stream.timeout(timeout)) {
      if (builder.length + chunk.length > maxBytes) {
        throw Exception('AI响应体积超出上限');
      }
      builder.add(chunk);
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('AI响应读取超时');
      }
    }
    return builder.takeBytes();
  }

  /// 流式对话：产出**累计文本**（每次都给出到目前为止的全文），
  /// 调用方直接赋值即可，不必自己拼接。
  ///
  /// 任一步失败即抛异常，由 [streamAnalysis] / [streamFollowUp] 负责处理或受控回退。
  Stream<String> _streamChat(String userPrompt) async* {
    final request = http.Request('POST', ApiEndpoint.resolve(_settings.apiEndpoint))
      ..headers.addAll(await _headers())
      ..headers['Accept'] = 'text/event-stream'
      ..body = jsonEncode({
        'model': _settings.model,
        'messages': [
          {
            'role': 'system',
            'content': '你是一个专业的学习辅导助手，擅长解析题目、分析学习薄弱点，并提供针对性建议。'
          },
          {'role': 'user', 'content': userPrompt},
        ],
        'temperature': 0.3,
        'max_tokens': 4096,
        'stream': true,
      });

    // 30s 只覆盖「拿到响应头」；正文的停滞由下面流上的 60s 空闲超时兜底
    final response = await _client.send(request).timeout(const Duration(seconds: 30));
    final contentType = response.headers['content-type'] ?? '';

    // 兼容一：服务商忽略 stream:true，按老格式一次性返回整段 JSON。
    if (response.statusCode == 200 && !contentType.contains('text/event-stream')) {
      final rawBytes = await _readStreamBounded(
        response.stream,
        maxBytes: _maxNonSseBytes,
        timeout: const Duration(seconds: 60),
      );
      final body = utf8.decode(rawBytes, allowMalformed: true);
      final content = _contentFromChatBody(body);
      if (content != null && content.isNotEmpty) {
        yield content.length > _maxStreamChars
            ? content.substring(0, _maxStreamChars)
            : content;
        return;
      }
      throw Exception('AI流式响应格式无法识别');
    }

    if (response.statusCode != 200) {
      final rawBytes = await _readStreamBounded(
        response.stream,
        maxBytes: _maxNonSseBytes,
        timeout: const Duration(seconds: 30),
      );
      final body = utf8.decode(rawBytes, allowMalformed: true);
      DebugLogService.instance
          .logRawResponse(_settings.apiEndpoint, response.statusCode, rawBytes.length);
      final code = response.statusCode;
      if (code == 401 || code == 402 || code == 403 || code == 404 || code == 429) {
        throw _AiStreamTerminalException(
          code,
          ApiEndpoint.explainStatus(code, body),
        );
      }
      throw Exception('AI服务返回错误 ($code)');
    }

    final buffer = StringBuffer();
    var received = false;
    var dirty = false;
    var lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    final lines = response.stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter()) // 自动处理 \n 与 \r\n
        .timeout(const Duration(seconds: 60)); // 流空闲超时

    await for (final line in lines) {
      if (DateTime.now().isAfter(deadline)) {
        throw Exception('AI流式响应超时');
      }
      if (isSseDoneLine(line)) break;
      final usage = usageFromSseLine(line);
      if (usage != null) _totalTokensUsed += usage;
      final delta = deltaFromSseLine(line);
      if (delta == null) continue;
      received = true;
      final remaining = _maxStreamChars - buffer.length;
      if (remaining <= 0) break;
      buffer.write(
          delta.length <= remaining ? delta : delta.substring(0, remaining));
      dirty = true;
      final now = DateTime.now();
      if (buffer.length < 2048 ||
          now.difference(lastEmit).inMilliseconds >= 32) {
        yield buffer.toString();
        lastEmit = now;
        dirty = false;
      }
    }
    if (dirty) {
      yield buffer.toString();
    }

    if (!received) throw Exception('AI流式响应为空');
  }

  /// 单题讲解的流式版本。
  ///
  /// - 命中缓存：整段给出，**不流式**（已保存的内容没必要重新生成）
  /// - 终态错误（401/402/403/404/429）：不回退重发，避免扣费与限流放大
  /// - 短片断失败（< 60 字）：回退到一次性的 [getAnalysis] 路径
  Stream<String> streamAnalysis(Question question,
      {String? bankSubject}) async* {
    if (question.id != null) {
      try {
        final cached = await _db.getCachedAnalysis(question.id!);
        if (cached != null && cached.isNotEmpty) {
          yield cached;
          return;
        }
      } catch (e) {
        DebugLogService.instance.log('AI', '解析缓存读取失败，直连 AI: $e');
      }
    }

    var last = '';
    try {
      await for (final acc
          in _streamChat(_analysisPrompt(question, bankSubject: bankSubject))) {
        last = acc;
        yield acc;
      }
      if (last.isEmpty || isAiError(last)) {
        yield await _generateAndCacheAnalysis(question,
            bankSubject: bankSubject);
        return;
      }
      // 写缓存**移出 try**：缓存写失败不该再发一次完整 AI 请求
      if (question.id != null) {
        try {
          await _db.cacheAnalysis(question.id!, last);
        } catch (e) {
          DebugLogService.instance.log('AI', '解析写缓存失败（不影响展示）: $e');
        }
      }
    } on _AiStreamTerminalException catch (e) {
      yield 'AI服务返回错误 (${e.statusCode})：${e.message}';
    } catch (e) {
      if (last.trim().length >= 60) {
        DebugLogService.instance.log('AI', '流式讲解中途中断，保留已生成内容: $e');
        yield '$last\n\n（连接中断，以上为已生成内容）';
        return;
      }
      DebugLogService.instance.log('AI', '流式讲解失败，回退一次性请求: $e');
      yield await _generateAndCacheAnalysis(question, bankSubject: bankSubject);
    }
  }

  /// 追问的流式版本。追问没有缓存语义，终态错误不回退。
  Stream<String> streamFollowUp(
      Question question, String analysis, String followUpQuestion) async* {
    var last = '';
    try {
      await for (final acc
          in _streamChat(_followUpPrompt(question, analysis, followUpQuestion))) {
        last = acc;
        yield acc;
      }
      if (last.isEmpty || isAiError(last)) {
        yield await askFollowUp(question, analysis, followUpQuestion);
      }
    } on _AiStreamTerminalException catch (e) {
      yield 'AI服务返回错误 (${e.statusCode})：${e.message}';
    } catch (e) {
      if (last.trim().length >= 60) {
        DebugLogService.instance.log('AI', '流式追问中途中断，保留已生成内容: $e');
        yield '$last\n\n（连接中断，以上为已生成内容）';
        return;
      }
      DebugLogService.instance.log('AI', '流式追问失败，回退一次性请求: $e');
      yield await askFollowUp(question, analysis, followUpQuestion);
    }
  }

  /// 主观题（名解/简答/问答）极速流式 AI 精批。
  Stream<String> streamSubjectiveGrade({
    required Question question,
    required String userAnswer,
    String? bankSubject,
  }) async* {
    final prompt = _subjectiveGradePrompt(
      question: question,
      userAnswer: userAnswer,
      bankSubject: bankSubject,
    );
    var last = '';
    try {
      await for (final acc in _streamChat(prompt)) {
        last = acc;
        yield acc;
      }
      if (last.isEmpty || isAiError(last)) {
        yield await _callAI(prompt);
      }
    } on _AiStreamTerminalException catch (e) {
      yield 'AI服务返回错误 (${e.statusCode})：${e.message}';
    } catch (e) {
      if (last.trim().length >= 60) {
        DebugLogService.instance.log('AI', '主观题流式精批中途中断，保留已生成内容: $e');
        yield '$last\n\n（连接中断，以上为已生成内容）';
        return;
      }
      DebugLogService.instance.log('AI', '主观题流式精批失败，回退一次性请求: $e');
      yield await _callAI(prompt);
    }
  }

  String _subjectiveGradePrompt({
    required Question question,
    required String userAnswer,
    String? bankSubject,
  }) {
    final subjectHint = (bankSubject != null && bankSubject.trim().isNotEmpty)
        ? '你是一位严谨的【${bankSubject.trim()}】课程阅卷教师。'
        : '你是一位严谨的课程阅卷教师。';
    final materialBlock = question.hasMaterial
        ? '【材料】${question.material!.trim()}\n'
        : '';
    return '''$subjectHint请对照参考答案，对下面这道${question.typeLabel}的学生作答进行客观、严谨的采分与步骤点评。

评判准则：
1. 识别数学与语义等价表达：如矩阵正交特征向量的符号取反、列顺序互换、特征向量非零常数倍缩放、等价代数化简或分数/小数/百分数等价写法，只要数学逻辑与结论等价，一律判正确。
2. 禁止套用「题眼」「顺口溜」等模板套话，直奔关键概念、定理条件与计算步骤。
3. 严禁虚构学生没写出来的步骤。

严格按以下格式输出（第一行必须严格遵守，便于解析）：
SCORE: <0到10的整数>/10 | <PASS或FAIL，>=6分为PASS>
**答对要点**：简明指出学生答对的核心步骤、概念或等价结论
**遗漏/偏差**：精准定位缺失条件、漏写的步骤或算错的具体环节（用 !!关键词!! 标出关键错误；若完全正确可写"无明显偏差"）
**参考补充**：按规范教辅表述补全最易丢分的关键句或公式（用 ==关键词== 标出核心词；行内公式用 \$...\$、独立公式用 \$\$...\$\$ 包裹，严禁裸写 \\frac/\\sqrt，严禁在公式内嵌套 == 或 !!）

$materialBlock【题目】${question.title}
【参考答案】${question.correctAnswer}
【学生作答】$userAnswer''';
  }

  /// 纯视觉转写：将学生手写草稿或纸质演算照片忠实转写为结构化文本与 LaTeX。
  /// 不纠错、不补步、不判分，仅负责把图里的内容原样读出来交给主模型判分。
  Future<(String, String?)> transcribeAnswerImage({
    required Uint8List imageBytes,
    required Question question,
    String? bankSubject,
  }) async {
    final endpoint = _settings.effectiveVisionEndpoint;
    final apiKey = _settings.effectiveVisionApiKey;
    final model = _settings.effectiveVisionModel.trim();
    if (apiKey.trim().isEmpty || model.isEmpty) {
      return ('', '请先在「设置 → AI 接口」配置视觉模型 API Key 与模型名');
    }
    final subjectLine = (bankSubject != null && bankSubject.trim().isNotEmpty)
        ? '（学科：${bankSubject.trim()}）'
        : '';
    final prompt = '''你是一个高精度的手写数学/理工/医学作答 OCR 转写引擎$subjectLine。
请忠实转写图片中学生写下的所有文字、公式、推导步骤与最终结论：
- 数学公式、分数、根号、行列式、矩阵一律用 `\$...\$`（行内）或 `\$\$...\$\$`（独立成段）包裹标准 LaTeX（如 `\$\$\\begin{pmatrix} ... \\end{pmatrix}\$\$`、`\$\$\\begin{vmatrix} ... \\end{vmatrix}\$\$`、`\$\\frac{a}{b}\$`），严禁输出裸 LaTeX 命令；
- 严格忠实于图片原貌：不要纠正学生的计算错误，不要补写跳过的步骤，不要评价对错，不要添加解题解析；
- 按图片书写顺序逐行输出，若有划掉/涂改的草稿请忽略涂改部分，仅保留最终保留的内容；
- 若图片局部字迹模糊无法辨认，用 `[字迹模糊]` 标出，不要猜测。
- 仅用于辅助辨认专业符号的题目背景：${question.title}''';
    try {
      final b64 = base64Encode(imageBytes);
      final response = await _client
          .post(
            ApiEndpoint.resolve(endpoint),
            headers: await _headersFor(endpoint, apiKey),
            body: jsonEncode({
              'model': model,
              'messages': [
                {
                  'role': 'user',
                  'content': [
                    {'type': 'text', 'text': prompt},
                    {
                      'type': 'image_url',
                      'image_url': {'url': 'data:image/jpeg;base64,$b64'},
                    },
                  ],
                },
              ],
              'temperature': 0.0,
              'max_tokens': 2048,
            }),
          )
          .timeout(const Duration(seconds: 60));
      if (response.statusCode == 200) {
        final data =
            jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = (_extractChoiceContent(data) ?? '').trim();
        _trackUsage(data);
        if (content.isEmpty) {
          return ('', '视觉模型未识别出有效作答内容，请确认图片清晰后重试');
        }
        return (content, null);
      }
      final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
      final friendly = _friendlyVisionError(response.statusCode, bodyText);
      return ('', friendly);
    } catch (e) {
      return ('', '视觉识图请求失败：$e');
    }
  }

  /// 多模态作答判分：
  /// - 若开启「独立视觉模型」：先调用视觉模型纯视觉转写，再将转写文本交给主模型按权威教辅标准判分；
  /// - 若关闭：直接将图片与题目/参考答案一并交给主模型完成识图与判分。
  Future<MultimodalGradeResult> gradeMultimodalAnswer({
    required Question question,
    required Uint8List imageBytes,
    String typedAnswer = '',
    String? bankSubject,
    void Function(String stage)? onStage,
  }) async {
    final typed = typedAnswer.trim();
    if (_settings.useIndependentVisionModel) {
      onStage?.call('视觉模型识图中…');
      final (ocrText, ocrErr) = await transcribeAnswerImage(
        imageBytes: imageBytes,
        question: question,
        bankSubject: bankSubject,
      );
      if (ocrErr != null) {
        return MultimodalGradeResult(
          usedIndependentVision: true,
          error: ocrErr,
        );
      }
      if (!_settings.isConfigured) {
        return MultimodalGradeResult(
          transcription: ocrText,
          usedIndependentVision: true,
          error: '已完成视觉识图，但主模型 API Key 未配置，请到「设置 → AI 接口」补全后判分。',
        );
      }
      onStage?.call('主模型判分中…');
      final combined = typed.isEmpty
          ? ocrText
          : '【文字补充】\n$typed\n\n【作答图视觉转写】\n$ocrText';
      final feedback = await _callAI(
        _subjectiveGradePrompt(
          question: question,
          userAnswer: combined,
          bankSubject: bankSubject,
        ),
        timeout: const Duration(seconds: 60),
      );
      if (isAiError(feedback) || feedback.trim().isEmpty) {
        final msg = feedback.trim().isEmpty
            ? 'AI 未返回判分内容，请重试。'
            : feedback;
        return MultimodalGradeResult(
          transcription: ocrText,
          rawFeedback: msg,
          usedIndependentVision: true,
          error: msg,
        );
      }
      return MultimodalGradeResult(
        transcription: ocrText,
        rawFeedback: feedback,
        header: SubjectiveGrader.parseAiGradeHeader(feedback),
        usedIndependentVision: true,
      );
    }

    // 单通道：直接把图片交给主模型多模态判分
    if (!_settings.isConfigured) {
      return const MultimodalGradeResult(
        error: '请先在「设置 → AI 接口」配置 API Key 后再使用多模态判分。',
      );
    }
    onStage?.call('多模态判分中…');
    final subjectHint = (bankSubject != null && bankSubject.trim().isNotEmpty)
        ? '你是一位严谨的【${bankSubject.trim()}】课程阅卷教师。'
        : '你是一位严谨的课程阅卷教师。';
    final materialBlock = question.hasMaterial
        ? '【材料】${question.material!.trim()}\n'
        : '';
    final typedBlock = typed.isEmpty ? '' : '\n【文字补充】$typed';
    final prompt = '''$subjectHint请先忠实识别图片中学生的手写/拍照作答过程，再对照参考答案进行客观、严谨的采分与步骤点评。

评判准则：
1. 识别数学与语义等价表达（如矩阵正交特征向量列顺序互换/符号取反、特征向量非零倍数缩放、等价代数化简等），等价即判对。
2. 严禁虚构图片中未写出的步骤，严禁套用「题眼」「顺口溜」等模板套话。

严格按以下格式输出（第一行必须严格遵守，便于解析）：
SCORE: <0到10的整数>/10 | <PASS或FAIL，>=6分为PASS>
**作答识别**：用简洁文本忠实摘录图片中学生的关键步骤与最终结论（公式一律用 \$...\$ 或 \$\$...\$\$ 包裹）
**答对要点**：简明指出学生答对的核心步骤、概念或等价结论
**遗漏/偏差**：精准定位缺失条件、漏写的步骤或算错的具体环节（用 !!关键词!! 标出关键错误；若完全正确写"无明显偏差"）
**参考补充**：按规范教辅表述补全关键推导或易漏条件（用 ==关键词== 标出核心词；严禁在公式内嵌套 == 或 !!）

$materialBlock【题目】${question.title}
【参考答案】${question.correctAnswer}$typedBlock''';
    try {
      final b64 = base64Encode(imageBytes);
      final response = await _client
          .post(
            ApiEndpoint.resolve(_settings.apiEndpoint),
            headers: await _headers(),
            body: jsonEncode({
              'model': _settings.model,
              'messages': [
                {
                  'role': 'user',
                  'content': [
                    {'type': 'text', 'text': prompt},
                    {
                      'type': 'image_url',
                      'image_url': {'url': 'data:image/jpeg;base64,$b64'},
                    },
                  ],
                },
              ],
              'temperature': 0.1,
              'max_tokens': 2500,
            }),
          )
          .timeout(const Duration(seconds: 75));
      if (response.statusCode == 200) {
        final data =
            jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = (_extractChoiceContent(data) ?? '').trim();
        _trackUsage(data);
        if (content.isEmpty) {
          return const MultimodalGradeResult(
            error: 'AI 未返回判分内容，请重试。',
          );
        }
        final header = SubjectiveGrader.parseAiGradeHeader(content);
        final ocrMatch = RegExp(
          r'\*{0,2}作答识别\*{0,2}\s*[：:]\s*\*{0,2}\s*([\s\S]*?)(?=\n\*{0,2}(?:答对要点|遗漏|偏差|参考补充)|$)',
        ).firstMatch(content);
        final transcription = ocrMatch?.group(1)?.trim() ?? '';
        return MultimodalGradeResult(
          transcription: transcription,
          rawFeedback: content,
          header: header,
          usedIndependentVision: false,
        );
      }
      final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
      return MultimodalGradeResult(
        error: _friendlyVisionError(response.statusCode, bodyText),
      );
    } catch (e) {
      return MultimodalGradeResult(error: '多模态判分请求失败：$e');
    }
  }

  String _friendlyVisionError(int code, String bodyText) {
    final lower = bodyText.toLowerCase();
    final looksVisionUnsupported = (code == 400 || code == 415 || code == 422) &&
        (lower.contains('image') ||
            lower.contains('vision') ||
            lower.contains('multimodal') ||
            lower.contains('image_url') ||
            bodyText.contains('图片') ||
            bodyText.contains('多模态'));
    if (looksVisionUnsupported) {
      return '当前模型不支持识别图片。请到「设置 → AI 接口」开启「独立视觉模型」（如 Qwen-VL、GLM-4V、Gemini、GPT-4o），或将主模型切换为多模态模型。';
    }
    return ApiEndpoint.explainStatus(code, bodyText);
  }

  /// 独立视觉模型连通性测试（设置页「测试视觉连接」按钮）
  Future<(bool, String)> testVisionConnection() async {
    final raw = _settings.effectiveVisionEndpoint.trim();
    final key = _settings.effectiveVisionApiKey.trim();
    final model = _settings.effectiveVisionModel.trim();
    if (key.isEmpty) {
      return (false, '请先填写视觉模型或主模型的 API Key');
    }
    if (model.isEmpty) {
      return (false, '请先填写视觉模型名称');
    }
    final uri = ApiEndpoint.resolve(raw);
    try {
      final response = await _client
          .post(
            uri,
            headers: await _headersFor(raw, key),
            body: jsonEncode({
              'model': model,
              'messages': [
                {'role': 'user', 'content': 'hi'},
              ],
              'max_tokens': 1,
            }),
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode == 200) {
        final data =
            jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        if (data['choices'] != null) {
          return (true, '视觉模型连接成功：$model 可用');
        }
        return (false, '返回结构异常，可能不是 OpenAI 兼容接口');
      }
      return (
        false,
        ApiEndpoint.explainStatus(
          response.statusCode,
          utf8.decode(response.bodyBytes, allowMalformed: true),
        )
      );
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('TimeoutException')) {
        return (false, '连接超时（20 秒），请检查网络或视觉接口地址');
      }
      return (false, '连接失败：$msg');
    }
  }

  /// 判断是否为 AI 失败/错误串（非真实解析内容）
  static bool isAiError(String s) {
    // 去空格后判前缀：曾因文案「AI 解析生成失败」带空格而这里查的是
    // 「AI解析生成失败」，错误文本被当成解析内容缓存
    final t = s.trim().replaceAll(' ', '');
    return t.startsWith('AI请求失败') ||
        t.startsWith('AI服务返回错误') ||
        t.startsWith('AI解析生成失败') ||
        t.startsWith('AI返回了空响应') ||
        t.startsWith('解析生成失败');
  }

  /// 追问功能：基于原题和解析进行追问（聊天式）
  ///
  /// v1.28：篇幅随「AI 解析详细程度」档位浮动；关键词标记沿用同一套约定符号；
  /// 渲染器已支持 Markdown 表格，故不再禁止表格，仅在需要对比/罗列时使用。
  Future<String> askFollowUp(Question question, String analysis,
          String followUpQuestion) async =>
      await _callAI(_followUpPrompt(question, analysis, followUpQuestion));

  /// 追问的提示词（同上：流式与一次性共用同一份）
  String _followUpPrompt(
      Question question, String analysis, String followUpQuestion) {
    final detail = _detailBlock;
    final marking = _markingBlock;

    return '''你是一个专业的答题解析助手，正在以聊天的方式回答学生的追问。

原题：${question.title}
${question.options.isNotEmpty ? '选项：\n${question.optionsWithLabels.join('\n')}' : ''}
正确答案：${question.correctAnswer}

之前的解析：$analysis

学生的追问：$followUpQuestion

请直接回答学生的疑问，不要复述题干，也不要重复之前已讲过的内容。
$detail$marking
# 输出格式
- 用 Markdown 输出，**默认用段落和列表**。
- 数学公式统一使用 `\$...\$`（行内）或 `\$\$...\$\$`（独立块级公式，首尾单独成行），严禁裸写 `\\frac`/`\\sqrt` 等无定界符 LaTeX；不要在公式内部嵌套 `==` 或 `!!`。
- 只有当「对比多项、罗列多条」时，才用 Markdown 表格（| 表头 | ... | + | --- | 分隔行）；其余情况不要用表格。
- 不要输出 JSON 或代码块包裹正文。''';
  }

  /// 生成薄弱点分析
  Future<String> generateWeaknessAnalysis(
      List<Map<String, dynamic>> bankStats, double overallAccuracy) async {
    if (bankStats.isEmpty) return '暂无刷题记录，无法生成薄弱点分析。';

    final statsText = bankStats.map((s) {
      final total = s['total'];
      final correct = s['correct'];
      final acc =
          total > 0 ? ((correct / total) * 100).toStringAsFixed(1) : '0';
      return '共$total题，正确$correct题，正确率${acc}%';
    }).join('；');

    final prompt = '''你是一个学习数据分析助手。根据数据诊断薄弱方向，给出具体建议。

整体正确率：${overallAccuracy.toStringAsFixed(1)}%
各科目数据：$statsText

按以下格式回复（不提及题库名称，只说薄弱方向）：

## 🎯 薄弱诊断
根据正确率数据，指出需要加强的方向，如"**基础概念**部分薄弱，正确率仅xx%"、"**案例分析**能力不足"等

## 📋 改进方向
2-3条具体可操作的学习建议（不说题库名，说方向）

## 💪 鼓励
1句话鼓励

控制在150字，用 ## 分标题，**粗体**突出关键数据。''';

    return await _callAI(prompt);
  }

  /// 生成刷题小结
  Future<String> generateSessionSummary(
      int total, int correct, int wrong, int durationSeconds) async {
    final accuracy = total > 0 ? ((correct / total) * 100).toStringAsFixed(1) : '0';
    final minutes = durationSeconds ~/ 60;
    final seconds = durationSeconds % 60;

    final prompt = '''你是一个学习助手。为以下刷题结果生成小结：

题量：$total 题 | 正确：$correct | 错误：$wrong | 正确率：${accuracy}% | 用时：${minutes}分${seconds}秒

用下面格式回复（带emoji）：

## 📊 本次表现
一句话总结

## ⚠️ 注意
1条改进建议

控制在80字以内。''';

    return await _callAI(prompt);
  }

  // ======================== v1.0.2 对齐里程碑：AI 打标签 / 生成建议 ========================

  // ======================== F2 导入校对 ========================

  /// 对一批题目进行 AI 校对，返回疑点列表。
  /// 每条疑点：{index（0起）, issue（问题描述）, suggestion（建议修改）}
  /// 只检查「可疑」题（结构上有歧义的），不逐题精读。
  Future<List<Map<String, dynamic>>> proofreadQuestions(
      List<Question> questions) async {
    if (questions.isEmpty) return [];

    // 只把可疑题发给 AI（选项缺失/答案在选项外/填空无答案），降低 API 花费
    final suspicious = <int, Question>{};
    for (var i = 0; i < questions.length; i++) {
      final q = questions[i];
      final ans = q.correctAnswer.trim();
      final isChoice =
          q.questionType == 'single_choice' || q.questionType == 'multi_choice';
      final isTrueFalse = q.questionType == 'true_false';
      final isFillOrEssay = !isChoice && !isTrueFalse;

      var suspicious_ = false;
      // 选择题：缺失选项或答案字母不在选项范围内
      if (isChoice && q.options.isEmpty) {
        suspicious_ = true;
      } else if (isChoice && q.options.isNotEmpty) {
        final letters =
            ans.split(',').map((l) => l.trim().toUpperCase()).toList();
        final maxLetter =
            String.fromCharCode(64 + q.options.length); // 'A'+n-1
        for (final l in letters) {
          if (l.length != 1 || l.compareTo('A') < 0 || l.compareTo(maxLetter) > 0) {
            suspicious_ = true;
            break;
          }
        }
      }
      // 判断题：答案不是「对」「错」
      if (isTrueFalse && ans != '对' && ans != '错') suspicious_ = true;
      // 填空/简答：答案为空
      if (isFillOrEssay && ans.isEmpty) suspicious_ = true;
      // 题干过短（可能截断）
      if (q.title.trim().length < 5) suspicious_ = true;

      if (suspicious_) suspicious[i] = q;
    }

    if (suspicious.isEmpty) return [];

    // 批量发给 AI，每批最多 10 题，避免超时
    const batchSize = 10;
    final results = <Map<String, dynamic>>[];
    final entries = suspicious.entries.toList();

    for (var b = 0; b < entries.length; b += batchSize) {
      final batch = entries.sublist(b, min(b + batchSize, entries.length));
      final qList = batch
          .map((e) =>
              '题目 ${e.key + 1}：${e.value.title.substring(0, min(e.value.title.length, 100))}\n'
              '类型：${e.value.typeLabel}  答案：${e.value.correctAnswer}\n'
              '${e.value.options.isNotEmpty ? (() { final s = "选项：${e.value.optionsWithLabels.join("/")}"; return s.substring(0, min(100, s.length)); })() : ""}')
          .join('\n---\n');

      final prompt =
          '''你是一个题目质量审核助手。以下是从导入文档中解析出的题目，请找出可能存在的问题。

$qList

对每道有问题的题目，输出 JSON 对象（无问题则输出 {"issues": []}）：
{"issues": [{"index": 题目编号, "issue": "问题描述（20字内）", "suggestion": "建议修改（50字内）"}]}
只输出 JSON，不加任何其他文字。''';

      try {
        final response = await _client
            .post(
          ApiEndpoint.resolve(_settings.apiEndpoint),
          headers: await _headers(),
          body: jsonEncode({
            'model': _settings.model,
            'messages': [
              {
                'role': 'system',
                'content': '你是题目质量审核助手，只输出合法 JSON，不加任何其他内容。'
              },
              {'role': 'user', 'content': prompt},
            ],
            'temperature': 0.1,
            'max_tokens': 2048,
            'response_format': {'type': 'json_object'},
          }),
        )
            .timeout(const Duration(seconds: 60));

        if (response.statusCode == 200) {
          final data = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
          _trackUsage(data);
          final content = _extractChoiceContent(data) ?? '{"issues":[]}';
          // AI 可能返回 {"issues": [...]} 或直接 [...]，并兼容 ```json 围栏
          dynamic parsed;
          try {
            final stripped = _stripFence(content);
            if (stripped.startsWith('[')) {
              parsed = jsonDecode(stripped);
            } else {
              parsed = _extractJsonBody(stripped);
            }
          } catch (_) {
            continue;
          }
          List<dynamic> issues;
          if (parsed is List) {
            issues = parsed;
          } else if (parsed is Map) {
            issues = (parsed.values.whereType<List>().firstOrNull) ?? [];
          } else {
            continue;
          }
          for (final issue in issues) {
            if (issue is Map) {
              final idx = issue['index'];
              if (idx is int && idx >= 1 && idx <= questions.length) {
                results.add({
                  'index': idx - 1, // 转回 0 起
                  'issue': issue['issue']?.toString() ?? '可疑题目',
                  'suggestion': issue['suggestion']?.toString() ?? '',
                });
              }
            }
          }
        }
      } catch (e) {
        DebugLogService.instance.log('PROOFREAD', 'batch error: $e');
      }
    }
    return results;
  }


  /// 为单道题打知识点标签（v1.0.2 对齐里程碑：教材章节分类助手）。
  /// 返回知识点名（≤10字）；失败时返回失败标记：
  /// 'AI请求失败' / 'AI服务返回错误' / 'AI解析生成失败'（与里程碑分组口径一致）
  Future<String> tagKnowledgePoint(Question question) async {
    final prompt = '''请判断下面这道题属于哪个章节级知识点（不超过10字）。
只输出知识点名称，不加引号/标点/解释，不加学科前缀（如"函数极限""近代史""牛顿定律"）。
若无法判断，输出"其他"。

题目：${question.title}
${question.options.isNotEmpty ? '选项：\n${question.optionsWithLabels.join('\n')}' : ''}
正确答案：${question.correctAnswer}''';
    try {
      final response = await _client.post(
        ApiEndpoint.resolve(_settings.apiEndpoint),
        headers: await _headers(),
        body: jsonEncode({
          'model': _settings.model,
          'messages': [
            {
              'role': 'system',
              'content': '你是教材章节分类助手。请判断下面这道题属于哪个章节级知识点。'
            },
            {'role': 'user', 'content': prompt},
          ],
          'temperature': 0.1,
          'max_tokens': 64,
        }),
      ).timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final data = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = _extractChoiceContent(data);
        _trackUsage(data);
        final kp = _cleanTag(content ?? '');
        if (kp.isEmpty) return 'AI解析生成失败';
        return kp;
      }
      return 'AI服务返回错误 (${response.statusCode})';
    } catch (_) {
      return 'AI请求失败';
    }
  }

  /// 清洗打标签输出：去引号/标点/前后缀，截断到 20 字
  static String _cleanTag(String raw) {
    var s = raw.trim();
    s = s.replaceAll(RegExp(r'^[【\[\(（]+'), '');
    s = s.replaceAll(RegExp(r'[】\]\)）]+$'), '');
    s = s.replaceAll(RegExp(r'[。，、；：\s]+$'), '');
    s = s.split('\n').first.trim();
    if (s.length > 20) s = s.substring(0, 20);
    return s.trim();
  }

  /// 基于错题知识点统计生成 AI 深度诊断（v1.0.2 对齐里程碑）。
  /// [statsText]：本地精炼后的统计文本（知识点 + 错题数 + 正确率）
  Future<String> generateKpAdvice(String statsText) async {
    if (statsText.trim().isEmpty) return '暂无错题数据，无法精炼。';
    final prompt = '''按优先级从高到低列出 1-3 个最需要复习的知识点，每个点用 **知识点名** 开头，附一句判断依据（如"正确率仅xx%、错题x道"）

基于以下统计：
$statsText

控制在180字，用 ## 分标题，**粗体**突出知识点名和关键数据。''';
    try {
      final response = await _client.post(
        ApiEndpoint.resolve(_settings.apiEndpoint),
        headers: await _headers(),
        body: jsonEncode({
          'model': _settings.model,
          'messages': [
            {
              'role': 'system',
              // v1.0.2 对齐里程碑：根据错题本的知识点分布数据精炼
              'content': '你是一个学习数据分析助手。根据错题本的知识点分布数据，精炼出最需要优先复习的知识点类型，并给出建议。'
            },
            {'role': 'user', 'content': prompt},
          ],
          'temperature': 0.3,
          'max_tokens': 1024,
        }),
      ).timeout(const Duration(seconds: 30));
      if (response.statusCode == 200) {
        final data = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = _extractChoiceContent(data);
        _trackUsage(data);
        return content ?? '解析生成失败，请检查网络或 API 配置后重试。';
      }
      return 'AI服务返回错误 (${response.statusCode})，请检查API配置。';
    } catch (_) {
      return 'AI请求失败';
    }
  }

  /// 篇幅要求：按「AI 解析详细程度」档位拼装（v1.28）
  String get _detailBlock => switch (_settings.analysisDetail) {
        AnalysisDetail.brief => '''
# 篇幅要求（重要）
- 全文尽量精炼（约 150 字以内，计算/推导题以写清关键变形步骤为先）。
- 直奔核心依据与结论，删掉寒暄、铺垫与无意义重复。
- 选择题「选项辨析」重点剖析最易混淆的 1~2 个干扰项，其余简要带过。''',
        AnalysisDetail.standard => '''
# 篇幅要求
- 全文控制在 300 字以内（复杂推导题可适当展开至步骤完整）。
- 行文简洁严密，兼顾逻辑完整与可读性。
- 选择题「选项辨析」说明主要干扰项的错因与概念区别。''',
        AnalysisDetail.detailed => '''
# 篇幅要求
- 按教材与考研权威教辅的深度完整展开，推导不跳步、概念辨析透彻。''',
      };

  /// 关键词标记（可关闭）：让 AI 用约定符号标出决定答案的词，渲染器上色
  String get _markingBlock => _settings.keywordHighlight
      ? '''
# 关键词标记
在正文中用以下符号标出关键词（渲染器会加色显示，务必成对闭合）：
- `==关键词==` 标出「关键依据/决定答案的词」
- `!!关键词!!` 标出「易错陷阱/否定词」（如"最""不是""除外"）
每段最多标 2 处，只标词或短语（不超过 8 字），不要标整句，不要嵌套。'''
      : '';

  /// 核心 AI 调用方法
  Future<String> _callAIForAnalysis(Question question,
          {String? bankSubject}) async =>
      await _callAI(_analysisPrompt(question, bankSubject: bankSubject));

  /// 测试入口：构建实际发送给 AI 的解析提示词。
  @visibleForTesting
  String buildAnalysisPrompt(Question question, {String? bankSubject}) =>
      _analysisPrompt(question, bankSubject: bankSubject);

  /// 单题讲解的提示词。抽出来是因为流式与一次性两条路径必须用**完全相同**的
  /// 提示词——否则「流式失败回退一次性」会得到口径不一致的讲解。
  /// [bankSubject] 来自题库的学科标签（F3b），非空时在角色定义里点明学科。
  String _analysisPrompt(Question question, {String? bankSubject}) {
    final detail = _detailBlock;
    final marking = _markingBlock;
    final subject = (bankSubject ?? '').trim();
    final subjectLine = subject.isNotEmpty ? '，这是一道【$subject】题目' : '';
    final optionsText = question.options.isNotEmpty
        ? '选项：\n${question.optionsWithLabels.join('\n')}'
        : '';
    final materialText =
        question.hasMaterial ? '材料：\n${question.material!.trim()}' : '';

    final custom = _settings.customAnalysisPrompt.trim();
    if (custom.isNotEmpty) {
      final substituted = custom
          .replaceAll('{{title}}', question.title)
          .replaceAll('{{options}}', optionsText)
          .replaceAll('{{answer}}', question.correctAnswer)
          .replaceAll('{{subject}}', subject)
          .replaceAll('{{material}}', materialText);
      if (custom.contains('{{title}}')) {
        return substituted;
      }
      final buf = StringBuffer()
        ..writeln(substituted)
        ..writeln()
        ..writeln('# 题目');
      if (subject.isNotEmpty) buf.writeln('学科：$subject');
      if (materialText.isNotEmpty) buf.writeln(materialText);
      buf.writeln(question.title);
      if (optionsText.isNotEmpty) buf.writeln(optionsText);
      buf.writeln('正确答案：${question.correctAnswer}');
      return buf.toString().trimRight();
    }

    final isMathOrDerivation = question.questionType == 'calc' ||
        question.title.contains(r'\begin{') ||
        question.correctAnswer.contains(r'\begin{') ||
        question.title.contains('证明') ||
        question.title.contains('求解');
    final isSubjective = question.questionType == 'ming_jie' ||
        question.questionType == 'jian_da' ||
        question.questionType == 'jie_da';

    final String styleGuide;
    if (isMathOrDerivation) {
      styleGuide = '''# 输出格式（按高等数学/理工科权威教辅体例）
**答案：** [最终结论；涉及矩阵/公式用规范 LaTeX]
**解题思路：** [1~2 句点明本题所用的定义、定理、判定准则或切入方向]
**推导过程：**
[按严谨逻辑分步书写关键变换与代入过程，每步因果清晰；矩阵、行列式、分式与积分用标准 LaTeX 表达]
（若本题确有考生高频易错点，再另起一行写 **易错提醒：** 说明具体陷阱；没有则不要硬凑。）''';
    } else if (isSubjective) {
      styleGuide = '''# 输出格式（按高校教材配套习题解析体例）
**参考要点：** [简明凝练核心得分点]
**原理与展开：**
[按学科规范分层次阐述定义、机制、条件与结论之间的逻辑关系；涉及医学/理工术语与参考区间务必准确]
（若确有常见混淆点，可补一行 **易错提醒：**；没有则省略。）''';
    } else {
      styleGuide = '''# 输出格式（按高等教育权威教辅体例）
**答案：** [选项字母或判断结果]
**核心解析：** [直接依据学科概念、机制、定理或数据给出清晰严密的推导/判断依据]
**选项辨析：** [结合原理具体说明主要干扰项为什么错，以及与正确选项的本质区分]
（若本题确有隐蔽前提、否定词或易混界限，可补一行 **易错提醒：**；没有则省略。）''';
    }

    return '''# 角色与风格要求
你是一位编撰高等教育权威教辅（如高等教育出版社、人民卫生出版社及主流考研配套解析）的学科审校专家$subjectLine。
请用**严谨、自然、直切本质**的学术解析语言作答：
- 像正规权威教辅的答案解析一样，先亮出依据与思路，再把关键推导或概念辨析讲透；
- **严禁模板化与凑数**：禁止使用死板的固定套话栏目，禁止强行编造口诀，不要复述题干凑字数，不要写空洞的总结语；
- 数学公式格式：行内公式统一用 `\$...\$` 包裹，独立公式块统一用 `\$\$...\$\$`（或 `\\[` 与 `\\]`）包裹并单独成行；严禁裸写 `\\frac`/`\\sqrt` 等无定界符命令，严禁把 `==` 或 `!!` 写进公式内部；优先使用标准 LaTeX 表达分式、矩阵、行列式与积分；
- 只有题目确实存在易混概念、边界条件或符号陷阱时，才补充简短的「易错提醒」。

# 题目
${materialText.isNotEmpty ? '$materialText\n' : ''}${question.title}
${optionsText.isNotEmpty ? optionsText : ''}
正确答案：${question.correctAnswer}
$detail${marking.isNotEmpty ? '\n\n$marking' : ''}
$styleGuide''';
  }

  Future<String> _callAI(String userPrompt,
      {Duration timeout = const Duration(seconds: 30)}) async {
    try {
      final response = await _client.post(
        ApiEndpoint.resolve(_settings.apiEndpoint),
        headers: await _headers(),
        body: jsonEncode({
          'model': _settings.model,
          'messages': [
            {
              'role': 'system',
              'content': '你是一个专业的学习辅导助手，擅长解析题目、分析学习薄弱点，并提供针对性建议。'
            },
            {'role': 'user', 'content': userPrompt},
          ],
          'temperature': 0.3,
          'max_tokens': 4096,
        }),
      ).timeout(timeout);

      if (response.statusCode == 200) {
        final logger = DebugLogService.instance;
        final rawBytes = response.bodyBytes;
        logger.logRawResponse(_settings.apiEndpoint, response.statusCode, rawBytes.length);
        final decoded = utf8.decode(rawBytes, allowMalformed: true);
        logger.logUtf8Decode(rawBytes.length, decoded.length, decoded);
        final data = jsonDecode(decoded);
        final content = _extractChoiceContent(data);
        logger.log('PIPE:DECODE', 'contentLen=${content?.length ?? 0}  hasChoices=${data['choices'] != null}');
        _trackUsage(data);
        return content ?? '解析生成失败，请检查网络或 API 配置后重试。';
      } else {
        return 'AI服务返回错误 (${response.statusCode})，请检查API配置。';
      }
    } catch (e) {
      return 'AI请求失败: ${e.toString()}';
    }
  }

  void _trackUsage(Map<String, dynamic> data) {
    final usage = data['usage'];
    if (usage != null) {
      _totalTokensUsed += (usage['total_tokens'] as int?) ?? 0;
    }
  }

  /// 查询 API 余额（元）：base 从可配置 apiEndpoint 推导（换供应商后余额接口跟随），
  /// 仅当主机为 deepseek.com 时请求其专用余额接口，其余主机按通用 /user/balance 尝试
  Future<double?> fetchBalance() async {
    if (_settings.apiKey.isEmpty) return null;
    if (_cachedBalance != null && _balanceCacheTime != null &&
        DateTime.now().difference(_balanceCacheTime!) < _balanceCacheDuration) {
      return _cachedBalance;
    }
    try {
      // 余额接口为 DeepSeek 官方专用；非 DeepSeek 域名不向外发送带 Key 的 /user/balance 请求
      final chatUri = ApiEndpoint.resolve(_settings.apiEndpoint);
      if (!ApiEndpoint.isDeepSeek(chatUri)) return null;
      final balanceUri = ApiEndpoint.balanceUrl(chatUri);
      final response = await _client.get(
        balanceUri,
        headers: {
          'Accept': 'application/json',
          'Authorization': 'Bearer ${_settings.apiKey}',
        },
      ).timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final infos = data['balance_infos'] as List?;
        if (infos != null && infos.isNotEmpty) {
          final total = double.tryParse(infos[0]['total_balance']?.toString() ?? '') ?? 0;
          _cachedBalance = total;
          _balanceCacheTime = DateTime.now();
          return total;
        }
      }
    } catch (_) {}
    return _cachedBalance;
  }

  /// 估算剩余可刷题数（基于余额与单题估算成本 kAiCostPerQuestionYuan）
  int getEstimatedRemainingQuestions() {
    final balance = _cachedBalance;
    if (balance == null || balance <= 0 || kAiCostPerQuestionYuan <= 0) {
      return -1;
    }
    return (balance / kAiCostPerQuestionYuan).round();
  }

  /// 统一的请求头（v1.28）
  ///
  /// 除认证外注入供应商专用头：
  /// - opencode Zen/Go：`x-opencode-session`（必需，否则 400「cannot be
  ///   routed efficiently」）+ client/project 标识
  /// - OpenRouter：来源归因头
  /// - 统一自定义 User-Agent（部分网关拒绝通用 SDK UA）
  Future<Map<String, String>> _headers() =>
      _headersFor(_settings.apiEndpoint, _settings.apiKey);

  Future<Map<String, String>> _headersFor(
      String endpoint, String apiKey) async {
    final uri = ApiEndpoint.resolve(endpoint);
    final sessionId = await DeviceService.instance.deviceId;
    return {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $apiKey',
      ...ApiEndpoint.vendorHeaders(uri, sessionId: sessionId),
    };
  }

  /// 拉取可用模型列表（OpenAI 兼容 `GET /models`）。
  ///
  /// 供设置页「选择模型」使用：免去用户手填模型名（第三方网关模型名
  /// 各不相同，填错会 400/422）。返回 (模型 id 列表, 错误说明)。
  Future<(List<String>, String?)> fetchModels() async {
    if (_settings.apiKey.trim().isEmpty) {
      return (<String>[], '请先填写 API Key');
    }
    final uri = ApiEndpoint.modelsUrl(_settings.apiEndpoint);
    try {
      final response = await _client.get(uri, headers: await _headers())
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        return (<String>[],
            ApiEndpoint.explainStatus(response.statusCode,
                utf8.decode(response.bodyBytes, allowMalformed: true)));
      }
      final body = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      final list = (body is Map ? body['data'] : null) ??
          (body is Map ? body['models'] : null) ??
          (body is List ? body : null);
      if (list is! List) return (<String>[], '返回结构异常，无法解析模型列表');
      final ids = <String>[];
      for (final e in list) {
        final id = e is Map ? (e['id'] ?? e['name'] ?? e['model']) : e;
        if (id != null && id.toString().trim().isNotEmpty) {
          ids.add(id.toString().trim());
        }
      }
      ids.sort();
      if (ids.isEmpty) return (<String>[], '该接口未返回任何模型');
      return (ids, null);
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('TimeoutException')) {
        return (<String>[], '拉取模型列表超时（20 秒）');
      }
      return (<String>[], '拉取失败：$msg');
    }
  }

  /// 连通性测试（设置页「测试连接」按钮）
  ///
  /// 发送一次极小的对话请求（1 token 上限），用真实往返验证：
  ///   端点归一化是否正确 → Key 是否有效 → 模型名是否可用。
  /// 返回 (ok, 人类可读说明)；说明里包含实际请求的端点，便于排查第三方兼容。
  Future<(bool, String)> testConnection() async {
    final raw = _settings.apiEndpoint.trim();
    if (_settings.apiKey.trim().isEmpty) {
      return (false, '请先填写 API Key');
    }
    final uri = ApiEndpoint.resolve(raw);
    final normalizedNote =
        uri.toString() == raw ? '' : '（地址已自动补全为 ${uri.toString()}）';
    try {
      final response = await _client.post(
        uri,
        headers: await _headers(),
        body: jsonEncode({
          'model': _settings.model.trim().isEmpty
              ? AppSettings.defaultModel
              : _settings.model.trim(),
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
          'max_tokens': 1,
        }),
      ).timeout(const Duration(seconds: 20));

      if (response.statusCode == 200) {
        final data = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
        final content = _extractChoiceContent(data);
        // 200 且结构正确 → 连通；内容为空也视为成功（部分供应商 max_tokens=1 无内容）
        if (data['choices'] != null || content != null) {
          return (true, '连接成功，模型 ${_settings.model} 可用$normalizedNote');
        }
        return (false, '返回结构异常，可能不是 OpenAI 兼容接口$normalizedNote');
      }
      return (false,
          '${ApiEndpoint.explainStatus(response.statusCode, utf8.decode(response.bodyBytes, allowMalformed: true))}$normalizedNote');
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('TimeoutException')) {
        return (false, '连接超时（20 秒），请检查网络或地址$normalizedNote');
      }
      return (false, '连接失败：$msg$normalizedNote');
    }
  }

  /// 释放本服务自建的 HTTP 客户端；注入进来的 client 不归本服务管（见
  /// [_ownsClient]），由调用方自己决定何时关闭。
  void dispose() {
    if (_ownsClient) _client.close();
  }
}

class _SharedOptionGroup {
  final List<String> options;
  final List<String> stems;
  const _SharedOptionGroup({required this.options, required this.stems});
}
