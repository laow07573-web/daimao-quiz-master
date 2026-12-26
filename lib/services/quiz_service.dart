import 'dart:async';
import '../models/question.dart';
import '../models/question_bank.dart';
import '../models/quiz_session.dart';
import '../models/answer_record.dart';
import '../utils/answer_normalizer.dart';
import '../utils/math_answer_matcher.dart';
import 'database_service.dart';
import 'debug_log_service.dart';

/// 出题排序模式
enum QuizOrderMode {
  /// 智能排序：FSRS 到期 > 薄弱/错题 > 未做新题 > 已掌握熟题
  smart,

  /// 按原题库顺序（导入序号 `id ASC`）
  original,
}

class QuizService {
  final DatabaseService _db = DatabaseService.instance;

  /// v1.0.2 设计审查修复：会话计数夹取上限提为命名常量
  static const int maxSessionCount = 1 << 30;

  // 当前会话状态
  QuizSession? _currentSession;
  List<Question> _questions = [];
  int _currentIndex = 0;
  DateTime? _answerStartTime; // 当前题目开始计时
  DateTime? _activeSegmentStart;
  int _accumulatedDurationSeconds = 0;
  bool _persistSession = true;
  final Map<int, AnswerRecord> _ephemeralRecords = {};

  bool get _isPersisted => _persistSession && _currentSession?.id != null;

  QuizSession? get currentSession => _currentSession;
  List<Question> get questions => _questions;
  int get currentIndex => _currentIndex;
  int get totalQuestions => _questions.length;
  Question? get currentQuestion =>
      _currentIndex < _questions.length && _currentIndex >= 0
          ? _questions[_currentIndex]
          : null;
  bool get isLastQuestion => _currentIndex >= _questions.length - 1;
  bool get hasNext => _currentIndex < _questions.length - 1;
  bool get hasPrevious => _currentIndex > 0;
  DateTime? get answerStartTime => _answerStartTime;
  int get answerReactionMs =>
      _answerStartTime != null
          ? DateTime.now().difference(_answerStartTime!).inMilliseconds
          : 0;
  void markAnswerStart() => _answerStartTime = DateTime.now();

