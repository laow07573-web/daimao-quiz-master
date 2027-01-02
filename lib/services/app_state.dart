import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../utils/image_occlusion.dart';
import '../utils/option_shuffler.dart';
import '../utils/subjective_grader.dart';
import 'package:http/http.dart' as http;
import '../models/question.dart';
import '../models/question_image.dart';
import '../models/question_bank.dart';
import '../models/question_note.dart';
import '../models/quiz_session.dart';
import '../models/answer_record.dart';
import '../models/follow_up_message.dart';
import '../models/app_settings.dart';
import 'database_service.dart';
import 'device_service.dart';
import 'online_file_parse_service.dart';
import '../utils/question_image_tokens.dart';
import '../utils/doc_boxes.dart';
import 'doc_parser_service.dart';
import 'ocr_service.dart';
import 'pdf_import_service.dart';
import 'bank_file_service.dart';
import 'reminder_service.dart';
import '../models/bank_group.dart';
import 'ai_service.dart';
import 'quiz_service.dart';
export 'quiz_service.dart' show QuizOrderMode;
import 'sample_bank.dart';
import 'stats_service.dart';
import 'debug_log_service.dart';
import 'docx_export_service.dart';
import 'export_storage.dart';
import 'fsrs_service.dart';
import 'key_crypto.dart';
import 'secure_key_storage.dart';

/// PDF / 文档导入解析模式。
enum PdfImportMode {
  /// 本地图文提取（默认；无文字层扫描件自动走 OCR / 视觉）
  standard,

  /// 忽略残缺文字层，逐页交视觉模型识公式与电路图
  pageVision,

  /// 走设置中配置的 DeepSeek / 智谱 / Kimi / 自定义在线 OCR
  onlineOcr;

  String get label => switch (this) {
        PdfImportMode.standard => '标准提取',
        PdfImportMode.pageVision => '整页视觉',
        PdfImportMode.onlineOcr => '在线 OCR',
      };

  String get hint => switch (this) {
        PdfImportMode.standard => '本地图文提取，速度快；无文字层扫描件自动识别',
        PdfImportMode.pageVision => '忽略残缺文字层，逐页交视觉模型识公式/电路图',
        PdfImportMode.onlineOcr => '走设置中配置的 DeepSeek / 智谱 / Kimi 云端 OCR',
      };
}

/// 循序渐进的一次刷题区间记录（用于「上次刷题区间」「最常刷题区间」）
class SequentialRange {
  final int from;
  final int to;
  final DateTime at;
  const SequentialRange(this.from, this.to, this.at);

  String get label => '第 $from–$to 题';
}

/// 循序渐进全景图单题槽位（1 起入库序号 + 真实作答/错题/收藏状态）。
class SequentialQuestionSlot {
  const SequentialQuestionSlot({
    required this.id,
    required this.ordinal,
    required this.title,
    required this.questionType,
    this.chapter,
    this.knowledgePoint,
    required this.answered,
    required this.correct,
    required this.wrong,
    this.lastIsCorrect,
    required this.isBookmarked,
    required this.isDue,
  });

  final int id;
  final int ordinal;
  final String title;
  final String questionType;
  final String? chapter;
  final String? knowledgePoint;
  final int answered;
  final int correct;
  final int wrong;
  final bool? lastIsCorrect;
  final bool isBookmarked;
  final bool isDue;

  bool get isAnswered => answered > 0;

  /// 是否需要重点重攻（最近一次答错或当前 FSRS 到期）
  bool get isNeedFix => lastIsCorrect == false || isDue || (answered > 0 && wrong > 0 && lastIsCorrect != true);

  /// 是否已稳定答对
  bool get isMasteredCorrect => answered > 0 && lastIsCorrect == true && !isDue;
}

/// 错题本富条目：单题 + 所属题库名 + 作答统计 + FSRS 卡 + 收藏标记。
class ErrorQuestionItem {
  const ErrorQuestionItem({
    required this.question,
    required this.bankName,
    required this.answered,
    required this.correct,
    required this.wrong,
    this.lastAnsweredAt,
    this.card,
    required this.isBookmarked,
    this.recentWrongCount = 0,
    this.lastWrongAt,
    this.latestIsCorrect,
  });

  final Question question;
  final String bankName;
  final int answered;
  final int correct;
  final int wrong;
  final String? lastAnsweredAt;
  final FSRSCardState? card;
  final bool isBookmarked;

  /// 近 24 小时内答错次数（仅近 24h 错题列表填充）
  final int recentWrongCount;

  /// 近 24 小时内最近一次答错时间（ISO-8601 字符串）
  final String? lastWrongAt;

  /// 最近一次作答是否答对（用于标记「已订正 / 待巩固」）
  final bool? latestIsCorrect;

  double? get accuracy => answered > 0 ? correct / answered : null;

  bool isDueAt(DateTime now) =>
      card != null && FSRSService.isDue(card!, now);

  /// 是否已跨自然日逾期（比「今天到期」更紧急）
  bool isOverdueAt(DateTime now) {
    if (card == null) return false;
    final todayStart = DateTime(now.year, now.month, now.day);
    final nextDay = DateTime(
        card!.nextReviewAt.year, card!.nextReviewAt.month, card!.nextReviewAt.day);
    return nextDay.isBefore(todayStart);
  }

  /// 是否今日到期（自然日为今天且已到期）
  bool isDueTodayAt(DateTime now) {
    if (card == null) return false;
    if (!FSRSService.isDue(card!, now)) return false;
    return !isOverdueAt(now);
  }

  /// 逾期天数（未逾期返回 0）
  int overdueDaysAt(DateTime now) {
    if (card == null) return 0;
    final todayStart = DateTime(now.year, now.month, now.day);
    final nextDay = DateTime(
        card!.nextReviewAt.year, card!.nextReviewAt.month, card!.nextReviewAt.day);
    final diff = todayStart.difference(nextDay).inDays;
    return diff > 0 ? diff : 0;
  }

  /// 是否高频顽固错题（累计做错 ≥ 2 次，或做过 ≥ 2 次且正确率 < 50%）
  bool get isStubborn =>
      wrong >= 2 || (answered >= 2 && (accuracy ?? 1.0) < 0.5);

  /// 综合紧迫度评分（越大越该先刷）
  double urgencyScoreAt(DateTime now) {
    var score = 0.0;
    if (isOverdueAt(now)) {
      score += 100 + overdueDaysAt(now).clamp(0, 60) * 2.0;
    } else if (isDueTodayAt(now)) {
      score += 70;
    }
    score += wrong * 14.0;
    if (accuracy != null) {
      score += (1.0 - accuracy!) * 25.0;
    }
    if (isBookmarked) score += 8.0;
    return score;
  }
}

/// 结算统一判分模式下的待判多模态作答条目。
class PendingMultimodalSubmission {
  const PendingMultimodalSubmission({
    required this.questionIndex,
    required this.question,
    required this.imagePath,
    required this.imageBytes,
    this.typedAnswer = '',
  });

  final int questionIndex;
  final Question question;
  final String imagePath;
  final Uint8List imageBytes;
  final String typedAnswer;
}

/// 单题多模态作答上下文（供即时判分卡片、结算统一判分与 Markdown 笔记默认附带原图/作答复用）。
class MultimodalAnswerContext {
  const MultimodalAnswerContext({
    required this.questionId,
    required this.question,
    required this.imagePath,
    this.typedAnswer = '',
    this.transcription = '',
    this.gradeFeedback = '',
    this.header,
    this.isDeferred = false,
    this.loading = false,
    this.stage = '',
    this.error,
    this.committedRating,
    this.committedIsCorrect,
    this.answerRecordId,
  });

  final int questionId;
  final Question question;
  final String imagePath;
  final String typedAnswer;
  final String transcription;
  final String gradeFeedback;
  final AiGradeHeader? header;
  final bool isDeferred;
  final bool loading;
  final String stage;
  final String? error;
  final int? committedRating;
  final bool? committedIsCorrect;
  final int? answerRecordId;

  String get displayAnswer {
    final t = transcription.trim();
    if (t.isNotEmpty) return t;
    final typed = typedAnswer.trim();
    if (typed.isNotEmpty) return typed;
    return '[多模态作答]';
  }

  MultimodalAnswerContext copyWith({
    String? imagePath,
    String? typedAnswer,
    String? transcription,
    String? gradeFeedback,
    AiGradeHeader? header,
    bool clearHeader = false,
    bool? isDeferred,
    bool? loading,
    String? stage,
    String? error,
    bool clearError = false,
    int? committedRating,
    bool? committedIsCorrect,
    int? answerRecordId,
  }) {
    return MultimodalAnswerContext(
      questionId: questionId,
      question: question,
      imagePath: imagePath ?? this.imagePath,
      typedAnswer: typedAnswer ?? this.typedAnswer,
      transcription: transcription ?? this.transcription,
      gradeFeedback: gradeFeedback ?? this.gradeFeedback,
      header: clearHeader ? null : (header ?? this.header),
      isDeferred: isDeferred ?? this.isDeferred,
      loading: loading ?? this.loading,
      stage: stage ?? this.stage,
      error: clearError ? null : (error ?? this.error),
      committedRating: committedRating ?? this.committedRating,
      committedIsCorrect: committedIsCorrect ?? this.committedIsCorrect,
      answerRecordId: answerRecordId ?? this.answerRecordId,
    );
  }
}

class AppState extends ChangeNotifier {
  /// 测试注入：给定则用它构造 [AIService]（配合 MockClient 覆盖流式竞态等
  /// 只能在 AppState 层验证的行为）。生产代码不传，行为不变。
  AppState({http.Client? aiClient}) : _aiClientOverride = aiClient;

  final http.Client? _aiClientOverride;

  final DatabaseService _db = DatabaseService.instance;
  final QuizService _quizService = QuizService();
  final StatsService _statsService = StatsService();
  AIService? _aiService;

  // 设置
  AppSettings _settings = AppSettings();
  AppSettings get settings => _settings;
  int _settingsReloadRevision = 0;
  int get settingsReloadRevision => _settingsReloadRevision;
  Future<void> _seqProgressChain = Future<void>.value();

  // 题库
  List<QuestionBank> _banks = [];
  List<QuestionBank> get banks => _banks;

  // 选中用于刷题的题库
  Set<int> _selectedBankIds = {};
  Set<int> get selectedBankIds => _selectedBankIds;

  // v1.30 题库分组（单层标签，题库与分组多对多）
  List<BankGroup> _groups = [];
  List<BankGroup> get groups => _groups;

  /// 题库 id → 所属分组 id 列表（题库页分区渲染一次取完）
  Map<int, List<int>> _bankGroupIds = {};
  Map<int, List<int>> get bankGroupIds => _bankGroupIds;

  /// 题库页分组筛选：null=全部，[BankGroup.ungroupedId]=未分组，>0=该分组
  int? _groupFilter;
  int? get groupFilter => _groupFilter;
  void setGroupFilter(int? groupId) {
    _groupFilter = groupId;
    notifyListeners();
  }

  /// 某题库所属分组（空列表=未分组）
  List<int> groupsOfBank(int bankId) => _bankGroupIds[bankId] ?? const [];

  /// 某分组下的题库（groupId 传 [BankGroup.ungroupedId] 取未分组）
  List<QuestionBank> banksOfGroup(int? groupId) {
    if (groupId == null) return _banks;
    if (groupId == BankGroup.ungroupedId) {
      return _banks.where((b) => groupsOfBank(b.id!).isEmpty).toList();
    }
    return _banks.where((b) => groupsOfBank(b.id!).contains(groupId)).toList();
  }

  // 刷题状态
  QuizSession? _currentSession;
  QuizSession? get currentSession => _currentSession;
  List<Question> _quizQuestions = [];
  List<Question> get quizQuestions => _quizQuestions;
  int _currentQuestionIndex = 0;
  int get currentQuestionIndex => _currentQuestionIndex;
  Question? get currentQuestion => _currentQuestionIndex < _quizQuestions.length
      ? _quizQuestions[_currentQuestionIndex]
      : null;
  bool get isLastQuestion => _currentQuestionIndex >= _quizQuestions.length - 1;

  // 当前题目的AI解析
  String? _currentAnalysis;
  String? get currentAnalysis => _currentAnalysis;
  bool _analysisLoading = false;
  bool get analysisLoading => _analysisLoading;

  /// 进行中的讲解流（切题 / 重建 AI 服务 / 退出时要取消）
  StreamSubscription<String>? _analysisSub;

  /// 解析流的通知节流时间戳（见 _notifyAnalysisThrottled）
  DateTime _lastAnalysisNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// 解析代次：每发起一次生成就自增。**同一题可能有多条流**（点重新生成、
  /// 切走再切回），所以守卫要用代次而不是题号——否则旧流的 chunk 会被当成新结果。
  int _analysisGen = 0;

  /// 正在流式生成的追问回复（App 内对话页据此渲染「边生成边显示」的气泡）；
  /// 生成完成后并入 followUpHistory，这里清空。
  String _streamingReply = '';
  String get streamingReply => _streamingReply;

  // 上次答题结果
  AnswerRecord? _lastAnswerRecord;
  AnswerRecord? get lastAnswerRecord => _lastAnswerRecord;

  // 答题历史（按题目索引存储，支持前后翻题）
  final List<AnswerRecord?> _answerHistory = [];
  bool _skipFSRS = false;
  bool get skipFSRS => _skipFSRS;
  void set skipFSRS(bool v) => _skipFSRS = v;
  bool _noShuffle = false;
  void set noShuffle(bool v) => _noShuffle = v;
  QuizOrderMode _quizOrderMode = QuizOrderMode.smart;
  QuizOrderMode get quizOrderMode => _quizOrderMode;

  bool _shuffleOptions = false;
  bool get shuffleOptions => _shuffleOptions;

  int? _optionShuffleSeed;
  bool get isOptionShuffleActive => _optionShuffleSeed != null;
  final Map<String, OptionShuffleMap> _optionShuffleCache = {};

  OptionShuffleMap? optionShuffleFor(Question question) {
    final seed = _optionShuffleSeed;
    if (seed == null) return null;
    final key =
        '$seed:${question.id ?? identityHashCode(question)}:${question.options.length}';
    return _optionShuffleCache.putIfAbsent(
      key,
      () => OptionShuffler.buildForQuestion(question, seed: seed),
    );
  }

  Future<void> setQuizOrderMode(QuizOrderMode mode) async {
    _quizOrderMode = mode;
    await _db.setSetting(
      'quiz_order_mode',
      mode == QuizOrderMode.original ? 'original' : 'smart',
    );
    notifyListeners();
  }

  Future<void> setShuffleOptions(bool enabled) async {
    _shuffleOptions = enabled;
    await _db.setSetting('quiz_shuffle_options', enabled ? '1' : '0');
    notifyListeners();
  }
  bool get hasPrevious => _currentQuestionIndex > 0;

  // 单题统计
  Map<String, int> _currentQuestionStats = {};
  Map<String, int> get currentQuestionStats => _currentQuestionStats;

  // v1.0.2 FSRS 可见化：当前题的复习卡（下次复习时间展示）
  FSRSCardState? _currentFsrsCard;
  FSRSCardState? get currentFsrsCard => _currentFsrsCard;

  // v1.0.2 聊天气泡式追问：当前题追问历史（用户/AI 消息）
  List<FollowUpMessage> _followUpHistory = [];
  List<FollowUpMessage> get followUpHistory => _followUpHistory;
  bool _followUpLoading = false;
  bool get followUpLoading => _followUpLoading;

  /// 清空当前题上下文（单题统计 + 复习卡 + 追问历史）
  void _clearQuestionContext() {
    _currentQuestionStats = {};
    _currentFsrsCard = null;
    _followUpHistory = [];
    // 流式输出改造：切题时必须掐断进行中的流，否则旧题的 chunk 会写进新题
    _cancelAnalysisStream();
    _streamingReply = '';
  }

  // 首页统计
  HomeStats? _homeStats;
  HomeStats? get homeStats => _homeStats;

  /// 统计数据版本号。
  ///
  /// 任何会改变「统计口径」的写入都应调用 [bumpStatsRevision]：
  /// 答题结束、导入/删除题库、改判、打标签、生成/清除模拟数据……
  /// 首页（本周战绩卡是页面私有 state）与统计页据此自动重载本地统计，
  /// 免得每个调用点都要记得手动刷新、漏一处就出现「数据不更新」。
  int _statsRevision = 0;
  int get statsRevision => _statsRevision;

  /// 统计是否包含模拟数据（开发者选项）。默认 false：只统计真实作答。
  bool get includeSimulatedStats => DatabaseService.includeSimulatedData;

  bool _hasSimulatedData = false;

  /// 库里是否存有模拟数据（用于「检测到模拟数据但未纳入统计」提示）。
  bool get hasSimulatedData => _hasSimulatedData;

  /// 切换「统计包含模拟数据」。持久化，并立即刷新统计口径。
  Future<void> setIncludeSimulatedStats(bool v) async {
    DatabaseService.includeSimulatedData = v;
    await _db.setSetting('stats_include_simulated', v ? '1' : '0');
    await bumpStatsRevision();
  }

  /// 标记统计数据已变化：重算累计统计 + 单次合并通知所有监听者（避免连发两次全树重建）。
  Future<void> bumpStatsRevision() async {
    _homeStats = await _statsService.getHomeStats();
    _statsRevision++;
    notifyListeners();
  }

  String? _weaknessAnalysis;
  String? get weaknessAnalysis => _weaknessAnalysis;

  // 导入进度
  double _importProgress = 0;
  double get importProgress => _importProgress;
  String _importStatus = '';
  String get importStatus => _importStatus;
  bool _useAiImport = false;
  bool get useAiImport => _useAiImport;

  // v1.27 后台导入：任务在应用层运行，离开导入页不中断；
  // 首页展示进度卡，完成后经 [pendingImportResult] 弹完成提示。
  bool _importTaskActive = false;
  bool get importTaskActive => _importTaskActive;
  ImportTaskResult? _pendingImportResult;
  ImportTaskResult? get pendingImportResult => _pendingImportResult;
  // 当前解析阶段在总进度中的起点/跨度（JSON 与 AI 解析两阶段共存时拼接）
  double _bgProgressBase = 0;
  double _bgProgressSpan = 1;

  /// 当前导入的取消令牌（每次 [parseForPreview] 重建）。
  AIParseCancellationToken? _importCancelToken;

  /// 用户已请求取消本次导入。
  ///
  /// 取消可能发生在 AI 解析开始之前（如先导入 JSON 题库的阶段），此时
  /// 还没有令牌可置位——用这个标记让 [parseForPreview] 直接放弃，避免
  /// 「取消了却仍启动一整轮 AI 请求」。新一次后台导入开始时复位。
  bool _importCancelRequested = false;

  /// 取消当前导入：置取消令牌而不只是藏 UI。
  ///
  /// 解析侧在每个请求/重试检查点读取令牌，取消后不再发新请求；在途请求
  /// 会在响应到达时被丢弃（Dart 的 http 无法真正中断已发出的连接）。
  void cancelActiveImport() {
    _importCancelRequested = true;
    _importCancelToken?.cancel();
  }

  void _abortImportIfCancelled(AIParseCancellationToken token) {
    if (!token.isCancelled) return;
    if (identical(_importCancelToken, token)) _importCancelToken = null;
    _importProgress = 0;
    _importStatus = '已取消导入';
    notifyListeners();
  }

  /// 扫描版 PDF 的导入页范围（**1 起、闭区间**；null = 不限制）。
  /// 由导入页在选完文件后设置，`parseForPreview` 读取。导入结束不清零（下次沿用）。
  int? importPageFrom;
  int? importPageTo;

  void setImportPageRange(int? from, int? to) {
    importPageFrom = from;
    importPageTo = to;
    notifyListeners();
  }

  /// 消费完成提示（主壳弹窗后调用，防重复弹）
  ImportTaskResult? consumeImportResult() {
    final r = _pendingImportResult;
    _pendingImportResult = null;
    return r;
  }

  void setUseAiImport(bool value) {
    _useAiImport = value;
    notifyListeners();
  }

  // 预览导入：解析后先预览再确认
  List<Question> _previewQuestions = [];
  List<Question> get previewQuestions => _previewQuestions;
  String _previewBankName = '';
  String get previewBankName => _previewBankName;

  /// 未归属配图（AI 丢占位符、又按期望题序挂不上题）：预览页手动指派。
  /// 图片必须随题显示，宁可显性待指派也不静默丢。
  Map<int, QuestionImage> _previewOrphans = {};
  Map<int, QuestionImage> get previewOrphans => _previewOrphans;
  // v1.0.2 设计审查修复：分块解析失败原因（预览页显性提示，不再伪装 0 题成功）
  List<String> _previewParseErrors = [];
  List<String> get previewParseErrors => _previewParseErrors;

  /// 预览质量提醒（混排公式缺失、豆腐块乱码、残缺等式、跳过 WMF/EMF 等）
  String? _previewQualityWarning;
  String? get previewQualityWarning => _previewQualityWarning;

  /// 文档视图的源 PDF 路径（只有 PDF 导入才有；模板 / JSON 导入为 null）
  String? _previewDocPath;
  String? get previewDocPath => _previewDocPath;

  /// 文档视图里框选出来的框（坐标归一化，见 utils/doc_boxes.dart）
  List<DocBox> _previewDocBoxes = [];
  List<DocBox> get previewDocBoxes => _previewDocBoxes;

  void setPreviewDocBoxes(List<DocBox> boxes) {
    _previewDocBoxes = List.of(boxes);
    notifyListeners();
  }

  /// 解析文件并在预览中展示（不保存到数据库）
  Future<void> parseForPreview(
    List<String> filePaths, {
    PdfImportMode? pdfMode,
  }) async {
    _previewQuestions = [];
    _previewParseErrors = [];
    _previewOrphans = {};
    _previewQualityWarning = null;
    _importProgress = 0;
    _importStatus = '正在解析...';
    notifyListeners();

    final files = filePaths
        .where((p) =>
            p.toLowerCase().endsWith('.docx') ||
            p.toLowerCase().endsWith('.doc') ||
            p.toLowerCase().endsWith('.pdf'))
        .map((p) => File(p))
        .toList();

    if (files.isEmpty) {
      _importStatus = '未找到有效的 DOC/DOCX/PDF 文件';
      notifyListeners();
      return;
    }

    if (!_settings.isConfigured || _aiService == null) {
      _importStatus = '请先在设置中配置 API Key';
      notifyListeners();
      return;
    }

    // 取消发生在 AI 解析开始前（如先导入 JSON 题库的阶段）：不再启动解析。
    if (_importCancelRequested) {
      _importStatus = '已取消导入';
      notifyListeners();
      return;
    }

    // 每次解析新建取消令牌：UI 的「取消」置位后，解析侧停止后续请求/页；
    // finally 中清理引用，避免 _cancelled.future 永不完成造成整份响应常驻内存。
    final cancelToken = AIParseCancellationToken();
    _importCancelToken = cancelToken;
    try {
      await _parseForPreviewBody(
        files.first,
        cancelToken: cancelToken,
        pdfMode: pdfMode,
      );
    } finally {
      if (identical(_importCancelToken, cancelToken)) {
        _importCancelToken = null;
      }
    }
  }

