import 'dart:math';

/// FSRS-5 简化实现：Free Spaced Repetition Scheduler
///
/// 参考: https://github.com/open-spaced-repetition/fsrs4anki
///
/// 每道错题维护一个 FSRSCardState，记录：
///   - stability: 记忆稳定性（天），越大 = 忘得越慢
///   - difficulty: 题目难度 (1.0 ~ 10.0，越大越难)
///   - next_review_at: 下次应复习的时间
///
/// 答题后调用 schedule() 更新状态，自动计算下一次复习时间。
///
/// P1-4 修正（本文件）：
///   - 难度更新：ΔD = −w[6]·(G−3)，再做向初始难度的均值回归
///     （修复前 `D + w[4]·(0 − w[3])` = D − 56.25，恒被钳到下限 2.0，
///     即「答错后难度变成最低」，与注释语义相反）
///   - 间隔：由遗忘曲线 R(t) = retention^(t/S) 反解 t = S·ln(r)/ln(0.9)，
///     再乘难度因子 (11 − D)/6
///     （修复前 `S·(9·(1/D) − 1)` 在 D≥9 时为负 → 高难度卡间隔恒 1 天）
///
/// P1-4 稳健性补口（外部输入没设防 → 实测 37334 天级间隔）：
///   - 非法 stability（0 / 负 / NaN / Infinity）按 initCard 语义重建该卡
///   - 非法 difficulty（越界 / NaN / Infinity）清洗到 [2,10] 或该档初值
///   - 间隔硬上限 3650 天（10 年），任何输入都不会把复习计划排到百年后
class FSRSService {
  FSRSService._();

  /// 请求保留率（目标：90% 的题目在复习时能答对）
  static const double _requestRetention = 0.9;

  /// FSRS-5 默认权重
  static const List<double> _w = [
    0.5701,
    1.4436,
    4.1383,
    10.9353,
    5.1442,
    1.2002,
    0.6423,
    1.3217,
    0.0457,
    1.5151,
    0.1575,
    1.4249,
    2.4068,
    0.0423,
    0.3148,
    1.2502,
    0.1652,
    0.8310,
    1.7699,
  ];

  /// 间隔下限：任何合法 S/D 下，下次复习至少 1 天后
  static const double _minIntervalDays = 1.0;

  /// 间隔上限：10 年（3650 天）。
  ///
  /// 依据：S 的存储上限是 36500 天（100 年），而间隔还要乘难度因子
  /// (11−D)/6（D=2 时 1.5 倍），会把上限继续放大到 54750 天；t12 探针里
  /// S 被 NaN 链抬到 36500 后即算出 37334 天。给间隔本身定死上限，
  /// 保证「任何输入都不会把复习计划排到百年后」。
  /// 取 10 年而不是 1 年：成熟卡的真实稳定性可达数年，1 年会抹平
  /// 「越熟间隔越长」的单调性；10 年 ≥ 任何真实备考周期，且在
  /// S ≤ 3650·6/(11−D) 的范围内不改变既有取值（既有用例最大 S=36500、
  /// 典型 S ≤ 30，取值分别为饱和值与 45 天以内的原值）。
  static const double _maxIntervalDays = 3650.0;

  /// 难度上下限：沿用本 App 既有存储口径（FSRS 规范为 [1,10]，
  /// 这里保持历史 [2,10]，仅钳制数值、不涉及字段/表结构）
  static const double _minDifficulty = 2.0;
  static const double _maxDifficulty = 10.0;

  /// 均值回归权重（FSRS-5 规范中为 w[7]，定义域 [0, 1)）。
  ///
  /// 本文件的权重表在 [7] 位是 1.3217，越界；直接代入会得到
  ///   D' = 1.3217·D0(4) + (1 − 1.3217)·(D + ΔD)
  ///      = 1.3217·D0(4) − 0.3217·(D + ΔD)
  /// 相当于把当日难度项取了负号 —— 这正是「Again 之后难度被钉在下限 2.0」
  /// 的另一半成因（P1-4）。规范域外的权重没有可用语义，因此回落到表内
  /// 同量级的小系数 [8]=0.0457（与 fsrs4anki 公开默认参数中均值回归系数
  /// 的量级一致）：保留「轻微向初始难度回拉」的语义，又不影响 rating
  /// 单调性。_w 权重表数值本身未改动（P1-4 约束）。
  static final double _meanReversionWeight =
      (_w[7] >= 0 && _w[7] < 1) ? _w[7] : _w[8];