  /// 开始新的刷题会话
  /// [persistSession] 为 false 时不落库（练习/背题模式不产生会话行，
  /// 避免「退出后本次练习记录将不保存」的幽灵会话）
  Future<void> startQuiz({
    required List<int> bankIds,
    required String mode,
    required int questionCount,
    List<QuestionBank>? allBanks,
    bool noShuffle = false,
    QuizOrderMode? orderMode,
    Set<String>? questionTypes,
    bool persistSession = true,
    List<Question>? presetQuestions,
  }) async {
    // 从指定题库抽取题目（original 保持题库原始顺序，smart 按掌握度优先级出题）。
    // v1.0.2 设计审查修复：LIMIT 下推数据库，不再全量加载后内存截断。
    //
    // v1.30 循序渐进模式：调用方已按「题库原顺序 + 题号区间」取好题，
    // 用 presetQuestions 直接传入，避免二次查询打乱顺序。
    final effectiveTypes = (questionTypes != null && questionTypes.isNotEmpty)
        ? questionTypes
        : null;
    final effectiveOrder =
        orderMode ?? (noShuffle ? QuizOrderMode.original : QuizOrderMode.smart);
    var fetched = presetQuestions ??
        (effectiveOrder == QuizOrderMode.original
            ? await _db.getQuestionsByBanks(
                bankIds,
                random: false,
                limit: questionCount,
                questionTypes: effectiveTypes,
              )
            : await _db.getQuestionsByBanksSmart(
                bankIds,
                limit: questionCount,
                questionTypes: effectiveTypes,
              ));
    if (presetQuestions == null && fetched.isNotEmpty) {
      final groupKeysByBank = <int, Set<String>>{};
      final seenIds = <int>{};
      for (final q in fetched) {
        if (q.id != null) seenIds.add(q.id!);
        final gk = q.groupKey?.trim();
        if (gk != null && gk.isNotEmpty) {
          groupKeysByBank.putIfAbsent(q.bankId, () => {}).add(gk);
        }
      }
      if (groupKeysByBank.isNotEmpty) {
        final siblings = await _db.getQuestionsByGroupKeys(groupKeysByBank);
        final combined = <Question>[...fetched];
        for (final s in siblings) {
          if (effectiveTypes != null &&
              !effectiveTypes.contains(s.questionType)) {
            continue;
          }
          if (s.id == null || seenIds.add(s.id!)) {
            combined.add(s);
          }
        }
        fetched = combined;
      }
    }
    _questions = clusterCompoundQuestions(fetched);
    _accumulatedDurationSeconds = 0;
    _activeSegmentStart = DateTime.now();

    // v1.0.2 设计审查修复：空题库不创建会话（避免 0 题幽灵会话
    // 污染最近会话/历史列表与统计）
    if (_questions.isEmpty) {
      _currentSession = null;
      _currentIndex = 0;
      _answerStartTime = DateTime.now();
      DebugLogService.instance.log('SESSION', '所选题库无题目，未创建会话');
      return;
    }

    // 创建会话
    _persistSession = persistSession;
    _ephemeralRecords.clear();
    _currentSession = QuizSession(
      bankIds: bankIds.join(','),
      mode: mode,
      totalQuestions: _questions.length,
      startTime: DateTime.now().toIso8601String(),
    );

    if (persistSession) {
      // 开始新会话前，清空上一次未完成会话的断档记录（会话行/题目顺序/题库关联）：
      // 用户已开始新一轮答题，旧的中断会话不再可续刷。
      // 空题库不建会话时不会走到这里，旧会话仍可续刷
      await _db.deleteUnfinishedSessions();
      _currentSession = QuizSession(
        id: await _db.insertSession(_currentSession!),
        bankIds: _currentSession!.bankIds,
        mode: _currentSession!.mode,
        totalQuestions: _currentSession!.totalQuestions,
        startTime: _currentSession!.startTime,
      );
      // v1.0.2 七项改进：会话题目顺序 + 题库关联（断点续刷/历史副标题用）
      await _db.insertSessionBanks(_currentSession!.id!, bankIds);
      await _db.insertSessionQuestions(_currentSession!.id!, _questions);
    }

    DebugLogService.instance.log('SESSION', '新会话 id=${_currentSession!.id} start=${_currentSession!.startTime} questions=${_currentSession!.totalQuestions}');
    _currentIndex = 0;
    _answerStartTime = DateTime.now();
  }

  /// 复合材料题（同 groupKey）成簇保序：
  /// 即使随机抽题，也会把同一材料下的所有小题聚在一起并按 [Question.groupOrder] 升序排列，
  /// 防止病例/阅读理解的 1、2、3 小题被打散到整套卷子各处。
  static List<Question> clusterCompoundQuestions(List<Question> input) {
    if (input.length <= 1) return input;
    final hasAnyGroup =
        input.any((q) => q.groupKey != null && q.groupKey!.trim().isNotEmpty);
    if (!hasAnyGroup) return input;

    final byGroup = <String, List<Question>>{};
    for (final q in input) {
      final gk = q.groupKey?.trim();
      if (gk != null && gk.isNotEmpty) {
        final clusterId = '${q.bankId}::$gk';
        byGroup.putIfAbsent(clusterId, () => []).add(q);
      }
    }
    for (final list in byGroup.values) {
      list.sort((a, b) {
        final ao = a.groupOrder ?? (a.id ?? 0);
        final bo = b.groupOrder ?? (b.id ?? 0);
        return ao.compareTo(bo);
      });
    }

    final emitted = <String>{};
    final out = <Question>[];
    for (final q in input) {
      final gk = q.groupKey?.trim();
      if (gk == null || gk.isEmpty) {
        out.add(q);
      } else {
        final clusterId = '${q.bankId}::$gk';
        if (emitted.add(clusterId)) {
          out.addAll(byGroup[clusterId]!);
        }
      }
    }
    return out;
  }