  Future<void> _parseForPreviewBody(
    File file, {
    required AIParseCancellationToken cancelToken,
    PdfImportMode? pdfMode,
  }) async {
    final fileName = file.path.split('/').last.split('\\').last;

    final isPdf = file.path.toLowerCase().endsWith('.pdf');
    final effectiveMode = pdfMode ??
        (_settings.isOnlineOcrReady
            ? PdfImportMode.onlineOcr
            : PdfImportMode.standard);

    // 显式选择「在线 OCR」但未配置密钥/通道时给出明确指引
    if (effectiveMode == PdfImportMode.onlineOcr &&
        !_settings.isOnlineOcrReady) {
      _importStatus =
          '尚未配置「在线解析」通道或 API Key，请前往「设置 → 高级 → 在线解析」完成配置后重试';
      notifyListeners();
      return;
    }

    // F6 在线解析：支持 DeepSeek 官方 OCR / Kimi / 智谱 BigModel / 自定义兼容通道。
    if (pdfMode == null &&
        _settings.onlineOcrEnabled &&
        !_settings.isOnlineOcrReady) {
      DebugLogService.instance.log(
        'ONLINE_OCR',
        'skip (missing key or unsafe endpoint): provider=${_settings.onlineOcrProvider.name} fallback=local',
      );
    }
    if (effectiveMode == PdfImportMode.onlineOcr &&
        _settings.isOnlineOcrReady) {
      final ocrProvider = _settings.onlineOcrProvider;
      DebugLogService.instance.log(
        'IMPORT',
        'online OCR path: provider=${ocrProvider.name} file=$fileName type=${isPdf ? "pdf" : "docx"}',
      );
      _previewBankName = fileName.replaceAll(
          RegExp(r'\.(pdf|docx|doc)$', caseSensitive: false), '');
      _previewDocPath = isPdf ? file.path : null;
      _previewDocBoxes = [];
      _importStatus = '在线解析（${ocrProvider.label}）：上传文件...';
      notifyListeners();
      try {
        final svc = OnlineFileParseService(
          provider: ocrProvider,
          apiKey: _settings.effectiveOnlineOcrKey,
          customBaseUrl: _settings.onlineOcrEndpoint,
        );
        final String onlineText;
        try {
          onlineText = await svc.extractText(
            file,
            onStatus: (m) {
              _importStatus = '在线解析（${ocrProvider.label}）· $m';
              notifyListeners();
            },
            cancelToken: cancelToken,
          );
        } finally {
          svc.dispose();
        }
        if (cancelToken.isCancelled) {
          _importStatus = '已取消导入';
          notifyListeners();
          return;
        }
        if (onlineText.trim().length < 20) {
          _importStatus = '在线解析返回内容过少（${onlineText.trim().length} 字符），请检查文件';
          notifyListeners();
          return;
        }
        // 在线提取的文本交给当前 AI 切题（可能是任意 provider，不必与 OCR 同源）
        _importStatus = '在线解析完成，AI 切题中...';
        notifyListeners();
        final onlineResult = await _aiService!.parseQuestionsFromRawText(
          onlineText,
          0,
          (d, t) {
            _importStatus = 'AI 切题 (${d.floor()}/$t 块)';
            _importProgress =
                (_bgProgressBase + _bgProgressSpan * (t > 0 ? d / t : 0))
                    .clamp(0.0, 1.0);
            notifyListeners();
          },
          cancelToken: cancelToken,
        );
        if (cancelToken.isCancelled) {
          _abortImportIfCancelled(cancelToken);
          return;
        }
        final onlineMaterialized = materializeQuestionImages(
            questions: onlineResult.questions, pool: const {});
        _previewQuestions = onlineMaterialized.questions;
        _previewOrphans = onlineMaterialized.orphans;
        _previewParseErrors = onlineResult.errors;
        DebugLogService.instance.log('IMPORT',
            'online OCR done: provider=${ocrProvider.name} questions=${_previewQuestions.length} errors=${_previewParseErrors.length}');
        _importProgress = 1.0;
        if (_previewQuestions.isEmpty && _previewParseErrors.isNotEmpty) {
          _importStatus = '解析失败：${_previewParseErrors.first}';
          notifyListeners();
          return;
        }
        _importStatus =
            '解析完成，共 ${_previewQuestions.length} 道题目，请预览确认'
            '${_previewParseErrors.isNotEmpty ? '（${_previewParseErrors.length} 个分块失败，已跳过）' : ''}';
        notifyListeners();
        return;
      } on OnlineFileParseException catch (e) {
        DebugLogService.instance.log('ONLINE_OCR', 'failed: ${e.message}');
        _importStatus =
            '在线解析失败（${ocrProvider.label}）：${e.message}\n可在设置中切换解析通道或关闭「在线解析」改用本地解析';
        notifyListeners();
        return;
      } catch (e) {
        DebugLogService.instance.log('ONLINE_OCR', 'unexpected: $e');
        _importStatus =
            '在线解析出错（${ocrProvider.label}）：$e\n可在设置中切换解析通道或关闭「在线解析」改用本地解析';
        notifyListeners();
        return;
      }
    }

    DebugLogService.instance.log('IMPORT',
        'parseForPreview: file=$fileName type=${isPdf ? "pdf" : "docx"} size=${file.existsSync() ? file.lengthSync() : -1}');
    // v1.30：文档视图要渲染源 PDF 画面；非 PDF 导入没有画面可勾画
    _previewDocPath = isPdf ? file.path : null;
    _previewDocBoxes = [];
    String rawText = '';
    var imagePool = <int, QuestionImage>{};
    var scannedPdf = false;
    var forcePageVision = false;
    final startPage = ((importPageFrom ?? 1) - 1).clamp(0, 1 << 30);
    final endPage = importPageTo?.clamp(0, 1 << 30);
    if (isPdf) {
      _previewBankName =
          fileName.replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '');
      if (effectiveMode == PdfImportMode.pageVision) {
        // 用户显式选择「整页视觉」：绕过残缺文字层和端上 OCR，逐页交视觉模型识公式与图
        forcePageVision = true;
      } else {
        // PDF：本地抽图文（图片是题目的一部分，随 {{img:N}} 占位符进解析流）
        _importStatus = '正在提取 PDF 图文...';
        notifyListeners();
        try {
          final extracted = await PdfImportService.extract(
            file.path,
            startPage: startPage,
            endPage: endPage,
            isCancelled: () => cancelToken.isCancelled,
          );
          rawText = extracted.rawText;
          imagePool = extracted.imagePool;
          if (extracted.hasMathLayoutWarning) {
            _previewQualityWarning = extracted.mathWarningReason;
          }
        } on PdfExtractException catch (e) {
          if (cancelToken.isCancelled) {
            _abortImportIfCancelled(cancelToken);
            return;
          }
          if (!e.scanned) {
            _importStatus = '「$fileName」${e.message}';
            notifyListeners();
            return;
          }
          // 扫描件/图片字：字画在图里、无文字层——改走视觉切题通道
          scannedPdf = true;
        }
      }
    } else {
      // 检测格式：不允许旧版二进制 .doc
      final format = DocParserService.detectFormat(file.path);
      if (format == 'doc') {
        _importStatus =
            '「$fileName」是旧版 .doc 格式，不兼容。\n请用 Word 打开 → 文件 → 另存为 → .docx';
        notifyListeners();
        return;
      }
      if (format != 'docx') {
        _importStatus = '「$fileName」不是有效的 DOCX 文件';
        notifyListeners();
        return;
      }
      _previewBankName = fileName.replaceAll(
          RegExp(r'\.(docx|doc)$', caseSensitive: false), '');
      _importStatus = '正在提取 Word 图文...';
      notifyListeners();
      final extracted = await DocParserService.extractDocument(file.path);
      rawText = extracted.rawText;
      imagePool = extracted.imagePool;
      if (extracted.hasMathLayoutWarning) {
        _previewQualityWarning = extracted.mathWarningReason;
      }
    }

    final AIParseResult result;
    if (forcePageVision) {
      final byPage = <int, List<Question>>{};
      final pageErrors = <int, String>{};
      var hitPermanentError = false;
      final now = DateTime.now().toIso8601String();
      _importStatus = '整页视觉解析：准备页图...';
      notifyListeners();
      try {
        final totalPages = await PdfImportService.pageCount(file.path);
        if (endPage != null && (endPage <= startPage || startPage >= totalPages)) {
          _importStatus = '「$fileName」所选页范围无效，请检查起始页与结束页';
          notifyListeners();
          return;
        }
        await PdfImportService.forEachScannedPage(
          file.path,
          startPage: startPage,
          endPage: endPage,
          parallel: 3,
          isCancelled: () => cancelToken.isCancelled || hitPermanentError,
          onProgress: (d, t) {
            if (cancelToken.isCancelled) return;
            _importStatus = '整页视觉解析 ($d/$t 页)';
            _importProgress =
                (_bgProgressBase + _bgProgressSpan * (t > 0 ? d / t : 0))
                    .clamp(0.0, 1.0);
            notifyListeners();
          },
          onPage: (i, t, jpeg) async {
            if (cancelToken.isCancelled || hitPermanentError) return;
            final r = await _aiService!.parseOnePageImage(
              jpeg,
              0,
              now,
              cancelToken: cancelToken,
              preservePermanentMarker: true,
            );
            byPage[i] = r.$1;
            if (r.$2 != null) {
              if (AIService.isPermanentErrorMarker(r.$2)) {
                hitPermanentError = true;
              }
              pageErrors[i] = AIService.stripInternalMarkers(r.$2!);
            }
          },
        );
      } on PdfExtractException catch (e) {
        _importStatus = '「$fileName」${e.message}';
        notifyListeners();
        return;
      }
      if (cancelToken.isCancelled) {
        _abortImportIfCancelled(cancelToken);
        return;
      }
      final pageKeys = byPage.keys.toList()..sort();
      final errKeys = pageErrors.keys.toList()..sort();
      final all = [for (final k in pageKeys) ...byPage[k]!];
      final errors = [
        for (final k in errKeys) '第 ${startPage + k + 1} 页：${pageErrors[k]}'
      ];
      result = AIParseResult(all, errors.length, errors);
    } else if (scannedPdf) {
      // 扫描件：**流式**逐页处理，不再整册驻留内存。
      // 实测 470 页 / 363MB 扫描件整册驻留时 PSS 到 810MB；流式后峰值只剩 1~2 页。
      // Android 先用端上 OCR 认文字（离线、免 Key），认不出再退视觉切题。
      final startPage = ((importPageFrom ?? 1) - 1).clamp(0, 1 << 30);
      final endPage = importPageTo?.clamp(0, 1 << 30);
      final ckptKey = '${File(file.path).lengthSync()}:$fileName';
      // 扫描件阶段跨度：OCR 占 55%，AI 切题占 45%（都落在本阶段 span 内）。
      // 旧实现 OCR 映射到 0.9、AI 又从 0 起算，进度条会从 93% 倒退到 0%，
      // 看起来像失败重来。
      const ocrShare = 0.55;
      final aiBase = _bgProgressBase + _bgProgressSpan * ocrShare;
      final aiSpan = _bgProgressSpan * (1 - ocrShare);
      var ocrBuf = StringBuffer();
      var ocrChars = 0;
      var fromPage = startPage;

      // 断点：同一份文件（按体积 + 文件名识别）上次识别到第几页
      try {
        final raw = await _db.getSetting('scan_import_ckpt');
        if (raw != null && raw.isNotEmpty) {
          final m = jsonDecode(raw);
          if (m is Map && m['key'] == ckptKey) {
            final text = (m['text'] as String?) ?? '';
            final next = (m['next'] as int?) ?? 0;
            if (next > fromPage && text.trim().length >= 100) {
              ocrBuf.write(text);
              ocrChars = text.trim().length;
              fromPage = next;
              DebugLogService.instance.log('IMPORT',
                  'scan checkpoint restored: resumeFromPage=$fromPage ocrChars=$ocrChars key=$ckptKey');
            }
          }
        }
      } catch (_) {}

      _importStatus = fromPage > startPage
          ? '扫描版 PDF：从第 ${fromPage - startPage + 1} 页续传...'
          : '扫描版 PDF：准备页图...';
      notifyListeners();

      if (OcrService.isSupported) {
        final session = OcrSession();
        var sinceCkpt = 0;
        try {
          await PdfImportService.forEachScannedPage(
            file.path,
            startPage: fromPage,
            endPage: endPage,
            isCancelled: () => cancelToken.isCancelled,
            onProgress: (d, t) {
              if (cancelToken.isCancelled) return;
              _importStatus = fromPage > startPage
                  ? '扫描版 PDF：识别文字（续传）($d/$t 页)'
                  : '扫描版 PDF：识别文字 ($d/$t 页)';
              _importProgress = (_bgProgressBase +
                      _bgProgressSpan * ocrShare * (t > 0 ? d / t : 0))
                  .clamp(0.0, 1.0);
              notifyListeners();
            },
            onPage: (i, t, jpeg) async {
              if (cancelToken.isCancelled) return;
              final txt = await session.recognize(jpeg);
              final s = txt?.trim() ?? '';
              if (s.isNotEmpty) {
                ocrBuf.writeln(s);
                ocrBuf.writeln();
                ocrChars += s.length;
              }
              sinceCkpt++;
              if (sinceCkpt >= 20) {
                sinceCkpt = 0;
                await _db.setSetting(
                    'scan_import_ckpt',
                    jsonEncode({
                      'key': ckptKey,
                      'next': fromPage + i + 1,
                      'text': ocrBuf.toString(),
                    }));
              }
            },
          );
        } finally {
          await session.dispose();
        }
      }

      // 用户取消：不再进入视觉/文本 AI 解析阶段。
      if (cancelToken.isCancelled) {
        _abortImportIfCancelled(cancelToken);
        return;
      }

      if (ocrChars < 100) {
        // OCR 不可用/认不出（如 Windows 端或版式太花）：退视觉切题。
        // 页图已在流式过程中丢弃，这里重新过一遍文档（只在这种退路里发生）。
        // v1.32：3 页并行（渲染仍串行），页图按编号归位，题目顺序不受影响。
        final byPage = <int, List<Question>>{};
        final pageErrors = <int, String>{};
        var hitPermanentError = false;
        final now = DateTime.now().toIso8601String();
        await PdfImportService.forEachScannedPage(
          file.path,
          startPage: startPage,
          endPage: endPage,
          parallel: 3,
          isCancelled: () => cancelToken.isCancelled || hitPermanentError,
          onProgress: (d, t) {
            if (cancelToken.isCancelled) return;
            _importStatus = '扫描版 PDF：视觉切题 ($d/$t 页)';
            // 视觉切题是 OCR 失败后的整册重扫：从 OCR 已推进到的位置继续，
            // 避免进度条又回到 0。
            _importProgress =
                (aiBase + aiSpan * (t > 0 ? d / t : 0)).clamp(0.0, 1.0);
            notifyListeners();
          },
          onPage: (i, t, jpeg) async {
            if (cancelToken.isCancelled || hitPermanentError) return;
            final r = await _aiService!.parseOnePageImage(
              jpeg,
              0,
              now,
              cancelToken: cancelToken,
              preservePermanentMarker: true,
            );
            byPage[i] = r.$1;
            if (r.$2 != null) {
              if (AIService.isPermanentErrorMarker(r.$2)) {
                hitPermanentError = true;
              }
              pageErrors[i] = AIService.stripInternalMarkers(r.$2!);
            }
          },
        );
        if (cancelToken.isCancelled) {
          _abortImportIfCancelled(cancelToken);
          return;
        }
        final pageKeys = byPage.keys.toList()..sort();
        final errKeys = pageErrors.keys.toList()..sort();
        final all = [for (final k in pageKeys) ...byPage[k]!];
        final errors = [
          for (final k in errKeys) '第 ${k + 1} 页：${pageErrors[k]}'
        ];
        result = AIParseResult(all, errors.length, errors);
      } else {
        // OCR 认出了可用文字层：与文字版 PDF 同路，文本模型即可切题
        result = await _aiService!.parseQuestionsFromRawText(
            ocrBuf.toString(),
            0,
            (d, t) {
              _importStatus = '扫描版 PDF：AI 切题 (${d.floor()}/$t 块)';
              _importProgress =
                  (aiBase + aiSpan * (t > 0 ? d / t : 0)).clamp(0.0, 1.0);
              notifyListeners();
            },
            cancelToken: cancelToken,
            onStatus: (m) {
              _importStatus = '扫描版 PDF：AI 切题 · $m';
              notifyListeners();
            });
        if (cancelToken.isCancelled) {
          _abortImportIfCancelled(cancelToken);
          return;
        }
        await _db.setSetting('scan_import_ckpt', '');
      }
    } else {
      _importStatus = 'AI 解析中...';
      notifyListeners();
      result = await _aiService!.parseQuestionsFromRawText(
          rawText,
          0,
          (d, t) {
            _importStatus = 'AI 解析中 (${d.floor()}/$t 块)';
            // v1.27 进度精确化：按分块推进进度条（映射到当前阶段跨度内）
            _importProgress =
                (_bgProgressBase + _bgProgressSpan * (t > 0 ? d / t : 0))
                    .clamp(0.0, 1.0);
            notifyListeners();
          },
          cancelToken: cancelToken,
          onStatus: (m) {
            _importStatus = 'AI 解析中 · $m';
            notifyListeners();
          });
      if (cancelToken.isCancelled) {
        _abortImportIfCancelled(cancelToken);
        return;
      }
    }
    if (cancelToken.isCancelled) {
      _abortImportIfCancelled(cancelToken);
      return;
    }
    // 配图物化：全局槽位重编为题内槽位；丢 token 的图按期望题序补挂，
    // 挂不上的显性进「待指派」，绝不静默丢图
    final materialized =
        materializeQuestionImages(questions: result.questions, pool: imagePool);
    _previewQuestions = materialized.questions;
    _previewOrphans = materialized.orphans;
    _previewParseErrors = result.errors;

    DebugLogService.instance.log('IMPORT',
        'parseForPreview done: questions=${_previewQuestions.length} errors=${_previewParseErrors.length} orphans=${_previewOrphans.length}');