  /// 评分归一化：FSRS 只有 Again/Hard/Good/Easy 四档。
  /// 越界评分按边界处理，避免 _w[rating−1] 越界、ΔD 被异常评分放大。
  static int _grade(int rating) => rating < 1 ? 1 : (rating > 4 ? 4 : rating);

  /// 外来行守卫：稳定性是否可参与运算。
  /// 同步快照 / 手工改库可能带来 0 / 负数 / NaN / Infinity 的 stability。
  static bool _isUsableStability(double stability) =>
      stability.isFinite && stability > 0;

  /// 外来行守卫：难度清洗。
  ///   非有限值（NaN / ±Infinity）→ 该评分档的 FSRS 初始难度 D0(G)；
  ///   越界（<2 或 >10）→ 钳到 [2,10]；合法值原样返回。
  /// 注意 Dart 的 `NaN.clamp(a, b)` 会返回**上限**（compareTo 把 NaN 视为
  /// 最大值），所以必须先显式挡掉非有限值。
  static double _sanitizedDifficulty(double difficulty, int grade) {
    if (!difficulty.isFinite) return _initDifficulty(grade);
    return difficulty.clamp(_minDifficulty, _maxDifficulty);
  }

  /// 复习计数：外来行的计数可能是负数等非法值，按 0 起算再 +1
  static int _nextReviewCount(int reviewCount) =>
      (reviewCount < 0 ? 0 : reviewCount) + 1;

  /// 按 initCard 语义重建一张「记忆状态不可用」的外来坏卡：
  /// 直接复用 initCard（单一事实来源），只把 reviewCount 按原行口径 +1。
  static FSRSCardState _rebuildCard(
      FSRSCardState card, int grade, DateTime now) {
    final rebuilt = initCard(card.questionId, now, rating: grade);
    return FSRSCardState(
      questionId: rebuilt.questionId,
      stability: rebuilt.stability,
      difficulty: rebuilt.difficulty,
      reviewCount: _nextReviewCount(card.reviewCount),
      lastReviewAt: rebuilt.lastReviewAt,
      nextReviewAt: rebuilt.nextReviewAt,
    );
  }

  /// FSRS-5 初始难度：D0(G) = w[4] − e^(w[5]·(G−1)) + 1，钳制到 [2,10]
  static double _initDifficulty(int grade) =>
      (_w[4] - exp(_w[5] * (grade - 1)) + 1)
          .clamp(_minDifficulty, _maxDifficulty);

  /// FSRS-5 难度更新：
  ///   ΔD = −w[6]·(G − 3)   → Again(G=1) 得 ΔD = +1.2846，难度上升；
  ///                            Easy(G=4) 得负值，难度下降
  ///   D' = wmr·D0(4) + (1 − wmr)·(D + ΔD)   → 向初始难度做均值回归
  /// 结果钳制到 [2,10]（不再出现「恒定被钳到 2.0」）。
  static double _nextDifficulty(double difficulty, int grade) {
    final deltaD = -_w[6] * (grade - 3);
    final reverted = _meanReversionWeight * _initDifficulty(4) +
        (1 - _meanReversionWeight) * (difficulty + deltaD);
    return reverted.clamp(_minDifficulty, _maxDifficulty);
  }