  /// 共享答案判定（刷题与练习共用）
  /// - 单选/判断：忽略大小写与首尾空白；判断题归一（√/×/T/F/正确/错误 → 对/错）
  /// - 多选：集合比较（忽略顺序与分隔符）
  /// - 填空：逐空去标点比对，空数不一致判错
  /// - 名解/简答/问答：去标点后包含匹配，答案过短判错
  /// - 空答案一律判错
  static bool judgeAnswer(Question question, String userAnswer) {
    final correctAnswer = question.correctAnswer.trim();
    final normalizedUser = userAnswer.trim();
    if (normalizedUser.isEmpty) return false;
    if (correctAnswer.isEmpty) return false;

    if (question.questionType == 'true_false') {
      // 判断题输入归一：对/√/正确/T/TRUE ↔ 错/×/错误/F/FALSE
      final u = _normalizeTrueFalse(normalizedUser);
      final c = _normalizeTrueFalse(correctAnswer);
      if (u == null || c == null) return false;
      return u == c;
    }

    if (question.questionType == 'multi_choice') {
      // 多选集合比较：忽略顺序与分隔符（A,C / C、A / c a / AC）。
      // 统一经 normalizeChoiceAnswer 归一，避免旧数据 "A、C" 被 extractChoiceLetters 截断尾项。
      final correctSet = _parseChoiceSet(normalizeChoiceAnswer(correctAnswer));
      final userSet = _parseChoiceSet(normalizeChoiceAnswer(normalizedUser));
      if (correctSet.isEmpty || userSet.isEmpty) return false;
      return setEquals(correctSet, userSet);
    }

    if (question.questionType == 'single_choice') {
      // 旧数据兜底：答案存成「A. 因为…」或「答案：A」时，用户点 A 仍应判对。
      final c = normalizeChoiceAnswer(correctAnswer);
      return normalizedUser.toUpperCase() == c.toUpperCase();
    }

    if (question.questionType == 'fill_blank' || question.questionType == 'cloze') {
      // 填空：两侧按同一组分隔符拆空（括号内部的逗号/顿号/分号不拆空），
      // 逐空去标点 + 忽略大小写比对，同时支持括号别名（如「杜勒小体（Döhle 小体）」
      // 或「供者（献血者）」，答出括号外主体、括号内别名或完整写法均判对）。
      final correctParts = _splitBlankParts(_stripThousandsCommas(correctAnswer));
      final userParts = _splitBlankParts(_stripThousandsCommas(normalizedUser));
      if (correctParts.isNotEmpty &&
          correctParts.length == userParts.length &&
          List.generate(
            correctParts.length,
            (i) => _matchFillBlankPart(userParts[i], correctParts[i]),
          ).every((v) => v)) {
        return true;
      }
      // 数值填空兜底（如 3/4 == 0.75 == 75%、9.8 m/s² == 9.8m/s^2）
      return MathAnswerMatcher.isEquivalent(normalizedUser, correctAnswer);
    }

    if (question.questionType == 'calc') {
      if (MathAnswerMatcher.isEquivalent(normalizedUser, correctAnswer)) {
        return true;
      }
      return stripPunct(normalizedUser) == stripPunct(correctAnswer);
    }

    if (question.questionType == 'ming_jie' ||
        question.questionType == 'jian_da' ||
        question.questionType == 'jie_da') {
      // 名解/简答/问答：去除标点后做包含匹配；
      // 恰好 3 字（如"细胞壁"）精确相等时豁免"过短判错"限制
      final userClean = stripPunct(normalizedUser);
      final correctClean = stripPunct(correctAnswer);
      if (userClean.isNotEmpty && userClean == correctClean) return true;
      return userClean.length > 3 &&
          (correctClean.contains(userClean) || userClean.contains(correctClean));
    }

    return normalizedUser.toUpperCase() == correctAnswer.toUpperCase();
  }

  /// 填空题剥离千分位逗号（如 1,000 -> 1000），避免被 _blankSeparator 当成两空
  static String _stripThousandsCommas(String raw) {
    final re = RegExp(r'(?<=\d),(?=\d{3}(?:[^\d]|$))');
    var out = raw;
    while (re.hasMatch(out)) {
      out = out.replaceAll(re, '');
    }
    return out;
  }

  /// 填空答案分隔符：中文分号（AI 解析多空答案）+ 逗号/顿号（导入归一）。
  static final RegExp _blankSeparator = RegExp(r'[；;，,、]');

  /// 括号别名正则：匹配中英文括号内的补充说明/同义别名（如 `（Döhle 小体）`、`(献血者)`）。
  static final RegExp _parenGroupPattern = RegExp(r'[（(]([^（）()]+)[）)]');