    // v1.0.2 设计审查修复：失败块显性提示，不再「解析完成，共 0 道题目」假成功
    if (_previewQuestions.isEmpty && _previewParseErrors.isNotEmpty) {
      _importStatus = '解析失败：${_previewParseErrors.first}';
      notifyListeners();
      return;
    }
    _importStatus = '解析完成，共 ${_previewQuestions.length} 道题目，请预览确认'
        '${_previewParseErrors.isNotEmpty ? '（${_previewParseErrors.length} 个分块失败，已跳过）' : ''}';
    notifyListeners();
  }

  /// 把「待指派」配图挂到预览中的某一题（题末占位符 + 题内槽位）
  void assignPreviewOrphan(int globalSlot, int questionIndex) {
    final img = _previewOrphans[globalSlot];
    if (img == null ||
        questionIndex < 0 ||
        questionIndex >= _previewQuestions.length) {
      return;
    }
    final q = _previewQuestions[questionIndex];
    final slot = nextFreeSlot(q);
    _previewOrphans = Map.of(_previewOrphans)..remove(globalSlot);
    _previewQuestions[questionIndex] = q.copyWith(
      title: '${q.title}\n{{img:$slot}}',
      images: [...q.images, img.asDraftAt(slot)],
    );
    notifyListeners();
  }

  /// v1.0.2 七项改进：同名题库自动改名（导入防重复）。
  /// 返回 (最终名字, 是否改名)
  Future<(String, bool)> ensureUniqueBankName(String base) async {
    final names = (await _db.getAllBanks()).map((b) => b.name).toSet();
    if (!names.contains(base)) return (base, false);
    var i = 2;
    while (names.contains('$base($i)')) {
      i++;
    }
    return ('$base($i)', true);
  }

  /// 确认导入：将预览题目保存到数据库。
  ///
  /// 返回新建的题库 id —— 导入页据此弹出「放进哪个分组」的选择弹窗。
  Future<int> confirmImport({Set<int> excludedIndices = const {}}) async {
    // 只筛选本次写入的快照，不修改预览；失败时编辑和删除墓碑仍可重试。
    final selected = [
      for (var i = 0; i < _previewQuestions.length; i++)
        if (!excludedIndices.contains(i)) _previewQuestions[i],
    ];
    if (selected.isEmpty) throw StateError('请至少保留一道题目');

    final now = DateTime.now().toIso8601String();
    // v1.0.2 七项改进：重名自动加后缀，杜绝同一文档重复导入产生重复题库
    final (uniqueName, renamed) = await ensureUniqueBankName(_previewBankName);
    final bankId = await _db.insertBank(QuestionBank(
      name: uniqueName,
      createdAt: now,
    ));

    final questions = selected
        .map((q) => Question(
              bankId: bankId,
              title: q.title,
              options: q.options,
              correctAnswer: q.correctAnswer,
              analysis: q.analysis,
              questionType: q.questionType,
              // v1.0.2 修复：预览阶段 AI 整理出的知识点不丢失
              knowledgePoint: q.knowledgePoint,
              createdAt: now,
              // v12：配图随题入库（题目的一部分，随题删除）
              images: q.images,
            ))
        .toList();

    try {
      await _db.insertQuestions(questions);
      await _db.updateBankQuestionCount(bankId, questions.length);
      await _loadBanks();
    } catch (_) {
      // 清理本次未完成的题库，避免用户重试产生重复/半成品题库。
      await _db.deleteBank(bankId);
      rethrow;
    }

    _importStatus = '导入完成！共 ${questions.length} 道题目'
        '${renamed ? '（检测到同名题库，已自动命名为「$uniqueName」）' : ''}';
    _previewQuestions = [];
    _previewOrphans = {};
    _previewQualityWarning = null;
    notifyListeners();
    await bumpStatsRevision();
    return bankId;
  }

  /// 一键导入内置示例题库（无需文件、无需 AI 解析）：
  /// 新用户/演示场景快速体验刷题。重名自动加后缀，返回导入题数。
  Future<int> importSampleBank() async {
    final now = DateTime.now().toIso8601String();
    final (uniqueName, _) = await ensureUniqueBankName(sampleBankName);
    final bankId = await _db.insertBank(QuestionBank(
      name: uniqueName,
      subject: sampleBankSubject,
      createdAt: now,
    ));
    final questions = sampleQuestions(bankId: bankId, createdAt: now);
    await _db.insertQuestions(questions);
    await _db.updateBankQuestionCount(bankId, questions.length);
    await _loadBanks();
    // v1.28.1 新生引导：尚无勾选题库时自动勾上刚导入的示例题库，
    // 导入完成即可直接从「定向爆破」开刷，不用再去题库管理页勾选。
    if (_selectedBankIds.isEmpty) _selectedBankIds.add(bankId);
    notifyListeners();
    await bumpStatsRevision();
    return questions.length;
  }

  /// 从预览中删除单题。v1.27：筛选态下按原始序号删除不错位。
  void removePreviewQuestion(int index) {
    if (index >= 0 && index < _previewQuestions.length) {
      _previewQuestions.removeAt(index);
      notifyListeners();
    }
  }

  /// 模板导入（不调 AI）：把本地规则解析出的题目直接放进预览页。
  /// 与 [parseForPreview] 的区别：不解析文件内容、不需要 API Key。
  void loadTemplatePreview(List<Question> questions, String bankName,
      {List<String> errors = const []}) {
    _previewQuestions = List.of(questions);
    _previewParseErrors = List.of(errors);
    _previewOrphans = {};
    _previewQualityWarning = null;
    _previewBankName = bankName;
    // 模板导入没有 PDF 画面
    _previewDocPath = null;
    _previewDocBoxes = [];
    _importProgress = 1;
    _importStatus = questions.isEmpty
        ? '模板里没有解析出题目'
        : '模板解析完成，共 ${questions.length} 道题目，请预览确认';
    notifyListeners();
  }

  /// 测试注入：直接填充预览题目（预览页交互测试用，跳过 AI 解析）。
  @visibleForTesting
  void setPreviewQuestionsForTest(List<Question> qs,
      {String bankName = '测试题库'}) {
    _previewQuestions = List.of(qs);
    _previewBankName = bankName;
    notifyListeners();
  }

  /// 编辑预览中的单题
  void updatePreviewQuestion(int index, Question updated) {
    if (index >= 0 && index < _previewQuestions.length) {
      _previewQuestions[index] = updated;
      notifyListeners();
    }
  }

  /// 清空预览
  void clearPreview() {
    _previewQuestions = [];
    _previewBankName = '';
    _previewQualityWarning = null;
    _previewDocPath = null;
    _previewDocBoxes = [];
    _importStatus = "";
    _importProgress = 0;
    notifyListeners();
  }

  // 刷题模式
  int _selectedQuestionCount = 50;
  int get selectedQuestionCount => _selectedQuestionCount;
  void setQuestionCount(int count) {
    _selectedQuestionCount = count;
    notifyListeners();
  }

  // 初始化
  Future<void> init() async {
    await _loadSettings();
    await _loadBanks();

    // 恢复「统计包含模拟数据」开关（开发者选项；默认关闭）。
    //
    // 必须在任何统计取数之前恢复：_loadHomeStats() 走的是同一套 sourceFilter，
    // 之前它排在恢复之前，冷启动时首页累计数字会按「只算真实作答」算一遍，
    // 之后就再没人重算——表现为模拟数据在首页看不到（实测 353 条模拟记录
    // 会被算成 0，见 test/dev_mode_test.dart 的冷启动口径用例）。
    try {
      final v = await _db.getSetting('stats_include_simulated');
      DatabaseService.includeSimulatedData = v == '1';
    } catch (_) {
      DatabaseService.includeSimulatedData = false;
    }
    _hasSimulatedData = await _db.hasSimulatedData();

    await _loadHomeStats();
    // _loadSettings() 内部已调用 _initAIService()，避免冷启动重复建/关 http.Client
    if (_aiService == null) _initAIService();
  }

  void cancelInFlightAiStreams() {
    _cancelAnalysisStream();
    for (final qid in _subjectiveGradeSubs.keys.toList()) {
      _subjectiveGradeGen[qid] = (_subjectiveGradeGen[qid] ?? 0) + 1;
      _subjectiveGradeSubs[qid]?.cancel();
    }
    _subjectiveGradeSubs.clear();
    _deferredGradingGen++;
  }

  void _initAIService() {
    // v1.0.2 设计审查修复：重建前关闭旧实例的 http.Client，
    // 避免每次保存设置/启动都泄漏一个 socket 连接。
    // 仅取消在途 AI 流（不清空活跃会话的 FSRS 基线、跳过记录与待判分多模态队列）。
    cancelInFlightAiStreams();
    _aiService?.dispose();
    _aiService = AIService(_settings, client: _aiClientOverride);
  }

  AIService? get aiService => _aiService;

  /// F2 导入校对：对预览题目做 AI 质检，返回 [{index, issue, suggestion}]
  /// index 为 previewQuestions 的 0 起下标（支持排除待删除题并保留原始下标）。
  Future<List<Map<String, dynamic>>> proofreadPreviewQuestions({
    Set<int> excludedIndices = const {},
  }) async {
    if (_aiService == null || _previewQuestions.isEmpty) return [];
    final origIndices = <int>[];
    final subset = <Question>[];
    for (var i = 0; i < _previewQuestions.length; i++) {
      if (excludedIndices.contains(i)) continue;
      origIndices.add(i);
      subset.add(_previewQuestions[i]);
    }
    if (subset.isEmpty) return [];
    final raw = await _aiService!.proofreadQuestions(subset);
    return raw.map((item) {
      final mapped = Map<String, dynamic>.from(item);
      final localIdx = (mapped['index'] as num?)?.toInt();
      if (localIdx != null && localIdx >= 0 && localIdx < origIndices.length) {
        mapped['index'] = origIndices[localIdx];
      }
      return mapped;
    }).toList();
  }

  /// F2：把校对后的修改应用回预览（AI 建议由用户手动改，这里只留口）。
  void applyProofreadFix(int index, Question fixed) =>
      updatePreviewQuestion(index, fixed);

  Future<double?> fetchAIBalance() async {
    return await _aiService?.fetchBalance();
  }

  int getEstimatedRemainingQuestions() {
    return _aiService?.getEstimatedRemainingQuestions() ?? -1;
  }

  // ======================== 设置 ========================

  Future<void> _loadSettings() async {
    // v1.0.2 七项改进：API Key 优先读 Android 安全存储（Keystore 加密），
    // 读不到时从 DB 旧密文迁移（一次性）
    var apiKey = await SecureKeyStorage.readApiKey();
    if (apiKey == null || apiKey.isEmpty) {
      final storedKey = await _db.getSetting('api_key') ?? '';
      apiKey = KeyCrypto.decrypt(storedKey);
      if (apiKey.isNotEmpty) {
        final migrated = await SecureKeyStorage.writeApiKey(apiKey);
        if (migrated) {
          await _db.deleteSetting('api_key');
        }
      }
    } else if (SecureKeyStorage.isSupported) {
      await _db.deleteSetting('api_key');
    }
    var deepseekOfficialKey = await SecureKeyStorage.readDeepseekOfficialKey();
    if (deepseekOfficialKey == null || deepseekOfficialKey.isEmpty) {
      final storedDsKey = await _db.getSetting('deepseek_official_key') ?? '';
      deepseekOfficialKey = KeyCrypto.decrypt(storedDsKey);
      if (deepseekOfficialKey.isNotEmpty) {
        final migrated =
            await SecureKeyStorage.writeDeepseekOfficialKey(deepseekOfficialKey);
        if (migrated) {
          await _db.deleteSetting('deepseek_official_key');
        }
      }
    } else if (SecureKeyStorage.isSupported) {
      await _db.deleteSetting('deepseek_official_key');
    }
    final apiEndpoint =
        await _db.getSetting('api_endpoint') ?? AppSettings.defaultApiEndpoint;
    final model = await _db.getSetting('model') ?? AppSettings.defaultModel;
    final soundEnabled = (await _db.getSetting('sound_enabled') ?? '1') == '1';
    final nickname = await _db.getSetting('nickname') ?? '';
    // 局域网同步设置（v11）
    final autoSync = (await _db.getSetting('auto_sync') ?? '0') == '1';
    final deviceName = await _db.getSetting('device_name') ?? '';
    final analysisDetailRaw = await _db.getSetting('analysis_detail') ?? '';
    final analysisDetail = AnalysisDetail.values
            .where((d) => d.name == analysisDetailRaw)
            .firstOrNull ??
        AnalysisDetail.brief;
    final keywordHighlight =
        (await _db.getSetting('keyword_highlight') ?? '1') != '0';
    final laoWuMode = (await _db.getSetting('lao_wu_mode') ?? '0') == '1';
    final importProofread =
        (await _db.getSetting('import_proofread') ?? '0') == '1';
    final onlineOcrEnabled =
        (await _db.getSetting('online_ocr_enabled') ?? '0') == '1';
    final onlineOcrProviderRaw =
        await _db.getSetting('online_ocr_provider') ?? '';
    final onlineOcrProvider = OnlineOcrProvider.values
            .where((p) => p.name == onlineOcrProviderRaw)
            .firstOrNull ??
        OnlineOcrProvider.deepseek;
    final onlineOcrEndpoint =
        await _db.getSetting('online_ocr_endpoint') ?? '';
    final customAnalysisPrompt =
        await _db.getSetting('custom_analysis_prompt') ?? '';
    final multimodalTimingRaw =
        await _db.getSetting('multimodal_grade_timing') ?? '';
    final multimodalGradeTiming = MultimodalGradeTiming.values
            .where((m) => m.name == multimodalTimingRaw)
            .firstOrNull ??
        MultimodalGradeTiming.instant;
    final useIndependentVisionModel =
        (await _db.getSetting('use_independent_vision_model') ?? '0') == '1';
    final visionApiEndpoint =
        await _db.getSetting('vision_api_endpoint') ?? '';
    final visionModel = await _db.getSetting('vision_model') ?? '';
    final autoAdvanceOnCorrect =
        (await _db.getSetting('auto_advance_on_correct') ?? '1') != '0';
    final autoShowLocalAnalysis =
        (await _db.getSetting('auto_show_local_analysis') ?? '0') == '1';
    var visionApiKey = await SecureKeyStorage.readVisionApiKey();
    if (visionApiKey == null || visionApiKey.isEmpty) {
      final storedVisionKey = await _db.getSetting('vision_api_key') ?? '';
      visionApiKey = KeyCrypto.decrypt(storedVisionKey);
      if (visionApiKey.isNotEmpty) {
        final migrated = await SecureKeyStorage.writeVisionApiKey(visionApiKey);
        if (migrated) {
          await _db.deleteSetting('vision_api_key');
        }
      }
    } else if (SecureKeyStorage.isSupported) {
      await _db.deleteSetting('vision_api_key');
    }
    _settings = AppSettings(
      apiKey: apiKey,
      apiEndpoint: apiEndpoint,
      model: model,
      soundEnabled: soundEnabled,
      nickname: nickname,
      autoSync: autoSync,
      deviceName: deviceName,
      analysisDetail: analysisDetail,
      keywordHighlight: keywordHighlight,
      laoWuMode: laoWuMode,
      importProofread: importProofread,
      onlineOcrEnabled: onlineOcrEnabled,
      deepseekOfficialKey: deepseekOfficialKey,
      onlineOcrProvider: onlineOcrProvider,
      onlineOcrEndpoint: onlineOcrEndpoint,
      customAnalysisPrompt: customAnalysisPrompt,
      multimodalGradeTiming: multimodalGradeTiming,
      useIndependentVisionModel: useIndependentVisionModel,
      visionApiEndpoint: visionApiEndpoint,
      visionApiKey: visionApiKey,
      visionModel: visionModel,
      autoAdvanceOnCorrect: autoAdvanceOnCorrect,
      autoShowLocalAnalysis: autoShowLocalAnalysis,
    );
    // v1.0.2 新增设置
    _vacationModeEnabled =
        (await _db.getSetting('vacation_mode_enabled') ?? '0') == '1';
    final vStart = await _db.getSetting('vacation_start_date');
    final vEnd = await _db.getSetting('vacation_end_date');
    _vacationStartDate = vStart != null ? DateTime.tryParse(vStart) : null;
    _vacationEndDate = vEnd != null ? DateTime.tryParse(vEnd) : null;
    _reminderEnabled = (await _db.getSetting('reminder_enabled') ?? '0') == '1';
    final rTime = await _db.getSetting('reminder_time');
    _reminderTime = rTime != null ? DateTime.tryParse(rTime) : null;
    final orderModeRaw = await _db.getSetting('quiz_order_mode');
    _quizOrderMode = orderModeRaw == 'original'
        ? QuizOrderMode.original
        : QuizOrderMode.smart;
    _shuffleOptions =
        (await _db.getSetting('quiz_shuffle_options') ?? '0') == '1';
    _initAIService();
    _settingsReloadRevision++;
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings newSettings) async {
    final prev = _settings;
    _settings = newSettings;
    final wroteApi = await SecureKeyStorage.writeApiKey(newSettings.apiKey);
    final wroteDs = await SecureKeyStorage.writeDeepseekOfficialKey(
        newSettings.deepseekOfficialKey);
    final wroteVision =
        await SecureKeyStorage.writeVisionApiKey(newSettings.visionApiKey);
    final entries = newSettings.toMap();
    for (final entry in entries.entries) {
      if (entry.key == 'api_key' && wroteApi) {
        await _db.deleteSetting('api_key');
        continue;
      }
      if (entry.key == 'deepseek_official_key' && wroteDs) {
        await _db.deleteSetting('deepseek_official_key');
        continue;
      }
      if (entry.key == 'vision_api_key' && wroteVision) {
        await _db.deleteSetting('vision_api_key');
        continue;
      }
      await _db.setSetting(entry.key, entry.value);
    }
    if (newSettings.deviceName.isNotEmpty) {
      await DeviceService.instance.setDeviceName(newSettings.deviceName);
    }
    final aiChanged = _aiService == null ||
        prev.apiKey != newSettings.apiKey ||
        prev.apiEndpoint != newSettings.apiEndpoint ||
        prev.model != newSettings.model ||
        prev.analysisDetail != newSettings.analysisDetail ||
        prev.keywordHighlight != newSettings.keywordHighlight ||
        prev.deepseekOfficialKey != newSettings.deepseekOfficialKey ||
        prev.customAnalysisPrompt != newSettings.customAnalysisPrompt ||
        prev.multimodalGradeTiming != newSettings.multimodalGradeTiming ||
        prev.useIndependentVisionModel !=
            newSettings.useIndependentVisionModel ||
        prev.visionApiEndpoint != newSettings.visionApiEndpoint ||
        prev.visionApiKey != newSettings.visionApiKey ||
        prev.visionModel != newSettings.visionModel;
    if (aiChanged) {
      _initAIService();
    }
    notifyListeners();
  }

  /// 局域网同步落库后刷新（题库列表 + 首页统计 + 统计版本号，确保所有页面同步重拉）
  Future<void> refreshAfterSync() async {
    await _loadBanks();
    await bumpStatsRevision();
  }

  // ======================== v1.0.2: 假期模式 / 每日提醒设置 ========================

  bool _vacationModeEnabled = false;
  DateTime? _vacationStartDate;
  DateTime? _vacationEndDate;
  bool _reminderEnabled = false;
  DateTime? _reminderTime;

  bool get vacationModeEnabled => _vacationModeEnabled;
  DateTime? get vacationStartDate => _vacationStartDate;
  DateTime? get vacationEndDate => _vacationEndDate;
  bool get reminderEnabled => _reminderEnabled;
  DateTime? get reminderTime => _reminderTime;

  /// 假期日期范围（用于连击冻结与日历标注）
  /// 用日历日构造推进，避免夏令时切换日偏移 1 小时；同时设 366 天上限防止异常范围 OOM。
  List<DateTime> get vacationDateRange {
    final start = _vacationStartDate;
    final end = _vacationEndDate;
    if (!_vacationModeEnabled || start == null || end == null) return const [];
    final result = <DateTime>[];
    var cursor = DateTime(start.year, start.month, start.day);
    final last = DateTime(end.year, end.month, end.day);
    while (!cursor.isAfter(last) && result.length < 366) {
      result.add(cursor);
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
    return result;
  }

  /// 保存假期模式（开关 + 起止日期）
  Future<void> setVacationMode({
    required bool enabled,
    DateTime? start,
    DateTime? end,
  }) async {
    _vacationModeEnabled = enabled;
    if (start != null) _vacationStartDate = start;
    if (end != null) _vacationEndDate = end;
    await _db.setSetting('vacation_mode_enabled', enabled ? '1' : '0');
    if (_vacationStartDate != null) {
      await _db.setSetting(
          'vacation_start_date', _vacationStartDate!.toIso8601String());
    }
    if (_vacationEndDate != null) {
      await _db.setSetting(
          'vacation_end_date', _vacationEndDate!.toIso8601String());
    }
    notifyListeners();
  }

  /// 保存每日提醒设置
  Future<void> setReminderSettings({
    required bool enabled,
    DateTime? time,
  }) async {
    _reminderEnabled = enabled;
    if (time != null) _reminderTime = time;
    await _db.setSetting('reminder_enabled', enabled ? '1' : '0');
    if (_reminderTime != null) {
      await _db.setSetting('reminder_time', _reminderTime!.toIso8601String());
    }
    notifyListeners();
  }

  // ======================== v1.0.2: 统计页数据 ========================

  /// 首页/统计页切换时刷新战绩数据。
  ///
  /// 走 bumpStatsRevision 而非「_loadHomeStats + notify」：首页的续刷卡片与
  /// 本周战绩是页面私有 state，只有版本号变了才会重载。切回首页时必须让它们
  /// 重新取数（不然在别的 Tab 里产生的变化切回来还是旧值）。
  Future<void> refreshWeeklyStats() async {
    await bumpStatsRevision();
  }

  /// 最近 N 天每日刷题量（date: DateTime, total: int）
  Future<List<Map<String, dynamic>>> getDailyStats(int days) =>
      _db.getDailyStats(days);

  /// 最近 N 天每日正确率（total/correct，与 getDailyStats 同日口径）
  Future<List<Map<String, dynamic>>> getDailyAccuracy(int days) =>
      _db.getDailyAccuracy(days);

  /// 年度每日刷题量映射（key: 'YYYY-MM-DD'）
  Future<Map<String, int>> getYearlyTotals() async {
    final list = await _db.getDailyStats(365);
    return {
      for (final d in list)
        '${(d['date'] as DateTime).year}-'
                '${(d['date'] as DateTime).month.toString().padLeft(2, '0')}-'
                '${(d['date'] as DateTime).day.toString().padLeft(2, '0')}':
            d['total'] as int,
    };
  }

  /// 趋势数据（含正确率，无记录天占位）。
  /// v1.0.3 历史数据可查：窗口参数化，统计页传 365 覆盖一年历史。
  Future<List<Map<String, dynamic>>> getTrendData({int days = 30}) async {
    final totals = await _db.getDailyStats(days);
    final accuracy = await _db.getDailyAccuracy(days);
    final accByDay = <String, Map<String, dynamic>>{
      for (final a in accuracy) a['day'] as String: a,
    };
    return totals.map((d) {
      final date = d['date'] as DateTime;
      final key = '${date.year}-${date.month.toString().padLeft(2, '0')}-'
          '${date.day.toString().padLeft(2, '0')}';
      final total = d['total'] as int;
      final acc = accByDay[key];
      final correct = acc != null ? (acc['correct'] as int?) ?? 0 : 0;
      return {
        'date': date,
        'total': total,
        'accuracy': total > 0 ? (correct / total) * 100 : 0.0,
      };
    }).toList();
  }

  /// 连续打卡天数（含今天，>=50 题/天，假期冻结）。
  /// 今天未刷时与截止昨天结果一致；今天已刷则计入当天，首页/统计页口径统一。
  /// P1-1：**不能**用 `upTo: DateTime.now()` 表达「含今天」——那会让「今天还没刷」
  /// 从今天起算后立刻 break，把连击显示成 0；改用 countTodayIfMet，
  /// 未达标时自动回退到昨天。
  Future<int> getStreakDays() async {
    final totals = await getYearlyTotals();
    return DatabaseService.countConsecutiveDays(
      totals,
      now: DateTime.now(),
      vacationStart: _vacationModeEnabled ? _vacationStartDate : null,
      vacationEnd: _vacationModeEnabled ? _vacationEndDate : null,
      countTodayIfMet: true,
    );
  }

  /// 周期统计（week/month/all）
  Future<PeriodStats> getPeriodStats(String period) =>
      _statsService.getPeriodStats(period);

  /// 周期内最长连击
  Future<int> getPeriodLongestStreak(String period) =>
      _statsService.getPeriodLongestStreak(period);

  /// 最近会话记录（LIMIT 下推数据库，不再全量加载后内存截断）
  Future<List<QuizSession>> getRecentSessions(int limit) async {
    return await _db.getAllSessions(limit: limit);
  }

  /// 按 id 查单个会话（改判后局部刷新用）
  Future<QuizSession?> getSessionById(int id) => _db.getSessionById(id);

  /// 会话详情（answer_records JOIN questions）
  Future<List<Map<String, dynamic>>> getSessionDetail(int sessionId) =>
      _db.getSessionDetail(sessionId);

  /// 按知识点正确率排行
  Future<List<Map<String, dynamic>>> getAccuracyByKnowledgePoint(
          {Set<int>? bankIds}) =>
      _db.getAccuracyByKnowledgePoint(bankIds: bankIds);

  /// 各题库正确率（薄弱点分析/统计页排行）
  Future<List<BankAccuracy>> getBankAccuracies() =>
      _statsService.getBankAccuracies();

  /// 首页书架：某题库今天到期的复习卡数（FSRS）
  Future<int> countDueReviewCardsForBank(int bankId) =>
      _db.countDueReviewCards(bankId);

  /// 首页工作台：某题库的知识点目录（题量 / 作答 / 正确率 / 到期）
  Future<List<Map<String, dynamic>>> getKnowledgePointOverview(int bankId) =>
      _db.getKnowledgePointOverview(bankId);

  // ======================== 题库管理 ========================

  Future<void> _loadBanks() async {
    _banks = await _db.getAllBanks();
    // v1.30 分组随题库一起刷新：题库页分区、导入完成后的分组弹窗都吃这份映射，
    // 分开加载会出现「题库已经到、分组还是旧的」的半拍状态。
    _groups = await _db.getAllGroups();
    _bankGroupIds = await _db.getBankGroupMap();
    notifyListeners();
  }

  // ======================== 题库分组（v1.30）========================

  /// 新建分组；重名直接拒绝（返回 null），由调用方提示
  Future<int?> createGroup(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    if (_groups.any((g) => g.name == trimmed)) return null;
    final id = await _db.insertGroup(BankGroup(
      name: trimmed,
      createdAt: DateTime.now().toIso8601String(),
    ));
    await _loadBanks();
    return id;
  }

  Future<bool> renameGroup(int groupId, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    if (_groups.any((g) => g.name == trimmed && g.id != groupId)) return false;
    await _db.renameGroup(groupId, trimmed);
    await _loadBanks();
    return true;
  }

  /// 删分组 = 只删标签，组内题库回到未分组（题目与记录不动）
  Future<void> deleteGroup(int groupId) async {
    await _db.deleteGroup(groupId);
    if (_groupFilter == groupId) _groupFilter = null;
    await _loadBanks();
  }

  Future<void> reorderGroups(List<int> orderedIds) async {
    await _db.reorderGroups(orderedIds);
    await _loadBanks();
  }

  /// 把若干题库放进分组（拖动落点 / 多选批量）
  Future<void> addBanksToGroup(int groupId, List<int> bankIds) async {
    await _db.addBanksToGroup(groupId, bankIds);
    await _loadBanks();
  }

  /// F3b：更新题库学科标签，驱动 AI 讲解使用对应学科口吻。
  Future<void> updateBankSubject(int bankId, String? subject) async {
    await _db.updateBankSubject(bankId, subject);
    await _loadBanks();
  }

  /// 把题库移出分组（拖到「未分组」）
  Future<void> removeBanksFromGroup(int groupId, List<int> bankIds) async {
    await _db.removeBanksFromGroup(groupId, bankIds);
    await _loadBanks();
  }

  /// 整体替换某题库的分组归属（编辑弹窗保存）
  Future<void> setBankGroups(int bankId, List<int> groupIds) async {
    await _db.setBankGroups(bankId, groupIds);
    await _loadBanks();
  }

  /// 把某个题库所有分组清空（拖到未分组时用）
  Future<void> moveBankToUngrouped(int bankId) async {
    await _db.setBankGroups(bankId, const []);
    await _loadBanks();
  }

  // ======================== 题目预览 / 编辑（v1.30）========================

  /// 某题库的全部题目（按题库原顺序 = 入库顺序，配图已挂载）
  Future<List<Question>> getBankQuestions(int bankId) async =>
      _withImages(await _db.getQuestionsByBankOrdered(bankId));

  /// 某题库内所有非空章节名（按首次出现顺序）。F5 章节功能。
  Future<List<String>> getBankChapters(int bankId) =>
      _db.getBankChapters(bankId);

  /// 循序渐进模式：按原顺序取某一区间（题号 1 起闭区间）
  Future<List<Question>> getBankQuestionsInRange(
          int bankId, int from, int to) async =>
      _withImages(await _db.getQuestionsByBankOrdered(bankId,
          offset: (from - 1).clamp(0, 1 << 30),
          limit: (to - from + 1).clamp(0, 1 << 30)));

  /// 单题在题库里的序号（1 起），用于「上次刷到第几题 / 断点续刷」
  Future<int> getQuestionOrdinal(int bankId, int questionId) =>
      _db.getQuestionOrdinal(bankId, questionId);

  /// 编辑任意一题（题库页预览/编辑）。
  /// 配图口径与 [updateCurrentQuestion] 一致：删掉的图会把 `{{img:N}}`
  /// 占位符从题干/选项/解析里一并清掉。
  Future<void> saveQuestionEdits(
    Question original, {
    required String title,
    required String answer,
    required String? type,
    String? analysis,
    List<QuestionImage>? images,
    bool resetRecords = false,
  }) async {
    if (original.id == null) return;
    final keep = images ?? original.images;
    final deletedSlots = original.images.map((i) => i.position).toSet()
      ..removeAll(keep.map((i) => i.position).toSet());
    final cleaned = deletedSlots.isEmpty
        ? (
            title: title,
            options: original.options,
            analysis: analysis,
            material: original.material,
          )
        : stripDeletedImageSlots(
            title: title,
            options: original.options,
            analysis: analysis,
            material: original.material,
            deletedSlots: deletedSlots,
          );
    final nextType = type ?? original.questionType;
    await _db.updateQuestion(
        original.id!, cleaned.title, answer, nextType,
        options: cleaned.options, analysis: cleaned.analysis);
    await _db.replaceQuestionImages(original.id!, keep);
    if (resetRecords) {
      await _db.resetQuestionRecords(original.id!);
      await clearActiveSessionStateForQuestion(original.id!);
    }
    final updatedQuestion = Question(
      id: original.id,
      bankId: original.bankId,
      title: cleaned.title,
      options: cleaned.options,
      correctAnswer: answer,
      analysis: cleaned.analysis,
      questionType: nextType,
      source: original.source,
      knowledgePoint: original.knowledgePoint,
      chapter: original.chapter,
      material: original.material,
      groupKey: original.groupKey,
      groupOrder: original.groupOrder,
      occlusionJson: original.occlusionJson,
      createdAt: original.createdAt,
      images: keep,
    );
    for (var i = 0; i < _quizQuestions.length; i++) {
      if (_quizQuestions[i].id == updatedQuestion.id) {
        _quizQuestions[i] = updatedQuestion;
      }
    }
    _quizService.replaceQuestionById(updatedQuestion);
    _optionShuffleCache.clear();
    notifyListeners();
    if (resetRecords) await bumpStatsRevision();
  }

  /// 删除单题（连同作答记录/复习卡/配图），题库题数同步减一
  Future<void> deleteQuestionById(int questionId) async {
    _syncActiveQuizRemoval((q) => q.id == questionId);
    await _db.deleteQuestion(questionId);
    await _loadBanks();
    await bumpStatsRevision();
  }

  /// 重置单题作答记录（编辑对话框「同时重置该题记录」）
  Future<void> resetQuestionRecords(int questionId) async {
    await _db.resetQuestionRecords(questionId);
    await bumpStatsRevision();
  }

  Future<void> importFiles(List<String> filePaths) async {
    _importProgress = 0;
    _importStatus = _useAiImport ? 'AI 解析准备中...' : '准备导入...';
    notifyListeners();

    final files = filePaths
        .where((p) =>
            p.toLowerCase().endsWith('.docx') ||
            p.toLowerCase().endsWith('.doc'))
        .map((p) => File(p))
        .toList();

    if (files.isEmpty) {
      _importStatus = '未找到有效的DOC/DOCX文件';
      notifyListeners();
      return;
    }

    // 检查 AI 模式是否需要设置
    if (_useAiImport && !_settings.isConfigured) {
      _importStatus = '请先在设置中配置 API Key 再使用 AI 整理';
      notifyListeners();
      return;
    }

    int totalQuestions = 0;
    int processedFiles = 0;
    int failedChunksTotal = 0;

    for (final file in files) {
      final fileName = file.path.split('/').last.split('\\').last;
      final bankName = fileName.replaceAll(
          RegExp(r'\.(docx|doc)$', caseSensitive: false), '');
      final now = DateTime.now().toIso8601String();
      final bankId = await _db.insertBank(QuestionBank(
        name: bankName,
        fileSource: file.path,
        createdAt: now,
      ));

      List<Question> questions;

      if (_useAiImport && _aiService != null) {
        // ===== AI 整理模式 =====
        _importStatus = '正在提取文本: $fileName';
        notifyListeners();

        final extracted = await DocParserService.extractDocument(file.path);
        final rawText = extracted.rawText;
        if (rawText.isEmpty) {
          // 空文本：清理刚建的空题库，避免残留 0 题题库
          await _db.deleteBank(bankId);
          processedFiles++;
          continue;
        }

        _importStatus = 'AI 正在解析题目: $fileName';
        notifyListeners();

        final result = await _aiService!.parseQuestionsFromRawText(
          rawText,
          bankId,
          (done, total) {
            _importStatus = 'AI 解析中 (${done.floor()}/$total 块): $fileName';
            notifyListeners();
          },
        );
        final materialized = materializeQuestionImages(
          questions: result.questions,
          pool: extracted.imagePool,
        );
        questions = materialized.questions;
        failedChunksTotal += result.failedChunks;
      } else {
        // ===== 正则解析模式（原有逻辑）=====
        _importStatus = '正在解析: $fileName';
        notifyListeners();
        questions =
            await DocParserService.parseFileInIsolate(file.path, bankId);
      }

      if (questions.isNotEmpty) {
        await _db.insertQuestions(questions);
        totalQuestions += questions.length;
        await _db.updateBankQuestionCount(bankId, questions.length);
      } else {
        // AI 解析失败/无可解析题目：清理空题库
        await _db.deleteBank(bankId);
      }

      processedFiles++;
      _importProgress = processedFiles / files.length;
      notifyListeners();
    }

    final mode = _useAiImport ? '（AI 整理）' : '';
    _importStatus = '导入完成$mode！共 $totalQuestions 道题目，${files.length} 个题库'
        '${failedChunksTotal > 0 ? '；其中 $failedChunksTotal 个分块解析失败（已跳过）' : ''}';
    await _loadBanks();
    notifyListeners();
  }

  /// JSON 题库导入（v1.0.2：分组建库，无需预览）
  /// 返回 (题库数, 题目数, 错误信息, 改名组数)——错误随返回值传递；
  /// v1.0.2 七项改进：同名题库自动加后缀，杜绝重复题库
  Future<(int, int, String?, int)> importJsonFiles(
      List<String> filePaths) async {
    var banks = 0;
    var questions = 0;
    var renamed = 0;
    String? firstError;
    final existingNames = (await _db.getAllBanks()).map((b) => b.name).toSet();
    for (final p in filePaths) {
      final (b, q, err, r) =
          await BankFileService.importJsonFile(p, existingNames: existingNames);
      banks += b;
      questions += q;
      renamed += r;
      firstError ??= err;
    }
    await _loadBanks();
    notifyListeners();
    return (banks, questions, firstError, renamed);
  }

  // ======================== v1.27 后台导入（离开导入页不中断） ========================

  static String _fileName(String path) => path.split('/').last.split('\\').last;

  /// 后台导入：立即返回，任务在应用层继续运行（可离开导入页）。
  /// [jsonFiles] JSON 题库直接入库（按文件推进进度）；
  /// [aiFiles] DOC/DOCX/PDF 走 AI 解析（按分块推进进度），解析完成后待预览确认。
  /// 两者混选时先 JSON 后 AI，总进度按阶段拼接。
  Future<void> startBackgroundImport({
    List<String> jsonFiles = const [],
    List<String> aiFiles = const [],
    PdfImportMode? pdfMode,
  }) async {
    if (_importTaskActive) return;
    if (jsonFiles.isEmpty && aiFiles.isEmpty) return;
    _importTaskActive = true;
    _importCancelRequested = false; // 新一次导入：清除上一轮残留的取消请求
    _importProgress = 0;
    _importStatus = '准备导入...';
    _bgProgressBase = 0;
    _bgProgressSpan = 1;
    notifyListeners();

    final hasAi = aiFiles.isNotEmpty;
    final jsonSpan = hasAi ? 0.3 : 1.0; // 混选时 JSON 占 0~0.3，AI 解析占 0.3~1
    var jsonBanks = 0;
    var jsonQuestions = 0;
    var jsonRenamed = 0;
    String? jsonError;

    try {
      // 阶段一：JSON 题库（按文件数推进，精确）
      if (jsonFiles.isNotEmpty) {
        final existingNames =
            (await _db.getAllBanks()).map((b) => b.name).toSet();
        for (var i = 0; i < jsonFiles.length; i++) {
          if (_importCancelRequested) {
            _importStatus = '已取消导入';
            break;
          }
          _importStatus =
              '正在导入题库 (${i + 1}/${jsonFiles.length})：${_fileName(jsonFiles[i])}';
          notifyListeners();
          final (b, q, err, r) = await BankFileService.importJsonFile(
              jsonFiles[i],
              existingNames: existingNames);
          jsonBanks += b;
          jsonQuestions += q;
          jsonRenamed += r;
          jsonError ??= err;
          _importProgress = jsonSpan * (i + 1) / jsonFiles.length;
          notifyListeners();
        }
        await _loadBanks();
      }

      // 阶段二：DOC/DOCX/PDF AI 解析（按分块推进；解析完待预览确认）
      if (hasAi) {
        _bgProgressBase = jsonSpan;
        _bgProgressSpan = 1 - jsonSpan;
        if (aiFiles.length > 1) {
          _importStatus =
              '已选 ${aiFiles.length} 个文档，本次仅解析第一个：${_fileName(aiFiles.first)}';
          notifyListeners();
        }
        await parseForPreview(aiFiles, pdfMode: pdfMode);
      }
    } catch (e) {
      _importStatus = '导入异常：$e';
    }

    // 汇总结果（完成提示由主壳在主页弹出）
    final ImportTaskResult result;
    if (hasAi) {
      if (_previewQuestions.isNotEmpty) {
        result = ImportTaskResult(
          kind: ImportTaskKind.docxParse,
          success: true,
          message: 'AI 解析完成，共 ${_previewQuestions.length} 道题目，'
              '请预览确认后入库'
              '${jsonBanks > 0 ? '\n（JSON 题库已入库：$jsonBanks 个 / $jsonQuestions 道）' : ''}',
          questionCount: _previewQuestions.length,
        );
      } else {
        // _importStatus 本身可能已带「解析失败：」前缀（预览解析那条路会加），
        // 这里再拼一次会出现「解析失败：解析失败：…」。
        final failDetail = _importStatus.startsWith('解析失败：')
            ? _importStatus.substring('解析失败：'.length)
            : _importStatus;
        result = ImportTaskResult(
          kind: ImportTaskKind.docxParse,
          success: false,
          message: (jsonBanks > 0
                  ? 'JSON 题库已入库（$jsonBanks 个 / $jsonQuestions 道），'
                      '但文档解析失败：'
                  : '解析失败：') +
              failDetail,
          questionCount: 0,
        );
      }
    } else if (jsonBanks > 0 || jsonQuestions > 0) {
      result = ImportTaskResult(
        kind: ImportTaskKind.json,
        success: true,
        message: 'JSON 导入完成：$jsonBanks 个题库，$jsonQuestions 道题'
            '${jsonRenamed > 0 ? '（$jsonRenamed 个同名题库已自动改名）' : ''}'
            '${jsonError != null ? '\n部分文件：$jsonError' : ''}',
        questionCount: jsonQuestions,
      );
    } else {
      result = ImportTaskResult(
        kind: ImportTaskKind.json,
        success: false,
        message: jsonError ?? _importStatus,
        questionCount: 0,
      );
    }

    _importTaskActive = false;
    _importProgress = 1;
    _pendingImportResult = result;
    _bgProgressBase = 0;
    _bgProgressSpan = 1;
    if (jsonFiles.isNotEmpty) {
      await bumpStatsRevision(); // JSON 已入库，同步刷新首页与统计页版本号。
    } else {
      notifyListeners();
    }
  }

  /// 后台导入示例题库（一键入口，完成后弹提示引导刷题）
  Future<void> startBackgroundSampleImport() async {
    if (_importTaskActive) return;
    _importTaskActive = true;
    _importProgress = 0.2;
    _importStatus = '正在导入示例题库...';
    notifyListeners();
    try {
      final count = await importSampleBank();
      _importProgress = 1;
      _pendingImportResult = ImportTaskResult(
        kind: ImportTaskKind.sample,
        success: true,
        message: '示例题库导入完成，共 $count 道题，快去刷题体验吧',
        questionCount: count,
      );
    } catch (e) {
      _pendingImportResult = ImportTaskResult(
        kind: ImportTaskKind.sample,
        success: false,
        message: '示例题库导入失败：$e',
        questionCount: 0,
      );
    }
    _importTaskActive = false;
    await _loadHomeStats();
    notifyListeners();
  }

  /// 模拟长期使用（开发者选项，幂等）
  Future<({String? error, int records, int cards})> simulateLongTermUse({
    int days = 90,
    bool randomWeakKp = false,
    bool dueToday = false,
  }) async {
    final r = await _db.simulateLongTermUse(
        days: days, randomWeakKp: randomWeakKp, dueToday: dueToday);
    _hasSimulatedData = await _db.hasSimulatedData();
    // 生成成功即自动打开「统计包含模拟数据」——否则开发者生成完
    // 在首页/统计看不到任何东西，等于白生成。
    if (r.error == null && r.records > 0) {
      await setIncludeSimulatedStats(true);
    } else {
      await bumpStatsRevision();
    }
    return r;
  }

  /// 清除模拟长期使用产生的全部数据（会话/记录/复习卡/错题条目）
  Future<int> clearSimulatedData() async {
    final n = await _db.clearSimulatedData();
    _hasSimulatedData = await _db.hasSimulatedData();
    await bumpStatsRevision();
    return n;
  }

  /// 删除题库（同时清理答案记录）
  Future<void> deleteBank(int bankId) async {
    _syncActiveQuizRemoval((q) => q.bankId == bankId);
    await _db.deleteBank(bankId);
    _selectedBankIds.remove(bankId);
    await _loadBanks();
    await bumpStatsRevision();
  }

  void toggleBankSelection(int bankId) {
    if (_selectedBankIds.contains(bankId)) {
      _selectedBankIds.remove(bankId);
    } else {
      _selectedBankIds.add(bankId);
    }
    notifyListeners();
  }

  /// 批量设置选中题库（题库管理「全选 / 清空」用）。
  ///
  /// 逐本 [toggleBankSelection] 会触发 N 次 notifyListeners，列表里几十个
  /// 题库时整页连抖 N 帧；这里一次性落盘并只通知一次。
  void setBankSelection(Iterable<int> bankIds) {
    final next = bankIds.toSet();
    if (next.length == _selectedBankIds.length &&
        next.containsAll(_selectedBankIds)) {
      return;
    }
    _selectedBankIds = next;
    notifyListeners();
  }

  /// 书架点选某一本题库：把它设为唯一选中项（首页 CTA / 开始页共用）。
  void selectOnlyBank(int bankId) {
    if (_selectedBankIds.length == 1 && _selectedBankIds.contains(bankId)) {
      return;
    }
    _selectedBankIds = {bankId};
    notifyListeners();
  }

  void setSelectedQuestionCount(int count) {
    _selectedQuestionCount = count;
    notifyListeners();
  }

  // ======================== 刷题逻辑 ========================

  /// 统计当前所选题库下各题型题数（用于发起刷题题型多选筛选）。
  Future<Map<String, int>> getSelectedBanksTypeCounts() async {
    if (_selectedBankIds.isEmpty) return const {};
    return _db.getQuestionTypeCountsByBanks(_selectedBankIds.toList());
  }

  Future<bool> startQuiz({
    bool persistSession = true,
    QuizOrderMode? orderMode,
    Set<String>? questionTypes,
    List<int>? bankIds,
    bool? shuffleOptions,
  }) async {
    final targetBankIds = (bankIds != null && bankIds.isNotEmpty)
        ? bankIds
        : _selectedBankIds.toList();
    if (targetBankIds.isEmpty) return false;

    // v1.0.2 设计审查修复：skipFSRS 复位收口到会话生命周期
    // （startQuiz/abortSession/endSession），不再依赖 QuizScreen.dispose 的
    // context.read 复位（Element 存活时机脆弱）
    _skipFSRS = false;

    final effectiveOrder =
        orderMode ?? (_noShuffle ? QuizOrderMode.original : _quizOrderMode);
    final effectiveShuffle = shuffleOptions ?? _shuffleOptions;
    _optionShuffleCache.clear();
    _optionShuffleSeed =
        effectiveShuffle ? (Random().nextInt(0x7FFFFFFE) + 1) : null;
    await _quizService.startQuiz(
      bankIds: targetBankIds,
      mode: targetBankIds.length > 1 ? 'mixed' : 'single',
      questionCount: _selectedQuestionCount,
      noShuffle: effectiveOrder == QuizOrderMode.original,
      orderMode: effectiveOrder,
      questionTypes: questionTypes,
      persistSession: persistSession,
    );

    _currentSession = _quizService.currentSession;
    _quizQuestions = await _withImages(_quizService.questions);
    _currentQuestionIndex = 0;
    _currentAnalysis = null;
    _lastAnswerRecord = null;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _analysisLoading = false;
    _answerHistory.clear();
    _answerHistory.length = _quizQuestions.length;

    // 代码审查修复：普通刷题开始时清掉上一轮的循序渐进区间，避免它残留到
    // 本场（见 _saveSequentialProgress 的模式判断）
    _sequentialBankId = null;
    _sequentialFrom = null;
    _sequentialTo = null;
    _sequentialOrdinals = null;
    if (_quizQuestions.isEmpty) {
      _clearActiveQuizMemory();
      notifyListeners();
      return false;
    }
    if (persistSession &&
        _currentSession?.id != null &&
        _optionShuffleSeed != null) {
      await _db.setSetting(
        'session_shuffle_seed_${_currentSession!.id}',
        '$_optionShuffleSeed',
      );
    }

    notifyListeners();
    return true;
  }

  void _clearActiveQuizMemory() {
    _currentSession = null;
    _quizQuestions = [];
    _currentQuestionIndex = 0;
    _lastAnswerRecord = null;
    _currentAnalysis = null;
    _analysisLoading = false;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _answerHistory.clear();
    _fsrsBaselineByQid.clear();
    _committedRatingByQid.clear();
    _resumedAnsweredQids.clear();
    _sequentialBankId = null;
    _sequentialFrom = null;
    _sequentialTo = null;
    _sequentialOrdinals = null;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
  }

  // ======================== 循序渐进（v1.30）========================

  static const _sequentialHistoryKey = 'sequential_ranges';

  /// 「上次停在第几题」单独存：区间历史只说明「刷过 1–11」，
  /// 不知道刷到哪；接着继续必须按**停下的位置**，不能按区间终点。
  static const _sequentialProgressKey = 'sequential_progress';

  /// 本次循序渐进的题库与区间（答题页顶部提示「第 x–y 题」用）
  int? _sequentialBankId;
  int? get sequentialBankId => _sequentialBankId;
  int? _sequentialFrom;
  int? get sequentialFrom => _sequentialFrom;
  int? _sequentialTo;
  int? get sequentialTo => _sequentialTo;
  List<int>? _sequentialOrdinals;

  /// 获取某题库的循序渐进全景状态（单条 SQL，供可视化进度地图与分段通关使用）。
  Future<List<SequentialQuestionSlot>> getBankSequentialOverview(
      int bankId) async {
    final rows = await _db.getBankQuestionProgress(bankId);
    final out = <SequentialQuestionSlot>[];
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      final rawLast = r['last_is_correct'];
      out.add(SequentialQuestionSlot(
        id: r['id'] as int,
        ordinal: i + 1,
        title: (r['title'] as String?) ?? '',
        questionType: (r['question_type'] as String?) ?? 'single_choice',
        chapter: r['chapter'] as String?,
        knowledgePoint: r['knowledge_point'] as String?,
        answered: (r['answered_count'] as int?) ?? 0,
        correct: (r['correct_count'] as int?) ?? 0,
        wrong: (r['wrong_count'] as int?) ?? 0,
        lastIsCorrect: rawLast == null ? null : (rawLast as int) == 1,
        isBookmarked: ((r['is_bookmarked'] as int?) ?? 0) == 1,
        isDue: ((r['is_due'] as int?) ?? 0) == 1,
      ));
    }
    return out;
  }

  /// 按题库原顺序刷指定题号区间（1 起闭区间）。
  /// [filter] 支持 `'all'`（全部）/ `'unanswered'`（仅未做）/ `'wrong'`（仅错题或到期）。
  /// [persistSession] 为 false 时用于顺序背题模式（不落幽灵会话）。
  /// 会话 mode 记 'sequential'，历史列表可区分于定向爆破。
  Future<void> startSequentialQuiz({
    required int bankId,
    required int from,
    required int to,
    String filter = 'all',
    bool persistSession = true,
  }) async {
    if (to < from) return;
    var qs = await getBankQuestionsInRange(bankId, from, to);
    List<int>? ordinals;
    if (qs.isNotEmpty) {
      if (filter != 'all') {
        final overview = await getBankSequentialOverview(bankId);
        final byId = {for (final s in overview) s.id: s};
        final filtered = <Question>[];
        final filteredOrdinals = <int>[];
        for (var i = 0; i < qs.length; i++) {
          final q = qs[i];
          final slot = q.id == null ? null : byId[q.id];
          final keep = switch (filter) {
            'unanswered' => slot == null || !slot.isAnswered,
            'wrong' => slot != null && slot.isNeedFix,
            _ => true,
          };
          if (keep) {
            filtered.add(q);
            filteredOrdinals.add(slot?.ordinal ?? (from + i));
          }
        }
        qs = filtered;
        ordinals = filteredOrdinals;
      } else {
        ordinals = [for (var i = 0; i < qs.length; i++) from + i];
      }
    }
    if (qs.isEmpty) {
      _quizService.reset();
      _currentSession = null;
      _quizQuestions = [];
      _currentQuestionIndex = 0;
      _lastAnswerRecord = null;
      _currentAnalysis = null;
      _clearQuestionContext();
      clearSubjectiveGrades();
      _answerHistory.clear();
      _sequentialBankId = null;
      _sequentialFrom = null;
      _sequentialTo = null;
      _sequentialOrdinals = null;
      notifyListeners();
      return;
    }
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    _skipFSRS = false;

    final ordinalById = <int, int>{
      for (var i = 0; i < qs.length; i++)
        if (qs[i].id != null) qs[i].id!: ordinals![i],
    };

    await _quizService.startQuiz(
      bankIds: [bankId],
      mode: 'sequential',
      questionCount: qs.length,
      noShuffle: true,
      persistSession: persistSession,
      // 顺序取题已由 getBankQuestionsInRange 完成，直接灌入避免二次查询
      presetQuestions: qs,
    );

    // 与 QuizService.clusterCompoundQuestions 重排后的真实题序保持绝对一致
    _currentSession = _quizService.currentSession;
    _quizQuestions = List<Question>.of(_quizService.questions);
    _currentQuestionIndex = 0;
    _currentAnalysis = null;
    _lastAnswerRecord = null;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _analysisLoading = false;
    _answerHistory.clear();
    _answerHistory.length = _quizQuestions.length;

    _sequentialBankId = bankId;
    _sequentialFrom = from;
    _sequentialTo = to;
    _sequentialOrdinals = [
      for (var i = 0; i < _quizQuestions.length; i++)
        (_quizQuestions[i].id != null
                ? ordinalById[_quizQuestions[i].id!]
                : null) ??
            (i < ordinals!.length ? ordinals[i] : from + i),
    ];
    _saveSequentialProgress();
    await _recordSequentialRange(bankId, from, to);
    notifyListeners();
  }

  /// 某题库的区间历史（新 → 旧）
  Future<List<SequentialRange>> getSequentialHistory(int bankId) async {
    final raw = await _db.getSetting(_sequentialHistoryKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List;
      final out = <SequentialRange>[];
      for (final e in list) {
        if (e is! Map) continue;
        if (e['bankId'] != bankId) continue;
        final f = e['from'] as int?;
        final t = e['to'] as int?;
        if (f == null || t == null) continue;
        out.add(SequentialRange(
          f,
          t,
          DateTime.tryParse(e['at'] as String? ?? '') ??
              DateTime.fromMillisecondsSinceEpoch(0),
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 最常刷的区间（按出现次数 Top N，同次数取更近的）
  Future<List<(SequentialRange range, int count)>> getFrequentRanges(
    int bankId, {
    int top = 3,
  }) async {
    final history = await getSequentialHistory(bankId);
    final counts = <String, (SequentialRange, int)>{};
    for (final r in history) {
      final key = '${r.from}-${r.to}';
      final prev = counts[key];
      // history 新→旧，先到的是更新的那次
      counts[key] = prev == null ? (r, 1) : (prev.$1, prev.$2 + 1);
    }
    final list = counts.values.toList()
      ..sort((a, b) {
        final byCount = b.$2.compareTo(a.$2);
        return byCount != 0 ? byCount : b.$1.at.compareTo(a.$1.at);
      });
    return list.take(top).toList();
  }

  /// 上次停在第几题（题号，1 起）；无记录返回 null。
  /// 优先用按题库隔离的「停下的位置」，兼容旧版单题库结构，没有才回落到上次区间的起点。
  Future<int?> getSequentialResumePoint(int bankId) async {
    final raw = await _db.getSetting(_sequentialProgressKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final m = jsonDecode(raw);
        if (m is Map) {
          final banks = m['banks'];
          if (banks is Map) {
            final entry = banks['$bankId'];
            if (entry is Map && entry['ordinal'] is int) {
              return entry['ordinal'] as int;
            }
          } else if (m['bankId'] == bankId && m['ordinal'] is int) {
            return m['ordinal'] as int;
          }
        }
      } catch (_) {
        // 数据坏了就当没有，别让「继续」按钮挡住刷题
      }
    }
    final history = await getSequentialHistory(bankId);
    if (history.isEmpty) return null;
    return history.first.from;
  }

  /// 记录当前进度（仅循序渐进会话），按 bankId 独立保存，避免切换题库覆盖旧进度。
  void _saveSequentialProgress() {
    if (_currentSession?.mode != 'sequential') return;
    final bankId = _sequentialBankId;
    final from = _sequentialFrom;
    if (bankId == null || from == null) return;
    final ordinal = (_sequentialOrdinals != null &&
            _currentQuestionIndex >= 0 &&
            _currentQuestionIndex < _sequentialOrdinals!.length)
        ? _sequentialOrdinals![_currentQuestionIndex]
        : (from + _currentQuestionIndex);
    final to = _sequentialTo ?? ordinal;
    final clamped = ordinal > to ? to : ordinal;
    final nowIso = DateTime.now().toIso8601String();
    _seqProgressChain = _seqProgressChain.catchError((_) {}).then((_) async {
      try {
        final existingRaw = await _db.getSetting(_sequentialProgressKey);
        final banks = <String, dynamic>{};
        if (existingRaw != null && existingRaw.isNotEmpty) {
          final decoded = jsonDecode(existingRaw);
          if (decoded is Map) {
            if (decoded['banks'] is Map) {
              banks.addAll(Map<String, dynamic>.from(decoded['banks'] as Map));
            } else if (decoded['bankId'] is int && decoded['ordinal'] is int) {
              banks['${decoded['bankId']}'] = {
                'ordinal': decoded['ordinal'],
                'at': decoded['at'] ?? nowIso,
              };
            }
          }
        }
        banks['$bankId'] = {'ordinal': clamped, 'at': nowIso};
        await _db.setSetting(
          _sequentialProgressKey,
          jsonEncode({'banks': banks}),
        );
      } catch (_) {}
    });
  }

  Future<void> _recordSequentialRange(int bankId, int from, int to) async {
    final raw = await _db.getSetting(_sequentialHistoryKey);
    var list = <dynamic>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) list = List.of(decoded);
      } catch (_) {
        list = [];
      }
    }
    list.insert(0, {
      'bankId': bankId,
      'from': from,
      'to': to,
      'at': DateTime.now().toIso8601String(),
    });
    // 只留最近 200 条：最常区间统计够用，又不会让设置表无限长
    if (list.length > 200) list = list.sublist(0, 200);
    await _db.setSetting(_sequentialHistoryKey, jsonEncode(list));
  }

  /// 提交当前题答案
  ///
  /// [isCorrectOverride] 与 [fsrsRatingOverride] 供主观题采分点自评（1..4 档）直通 FSRS，
  /// 零等待完成评分并按真实记忆掌握度安排下次复习。
  Future<void> submitAnswer(
    String userAnswer, {
    bool? isCorrectOverride,
    int? fsrsRatingOverride,
  }) async {
    final question = _quizService.currentQuestion;
    if (question == null) return;

    // v1.0.2 设计审查修复（async gap 竞态）：await DB 写入期间用户可能切题，
    // 必须用提交时刻的题号/题目 id 写历史槽位与统计，否则记录会写入错误槽
    final submitIndex = _currentQuestionIndex;
    final submitQid = question.id!;
    final reactionMs = _quizService.answerReactionMs;

    // v1.0.2 完善：该题已有作答记录（返回上一题重新作答或主观题改判档位）→ 走更新路径，
    // 不新增记录、不污染刷题量统计；若重复点击当前已定档位，直接幂等返回不做任何写库/叠加。
    final hasPrev = submitIndex < _answerHistory.length &&
        _answerHistory[submitIndex] != null;
    if (hasPrev &&
        fsrsRatingOverride != null &&
        _committedRatingByQid[submitQid] == fsrsRatingOverride &&
        _answerHistory[submitIndex]!.userAnswer == userAnswer) {
      return;
    }
    final willExplicitFsrs = !_skipFSRS;
    final AnswerRecord record;
    if (hasPrev) {
      // 重答统一跳过 QuizService/rejudgeAnswerRecord 内置 FSRS 调度，
      // 防止客观题重答绕过 _fsrsBaselineByQid 滚雪球，也避免 _skipFSRS 时逻辑反转。
      record = await _quizService.resubmitAnswer(
        userAnswer,
        isCorrectOverride: isCorrectOverride,
        skipFsrs: true,
      );
    } else {
      record = await _quizService.submitAnswer(
        userAnswer,
        isCorrectOverride: isCorrectOverride,
      );
    }
    _currentSession = _quizService.currentSession;

    // 存储答题历史（按提交时刻的槽位）；仅当未切题时刷新 _lastAnswerRecord
    _skippedIndices.remove(submitIndex);
    if (submitIndex < _answerHistory.length) {
      _answerHistory[submitIndex] = record;
    }
    if (_currentQuestionIndex == submitIndex) {
      _lastAnswerRecord = record;
    }

    // 加载单题统计（按提交时刻的题目；切题后由 _restoreAnswerState 覆盖）
    final stats = await _quizService.getQuestionStats(submitQid);
    if (_currentQuestionIndex == submitIndex) {
      _currentQuestionStats = stats;
    }

    // 不再自动加载解析，由用户手动触发（仅当前题未变时才复位展示状态）
    if (_currentQuestionIndex == submitIndex) {
      _currentAnalysis = null;
      _analysisLoading = false;
    }

    // 记录本次提交的 FSRS 档位，并从「本题本轮首次作答前的基线卡」重算 FSRS，
    // 保证反复切换/改判档位绝对幂等，绝不把 stability/reps 叠加滚动。
    final effectiveRating = fsrsRatingOverride ??
        FSRSService.inferRating(record.isCorrect, reactionMs);
    _committedRatingByQid[submitQid] = effectiveRating;
    final mmCtx = _multimodalByQid[submitQid];
    if (mmCtx != null) {
      _pendingMultimodalByQid.remove(submitQid);
      _multimodalByQid[submitQid] = mmCtx.copyWith(
        committedRating: effectiveRating,
        committedIsCorrect: record.isCorrect,
        answerRecordId: record.id,
      );
    }
    if (willExplicitFsrs) {
      try {
        await _updateFSRSIfNeeded(
          submitQid,
          record: record,
          reactionMs: reactionMs,
          ratingOverride: effectiveRating,
        );
      } catch (e) {
        DebugLogService.instance.log('FSRS', '更新 FSRS 失败: $e');
      }
    }
    // v1.0.2 FSRS 可见化：提交后重读复习卡（间隔已更新），题号不变才回显
    if (_currentQuestionIndex == submitIndex) {
      _currentFsrsCard = await _db.getFSRSCard(submitQid);
    }

    notifyListeners();
  }

  // ── 主观题后台异步 AI 精批 + 本轮 FSRS 幂等改判基线 ──
  final Map<int, SubjectiveAiGradeState> _subjectiveGrades = {};
  final Map<int, StreamSubscription<String>> _subjectiveGradeSubs = {};
  final Map<int, int> _subjectiveGradeGen = {};
  final Map<int, FSRSCardState?> _fsrsBaselineByQid = {};
  final Map<int, int> _committedRatingByQid = {};
  final Set<int> _resumedAnsweredQids = {};

  /// 按当前会话作答记录从后往前扫描末尾连续答对数（跳开尚未作答的空槽），
  /// 保证回翻改判既不抹零有效连击、也不复活已断连击。
  int get currentTrailingCorrectStreak {
    var streak = 0;
    for (var i = _answerHistory.length - 1; i >= 0; i--) {
      final r = _answerHistory[i];
      if (r == null) continue;
      if (r.isCorrect) {
        streak++;
      } else {
        break;
      }
    }
    return streak;
  }

  SubjectiveAiGradeState? subjectiveGradeFor(int? questionId) =>
      questionId == null ? null : _subjectiveGrades[questionId];

  /// 本轮会话中该题已提交的 FSRS 档位（1..4），用于禁用重复点击与高亮已选档位。
  int? committedRatingFor(int? questionId) =>
      questionId == null ? null : _committedRatingByQid[questionId];

  int get pendingSubjectiveGradeCount =>
      _subjectiveGrades.values.where((s) => s.loading).length;

  /// 对主观题发起流式 AI 精批（切到下一题后仍可在后台跑完，不阻塞刷题节奏）。
  /// 命中同题+同作答的会话缓存直接返回，不重复消耗 Token。
  void startSubjectiveAiGrade({
    required Question question,
    required String userAnswer,
    bool force = false,
  }) {
    final qid = question.id;
    final cleanAnswer = userAnswer.trim();
    if (qid == null || cleanAnswer.isEmpty) return;
    if (_aiService == null || !_settings.isConfigured) {
      _subjectiveGrades[qid] = SubjectiveAiGradeState(
        userAnswer: cleanAnswer,
        loading: false,
        rawText: '',
        error: '请先在「设置 → AI 接口」配置 API Key 后再使用 AI 精批。',
      );
      notifyListeners();
      return;
    }

    final existing = _subjectiveGrades[qid];
    if (!force &&
        existing != null &&
        existing.userAnswer == cleanAnswer &&
        (existing.loading || existing.rawText.isNotEmpty)) {
      return;
    }

    _subjectiveGradeSubs[qid]?.cancel();
    final gen = (_subjectiveGradeGen[qid] ?? 0) + 1;
    _subjectiveGradeGen[qid] = gen;
    _subjectiveGrades[qid] = SubjectiveAiGradeState(
      userAnswer: cleanAnswer,
      loading: true,
      rawText: '',
    );
    notifyListeners();

    String? subject;
    for (final b in _banks) {
      if (b.id == question.bankId) {
        subject = b.subject;
        break;
      }
    }

    var lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
    final sub = _aiService!
        .streamSubjectiveGrade(
          question: question,
          userAnswer: cleanAnswer,
          bankSubject: subject,
        )
        .listen(
      (acc) {
        if (_disposed || _subjectiveGradeGen[qid] != gen) return;
        final prevHeader = _subjectiveGrades[qid]?.header;
        final header = SubjectiveGrader.parseAiGradeHeader(acc);
        _subjectiveGrades[qid] = SubjectiveAiGradeState(
          userAnswer: cleanAnswer,
          loading: true,
          rawText: acc,
          header: header,
        );
        final now = DateTime.now();
        final justGotHeader = prevHeader == null && header != null;
        if (justGotHeader || now.difference(lastNotify).inMilliseconds >= 60) {
          lastNotify = now;
          notifyListeners();
        }
      },
      onError: (Object e) {
        if (_disposed || _subjectiveGradeGen[qid] != gen) return;
        _subjectiveGrades[qid] = SubjectiveAiGradeState(
          userAnswer: cleanAnswer,
          loading: false,
          rawText: _subjectiveGrades[qid]?.rawText ?? '',
          header: _subjectiveGrades[qid]?.header,
          error: 'AI 精批失败：$e',
        );
        _subjectiveGradeSubs.remove(qid);
        notifyListeners();
      },
      onDone: () {
        if (_disposed || _subjectiveGradeGen[qid] != gen) return;
        final cur = _subjectiveGrades[qid];
        if (cur != null) {
          final header =
              cur.header ?? SubjectiveGrader.parseAiGradeHeader(cur.rawText);
          _subjectiveGrades[qid] = SubjectiveAiGradeState(
            userAnswer: cleanAnswer,
            loading: false,
            rawText: cur.rawText,
            header: header,
            error: cur.rawText.isEmpty ? 'AI 未返回内容，请重试' : null,
          );
        }
        _subjectiveGradeSubs.remove(qid);
        notifyListeners();
      },
    );
    _subjectiveGradeSubs[qid] = sub;
  }

  // 本轮主动跳过的题号（不计入 FSRS 复习曲线、错题本与正确率分母）
  final Set<int> _skippedIndices = {};
  int get skippedQuestionCount => _skippedIndices.length;
  bool isQuestionSkipped(int index) => _skippedIndices.contains(index);

  /// 标记当前题为「跳过」（不产生作答记录、不进入错题本、不更新 FSRS 曲线）。
  void markCurrentQuestionSkipped() {
    final idx = _currentQuestionIndex;
    if (idx < 0 || idx >= _quizQuestions.length) return;
    if (idx < _answerHistory.length && _answerHistory[idx] != null) return;
    final qid = _quizQuestions[idx].id;
    if (qid != null) {
      _pendingMultimodalByQid.remove(qid);
      _multimodalByQid.remove(qid);
    }
    _skippedIndices.add(idx);
    notifyListeners();
  }

  // 本轮多模态作答上下文与结算统一判分队列
  final Map<int, PendingMultimodalSubmission> _pendingMultimodalByQid = {};
  final Map<int, MultimodalAnswerContext> _multimodalByQid = {};
  final Set<int> _overridingMultimodalQids = {};
  bool _deferredGradingActive = false;
  int _deferredGradingDone = 0;
  int _deferredGradingTotal = 0;
  int _deferredGradingGen = 0;
  QuizSession? _activeSummarySession;

  bool isOverridingMultimodal(int questionId) =>
      _overridingMultimodalQids.contains(questionId);

  MultimodalAnswerContext? multimodalContextFor(int? questionId) =>
      questionId == null ? null : _multimodalByQid[questionId];

  List<MultimodalAnswerContext> get multimodalSessionContexts =>
      _multimodalByQid.values.toList(growable: false);

  int get pendingDeferredMultimodalCount => _pendingMultimodalByQid.length;
  bool get deferredGradingActive => _deferredGradingActive;
  int get deferredGradingDone => _deferredGradingDone;
  int get deferredGradingTotal => _deferredGradingTotal;

  String? _subjectForQuestion(Question question) {
    for (final b in _banks) {
      if (b.id == question.bankId) return b.subject;
    }
    return null;
  }

  /// 暂存多模态作答图（结算统一判分模式）：不阻断刷题节奏，结束会话后在小结页批量判分。
  void queueDeferredMultimodalSubmission({
    required int questionIndex,
    required Question question,
    required Uint8List imageBytes,
    required String imagePath,
    String typedAnswer = '',
  }) {
    final qid = question.id;
    if (qid == null) return;
    _skippedIndices.remove(questionIndex);
    _pendingMultimodalByQid[qid] = PendingMultimodalSubmission(
      questionIndex: questionIndex,
      question: question,
      imagePath: imagePath,
      imageBytes: imageBytes,
      typedAnswer: typedAnswer.trim(),
    );
    _multimodalByQid[qid] = MultimodalAnswerContext(
      questionId: qid,
      question: question,
      imagePath: imagePath,
      typedAnswer: typedAnswer.trim(),
      isDeferred: true,
      loading: false,
      stage: '已暂存，结算统一判分',
    );
    notifyListeners();
  }

  /// 取消某题的暂存多模态作答。
  void removeDeferredMultimodalSubmission(int questionId) {
    _pendingMultimodalByQid.remove(questionId);
    _multimodalByQid.remove(questionId);
    notifyListeners();
  }

  /// 即时多模态判分：按设置走「独立视觉转写 → 主模型判分」或「主模型直判」。
  Future<void> runInstantMultimodalGrade({
    required Question question,
    required Uint8List imageBytes,
    required String imagePath,
    String typedAnswer = '',
    int? questionIndex,
  }) async {
    final qid = question.id;
    if (qid == null) return;
    _skippedIndices.remove(questionIndex ?? _currentQuestionIndex);
    if (_aiService == null || !_settings.isVisionConfigured) {
      final err = _settings.useIndependentVisionModel
          ? '请先在「设置 → AI 接口」配置视觉模型 API Key 与模型名。'
          : '请先在「设置 → AI 接口」配置 API Key 后再使用多模态判分。';
      _multimodalByQid[qid] = MultimodalAnswerContext(
        questionId: qid,
        question: question,
        imagePath: imagePath,
        typedAnswer: typedAnswer.trim(),
        loading: false,
        error: err,
      );
      _subjectiveGrades[qid] = SubjectiveAiGradeState(
        userAnswer: typedAnswer.trim().isEmpty ? '[多模态作答]' : typedAnswer.trim(),
        loading: false,
        rawText: '',
        error: err,
      );
      notifyListeners();
      return;
    }

    final gen = (_subjectiveGradeGen[qid] ?? 0) + 1;
    _subjectiveGradeGen[qid] = gen;
    _multimodalByQid[qid] = MultimodalAnswerContext(
      questionId: qid,
      question: question,
      imagePath: imagePath,
      typedAnswer: typedAnswer.trim(),
      loading: true,
      stage: _settings.useIndependentVisionModel ? '视觉模型识图中…' : '多模态判分中…',
    );
    _subjectiveGrades[qid] = SubjectiveAiGradeState(
      userAnswer: typedAnswer.trim().isEmpty ? '[多模态作答]' : typedAnswer.trim(),
      loading: true,
      rawText: '',
    );
    notifyListeners();

    final res = await _aiService!.gradeMultimodalAnswer(
      question: question,
      imageBytes: imageBytes,
      typedAnswer: typedAnswer,
      bankSubject: _subjectForQuestion(question),
      onStage: (stage) {
        if (_disposed || _subjectiveGradeGen[qid] != gen) return;
        final cur = _multimodalByQid[qid];
        if (cur != null) {
          _multimodalByQid[qid] = cur.copyWith(stage: stage);
          notifyListeners();
        }
      },
    );
    if (_disposed || _subjectiveGradeGen[qid] != gen) return;

    _multimodalByQid[qid] = MultimodalAnswerContext(
      questionId: qid,
      question: question,
      imagePath: imagePath,
      typedAnswer: typedAnswer.trim(),
      transcription: res.transcription,
      gradeFeedback: res.rawFeedback,
      header: res.header,
      isDeferred: false,
      loading: false,
      stage: res.error == null ? '判分完成' : '',
      error: res.error,
    );
    _subjectiveGrades[qid] = SubjectiveAiGradeState(
      userAnswer: res.transcription.trim().isNotEmpty
          ? res.transcription.trim()
          : (typedAnswer.trim().isEmpty ? '[多模态作答]' : typedAnswer.trim()),
      loading: false,
      rawText: res.rawFeedback,
      header: res.header,
      error: res.error,
    );
    notifyListeners();
  }

  /// 结算页批量执行待判的多模态作答：逐题调用 AI 判分并落库作答记录、错题本、FSRS 与会话统计。
  Future<QuizSession> processDeferredMultimodalGrades(
    QuizSession baseSession, {
    void Function(QuizSession updated)? onProgress,
  }) async {
    if (_pendingMultimodalByQid.isEmpty) return baseSession;
    final items = _pendingMultimodalByQid.values.toList()
      ..sort((a, b) => a.questionIndex.compareTo(b.questionIndex));
    final myGen = ++_deferredGradingGen;
    _activeSummarySession = baseSession;
    _deferredGradingActive = true;
    _deferredGradingDone = 0;
    _deferredGradingTotal = items.length;
    notifyListeners();

    try {
      for (final item in items) {
        if (_disposed || myGen != _deferredGradingGen) break;
        final qid = item.question.id!;
        _pendingMultimodalByQid.remove(qid);

        if (_aiService == null || !_settings.isVisionConfigured) {
          final err = _settings.useIndependentVisionModel
              ? '未配置独立视觉模型，请在结算页手动评分或前往设置配置。'
              : '未配置 AI API Key，请在结算页手动评分或前往设置配置。';
          _multimodalByQid[qid] = MultimodalAnswerContext(
            questionId: qid,
            question: item.question,
            imagePath: item.imagePath,
            typedAnswer: item.typedAnswer,
            isDeferred: true,
            loading: false,
            error: err,
          );
          _deferredGradingDone++;
          notifyListeners();
          continue;
        }

        _multimodalByQid[qid] = MultimodalAnswerContext(
          questionId: qid,
          question: item.question,
          imagePath: item.imagePath,
          typedAnswer: item.typedAnswer,
          isDeferred: true,
          loading: true,
          stage: _settings.useIndependentVisionModel ? '视觉模型识图中…' : '多模态判分中…',
        );
        notifyListeners();

        final res = await _aiService!.gradeMultimodalAnswer(
          question: item.question,
          imageBytes: item.imageBytes,
          typedAnswer: item.typedAnswer,
          bankSubject: _subjectForQuestion(item.question),
          onStage: (stage) {
            if (_disposed || myGen != _deferredGradingGen) return;
            final cur = _multimodalByQid[qid];
            if (cur != null) {
              _multimodalByQid[qid] = cur.copyWith(stage: stage);
              notifyListeners();
            }
          },
        );

        if (_disposed || myGen != _deferredGradingGen) break;

        // 若 AI 判分飞行期间用户已在结算页手动改判或正在改判中，保留用户判分结果，仅补全展示文本。
        final latestCtx = _multimodalByQid[qid];
        if ((latestCtx != null && latestCtx.committedRating != null) ||
            _overridingMultimodalQids.contains(qid)) {
          if (latestCtx != null) {
            _multimodalByQid[qid] = latestCtx.copyWith(
              transcription:
                  res.transcription.isNotEmpty ? res.transcription : null,
              gradeFeedback:
                  res.rawFeedback.isNotEmpty ? res.rawFeedback : null,
              header: res.header,
              loading: false,
              stage: res.error == null ? '判分完成' : '',
              error: res.error,
              clearError: res.error == null,
            );
          }
          _deferredGradingDone++;
          onProgress?.call(_activeSummarySession ?? baseSession);
          notifyListeners();
          continue;
        }

        final ctx = MultimodalAnswerContext(
          questionId: qid,
          question: item.question,
          imagePath: item.imagePath,
          typedAnswer: item.typedAnswer,
          transcription: res.transcription,
          gradeFeedback: res.rawFeedback,
          header: res.header,
          isDeferred: true,
          loading: false,
          stage: res.error == null ? '判分完成' : '',
          error: res.error,
        );

        if (res.header != null && res.error == null) {
          final locked = _overridingMultimodalQids.add(qid);
          final midCtx = _multimodalByQid[qid];
          if (!locked || (midCtx != null && midCtx.committedRating != null)) {
            if (locked) _overridingMultimodalQids.remove(qid);
            if (midCtx != null) {
              _multimodalByQid[qid] = midCtx.copyWith(
                transcription:
                    res.transcription.isNotEmpty ? res.transcription : null,
                gradeFeedback:
                    res.rawFeedback.isNotEmpty ? res.rawFeedback : null,
                header: res.header,
                loading: false,
                stage: '判分完成',
                clearError: true,
              );
            }
            _deferredGradingDone++;
            onProgress?.call(_activeSummarySession ?? baseSession);
            notifyListeners();
            continue;
          }
          try {
            final passed = res.header!.passed;
            final rating = res.header!.suggestedRating;
            final session = _activeSummarySession ?? baseSession;
            // 防止「重新作答 → 暂存多模态判分」在同一会话内插入重复作答记录
            final existing = session.id != null
                ? await _db.getAnswerRecordBySessionQuestion(session.id!, qid)
                : null;
            int recId;
            var correctDelta = 0;
            var wrongDelta = 0;
            if (existing != null && existing.id != null) {
              recId = existing.id!;
              await _db.updateAnswerRecordAnswer(
                recId,
                ctx.displayAnswer,
                passed,
                DateTime.now(),
              );
              if (existing.isCorrect != passed) {
                correctDelta = passed ? 1 : -1;
                wrongDelta = passed ? -1 : 1;
              }
            } else {
              final record = AnswerRecord(
                sessionId: session.id,
                questionId: qid,
                userAnswer: ctx.displayAnswer,
                isCorrect: passed,
                answeredAt: DateTime.now().toIso8601String(),
              );
              recId = await _db.insertAnswerRecord(record);
              correctDelta = passed ? 1 : 0;
              wrongDelta = passed ? 0 : 1;
            }
            if (_disposed || myGen != _deferredGradingGen) break;
            // 注意：error_book 表代表「手动收藏」，不再在自动判分失败时静默写入收藏
            await _applyFsrsRating(qid, rating);
            final curSession = _activeSummarySession ?? session;
            final nextCorrect = (curSession.correctCount + correctDelta)
                .clamp(0, QuizService.maxSessionCount);
            final nextWrong = (curSession.wrongCount + wrongDelta)
                .clamp(0, QuizService.maxSessionCount);
            final nextSession = QuizSession(
              id: curSession.id,
              bankIds: curSession.bankIds,
              mode: curSession.mode,
              totalQuestions:
                  curSession.totalQuestions >= (nextCorrect + nextWrong)
                      ? curSession.totalQuestions
                      : nextCorrect + nextWrong,
              correctCount: nextCorrect,
              wrongCount: nextWrong,
              startTime: curSession.startTime,
              endTime: curSession.endTime,
              durationSeconds: curSession.durationSeconds,
              source: curSession.source,
            );
            _activeSummarySession = nextSession;
            if (nextSession.id != null) {
              await _db.updateSession(nextSession);
            }
            if (_disposed || myGen != _deferredGradingGen) break;
            _multimodalByQid[qid] = ctx.copyWith(
              committedRating: rating,
              committedIsCorrect: passed,
              answerRecordId: recId,
            );
          } finally {
            _overridingMultimodalQids.remove(qid);
          }
        } else {
          _multimodalByQid[qid] = ctx;
        }

        _deferredGradingDone++;
        onProgress?.call(_activeSummarySession ?? baseSession);
        notifyListeners();
      }
    } finally {
      if (myGen == _deferredGradingGen) {
        _deferredGradingActive = false;
        if (!_disposed) {
          await bumpStatsRevision();
          notifyListeners();
        }
      }
    }
    return _activeSummarySession ?? baseSession;
  }

  /// 在结算页手动改判/补判某道多模态题（幂等更新 FSRS、错题本与会话统计，防并发双击重复写库）。
  Future<QuizSession> overrideDeferredMultimodalRating(
    QuizSession currentSession,
    Question question,
    int rating,
    bool isCorrect,
  ) async {
    final qid = question.id;
    final ctx = qid == null ? null : _multimodalByQid[qid];
    if (qid == null || ctx == null) return _activeSummarySession ?? currentSession;
    if (ctx.committedRating == rating) return _activeSummarySession ?? currentSession;
    if (!_overridingMultimodalQids.add(qid)) {
      return _activeSummarySession ?? currentSession;
    }
    final myGen = _deferredGradingGen;
    notifyListeners();
    try {
      final prevCorrect = ctx.committedIsCorrect;
      var session = _activeSummarySession ?? currentSession;
      int? recordId = ctx.answerRecordId;
      AnswerRecord? existingRec;
      if (recordId == null && session.id != null) {
        existingRec =
            await _db.getAnswerRecordBySessionQuestion(session.id!, qid);
        if (_disposed || myGen != _deferredGradingGen) {
          return _activeSummarySession ?? currentSession;
        }
        recordId = existingRec?.id;
      }

      if (recordId == null) {
        recordId = await _db.insertAnswerRecord(AnswerRecord(
          sessionId: session.id,
          questionId: qid,
          userAnswer: ctx.displayAnswer,
          isCorrect: isCorrect,
          answeredAt: DateTime.now().toIso8601String(),
        ));
        if (_disposed || myGen != _deferredGradingGen) {
          return _activeSummarySession ?? currentSession;
        }
        session = _activeSummarySession ?? currentSession;
        session = QuizSession(
          id: session.id,
          bankIds: session.bankIds,
          mode: session.mode,
          totalQuestions:
              session.totalQuestions > (session.correctCount + session.wrongCount)
                  ? session.totalQuestions
                  : session.correctCount + session.wrongCount + 1,
          correctCount: session.correctCount + (isCorrect ? 1 : 0),
          wrongCount: session.wrongCount + (isCorrect ? 0 : 1),
          startTime: session.startTime,
          endTime: session.endTime,
          durationSeconds: session.durationSeconds,
          source: session.source,
        );
        _activeSummarySession = session;
        if (session.id != null) await _db.updateSession(session);
        if (_disposed || myGen != _deferredGradingGen) {
          return _activeSummarySession ?? currentSession;
        }
      } else {
        final priorCorrect =
            existingRec != null ? existingRec.isCorrect : prevCorrect;
        if (priorCorrect != isCorrect) {
          await _db.updateAnswerRecordAnswer(
            recordId,
            ctx.displayAnswer,
            isCorrect,
            DateTime.now(),
          );
          if (_disposed || myGen != _deferredGradingGen) {
            return _activeSummarySession ?? currentSession;
          }
          if (priorCorrect != null) {
            session = _activeSummarySession ?? currentSession;
            session = QuizSession(
              id: session.id,
              bankIds: session.bankIds,
              mode: session.mode,
              totalQuestions: session.totalQuestions,
              correctCount: (session.correctCount + (isCorrect ? 1 : -1))
                  .clamp(0, QuizService.maxSessionCount),
              wrongCount: (session.wrongCount + (isCorrect ? -1 : 1))
                  .clamp(0, QuizService.maxSessionCount),
              startTime: session.startTime,
              endTime: session.endTime,
              durationSeconds: session.durationSeconds,
              source: session.source,
            );
            _activeSummarySession = session;
            if (session.id != null) await _db.updateSession(session);
            if (_disposed || myGen != _deferredGradingGen) {
              return _activeSummarySession ?? currentSession;
            }
          }
        } else if (existingRec != null &&
            existingRec.userAnswer != ctx.displayAnswer) {
          await _db.updateAnswerRecordAnswer(
            recordId,
            ctx.displayAnswer,
            isCorrect,
            DateTime.now(),
          );
          if (_disposed || myGen != _deferredGradingGen) {
            return _activeSummarySession ?? currentSession;
          }
        }
      }

      // 注意：error_book 表代表「手动收藏」，改判不污染收藏列表
      await _applyFsrsRating(qid, rating);
      if (_disposed || myGen != _deferredGradingGen) {
        return _activeSummarySession ?? currentSession;
      }
      _multimodalByQid[qid] = ctx.copyWith(
        committedRating: rating,
        committedIsCorrect: isCorrect,
        answerRecordId: recordId,
      );
      await bumpStatsRevision();
      return session;
    } finally {
      _overridingMultimodalQids.remove(qid);
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _applyFsrsRating(int questionId, int rating) async {
    if (_skipFSRS) return;
    if (!_fsrsBaselineByQid.containsKey(questionId)) {
      _fsrsBaselineByQid[questionId] = await _db.getFSRSCard(questionId);
    }
    final baseline = _fsrsBaselineByQid[questionId];
    final now = DateTime.now();
    final updated = baseline != null
        ? FSRSService.schedule(baseline, rating, now)
        : FSRSService.initCard(questionId, now, rating: rating);
    await _db.upsertFSRSCard(updated);
    _committedRatingByQid[questionId] = rating;
  }

  /// 清理本轮会话的后台精批订阅、跳过记录、多模态队列与 FSRS 幂等基线（开新轮或 dispose 时调用）
  void clearSubjectiveGrades() {
    for (final qid in _subjectiveGradeSubs.keys.toList()) {
      _subjectiveGradeGen[qid] = (_subjectiveGradeGen[qid] ?? 0) + 1;
      _subjectiveGradeSubs[qid]?.cancel();
    }
    _subjectiveGradeSubs.clear();
    _subjectiveGrades.clear();
    _fsrsBaselineByQid.clear();
    _committedRatingByQid.clear();
    _resumedAnsweredQids.clear();
    _skippedIndices.clear();
    _pendingMultimodalByQid.clear();
    _multimodalByQid.clear();
    _overridingMultimodalQids.clear();
    _deferredGradingGen++;
    _deferredGradingActive = false;
    _deferredGradingDone = 0;
    _deferredGradingTotal = 0;
    _activeSummarySession = null;
  }

  /// 编辑题目并勾选「重置该题记录」后，同步清理活跃会话里该题的缓存记录与 FSRS 基线，
  /// 避免后续误触发旧基线重判而复活已删除的 FSRS 卡片。
  Future<void> clearActiveSessionStateForQuestion(int questionId) async {
    _fsrsBaselineByQid.remove(questionId);
    _committedRatingByQid.remove(questionId);
    _resumedAnsweredQids.remove(questionId);
    _pendingMultimodalByQid.remove(questionId);
    _multimodalByQid.remove(questionId);
    _subjectiveGradeSubs.remove(questionId)?.cancel();
    _subjectiveGrades.remove(questionId);
    for (var i = 0; i < _quizQuestions.length; i++) {
      if (_quizQuestions[i].id == questionId) {
        if (i < _answerHistory.length) _answerHistory[i] = null;
        _skippedIndices.remove(i);
      }
    }
    if (currentQuestion?.id == questionId) {
      _lastAnswerRecord = null;
      _currentFsrsCard = null;
      _currentQuestionStats = await _quizService.getQuestionStats(questionId);
    }
    notifyListeners();
  }

  /// v1.0.2 设计审查修复：进入「重新作答」只清 UI 展示状态。
  /// 保留 _answerHistory 记录 → 再提交时 hasPrev 为 true，走 resubmitAnswer
  /// 更新路径（不新增记录、不双计会话统计）；此前置 null 会走新增路径
  void resetCurrentAnswer() {
    final qid = currentQuestion?.id;
    if (qid != null) {
      _pendingMultimodalByQid.remove(qid);
      _multimodalByQid.remove(qid);
      _subjectiveGradeSubs.remove(qid)?.cancel();
      _subjectiveGrades.remove(qid);
    }
    _lastAnswerRecord = null;
    _clearQuestionContext();
    _currentAnalysis = null;
    _analysisLoading = false;
    notifyListeners();
  }

  /// 更新 FSRS 间隔重复状态
  Future<void> _updateFSRSIfNeeded(
    int questionId, {
    AnswerRecord? record,
    int? reactionMs,
    int? ratingOverride,
  }) async {
    final effectiveRecord = record ?? _lastAnswerRecord;
    if (effectiveRecord == null) return;

    final effectiveReactionMs = reactionMs ?? _quizService.answerReactionMs;
    final rating = ratingOverride ??
        FSRSService.inferRating(effectiveRecord.isCorrect, effectiveReactionMs);

    // 首次作答前快照原始 FSRS 卡：同一轮内改判档位时始终基于此快照重算，
    // 绝不把已经 schedule 过的卡再 schedule 一次（防止 reps/stability 无限滚雪球）。
    if (!_fsrsBaselineByQid.containsKey(questionId)) {
      _fsrsBaselineByQid[questionId] = await _db.getFSRSCard(questionId);
    }
    final existingCard = _fsrsBaselineByQid[questionId];
    final now = DateTime.now();

    if (existingCard != null) {
      // 已有卡：根据评分更新间隔；若该题是断点续刷恢复前已答过的题，
      // 保留恢复前 reviewCount，避免跨断点重判把复习次数再叠加一轮。
      var updated = FSRSService.schedule(existingCard, rating, now,
          reactionMs: effectiveReactionMs);
      if (_resumedAnsweredQids.contains(questionId)) {
        updated = FSRSCardState(
          questionId: updated.questionId,
          stability: updated.stability,
          difficulty: updated.difficulty,
          reviewCount: existingCard.reviewCount,
          lastReviewAt: updated.lastReviewAt,
          nextReviewAt: updated.nextReviewAt,
        );
      }
      await _db.upsertFSRSCard(updated);
    } else {
      // 第一次作答（无论对错）都建卡：只给错题建卡会让一次答对的题永远
      // 不再进入复习队列，「今日到期」在新库里恒为 0。
      // 初值按本次评分取（首答对不再是 Again 的 0.57 天）。
      final card = FSRSService.initCard(questionId, now, rating: rating);
      await _db.upsertFSRSCard(card);
    }
  }

  Future<void> _loadAnalysis() async {
    if (_aiService == null || currentQuestion == null) return;
    final q = currentQuestion!;

    // v1.28.1 新生引导：未配置 Key 时回落展示题目自带解析（示例题库每题都有），
    // 有 Key 才走 AI（缓存 / 实时请求）。无自带解析则置空，由 UI 显示引导卡。
    if (!_settings.isConfigured) {
      final builtin = q.analysis?.trim() ?? '';
      _currentAnalysis = builtin.isNotEmpty ? builtin : null;
      _analysisLoading = false;
      notifyListeners();
      return;
    }

    _analysisLoading = true;
    notifyListeners();

    // 流式输出：边生成边显示。命中缓存时 streamAnalysis 会整段给出（不流式），
    // 因此这里的消费逻辑对「缓存 / 流式 / 回退一次性」三种情况都成立。
    //
    // 三处必须的防护：
    //   · 切题竞态：chunk 到达时比对题号，不是当前题就丢弃（流已随切题取消，
    //     但取消与在途 chunk 之间有窗口）
    //   · 节流：markdown 每帧全量重解析，逐 chunk 通知会掉帧 → 60ms 合并一次
    //   · 异常兜底：finally 复位 loading，防止加载圈永久卡死（沿用原逻辑）
    final questionId = q.id;
    // 必须先取消上一条流，并用**代次**而非题号做守卫：
    // 「点重新生成解析」「切走再切回」都会让同一题有两条流在跑，题号相等挡不住，
    // 两条流的 chunk 会交错写入 currentAnalysis（文本抖动、缓存被旧版本覆盖、
    // 还多花一份 token）。旧订阅若只是被覆盖赋值，就再也取消不掉了。
    _cancelAnalysisStream();
    final gen = ++_analysisGen;
    // F3b：从 _banks 查出当前题目所属题库的学科标签，传给 AI 讲解提示词
    final bankSubject = _banks
        .where((b) => b.id == q.bankId)
        .firstOrNull
        ?.subject;
    final sub = _aiService!.streamAnalysis(q, bankSubject: bankSubject).listen(
      (accumulated) {
        // 注意：不要在这里写 onError/onDone —— 下面的 `asFuture()` 会**覆盖**
        // listen 时传入的这两个回调（Dart SDK 行为），写了也不会执行。
        // 收尾统一由 catch / finally 负责。
        if (gen != _analysisGen || currentQuestion?.id != questionId) return;
        _currentAnalysis = accumulated;
        _analysisLoading = false; // 首个 chunk 到达即撤掉转圈
        _notifyAnalysisThrottled();
      },
      cancelOnError: true,
    );
    _analysisSub = sub;

    try {
      await sub.asFuture<void>();
    } catch (e) {
      DebugLogService.instance.log('AI', '解析加载失败: $e');
      if (gen == _analysisGen && currentQuestion?.id == questionId) {
        _currentAnalysis = null;
      }
    } finally {
      if (gen == _analysisGen && currentQuestion?.id == questionId) {
        _analysisLoading = false;
        notifyListeners();
      }
    }
  }

  /// 解析流的节流通知：60ms 内的多个 chunk 合并成一次 notifyListeners。
  void _notifyAnalysisThrottled() {
    final now = DateTime.now();
    if (now.difference(_lastAnalysisNotify) <
        const Duration(milliseconds: 60)) {
      return;
    }
    _lastAnalysisNotify = now;
    notifyListeners();
  }

  void _cancelAnalysisStream() {
    _analysisSub?.cancel();
    _analysisSub = null;
    // 代次自增：让在途 chunk 的回调立刻失效（取消与在途 chunk 之间有窗口）
    _analysisGen++;
  }

  /// 手动查看解析
  Future<void> showAnalysis() async {
    // 流式改造：**不再 await 解析**。对话页进入时会调它，若在这里等整条流结束，
    // 页面就一直显示转圈，「边生成边显示」等于白做。解析结果通过
    // currentAnalysis 的增量通知驱动 UI，调用方不需要等。
    unawaited(_loadAnalysis());
    await _loadFollowUpHistory();
  }

  /// 加载当前题的追问历史（聊天气泡式）
  Future<void> _loadFollowUpHistory() async {
    final q = currentQuestion;
    if (q?.id == null) {
      if (_followUpHistory.isNotEmpty) {
        _followUpHistory = [];
        notifyListeners();
      }
      return;
    }
    final qId = q!.id!;
    final rows = await _db.getFollowUpMessages(qId);
    if (currentQuestion?.id != qId) return;
    _followUpHistory = rows.map(FollowUpMessage.fromMap).toList();
    notifyListeners();
  }

  /// 供独立「AI 对话页」主动拉取当前题历史（页面进入时调用）
  Future<void> loadFollowUpHistory() => _loadFollowUpHistory();

  /// 清空当前题的追问历史（对话页右上角「清空对话」）
  Future<void> clearFollowUpHistory() async {
    final q = currentQuestion;
    if (q?.id == null) return;
    final qId = q!.id!;
    await _db.deleteFollowUpMessages(qId);
    if (currentQuestion?.id != qId) return;
    _followUpHistory = [];
    notifyListeners();
  }

  /// 重新生成解析（清除缓存）
  Future<void> regenerateAnalysis() async {
    if (_aiService == null || currentQuestion == null) return;
    // 清除缓存，强制 AI 重新生成
    if (currentQuestion!.id != null) {
      await _db.cacheAnalysis(currentQuestion!.id!, '');
    }
    _currentAnalysis = null;
    await _loadAnalysis();
  }

  /// 追问题目（聊天气泡式：用户消息与 AI 回复均入历史并持久化）
  Future<void> sendFollowUp(String question) async {
    final q = currentQuestion;
    if (_aiService == null || q?.id == null || _currentAnalysis == null) return;
    if (_followUpLoading) return; // 发送中防重复
    _followUpLoading = true;

    final qId = q!.id!;
    final userMsg = FollowUpMessage(role: 'user', content: question);
    _followUpHistory = [..._followUpHistory, userMsg];
    notifyListeners();

    var reply = '';
    var hadError = false;
    _streamingReply = '';
    final onCurrentQuestion = () => currentQuestion?.id == qId;
    try {
      await _db.saveFollowUpMessage(qId, 'user', question);
      await for (final acc
          in _aiService!.streamFollowUp(q, _currentAnalysis!, question)) {
        reply = acc;
        if (!onCurrentQuestion()) continue; // 已切题：不更新 UI，但继续收完
        _streamingReply = acc;
        _notifyAnalysisThrottled();
      }
    } catch (e) {
      hadError = true;
      DebugLogService.instance.log('AI', '追问失败: $e');
    } finally {
      _streamingReply = '';
      _followUpLoading = false;
    }

    if (hadError || reply.trim().isEmpty || _isAiError(reply)) {
      reply = '追问失败，请检查网络后重试。';
    }

    // 竞态保护：期间切题则不再插入当前 UI 历史（数据库已按捕获题号保存）
    if (currentQuestion?.id == qId) {
      final aiMsg = FollowUpMessage(role: 'assistant', content: reply);
      _followUpHistory = [..._followUpHistory, aiMsg];
    }
    notifyListeners();
    try {
      await _db.saveFollowUpMessage(qId, 'assistant', reply);
    } catch (e) {
      DebugLogService.instance.log('AI', '保存追问回复失败: $e');
    }
  }

  void nextQuestion() {
    if (_quizService.hasNext) {
      _quizService.nextQuestion();
      _currentQuestionIndex = _quizService.currentIndex;
      _saveSequentialProgress();
      _restoreAnswerState();
      notifyListeners();
    }
  }

  /// 返回上一题（只查看已答状态，不可修改答案）
  void previousQuestion() {
    if (_quizService.hasPrevious) {
      _quizService.previousQuestion();
      _currentQuestionIndex = _quizService.currentIndex;
      _saveSequentialProgress();
      _restoreAnswerState();
      notifyListeners();
    }
  }

  /// 直接跳转到指定题号（答题卡/底部圆点）。
  /// v1.0.2 设计审查修复：单次变更替代 while 逐题循环
  /// （每次 previous/next 都触发 notifyListeners + 逐题 DB 统计查询）
  void jumpToQuestion(int index) {
    if (_quizService.jumpToIndex(index)) {
      _currentQuestionIndex = _quizService.currentIndex;
      _saveSequentialProgress();
      _restoreAnswerState();
      notifyListeners();
    }
  }

  void _restoreAnswerState() {
    _currentAnalysis = null;
    _analysisLoading = false;
    _clearQuestionContext();
    if (_currentQuestionIndex < _answerHistory.length) {
      _lastAnswerRecord = _answerHistory[_currentQuestionIndex];
    } else {
      _lastAnswerRecord = null;
    }
    // v1.0.2 修复：返回已答题时保留单题统计（异步加载，避免切题竞态覆盖）
    final q = currentQuestion;
    if (q?.id != null) {
      final qid = q!.id!;
      Future.wait<Object?>([
        _quizService.getQuestionStats(qid).then<Object?>((v) => v).catchError((_) => null),
        _db.getFSRSCard(qid).then<Object?>((v) => v).catchError((_) => null),
      ]).then((results) {
        if (_disposed || _quizService.currentQuestion?.id != qid) return;
        final stats = results[0] as Map<String, int>?;
        final card = results[1] as FSRSCardState?;
        var changed = false;
        if (stats != null) {
          _currentQuestionStats = stats;
          changed = true;
        }
        if (card != _currentFsrsCard) {
          _currentFsrsCard = card;
          changed = true;
        }
        if (changed) notifyListeners();
      }).catchError((_) {});
    }
  }

  /// 当前会话是否已有作答记录
  bool get hasSessionAnswers => _quizService.hasAnyAnswers;

  /// 放弃当前会话（练习退出/未作答退出）：不保存记录、不产生幽灵会话
  Future<void> abortSession() async {
    _skipFSRS = false;
    final sid = _currentSession?.id;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    await _quizService.abortSession();
    if (sid != null) {
      await _db.deleteSetting('session_shuffle_seed_$sid');
    }
    _currentSession = null;
    _quizQuestions = [];
    _clearQuestionContext();
    clearSubjectiveGrades();
    _lastAnswerRecord = null;
    // 会话行被删掉，首页续刷入口可能需要跟着消失
    await bumpStatsRevision();
  }

  /// 暂停当前会话（v1.0.2 七项改进：断点续刷）。
  /// 保留 DB 会话行（end_time 为空，历史列表显示「未完成」），
  /// 作答记录已逐题落库，下次继续时不丢进度
  Future<void> pauseSession() async {
    _skipFSRS = false;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    await _quizService.pauseSession();
    _quizService.reset();
    _currentSession = null;
    _quizQuestions = [];
    _clearQuestionContext();
    clearSubjectiveGrades();
    _lastAnswerRecord = null;
    // 已答题 → 今天已刷，续排明天提醒
    try {
      await ReminderService.instance.rescheduleNextDay();
    } catch (_) {}
    // 必须走 bumpStatsRevision：本轮的作答已落库，但没走「答题结束」路径，
    // 而首页的续刷卡片与本周战绩都是页面私有 state，只在版本号变化时重载。
    // 只 notifyListeners 的话首页会拿旧值渲染 —— 实测表现为「暂停退出后回首页，
    // 续刷入口不出现、本周刷题仍显示 0，点一下刷新才出来」。
    await bumpStatsRevision();
  }

  /// 断点续刷：恢复最新未完成会话（题目顺序 + 作答历史 + 跳到第一个未答题）。
  /// 返回 true 表示恢复成功，调用方应进入 QuizScreen
  Future<bool> resumeUnfinishedSession() async {
    final unfinished = await _db.getLatestUnfinishedSession();
    if (unfinished == null) return false;
    final (session, _) = unfinished;
    if (session.id == null) return false;
    final questions = await _db.getSessionQuestions(session.id!);
    if (questions.isEmpty) return false;
    final records = await _db.getAnswerRecordsBySession(session.id!);

    final rawSeed = await _db.getSetting('session_shuffle_seed_${session.id}');
    _optionShuffleCache.clear();
    _optionShuffleSeed = int.tryParse(rawSeed ?? '');
    _skipFSRS = false;
    _quizService.loadQuiz(questions: questions, session: session);
    _quizQuestions = await _withImages(questions);
    _currentSession = session;
    _currentAnalysis = null;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _analysisLoading = false;
    _answerHistory.clear();
    _answerHistory.length = questions.length;
    if (session.mode == 'sequential') {
      final parsedBankIds = session.bankIds
          .split(',')
          .map((s) => int.tryParse(s.trim()))
          .whereType<int>()
          .toList();
      if (parsedBankIds.length == 1) {
        final bankId = parsedBankIds.first;
        final overview = await getBankSequentialOverview(bankId);
        final ordinalById = <int, int>{
          for (final s in overview) s.id: s.ordinal,
        };
        final ordinals = <int>[
          for (var i = 0; i < questions.length; i++)
            (questions[i].id != null ? ordinalById[questions[i].id!] : null) ??
                (i + 1),
        ];
        final minOrd = ordinals.reduce((a, b) => a < b ? a : b);
        final maxOrd = ordinals.reduce((a, b) => a > b ? a : b);
        _sequentialBankId = bankId;
        _sequentialFrom = minOrd;
        _sequentialTo = maxOrd;
        _sequentialOrdinals = ordinals;
      }
    }
    for (var i = 0; i < questions.length; i++) {
      final q = questions[i];
      if (q.id != null && records.containsKey(q.id)) {
        _answerHistory[i] = records[q.id];
        _resumedAnsweredQids.add(q.id!);
      }
    }
    // 跳到第一个未答题（全部答完则停在最后一题，走完成路径）
    var target = questions.length - 1;
    for (var i = 0; i < _answerHistory.length; i++) {
      if (_answerHistory[i] == null) {
        target = i;
        break;
      }
    }
    _quizService.jumpToIndex(target);
    _currentQuestionIndex = target;
    _restoreAnswerState();
    notifyListeners();
    return true;
  }

  /// 首页续刷卡片数据：最新未完成会话（含已答题数）
  Future<(QuizSession, int)?> getUnfinishedSessionInfo() =>
      _db.getLatestUnfinishedSession();

  /// 会话关联的题库名（统计页历史副标题用）
  Future<List<String>> getSessionBankNames(int sessionId) =>
      _db.getSessionBankNames(sessionId);

  Future<Map<int, List<String>>> getSessionBankNamesBatch(
          List<int> sessionIds) =>
      _db.getSessionBankNamesBatch(sessionIds);

  /// v1.0.2 FSRS 可见化：批量取题目复习卡（错题本知识点弹窗逐题展示用）
  Future<Map<int, FSRSCardState>> getFsrsCardsByIds(List<int> questionIds) =>
      _db.getFsrsCardsByIds(questionIds);

  /// 编辑当前题。[images] 为编辑后保留的配图（缺省沿用现状）；
  /// 被删掉的图，其 `{{img:N}}` 占位符从题干/选项/解析一并清掉——
  /// 图片是题目的一部分，删图即从题目内容中移除。
  /// 更新当前题的图片遮挡框（P3：画完遮罩框直接写库并刷新当前题对象）。
  Future<void> updateCurrentQuestionOcclusion(List<OcclusionBox> boxes) async {
    final q = currentQuestion;
    if (q == null || q.id == null) return;
    final encoded = OcclusionBox.encodeList(boxes);
    await _db.updateQuestionOcclusion(q.id!, encoded);
    final updated = q.copyWith(occlusionJson: encoded);
    for (var i = 0; i < _quizQuestions.length; i++) {
      if (_quizQuestions[i].id == q.id) {
        _quizQuestions[i] = updated;
      }
    }
    _quizService.replaceQuestionById(updated);
    notifyListeners();
  }

  Future<void> updateCurrentQuestion(String title, String answer, String? type,
      {List<QuestionImage>? images, String? analysis}) async {
    final q = currentQuestion;
    if (q == null) return;
    await saveQuestionEdits(
      q,
      title: title,
      answer: answer,
      type: type,
      images: images,
      analysis: analysis ?? q.analysis,
    );
  }

  /// 配图随题装载（v12）：图片是题目的一部分，
  /// 进入答题/复习前批量挂到题目对象上
  Future<List<Question>> _withImages(List<Question> questions) async {
    if (questions.isEmpty) return questions;
    final byId = await _db
        .getImagesForQuestions(questions.map((q) => q.id ?? -1).toList());
    return questions
        .map((q) => q.copyWith(images: byId[q.id] ?? const []))
        .toList();
  }

  void _syncActiveQuizRemoval(bool Function(Question) test) {
    if (_quizQuestions.isEmpty) return;
    final retainedQs = <Question>[];
    final retainedHistory = <AnswerRecord?>[];
    final retainedSkipped = <int>{};
    final indexMap = <int, int>{};
    final retainedOrdinals = _sequentialOrdinals != null ? <int>[] : null;
    var removedAny = false;
    for (var i = 0; i < _quizQuestions.length; i++) {
      final q = _quizQuestions[i];
      if (test(q)) {
        removedAny = true;
        if (q.id != null) {
          _fsrsBaselineByQid.remove(q.id);
          _committedRatingByQid.remove(q.id);
          _resumedAnsweredQids.remove(q.id);
          _pendingMultimodalByQid.remove(q.id);
          _multimodalByQid.remove(q.id);
          _overridingMultimodalQids.remove(q.id);
          _subjectiveGradeSubs.remove(q.id)?.cancel();
          _subjectiveGrades.remove(q.id);
        }
      } else {
        final newIdx = retainedQs.length;
        indexMap[i] = newIdx;
        retainedQs.add(q);
        retainedHistory.add(i < _answerHistory.length ? _answerHistory[i] : null);
        if (_skippedIndices.contains(i)) {
          retainedSkipped.add(newIdx);
        }
        if (retainedOrdinals != null &&
            _sequentialOrdinals != null &&
            i < _sequentialOrdinals!.length) {
          retainedOrdinals.add(_sequentialOrdinals![i]);
        }
      }
    }
    if (!removedAny) return;
    _quizService.removeQuestionsMatching(test);
    _quizQuestions = retainedQs;
    _answerHistory
      ..clear()
      ..addAll(retainedHistory);
    _skippedIndices
      ..clear()
      ..addAll(retainedSkipped);
    for (final qid in _pendingMultimodalByQid.keys.toList()) {
      final item = _pendingMultimodalByQid[qid]!;
      final remapped = indexMap[item.questionIndex];
      if (remapped == null) {
        _pendingMultimodalByQid.remove(qid);
      } else if (remapped != item.questionIndex) {
        _pendingMultimodalByQid[qid] = PendingMultimodalSubmission(
          questionIndex: remapped,
          question: item.question,
          imagePath: item.imagePath,
          imageBytes: item.imageBytes,
          typedAnswer: item.typedAnswer,
        );
      }
    }
    _sequentialOrdinals = retainedOrdinals;
    if (_quizQuestions.isEmpty) {
      _currentSession = null;
      _optionShuffleSeed = null;
      _optionShuffleCache.clear();
      _currentQuestionIndex = 0;
      _lastAnswerRecord = null;
      _currentAnalysis = null;
      _analysisLoading = false;
      _clearQuestionContext();
      clearSubjectiveGrades();
      _sequentialBankId = null;
      _sequentialFrom = null;
      _sequentialTo = null;
      _sequentialOrdinals = null;
    } else {
      _currentSession = _quizService.currentSession;
      _currentQuestionIndex = _quizService.currentIndex;
      _restoreAnswerState();
    }
  }

  /// v1.0.2 设计审查修复：编辑题目后，若当前题已作答，按新正确答案重判该记录，
  /// 使判定显示与落库记录一致（会话统计/FSRS 统一经基线差量修正，兼容非落库与切题竞态）
  Future<void> rejudgeCurrentAnswerAfterEdit() async {
    final record = _lastAnswerRecord;
    final q = currentQuestion;
    if (record == null || q == null) return;
    final editIndex = _currentQuestionIndex;
    final editQid = q.id;
    final isCorrect = QuizService.judgeAnswer(q, record.userAnswer ?? '');
    if (isCorrect == record.isCorrect) return;

    final AnswerRecord updated;
    if (record.id != null) {
      await _db.rejudgeAnswerRecord(record.id!, isCorrect, skipFsrs: true);
      _quizService.adjustSessionCounts(toCorrect: isCorrect);
      updated = record.copyWith(isCorrect: isCorrect);
      if (!_skipFSRS && editQid != null) {
        final rating = isCorrect ? 3 : 1;
        await _updateFSRSIfNeeded(
          editQid,
          record: updated,
          ratingOverride: rating,
        );
        _committedRatingByQid[editQid] = rating;
      }
    } else {
      _quizService.adjustSessionCounts(toCorrect: isCorrect);
      updated = record.copyWith(isCorrect: isCorrect);
    }

    _currentSession = _quizService.currentSession;
    if (editIndex < _answerHistory.length &&
        editIndex < _quizQuestions.length &&
        _quizQuestions[editIndex].id == editQid) {
      _answerHistory[editIndex] = updated;
    }
    if (_currentQuestionIndex == editIndex && currentQuestion?.id == editQid) {
      _lastAnswerRecord = updated;
      if (editQid != null) {
        _currentQuestionStats = await _quizService.getQuestionStats(editQid);
        _currentFsrsCard = await _db.getFSRSCard(editQid);
      }
    }
    notifyListeners();
  }

  Future<QuizSession> endSession() async {
    // 会话落库后统计口径变化（末尾统一 bump）
    _skipFSRS = false;
    _cancelAnalysisStream();
    _committedRatingByQid.clear();
    _resumedAnsweredQids.clear();
    final skippedCount = _skippedIndices.length;
    _skippedIndices.clear();
    final sid = _currentSession?.id;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    _currentSession = await _quizService.endSession(skippedCount: skippedCount);
    if (sid != null) {
      await _db.deleteSetting('session_shuffle_seed_$sid');
    }
    _quizService.reset();
    // v1.0.2: 答题完成后续排明天提醒；不阻塞结算页转场动画（MethodChannel + 时区库较慢）
    unawaited(
      ReminderService.instance.rescheduleNextDay().catchError((_) {}),
    );
    // 首页的续刷卡片要在这里消失、本周战绩要在这里更新，都靠版本号触发
    await bumpStatsRevision();
    return _currentSession!;
  }

  // ======================== 错题本 ========================

  Future<void> toggleErrorBook(int questionId) async {
    final inBook = await _db.isInErrorBook(questionId);
    if (inBook) {
      await _db.removeFromErrorBook(questionId);
    } else {
      await _db.addToErrorBook(questionId);
    }
  }

  Future<bool> isInErrorBook(int questionId) async {
    return await _db.isInErrorBook(questionId);
  }

  /// 获取错题本统计（按题库分组）：到期题数 + 收藏题数 + 全部去重
  Future<List<Map<String, dynamic>>> getErrorBookStats() async {
    return await _db.getErrorStatsByBank();
  }

  // ======================== v1.0.2: 错题本筛选/知识点 ========================

  /// 按筛选模式取错题全量题列表（mode: all/wrong/bookmark）
  Future<List<Question>> getFullErrorQuestions(String mode,
          {Set<int>? bankIds}) =>
      _db.getFullErrorQuestions(mode, bankIds: bankIds);

  /// 按筛选模式的错题总数
  Future<int> getFullErrorCount(String mode, {Set<int>? bankIds}) =>
      _db.getFullErrorCount(mode, bankIds: bankIds);

  /// 知识点分组统计（与主列表同口径）
  Future<List<Map<String, dynamic>>> getKnowledgePointStats(String mode,
          {Set<int>? bankIds}) =>
      _db.getKnowledgePointStats(mode, bankIds: bankIds);

  /// 按知识点取题（复习范围与主列表同口径）
  Future<List<Question>> getFullQuestionsByKnowledgePoint(
          String kp, String mode,
          {Set<int>? bankIds}) =>
      _db.getFullQuestionsByKnowledgePoint(kp, mode, bankIds: bankIds);

  /// 错题复习：按筛选模式取题（all/wrong/bookmark）+ 可选知识点
  /// [kp] 非空时复习指定知识点（会话 mode = kp_review）
  Future<void> startErrorReview({
    String mode = 'all',
    Set<int>? bankIds,
    String? kp,
  }) async {
    final List<Question> questions;
    if (kp != null && kp.isNotEmpty) {
      questions = await _db.getFullQuestionsByKnowledgePoint(kp, mode,
          bankIds: bankIds);
    } else {
      questions = await _db.getFullErrorQuestions(mode, bankIds: bankIds);
    }
    if (questions.isEmpty) {
      _clearActiveQuizMemory();
      notifyListeners();
      return;
    }

    questions.shuffle();
    // v1.0.2 修复：错题复习不再被 selectedQuestionCount（默认 50）静默截断，
    // 复习范围与错题本展示口径一致；同时保持 A3/A4 复合材料题成簇不打散。
    final selectedQuestions = QuizService.clusterCompoundQuestions(questions);
    _skipFSRS = false;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    _analysisLoading = false;
    _sequentialBankId = null;
    _sequentialFrom = null;
    _sequentialTo = null;
    _sequentialOrdinals = null;

    // 开始新会话前，清空上一次未完成会话的断档记录（新会话取代旧中断会话）
    await _db.deleteUnfinishedSessions();

    final session = QuizSession(
      bankIds: bankIds?.join(',') ?? 'all',
      mode: kp != null && kp.isNotEmpty ? 'kp_review' : 'error_review',
      totalQuestions: selectedQuestions.length,
      startTime: DateTime.now().toIso8601String(),
    );
    final sessionWithId = QuizSession(
      id: await _db.insertSession(session),
      bankIds: session.bankIds,
      mode: session.mode,
      totalQuestions: session.totalQuestions,
      startTime: session.startTime,
    );

    _quizService.loadQuiz(questions: selectedQuestions, session: sessionWithId);
    // v1.0.2 七项改进：会话题目顺序 + 题库关联（断点续刷/历史副标题用）
    final questionBankIds =
        selectedQuestions.map((q) => q.bankId).toSet().toList();
    await _db.insertSessionBanks(sessionWithId.id!, questionBankIds);
    await _db.insertSessionQuestions(sessionWithId.id!, selectedQuestions);
    _quizQuestions = await _withImages(_quizService.questions);
    _currentSession = _quizService.currentSession;
    _currentQuestionIndex = 0;
    _currentAnalysis = null;
    _lastAnswerRecord = null;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _answerHistory.clear();
    _answerHistory.length = _quizQuestions.length;

    notifyListeners();
  }

  /// 自定义错题复习：直接按给定题目集合（可已排序、限量、过滤题型/紧迫度或单题）开刷或背题。
  Future<void> startCustomErrorReview({
    required List<Question> questions,
    String sessionMode = 'error_review',
    bool shuffle = false,
    bool persistSession = true,
  }) async {
    if (questions.isEmpty) {
      _clearActiveQuizMemory();
      notifyListeners();
      return;
    }
    _skipFSRS = false;
    _optionShuffleSeed = null;
    _optionShuffleCache.clear();
    final picked = List<Question>.of(questions);
    if (shuffle) picked.shuffle();
    final ordered = QuizService.clusterCompoundQuestions(picked);
    final questionBankIds = ordered.map((q) => q.bankId).toSet().toList();

    QuizSession session = QuizSession(
      bankIds: questionBankIds.isEmpty ? 'all' : questionBankIds.join(','),
      mode: sessionMode,
      totalQuestions: ordered.length,
      startTime: DateTime.now().toIso8601String(),
    );

    if (persistSession) {
      await _db.deleteUnfinishedSessions();
      final sid = await _db.insertSession(session);
      session = QuizSession(
        id: sid,
        bankIds: session.bankIds,
        mode: session.mode,
        totalQuestions: session.totalQuestions,
        startTime: session.startTime,
      );
      if (questionBankIds.isNotEmpty) {
        await _db.insertSessionBanks(sid, questionBankIds);
      }
      await _db.insertSessionQuestions(sid, ordered);
    }

    _quizService.loadQuiz(questions: ordered, session: session);
    _quizQuestions = await _withImages(_quizService.questions);
    _currentSession = _quizService.currentSession;
    _currentQuestionIndex = 0;
    _currentAnalysis = null;
    _lastAnswerRecord = null;
    _clearQuestionContext();
    clearSubjectiveGrades();
    _answerHistory.clear();
    _answerHistory.length = _quizQuestions.length;
    _sequentialBankId = null;
    _sequentialFrom = null;
    _sequentialTo = null;
    _sequentialOrdinals = null;
    if (_quizQuestions.isEmpty) {
      _clearActiveQuizMemory();
    }

    notifyListeners();
  }

  /// 一键「斩题 / 标记已掌握」：把 FSRS 卡片按 Easy(4) 推进并保证下次复习推迟到未来，
  /// 立即从「待复习错题」队列移除，同时保留历史作答统计。
  Future<void> masterErrorQuestion(int questionId) async {
    final now = DateTime.now();
    final existing = await _db.getFSRSCard(questionId);
    FSRSCardState next;
    if (existing != null) {
      final scheduled = FSRSService.schedule(existing, 4, now);
      final minFuture = now.add(const Duration(days: 14));
      next = FSRSCardState(
        questionId: questionId,
        stability: scheduled.stability < 14.0 ? 14.0 : scheduled.stability,
        difficulty: scheduled.difficulty,
        reviewCount: scheduled.reviewCount,
        lastReviewAt: now,
        nextReviewAt: scheduled.nextReviewAt.isAfter(minFuture)
            ? scheduled.nextReviewAt
            : minFuture,
      );
    } else {
      next = FSRSCardState(
        questionId: questionId,
        stability: 14.0,
        difficulty: 3.5,
        reviewCount: 1,
        lastReviewAt: now,
        nextReviewAt: now.add(const Duration(days: 14)),
      );
    }
    await _db.upsertFSRSCard(next);
    await bumpStatsRevision();
  }

  // ======================== 本地笔记管理与学科合并 ========================

  Future<List<QuestionNoteRecord>> getAllQuestionNotes() =>
      _db.getAllQuestionNotes();

  Future<int> getQuestionNoteCount() => _db.getQuestionNoteCount();

  Future<QuestionNoteMeta> getQuestionNoteMeta(int questionId) =>
      _db.getQuestionNoteMeta(questionId);

  Future<void> saveQuestionNoteWithMeta(
    int questionId,
    String content, {
    int? stars,
    String? customSubject,
    bool clearCustomSubject = false,
    QuestionNoteSnapshot? snapshot,
  }) async {
    await _db.saveQuestionNoteWithMeta(
      questionId,
      content,
      stars: stars,
      customSubject: customSubject,
      clearCustomSubject: clearCustomSubject,
      snapshot: snapshot,
    );
    notifyListeners();
  }

  Future<void> updateQuestionNoteMeta(
    int questionId, {
    int? stars,
    String? customSubject,
    bool clearCustomSubject = false,
  }) async {
    await _db.updateQuestionNoteMeta(
      questionId,
      stars: stars,
      customSubject: customSubject,
      clearCustomSubject: clearCustomSubject,
    );
    notifyListeners();
  }

  Future<void> deleteQuestionNote(int questionId) async {
    await _db.deleteQuestionNote(questionId);
    notifyListeners();
  }

  Future<Map<String, String>> getNoteSubjectMerges() =>
      _db.getNoteSubjectMerges();

  Future<void> mergeNoteSubjects(List<String> sources, String target) async {
    final cleanTarget = target.trim();
    if (cleanTarget.isEmpty) return;
    final merges = Map<String, String>.from(await _db.getNoteSubjectMerges());
    for (final rawSrc in sources) {
      final src = rawSrc.trim();
      if (src.isEmpty || src == cleanTarget) continue;
      merges[src] = cleanTarget;
      for (final entry in merges.entries.toList()) {
        if (entry.value == src && entry.key != cleanTarget) {
          merges[entry.key] = cleanTarget;
        }
      }
    }
    merges.removeWhere((k, v) => k == v);
    await _db.saveNoteSubjectMerges(merges);
    notifyListeners();
  }

  Future<void> removeNoteSubjectMerge(String source) async {
    final merges = Map<String, String>.from(await _db.getNoteSubjectMerges());
    merges.remove(source);
    await _db.saveNoteSubjectMerges(merges);
    notifyListeners();
  }

  /// 取近 24 小时内答错过的题目富列表（按最近出错时间倒序，不受 FSRS 排期影响）。
  Future<List<ErrorQuestionItem>> getRecent24hWrongItems({
    Duration window = const Duration(hours: 24),
    DateTime? now,
  }) async {
    final rows =
        await _db.getRecentWrongQuestionsWithStats(window: window, now: now);
    if (rows.isEmpty) return const [];
    final ids = rows.map((r) => r['id'] as int).toList();
    final cards = await _db.getFsrsCardsByIds(ids);
    final bookmarked = await _db.getBookmarkedQuestionIds(ids);
    final bankNameById = {
      for (final b in _banks)
        if (b.id != null) b.id!: b.name,
    };
    return rows.map((m) {
      final q = Question.fromMap(m);
      final latestRaw = m['latest_is_correct'] as int?;
      return ErrorQuestionItem(
        question: q,
        bankName: bankNameById[q.bankId] ?? '题库 #${q.bankId}',
        answered: (m['answered_count'] as int?) ?? 0,
        correct: (m['correct_count'] as int?) ?? 0,
        wrong: (m['wrong_count'] as int?) ?? 0,
        lastAnsweredAt: m['last_answered_at'] as String?,
        card: q.id == null ? null : cards[q.id],
        isBookmarked: q.id != null && bookmarked.contains(q.id),
        recentWrongCount: (m['wrong_24h_count'] as int?) ?? 0,
        lastWrongAt: m['last_wrong_at'] as String?,
        latestIsCorrect: latestRaw == null ? null : latestRaw == 1,
      );
    }).toList();
  }

  /// 取错题本富列表：题目 + 所属题库名 + 作答统计 + FSRS 卡 + 收藏状态（3 条批量 SQL，无 N+1）。
  Future<List<ErrorQuestionItem>> getRichErrorItems(
    String mode, {
    Set<int>? bankIds,
  }) async {
    final rows = await _db.getErrorQuestionsWithStats(mode, bankIds: bankIds);
    if (rows.isEmpty) return const [];
    final ids = rows.map((r) => r['id'] as int).toList();
    final cards = await _db.getFsrsCardsByIds(ids);
    final bookmarked = await _db.getBookmarkedQuestionIds(ids);
    final bankNameById = {for (final b in _banks) if (b.id != null) b.id!: b.name};
    return rows.map((m) {
      final q = Question.fromMap(m);
      return ErrorQuestionItem(
        question: q,
        bankName: bankNameById[q.bankId] ?? '题库 #${q.bankId}',
        answered: (m['answered_count'] as int?) ?? 0,
        correct: (m['correct_count'] as int?) ?? 0,
        wrong: (m['wrong_count'] as int?) ?? 0,
        lastAnsweredAt: m['last_answered_at'] as String?,
        card: q.id == null ? null : cards[q.id],
        isBookmarked: q.id != null && bookmarked.contains(q.id),
      );
    }).toList();
  }

  // ======================== v1.0.2 对齐里程碑：打标签 / 改判 / 隐藏今日 ========================

  /// 未打知识标签的题目数（全库，设置页入口角标）
  Future<int> getUntaggedQuestionCount() => _db.getUntaggedQuestionCount();

  /// 未打知识标签的题目列表（全库，批处理上限）
  Future<List<Question>> getUntaggedQuestions({int limit = 200}) =>
      _db.getUntaggedQuestions(limit: limit);

  /// 更新题目知识点标签
  Future<void> updateQuestionKnowledgePoint(int questionId, String kp) =>
      _db.updateQuestionKnowledgePoint(questionId, kp);

  /// 改判一条作答记录（会话统计 + FSRS 同步修正）
  Future<void> rejudgeAnswerRecord(int recordId, bool isCorrect) async {
    await _db.rejudgeAnswerRecord(recordId, isCorrect);
    await bumpStatsRevision();
  }

  /// 隐藏今日全部作答记录
  Future<int> hideTodayRecords() async {
    final n = await _db.hideTodayRecords();
    await bumpStatsRevision();
    return n;
  }

  /// 恢复被隐藏的今日作答记录
  Future<int> restoreTodayRecords() async {
    final n = await _db.restoreTodayRecords();
    await bumpStatsRevision();
    return n;
  }

  /// 今日被隐藏记录条数
  Future<int> getHiddenTodayRecordCount() => _db.getHiddenTodayRecordCount();

  // ======================== v1.0.2 对齐里程碑：错题导出 JSON ========================

  /// 导出错题为 .json 题库文件（带 format 标记），返回 `(文件路径, 题数)`；
  /// 无题可导出时返回 `(null, 0)`。
  ///
  /// 排序与筛选都在 SQL 里做（默认「错得最多」= `ORDER BY wrong_count DESC`），
  /// 不把全量题拉到 Dart 再排。
  ///
  /// - [window]：按最近一次作答时间过滤，`'7d'` / `'30d'`
  /// - [recentFirst]：true = 最近做过的在前；默认错得最多的在前
  /// - [questionIds]：自定义选题导出
  /// - [knowledgePoint]：只导出某个知识点（「最薄弱点」导出走这里）
  /// - [includeStats]：给每题附 `stats` / `fsrs` 元数据。**向后兼容**：
  ///   导入侧只读已知键、忽略未知键，所以带统计的导出文件仍可被当前版本导入。
  Future<(String?, int)> exportErrorQuestionsJson(
    String mode, {
    Set<int>? bankIds,
    Set<int>? questionIds,
    String? knowledgePoint,
    String? window,
    bool recentFirst = false,
    bool includeStats = false,
  }) async {
    final rows = await _db.getErrorQuestionsWithStats(
      mode,
      bankIds: bankIds,
      questionIds: questionIds,
      knowledgePoint: knowledgePoint,
      window: window,
      recentFirst: recentFirst,
    );
    if (rows.isEmpty) return (null, 0);

    // 只有需要统计时才批量取 FSRS 卡（一次 IN 查询，不是逐题）
    Map<int, FSRSCardState> cards = const {};
    if (includeStats) {
      final ids = rows.map((r) => r['id'] as int).toList();
      cards = await _db.getFsrsCardsByIds(ids);
    }

    // v12：导出错题带图（图片是题目的一部分，导出文件可再导入回猫卷）
    final imageMap = await _db
        .getImagesForQuestions(rows.map((m) => m['id'] as int? ?? -1).toList());
    final list = rows.map((m) {
      final q = Question.fromMap(m);
      final images = imageMap[q.id] ?? const <QuestionImage>[];
      final entry = <String, dynamic>{
        'title': q.title,
        'options': q.options,
        'correct_answer': q.correctAnswer,
        'analysis': q.analysis,
        'question_type': q.questionType,
        'knowledge_point': q.knowledgePoint,
        if (q.chapter != null && q.chapter!.isNotEmpty) 'chapter': q.chapter,
        if (q.material != null && q.material!.isNotEmpty)
          'material': q.material,
        if (q.groupKey != null && q.groupKey!.isNotEmpty)
          'group_key': q.groupKey,
        if (q.groupOrder != null) 'group_order': q.groupOrder,
        if (q.occlusionJson != null && q.occlusionJson!.isNotEmpty)
          'occlusion_json': q.occlusionJson,
        if (images.isNotEmpty)
          'images': [
            for (final img in images)
              {
                'position': img.position,
                'mime': img.mime,
                'width': img.width,
                'height': img.height,
                'data_b64': base64Encode(img.content),
              },
          ],
      };
      if (includeStats) {
        entry['stats'] = {
          'answered': (m['answered_count'] as int?) ?? 0,
          'correct': (m['correct_count'] as int?) ?? 0,
          'wrong': (m['wrong_count'] as int?) ?? 0,
          'last_answered_at': m['last_answered_at'],
        };
        final card = q.id == null ? null : cards[q.id];
        if (card != null) {
          entry['fsrs'] = {
            'stability': card.stability,
            'difficulty': card.difficulty,
            'review_count': card.reviewCount,
            'last_review_at': card.lastReviewAt.toIso8601String(),
            'next_review_at': card.nextReviewAt.toIso8601String(),
          };
        }
      }
      return entry;
    }).toList();

    final stamp = DateTime.now();
    final json = const JsonEncoder.withIndent('  ').convert({
      'format': BankFileService.formatMarker,
      'name': '错题导出_${stamp.millisecondsSinceEpoch}',
      'count': list.length,
      'exported_at': stamp.toIso8601String(),
      'filter': {
        'mode': mode,
        if (window != null) 'window': window,
        if (knowledgePoint != null) 'knowledge_point': knowledgePoint,
      },
      'questions': list,
    });
    // 落在用户能找到的目录（见 [ExportStorage]），文件名带毫秒 + 亚毫秒，
    // 同一毫秒内连续导出两次不会互相覆盖。
    final name = '错题导出_${stamp.millisecondsSinceEpoch}'
        '${stamp.microsecond % 1000}';
    final dir = await ExportStorage.resolve();
    // 同一时钟读数内连导两次不互覆盖（两份都留）
    final file = _uniqueExportFile(dir, name, 'json');
    await file.writeAsString(json);
    return (file.path, list.length);
  }

  /// 生成打印用的错题练习卷（.docx），返回 `(文件路径, 题数)`；无题时 `(null, 0)`。
  ///
  /// 导出文件落盘去重：名字已被占用就加 -1/-2 后缀（两份都留）。
  /// 时间戳名在同一时钟读数内会撞车，靠存在性检查兜底
  static File _uniqueExportFile(Directory dir, String base, String ext) {
    var file = File('${dir.path}${Platform.pathSeparator}$base.$ext');
    var n = 1;
    while (file.existsSync()) {
      file = File('${dir.path}${Platform.pathSeparator}$base-$n.$ext');
      n++;
    }
    return file;
  }

  /// 与 [exportErrorQuestionsJson] 共用同一套范围筛选（bankIds / questionIds /
  /// knowledgePoint / window / recentFirst），差别只在**产物**：
  /// JSON 是给猫卷自己再导入用的，docx 是给学生打印纸质题目的。
  /// 两种 [DocxAnswerPlacement] 的内容完全一样，只有答案块的位置不同。
  Future<(String?, int)> exportErrorQuestionsDocx(
    String mode, {
    Set<int>? bankIds,
    Set<int>? questionIds,
    String? knowledgePoint,
    String? window,
    bool recentFirst = false,
    required DocxAnswerPlacement placement,
    String? subtitle,
  }) async {
    final rows = await _db.getErrorQuestionsWithStats(
      mode,
      bankIds: bankIds,
      questionIds: questionIds,
      knowledgePoint: knowledgePoint,
      window: window,
      recentFirst: recentFirst,
    );
    if (rows.isEmpty) return (null, 0);
    final questions = rows.map((m) => Question.fromMap(m)).toList();
    // v12：配图随题打印（图片是题目的一部分）
    final withImages = await _withImages(questions);

    final bytes = DocxExportService.build(
      questions: withImages,
      placement: placement,
      subtitle: subtitle,
    );
    final stamp = DateTime.now();
    final name = '错题练习_${stamp.millisecondsSinceEpoch}'
        '${stamp.microsecond % 1000}';
    final dir = await ExportStorage.resolve();
    // 同一时钟读数内连导两次不互覆盖（两份都留）
    final file = _uniqueExportFile(dir, name, 'docx');
    await file.writeAsBytes(bytes, flush: true);
    return (file.path, questions.length);
  }

  /// 批量取逐题作答统计（做过几次 / 正确数）。一次聚合查询，供错题列表与卡片使用。
  Future<Map<int, (int total, int correct)>> getQuestionStatsByIds(
          List<int> questionIds) =>
      _db.getQuestionStatsByIds(questionIds);

  /// 错题卡片数据：题目 + 作答次数/正确数 + FSRS 卡。
  ///
  /// 两条批量查询（题目+统计一条、FSRS 一条），**避免 N+1**；
  /// 卡片上要显示的「做过几次 / 正确率 / 下次复习」都来自这里。
  Future<
      List<
          ({
            Question question,
            int answered,
            int correct,
            FSRSCardState? card
          })>> getErrorQuestionCards(
    String mode, {
    Set<int>? bankIds,
    String? window,
    bool recentFirst = false,
  }) async {
    final rows = await _db.getErrorQuestionsWithStats(
      mode,
      bankIds: bankIds,
      window: window,
      recentFirst: recentFirst,
    );
    if (rows.isEmpty) return const [];
    final ids = rows.map((r) => r['id'] as int).toList();
    final cards = await _db.getFsrsCardsByIds(ids);
    return rows.map((m) {
      final q = Question.fromMap(m);
      return (
        question: q,
        answered: (m['answered_count'] as int?) ?? 0,
        correct: (m['correct_count'] as int?) ?? 0,
        card: q.id == null ? null : cards[q.id],
      );
    }).toList();
  }

  // ======================== 统计 ========================

  Future<void> _loadHomeStats() async {
    _homeStats = await _statsService.getHomeStats();
    notifyListeners();
  }

  Future<void> refreshWeaknessAnalysis() async {
    if (_aiService == null) return;

    final bankAccuracies = await _statsService.getBankAccuracies();
    final overallAccuracy = await _db.getOverallAccuracy();

    if (bankAccuracies.isEmpty) {
      _weaknessAnalysis = '暂无刷题数据，开始你的第一次刷题吧！';
    } else {
      _weaknessAnalysis = await _aiService!.generateWeaknessAnalysis(
        bankAccuracies
            .map((b) => {
                  'bank_name': b.bankName,
                  'total': b.total,
                  'correct': b.correct,
                })
            .toList(),
        overallAccuracy,
      );
    }
    notifyListeners();
  }

  /// 生成刷题小结
  Future<String> generateSessionSummary(QuizSession session) async {
    // 未配置 Key 时给出明确指引：与「网络/接口失败」区分开，
    // 否则用户会去排查网络，而实际只是没填 Key（其他入口同款口径）
    if (!_settings.isConfigured) {
      return '请先在设置中配置 API Key 后再生成小结。';
    }
    if (_aiService == null) return '';
    final result = await _aiService!.generateSessionSummary(
      session.totalQuestions,
      session.correctCount,
      session.wrongCount,
      session.durationSeconds,
    );
    // v1.0.2 对齐里程碑：失败统一提示
    if (_isAiError(result)) return '小结生成失败，请检查网络或 API 配置后重试。';
    return result;
  }

  /// AI 错误串判定（AI请求失败/AI服务返回错误/解析生成失败）
  bool _isAiError(String s) =>
      s.startsWith('AI请求失败') ||
      s.startsWith('AI服务返回错误') ||
      s.contains('解析生成失败');

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelAnalysisStream();
    clearSubjectiveGrades();
    _aiService?.dispose();
    super.dispose();
  }
}

/// 后台导入任务类型（v1.27）
enum ImportTaskKind { json, sample, docxParse }

/// 后台导入完成结果：主壳据此弹「导入完成」提示（仅一次，
/// 消费后清除）；docxParse 成功时引导去预览确认页。
class ImportTaskResult {
  final ImportTaskKind kind;
  final bool success;
  final String message;
  final int questionCount;

  const ImportTaskResult({
    required this.kind,
    required this.success,
    required this.message,
    this.questionCount = 0,
  });
}

/// 单道主观题的流式/后台 AI 精批状态。
class SubjectiveAiGradeState {
  const SubjectiveAiGradeState({
    required this.userAnswer,
    required this.loading,
    required this.rawText,
    this.header,
    this.error,
  });

  final String userAnswer;
  final bool loading;
  final String rawText;
  final AiGradeHeader? header;
  final String? error;
}