  /// 稳定性 → 下次间隔（天）。FSRS 遗忘曲线 R(t) = retention^(t/S) 的反解：
  ///   t(S) = S · ln(retention) / ln(0.9)
  /// 目标保留率 0.9 时该式恰为 t = S（与 FSRS 官方 I(S) = S/FACTOR·
  /// (retention^(1/DECAY) − 1) 在 retention=0.9 时等价），故稳定性越高间隔越长。
  ///
  /// 难度因子：保留原式「难度越高间隔越短」的产品意图，但把
  /// `9·(1/D) − 1`（D=10 时为 −0.1：间隔变负数、再被兜成恒定 1 天）
  /// 换成在 D∈[2,10] 上恒正的线性因子 (11 − D)/6
  /// （D=5 为中性 1.0，D=2 → 1.5，D=10 → 1/6），单调且不会退化。
  ///
  /// 返回值恒在 [1, 3650] 天：合法的 S>0 / D∈[2,10] 下间隔随 S、D 连续变化，
  /// 既不是常数，也不会小于 1 天；非法输入则按下面的守卫降级。
  static double nextIntervalDays(double stability, double difficulty) {
    // 外来行守卫（与 schedule 同口径；本函数不知道评分档，故取更保守的缺省）：
    //   S 非正 / 非有限 → 视为「没有记忆状态」，取最小的 FSRS 初值
    //     S0(Again)=w[0]（0.5701 天），即按最短间隔排期；
    //   D 非有限 → 取难度中位 5.0（难度因子恰为 1.0，既不放大也不缩短）；
    //   D 越界 → 钳到 [2,10]。
    final s = _isUsableStability(stability) ? stability : _w[0];
    final d = difficulty.isFinite
        ? difficulty.clamp(_minDifficulty, _maxDifficulty)
        : 5.0;
    final targetDays = s * (log(_requestRetention) / log(0.9));
    final difficultyFactor = (11.0 - d) / 6.0;
    final days = targetDays * difficultyFactor;
    if (days.isNaN) return _minIntervalDays; // 不可计算 → 最保守（1 天）
    if (days < _minIntervalDays) return _minIntervalDays;
    if (days > _maxIntervalDays) return _maxIntervalDays; // 含 +Infinity 溢出
    return days;
  }

  /// 创建一张新卡的初始 FSRS 状态（确定性，不再使用未播种的随机数）。
  ///
  /// FSRS-5 初值：S0(G) = w[G−1]、D0(G) = w[4] − e^(w[5]·(G−1)) + 1。
  /// 本 App 在「首次作答」（无论对错）时建卡（app_state.dart 的
  /// _updateFSRSIfNeeded），调用方传入本次评分 [rating]；默认仍按 G=1
  /// （Again）取初值，兼容既有调用点。
  static FSRSCardState initCard(
    int questionId,
    DateTime now, {
    int rating = 1,
  }) {
    final grade = _grade(rating);
    final initStability = _w[grade - 1];
    final initDifficulty = _initDifficulty(grade);
    final intervalDays =
        nextIntervalDays(initStability, initDifficulty).round();
    return FSRSCardState(
      questionId: questionId,
      stability: initStability,
      difficulty: initDifficulty,
      reviewCount: 0,
      lastReviewAt: now,
      nextReviewAt: now.add(Duration(days: intervalDays)),
    );
  }

  /// 根据评分更新卡的状态
  ///
  /// [rating]: 1=Again(又忘了), 2=Hard(困难), 3=Good(正常), 4=Easy(简单)
  /// [reactionMs]: 答题反应时间（毫秒），用于微调
  static FSRSCardState schedule(
    FSRSCardState card,
    int rating,
    DateTime now, {
    int reactionMs = 3000,
  }) {
    final grade = _grade(rating);

    // ===== 外来行守卫（P1-4 补口）=====
    // 同步快照 / 手工改库可能带来非法的记忆状态，不能直接参与乘除：
    // stability = 0 时 pow(0, −w[10]) = Infinity，再与 (e^(w[11]·(1−R)) − 1) = 0
    // 相乘得 NaN；而 Dart 的 NaN.clamp 取上限，于是 S 被抬到 36500、
    // 间隔 37334 天（t12 探针观测项 ①）。
    // 语义选择：**稳定性无效（0 / 负 / NaN / Infinity）即视为该行没有记忆状态，
    // 按 initCard 语义重建该卡**（S0(G)=w[G−1]、D0(G)=w[4]−e^(w[5](G−1))+1），
    // 等价于「这道题的第一次复习」：结果可解释、可复现，且不依赖任何
    // 从坏值推出来的中间量。难度越界只是数值异常（记忆状态仍在），
    // 所以只清洗、不重建。
    if (!_isUsableStability(card.stability)) {
      return _rebuildCard(card, grade, now);
    }

    final S = card.stability;
    final D = _sanitizedDifficulty(card.difficulty, grade);
    final elapsedDays =
        max(0.0, now.difference(card.lastReviewAt).inMilliseconds / 86400000.0);
    final R = elapsedDays > 0 && S > 0
        ? exp(log(_requestRetention) * elapsedDays / S)
        : 1.0;

    // 难度：ΔD = −w[6]·(G−3) + 向初始难度均值回归（见 _nextDifficulty）
    final newD = _nextDifficulty(D, grade);

    double newS;
    if (grade == 1) {
      // Again（遗忘）按 FSRS-5 遗忘后稳定性公式重置：
      // S'_f = w[11] · D^(−w[12]) · ((S+1)^w[13] − 1) · e^(w[14]·(1−R))
      // 防止成熟卡（如 S=60 天）遗忘后仍按 S*0.6423 排到 30+ 天后。
      final cappedS = min(S, 36500.0);
      final postLapse = _w[11] *
          pow(newD, -_w[12]) *
          (pow(cappedS + 1.0, _w[13]) - 1.0) *
          exp(_w[14] * (1.0 - R));
      newS = max(min(postLapse, S * _w[6]), 0.15);
    } else {
      // 成功回答：稳定性按
      // S' = S·(1 + w[9]·(11−D)·S^(−w[10])·(e^(w[11]·(1−R)) − 1)) 增长
      final sGrowth =
          _w[9] * (11 - newD) * pow(S, -_w[10]) * (exp(_w[11] * (1 - R)) - 1);
      newS = S * (1 + sGrowth);
      if (grade == 2) {
        newS = min(newS, S * 1.2); // Hard 上限
      } else if (grade == 4) {
        newS *= _w[15]; // Easy 加成
      }
    }

    // 输出守卫：极小但合法的 S（如 1e-300）也会让 pow(S, −w[10]) 溢出为
    // Infinity，与 (e^(w[11]·(1−R)) − 1) 的 0 相乘得 NaN，再被 NaN.clamp
    // 抬到上限 36500。算不出有限正数时退化为该评分档的 FSRS 初值 S0(G)。
    if (!newS.isFinite || newS <= 0) {
      newS = _w[grade - 1];
    }

    // 限幅
    newS = newS.clamp(0.01, 36500.0);

    final intervalDays = nextIntervalDays(newS, newD).round();

    return FSRSCardState(
      questionId: card.questionId,
      stability: newS,
      difficulty: newD,
      reviewCount: _nextReviewCount(card.reviewCount),
      lastReviewAt: now,
      nextReviewAt: now.add(Duration(days: intervalDays)),
    );
  }