  /// 仅在括号深度为 0 时按分隔符拆空，避免 `供者（献血者、给血者）` 被误拆成两空。
  static List<String> _splitBlankParts(String raw) {
    final parts = <String>[];
    final buf = StringBuffer();
    var depth = 0;
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (ch == '(' || ch == '（') {
        depth++;
        buf.write(ch);
      } else if (ch == ')' || ch == '）') {
        if (depth > 0) depth--;
        buf.write(ch);
      } else if (depth == 0 && _blankSeparator.hasMatch(ch)) {
        final seg = buf.toString().trim();
        if (stripPunct(seg).isNotEmpty) parts.add(seg);
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    final tail = buf.toString().trim();
    if (stripPunct(tail).isNotEmpty) parts.add(tail);
    return parts;
  }

  /// 单空比对：支持精确相等、括号外主体、括号内别名（含 `/`、`、`、`或` 并列别名）及数值等价。
  static bool _matchFillBlankPart(String userRaw, String correctRaw) {
    final u = stripPunct(userRaw);
    final c = stripPunct(correctRaw);
    if (u.isEmpty || c.isEmpty) return false;
    if (u == c) return true;

    // 从标准答案中抽取可接受的候选集合：完整答案 + 去括号主体 + 括号内各别名
    if (_parenGroupPattern.hasMatch(correctRaw)) {
      final outside =
          stripPunct(correctRaw.replaceAll(_parenGroupPattern, ''));
      if (outside.isNotEmpty && u == outside) return true;
      for (final m in _parenGroupPattern.allMatches(correctRaw)) {
        final insideRaw = (m.group(1) ?? '').trim();
        if (insideRaw.isEmpty) continue;
        final insideClean = stripPunct(insideRaw);
        if (insideClean.isNotEmpty && u == insideClean) return true;
        // 括号内可能以 / 、 ， , ； ; 或 列出多个别名
        for (final alias in insideRaw.split(RegExp(r'[/、，,;；]|或'))) {
          final aClean = stripPunct(alias);
          if (aClean.isNotEmpty && u == aClean) return true;
        }
      }
    }

    // 反向兜底：标准答案无括号但用户自己附带了括号注释（如写「供者（献血者）」对「供者」）
    if (_parenGroupPattern.hasMatch(userRaw)) {
      final userOutside =
          stripPunct(userRaw.replaceAll(_parenGroupPattern, ''));
      if (userOutside.isNotEmpty && userOutside == c) return true;
    }

    return MathAnswerMatcher.isEquivalent(userRaw, correctRaw);
  }

  /// 解析选择题答案字符串为字母集合（忽略顺序/分隔符/大小写）
  static Set<String> _parseChoiceSet(String s) {
    return s
        .split(RegExp(r'[,，、;；\s/]+'))
        .map((e) => e.trim().toUpperCase())
        .where((e) => e.isNotEmpty && RegExp(r'^[A-Z]$').hasMatch(e))
        .toSet();
  }

  /// 判断题输入归一（公开复用，保证 UI 回显与判分口径一致）：返回 '对'/'错'，无法识别返回 null
  static String? normalizeTrueFalse(String s) => _normalizeTrueFalse(s);

  /// 判断题输入归一：返回 '对'/'错'，无法识别返回 null
  static String? _normalizeTrueFalse(String s) {
    final t = s.trim().toUpperCase();
    // 否定类先行（"不正确"/"不对" 含 "正确"/"对" 子串）
    if (t == '不正确' || t == '不对' || t == '错误' || t == '错' ||
        t == '否' || t == 'NO' || t == 'N' ||
        t == '×' || t == '✗' || t == '✘' || t == 'X' ||
        t == 'F' || t == 'FALSE') {
      return '错';
    }
    if (t == '正确' || t == '对' || t == '是' || t == 'YES' || t == 'Y' ||
        t == '√' || t == '✓' || t == '✔' ||
        t == 'T' || t == 'TRUE') {
      return '对';
    }
    // 代码审查修复：文档导入的历史数据里，判断题答案可能直接存成了 A/B
    //（旧解析把「答案：A」原样入库，判断题 UI 又不认 A/B → 怎么答都判错）。
    // A=正确、B=错误；新导入已在解析侧换算成对/错，这里只兜旧数据。
    if (t == 'A') return '对';
    if (t == 'B') return '错';
    return null;
  }

  static bool setEquals(Set<String> a, Set<String> b) {
    if (a.length != b.length) return false;
    return a.containsAll(b);
  }

  /// 提交答案
  /// [isCorrectOverride] 非空时覆盖自动判分（用于主观题采分点自评/AI 精批定分）。
  Future<AnswerRecord> submitAnswer(
    String userAnswer, {
    bool? isCorrectOverride,
  }) async {
    final question = currentQuestion;
    if (question == null || _currentSession == null) {
      throw StateError('没有活跃的刷题会话');
    }

    final isCorrect = isCorrectOverride ?? judgeAnswer(question, userAnswer);

    DebugLogService.instance.logAnswerSubmit(
      userAnswer: userAnswer,
      correctAnswer: question.correctAnswer,
      isCorrect: isCorrect,
      questionType: question.questionType,
      questionTitle: question.title,
    );

    final record = AnswerRecord(
      questionId: question.id!,
      sessionId: _currentSession!.id,
      userAnswer: userAnswer,
      isCorrect: isCorrect,
      answeredAt: DateTime.now().toIso8601String(),
    );

    // 更新会话统计：在 await 前捕获会话快照，防止异步期间切会话/清空导致抛错或错位累加
    final sessionBeforeAwait = _currentSession;
    if (sessionBeforeAwait == null) {
      throw StateError('没有活跃的刷题会话');
    }

    // 非落库模式（练习/背题 persistSession=false）：只在内存记录，不写 SQLite，
    // 防止产生 session_id=NULL 的孤儿记录污染统计与错题本。
    final int? recordId =
        _isPersisted ? await _db.insertAnswerRecord(record) : null;

    // 同步内存会话统计
    if (_currentSession == null || _currentSession!.id != sessionBeforeAwait.id) {
      return AnswerRecord(
        id: recordId,
        questionId: record.questionId,
        sessionId: record.sessionId,
        userAnswer: record.userAnswer,
        isCorrect: record.isCorrect,
        aiAnalysis: record.aiAnalysis,
        answeredAt: record.answeredAt,
      );
    }
    if (isCorrect) {
      _currentSession = QuizSession(
        id: _currentSession!.id,
        bankIds: _currentSession!.bankIds,
        mode: _currentSession!.mode,
        totalQuestions: _currentSession!.totalQuestions,
        correctCount: _currentSession!.correctCount + 1,
        wrongCount: _currentSession!.wrongCount,
        startTime: _currentSession!.startTime,
        endTime: _currentSession!.endTime,
        durationSeconds: _currentSession!.durationSeconds,
        source: _currentSession!.source,
      );
    } else {
      _currentSession = QuizSession(
        id: _currentSession!.id,
        bankIds: _currentSession!.bankIds,
        mode: _currentSession!.mode,
        totalQuestions: _currentSession!.totalQuestions,
        correctCount: _currentSession!.correctCount,
        wrongCount: _currentSession!.wrongCount + 1,
        startTime: _currentSession!.startTime,
        endTime: _currentSession!.endTime,
        durationSeconds: _currentSession!.durationSeconds,
        source: _currentSession!.source,
      );
    }

    final saved = AnswerRecord(
      id: recordId,
      questionId: record.questionId,
      sessionId: record.sessionId,
      userAnswer: record.userAnswer,
      isCorrect: record.isCorrect,
      aiAnalysis: record.aiAnalysis,
      answeredAt: record.answeredAt,
    );
    if (!_isPersisted) {
      _ephemeralRecords[question.id!] = saved;
    }
    return saved;
  }

  /// 重新作答当前题（v1.0.2 完善：返回上一题后允许修改答案）。
  /// 已有记录则更新原记录（不新增，避免污染刷题量统计），
  /// 会话统计与 FSRS 由改判逻辑按新旧结果差量修正。
  Future<AnswerRecord> resubmitAnswer(
    String userAnswer, {
    bool? isCorrectOverride,
    bool skipFsrs = false,
  }) async {
    final question = currentQuestion;
    if (question == null || _currentSession == null) {
      throw StateError('没有活跃的刷题会话');
    }
    final isCorrect = isCorrectOverride ?? judgeAnswer(question, userAnswer);

    // 非落库会话：纯内存更新原记录，不触碰数据库、不对 null session.id 强解包
    if (!_isPersisted) {
      final prev = _ephemeralRecords[question.id!];
      if (prev == null) {
        return await submitAnswer(userAnswer, isCorrectOverride: isCorrect);
      }
      final now = DateTime.now();
      if (prev.isCorrect != isCorrect) {
        adjustSessionCounts(toCorrect: isCorrect);
      }
      final updated = AnswerRecord(
        id: null,
        questionId: question.id!,
        sessionId: null,
        userAnswer: userAnswer,
        isCorrect: isCorrect,
        answeredAt: prev.isCorrect == isCorrect
            ? prev.answeredAt
            : now.toIso8601String(),
      );
      _ephemeralRecords[question.id!] = updated;
      return updated;
    }

    final sessionBeforeAwait = _currentSession!;
    // 首次作答走正常提交路径
    final existing = await _db.getAnswerRecordBySessionQuestion(
        sessionBeforeAwait.id!, question.id!);
    if (_currentSession == null ||
        _currentSession!.id != sessionBeforeAwait.id) {
      return existing ??
          AnswerRecord(
            questionId: question.id!,
            sessionId: sessionBeforeAwait.id,
            userAnswer: userAnswer,
            isCorrect: isCorrect,
            answeredAt: DateTime.now().toIso8601String(),
          );
    }
    if (existing == null) {
      return await submitAnswer(userAnswer, isCorrectOverride: isCorrect);
    }

    final now = DateTime.now();
    final oldCorrect = existing.isCorrect;

    // 先按新旧结果差量修正会话统计 + FSRS（rejudge 读取的是旧记录值；
    // 若先更新记录再修正，oldCorrect 会读到新值导致差量修正被跳过）
    if (oldCorrect != isCorrect) {
      await _db.rejudgeAnswerRecord(existing.id!, isCorrect,
          skipFsrs: skipFsrs);
    }
    // 再更新答案内容。v1.0.2 设计审查修复：同判定时保留原 answered_at，
    // 避免 23:59 作答、次日重答同一答案导致记录跨天漂移
    if (oldCorrect == isCorrect) {
      await _db.updateAnswerRecordAnswer(existing.id!, userAnswer, isCorrect,
          DateTime.tryParse(existing.answeredAt) ?? now);
    } else {
      await _db.updateAnswerRecordAnswer(
          existing.id!, userAnswer, isCorrect, now);
    }

    if (_currentSession == null ||
        _currentSession!.id != sessionBeforeAwait.id) {
      return AnswerRecord(
        id: existing.id,
        questionId: question.id!,
        sessionId: sessionBeforeAwait.id,
        userAnswer: userAnswer,
        isCorrect: isCorrect,
        answeredAt: now.toIso8601String(),
      );
    }

    // 同步内存会话统计（按新旧结果差量调整）
    if (oldCorrect != isCorrect) {
      adjustSessionCounts(toCorrect: isCorrect);
    }

    return AnswerRecord(
      id: existing.id,
      questionId: question.id!,
      sessionId: sessionBeforeAwait.id,
      userAnswer: userAnswer,
      isCorrect: isCorrect,
      answeredAt: now.toIso8601String(),
    );
  }

  /// 移动到下一题
  bool nextQuestion() {
    if (hasNext) {
      _currentIndex++;
      _answerStartTime = DateTime.now();
      return true;
    }
    return false;
  }

  /// 返回上一题
  bool previousQuestion() {
    if (hasPrevious) {
      _currentIndex--;
      _answerStartTime = DateTime.now();
      return true;
    }
    return false;
  }

  /// 直接跳转到指定题号（答题卡/底部圆点跳题用）。
  /// v1.0.2 设计审查修复：单次变更替代 UI 层 while 逐题循环
  /// （O(n) 次 notify + O(n) 次单题统计查询）
  bool jumpToIndex(int index) {
    if (index < 0 || index >= _questions.length || index == _currentIndex) {
      return false;
    }
    _currentIndex = index;
    _answerStartTime = DateTime.now();
    return true;
  }

  /// 改判后同步内存会话计数（DB 已由 rejudgeAnswerRecord 差量修正；
  /// 内存会话需同步调整，否则 endSession 会用陈旧值覆盖 DB）
  void adjustSessionCounts({required bool toCorrect}) {
    final s = _currentSession;
    if (s == null) return;
    _currentSession = QuizSession(
      id: s.id,
      bankIds: s.bankIds,
      mode: s.mode,
      totalQuestions: s.totalQuestions,
      correctCount: (s.correctCount + (toCorrect ? 1 : -1)).clamp(0, maxSessionCount),
      wrongCount: (s.wrongCount + (toCorrect ? -1 : 1)).clamp(0, maxSessionCount),
      startTime: s.startTime,
      endTime: s.endTime,
      durationSeconds: s.durationSeconds,
      source: s.source,
    );
  }

  /// 当前会话是否已有作答记录（退出时用于区分"正常结束"与"放弃"）
  bool get hasAnyAnswers =>
      (_currentSession?.correctCount ?? 0) + (_currentSession?.wrongCount ?? 0) >
      0;

  /// 放弃当前会话：删除会话行与作答记录（练习模式退出/未作答退出），
  /// 兑现「退出后本次练习记录将不保存」的承诺，不产生 0 题幽灵会话
  Future<void> abortSession() async {
    final s = _currentSession;
    _questions = [];
    _currentSession = null;
    _currentIndex = 0;
    _activeSegmentStart = null;
    _accumulatedDurationSeconds = 0;
    _ephemeralRecords.clear();
    if (_persistSession && s?.id != null) {
      await _db.deleteSessionWithRecords(s!.id!);
    }
    _persistSession = true;
  }

  /// 暂停会话（v1.0.2 七项改进：断点续刷）。
  /// 累计本段活跃作答时长，避免跨天续刷按挂钟时间差虚高。
  Future<void> pauseSession() async {
    final s = _currentSession;
    if (s != null && _activeSegmentStart != null) {
      final elapsed = DateTime.now().difference(_activeSegmentStart!).inSeconds;
      if (elapsed > 0) {
        _accumulatedDurationSeconds += elapsed;
      }
      _activeSegmentStart = DateTime.now();
      _currentSession = QuizSession(
        id: s.id,
        bankIds: s.bankIds,
        mode: s.mode,
        totalQuestions: s.totalQuestions,
        correctCount: s.correctCount,
        wrongCount: s.wrongCount,
        startTime: s.startTime,
        endTime: s.endTime,
        durationSeconds: _accumulatedDurationSeconds,
        source: s.source,
      );
      if (_isPersisted) {
        await _db.updateSession(_currentSession!);
      }
    }
    DebugLogService.instance.log('SESSION',
        '暂停会话 id=${_currentSession?.id}（已用 ${_accumulatedDurationSeconds}s，可断点续刷）');
  }

  /// 结束当前会话
  /// [skippedCount] 为本轮主动跳过的题数（不计入 FSRS 与错题本，也不计入正确率分母）。
  Future<QuizSession> endSession({int skippedCount = 0}) async {
    if (_currentSession == null) {
      throw StateError('没有活跃的刷题会话');
    }

    final endTime = DateTime.now();
    final startTime = DateTime.parse(_currentSession!.startTime);
    final int durationSeconds;
    if (_activeSegmentStart != null) {
      final seg = endTime.difference(_activeSegmentStart!).inSeconds;
      final total = _accumulatedDurationSeconds + (seg > 0 ? seg : 0);
      durationSeconds = total < 0 ? 0 : total;
    } else {
      final raw = endTime.difference(startTime).inSeconds;
      durationSeconds = raw < 0 ? 0 : raw;
    }
    _activeSegmentStart = null;
    _accumulatedDurationSeconds = 0;

    final effectiveTotal = skippedCount > 0
        ? (_currentSession!.totalQuestions - skippedCount)
            .clamp(
                _currentSession!.correctCount + _currentSession!.wrongCount,
                _currentSession!.totalQuestions)
        : _currentSession!.totalQuestions;

    DebugLogService.instance.log('SESSION',
        '结束会话 id=${_currentSession!.id} start=$startTime end=$endTime duration=${durationSeconds}s skipped=$skippedCount');

    _currentSession = QuizSession(
      id: _currentSession!.id,
      bankIds: _currentSession!.bankIds,
      mode: _currentSession!.mode,
      totalQuestions: effectiveTotal,
      correctCount: _currentSession!.correctCount,
      wrongCount: _currentSession!.wrongCount,
      startTime: _currentSession!.startTime,
      endTime: endTime.toIso8601String(),
      durationSeconds: durationSeconds,
      source: _currentSession!.source,
    );

    if (_isPersisted) {
      await _db.updateSession(_currentSession!);
      DebugLogService.instance.log('SESSION',
          '已写入 DB: id=${_currentSession!.id} duration=${durationSeconds}s');
    }
    return _currentSession!;
  }

  /// 去除标点、空白符号，统一为纯文本用于比对
  static String stripPunct(String s) {
    return s
        .replaceAll(RegExp(r'^\s*(?:[（(]\d+[)）]\s*|\d+[)）.．、]\s*)'), '')
        .replaceAll(RegExp(r'^[\s]*[①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳][、.\s]*'), '')
        .replaceAll(
            // 字符类分三段 raw 拼接（避免非 raw 字符串吞掉 \s）
            RegExp(r'[，。！？；：、""' +
                r"「」『』【】《》（）·…—\s,.!?;:'" +
                r'\(\)\[\]\\/\-_=+*&^%$#@~`|{}<>]'),
            '')
        .trim()
        .toUpperCase();
  }

  /// 获取单题统计
  Future<Map<String, int>> getQuestionStats(int questionId) async {
    return await _db.getQuestionStats(questionId);
  }

  /// 同步编辑后的题目到当前会话列表，避免判分继续读到编辑前的旧答案/题型。
  void replaceQuestionById(Question updated) {
    if (updated.id == null) return;
    for (var i = 0; i < _questions.length; i++) {
      if (_questions[i].id == updated.id) {
        _questions[i] = updated;
      }
    }
  }

  /// 题库管理删题或删库时同步清理活跃内存会话中的已删题目，防止后续提交触发外键约束崩溃。
  void removeQuestionsMatching(bool Function(Question) test) {
    if (_questions.isEmpty) return;
    final removedIndices = <int>[];
    final retained = <Question>[];
    for (var i = 0; i < _questions.length; i++) {
      final q = _questions[i];
      if (test(q)) {
        removedIndices.add(i);
        if (q.id != null) _ephemeralRecords.remove(q.id);
      } else {
        retained.add(q);
      }
    }
    if (removedIndices.isEmpty) return;
    _questions = retained;
    if (_questions.isEmpty) {
      _currentSession = null;
      _currentIndex = 0;
      _ephemeralRecords.clear();
      return;
    }
    var shift = 0;
    for (final idx in removedIndices) {
      if (idx < _currentIndex) shift++;
    }
    _currentIndex = (_currentIndex - shift).clamp(0, _questions.length - 1);
    if (_currentSession != null) {
      final s = _currentSession!;
      var newCorrect = s.correctCount;
      var newWrong = s.wrongCount;
      if (!_isPersisted) {
        newCorrect = 0;
        newWrong = 0;
        for (final rec in _ephemeralRecords.values) {
          if (rec.isCorrect) {
            newCorrect++;
          } else {
            newWrong++;
          }
        }
      }
      _currentSession = QuizSession(
        id: s.id,
        bankIds: s.bankIds,
        mode: s.mode,
        totalQuestions: _questions.length,
        correctCount: newCorrect.clamp(0, _questions.length),
        wrongCount: newWrong.clamp(0, _questions.length),
        startTime: s.startTime,
        endTime: s.endTime,
        durationSeconds: s.durationSeconds,
        source: s.source,
      );
    }
  }

  /// 从外部加载题目和会话（用于错题重刷等不通过 startQuiz 的场景）
  void loadQuiz({
    required List<Question> questions,
    required QuizSession session,
  }) {
    _questions = List<Question>.of(questions);
    _currentSession = session;
    _persistSession = session.id != null;
    _accumulatedDurationSeconds =
        session.durationSeconds > 0 ? session.durationSeconds : 0;
    _activeSegmentStart = DateTime.now();
    _ephemeralRecords.clear();
    DebugLogService.instance.log('SESSION', '新会话 id=${_currentSession!.id} start=${_currentSession!.startTime} questions=${_currentSession!.totalQuestions}');
    _currentIndex = 0;
    _answerStartTime = DateTime.now();
  }

  /// 重置会话
  void reset() {
    _currentSession = null;
    _questions = [];
    _activeSegmentStart = null;
    _accumulatedDurationSeconds = 0;
    _ephemeralRecords.clear();
    _persistSession = true;
    DebugLogService.instance.log('SESSION', '会话已重置');
    _currentIndex = 0;
  }
}