  /// 根据答题正确性 + 反应时间自动推断 FSRS 评分
  ///
  /// 无需用户手动评分，从行为推断：
  ///   答错                   → 1 (Again)
  ///   答对 + 反应 ≥ 10 秒    → 2 (Hard)
  ///   答对 + 反应 3~10 秒    → 3 (Good)
  ///   答对 + 反应 < 3 秒     → 4 (Easy)
  static int inferRating(bool isCorrect, int reactionMs) {
    if (!isCorrect) return 1; // Again
    if (reactionMs < 3000) return 4; // Easy
    if (reactionMs < 10000) return 3; // Good
    return 2; // Hard
  }

  /// 卡片是否到期需要复习（自然日口径：截止今日 23:59:59 均视为今日到期）
  static bool isDue(FSRSCardState card, DateTime now) {
    final endOfToday = DateTime(now.year, now.month, now.day, 23, 59, 59, 999);
    return !card.nextReviewAt.isAfter(endOfToday);
  }
}

/// FSRS 卡片状态（对应数据库 fsrs_cards 表）
class FSRSCardState {
  final int questionId;
  final double stability;
  final double difficulty;
  final int reviewCount;
  final DateTime lastReviewAt;
  final DateTime nextReviewAt;

  const FSRSCardState({
    required this.questionId,
    required this.stability,
    required this.difficulty,
    required this.reviewCount,
    required this.lastReviewAt,
    required this.nextReviewAt,
  });

  Map<String, dynamic> toMap() => {
        'question_id': questionId,
        'stability': stability,
        'difficulty': difficulty,
        'review_count': reviewCount,
        'last_review_at': lastReviewAt.toIso8601String(),
        'next_review_at': nextReviewAt.toIso8601String(),
      };

  factory FSRSCardState.fromMap(Map<String, dynamic> map) {
    return FSRSCardState(
      questionId: map['question_id'] as int,
      stability: (map['stability'] as num).toDouble(),
      difficulty: (map['difficulty'] as num).toDouble(),
      reviewCount: map['review_count'] as int? ?? 0,
      lastReviewAt: DateTime.parse(map['last_review_at'] as String),
      nextReviewAt: DateTime.parse(map['next_review_at'] as String),
    );
  }

  @override
  String toString() =>
      'FSRSCard(qid=$questionId, S=${stability.toStringAsFixed(2)}d, '
      'D=${difficulty.toStringAsFixed(2)}, next=${nextReviewAt.toString().substring(0, 10)})';
}
