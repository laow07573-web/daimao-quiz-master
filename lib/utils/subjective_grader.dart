import 'dart:math' as math;

import '../services/quiz_service.dart';

/// 主观题（名解 / 简答 / 问答）单条采分点及本地命中状态。
class SubjectivePoint {
  const SubjectivePoint({
    required this.index,
    required this.text,
    required this.keywords,
    required this.hitKeywords,
    required this.autoHit,
    required this.score,
  });

  final int index;

  /// 该条采分点原文
  final String text;

  /// 提取出的核心词（术语 / 实词片段）
  final List<String> keywords;

  /// 用户作答中命中的核心词
  final List<String> hitKeywords;

  /// 本地预评是否自动勾选（命中核心词或字符 Bigram 相似度达标）
  final bool autoHit;

  /// 该条采分点本地匹配度（0.0 ~ 1.0）
  final double score;
}

/// 0ms 本地主观题预评结果。
class SubjectiveEvalResult {
  const SubjectiveEvalResult({
    required this.points,
    required this.coverage,
    required this.recommendedRating,
    required this.isOralRecall,
  });

  /// 拆解后的采分点清单
  final List<SubjectivePoint> points;

  /// 综合得分 / 采分点覆盖率（0.0 ~ 1.0）
  final double coverage;

  /// 推荐的 FSRS 四档评分：1=忘了(Again), 2=模糊(Hard), 3=记得(Good), 4=秒答(Easy)
  final int recommendedRating;

  /// true = 用户未输入文字，选择「口述 / 直接核对采分点」
  final bool isOralRecall;

  int get hitCount => points.where((p) => p.autoHit).length;

  /// 按用户手动调整后的勾选状态重新计算推荐 FSRS 档位。
  static int recommendRatingForRatio(double ratio, {bool exactFull = false}) {
    if (exactFull || ratio >= 0.92) return 4; // 秒答 Easy
    if (ratio >= 0.65) return 3; // 记得 Good
    if (ratio >= 0.35) return 2; // 模糊 Hard
    return 1; // 忘了 Again
  }
}

/// AI 流式精批首行协议解析结果。
///
/// 约定 AI 首行输出 `SCORE: 8/10 | PASS` 或 `SCORE: 4/10 | FAIL`（兼容全角冒号/竖线），
/// 收到前 10 个 token 即可提前翻牌定分，无需等整段点评流式结束。
class AiGradeHeader {
  const AiGradeHeader({
    required this.score,
    required this.maxScore,
    required this.passed,
    required this.body,
  });

  final double score;
  final double maxScore;
  final bool passed;

  /// 剥离首行协议后的纯点评正文
  final String body;

  double get ratio => maxScore > 0 ? (score / maxScore).clamp(0.0, 1.0) : 0.0;

  int get suggestedRating =>
      SubjectiveEvalResult.recommendRatingForRatio(ratio);
}

/// 主观题（名解 / 简答 / 问答）0ms 本地采分点拆解与预评引擎。
///
/// 设计目标：
///   1. 零网络依赖、零延迟（<5ms），完全离线可用；
///   2. 兼容各种格式的参考答案（序号分点、分号/句号长段、短术语）；
///   3. 兼顾「核心术语命中」与「字符 Bigram 相似度」，减少同义改写误杀；
///   4. 解析 AI 精批首行协议，实现前 10 token 极速出分。
class SubjectiveGrader {
  const SubjectiveGrader._();

  /// 是否属于主观题题型
  static bool isSubjectiveType(String type) =>
      type == 'ming_jie' || type == 'jian_da' || type == 'jie_da';

  /// 常见中文虚词/连接词（不作为核心采分关键词）
  static const Set<String> _stopWords = {
    '是指',
    '指的是',
    '就是',
    '因为',
    '所以',
    '可以',
    '能够',
    '以及',
    '或者',
    '并且',
    '同时',
    '主要',
    '一般',
    '通常',
    '具有',
    '包括',
    '属于',
    '一种',
    '一个',
    '进行',
    '发生',
    '产生',
    '形成',
    '导致',
    '引起',
    '作用',
    '过程',
    '状态',
    '现象',
    '特征',
    '特点',
    '表现',
    '方法',
    '方式',
    '原则',
    '问题',
    '情况',
    '内容',
    '部分',
    '方面',
    '阶段',
    '由于',
    '通过',
    '对于',
    '关于',
    '按照',
    '根据',
    '称为',
    '叫做',
    '又称',
    '简称',
    '即',
  };

  /// 把参考答案拆成 1..8 条可勾选的采分点。
  static List<String> splitKeyPoints(String referenceAnswer) {
    final raw = referenceAnswer.replaceAll('\r\n', '\n').trim();
    if (raw.isEmpty) return const [];

    // 保护 LaTeX 公式块与行内公式，避免多行矩阵、分段函数或式内的 `1)`/`(1)`/`;` 被误拆
    final protectedBlocks = <String>[];
    final normalized = raw.replaceAllMapped(
      RegExp(
        r'\$\$[\s\S]*?\$\$'
        r'|\\\[[\s\S]*?\\\]'
        r'|\\\([\s\S]*?\\\)'
        r'|\\begin\{([A-Za-z*]+)\}[\s\S]*?\\end\{\1\}'
        r'|\$(?!\s)[^\$\n]+?(?<!\s)\$',
      ),
      (m) {
        final idx = protectedBlocks.length;
        protectedBlocks.add(m.group(0)!);
        return '\uE000M$idx\uE001';
      },
    );

    String restoreBlocks(String s) {
      if (protectedBlocks.isEmpty) return s;
      return s.replaceAllMapped(
        RegExp(r'\uE000M(\d+)\uE001'),
        (m) => protectedBlocks[int.parse(m.group(1)!)],
      );
    }

    // 1) 优先识别显式编号分点：1. / （1）/ (1) / ① / 一、 / 换行条目
    final numberedSplit = normalized
        .replaceAllMapped(
          RegExp(
              r'(?<!^)(?:\n+|\s*)(?=(?:\d+(?:\.(?!\d)|[、．\)])|[（(]\d+[）)]|[①②③④⑤⑥⑦⑧⑨⑩]|[一二三四五六七八九十]+[、．]))'),
          (_) => '\n',
        )
        .split('\n')
        .map(_cleanPointLead)
        .where((s) => s.isNotEmpty)
        .toList();

    List<String> points;
    if (numberedSplit.length >= 2) {
      points = numberedSplit;
    } else {
      // 2) 无显式编号：按分号、换行拆；若仍为单段长文本再按句号拆
      final semiSplit = normalized
          .split(RegExp(r'[\n；;]+'))
          .map(_cleanPointLead)
          .where((s) => s.isNotEmpty)
          .toList();
      if (semiSplit.length >= 2) {
        points = semiSplit;
      } else {
        final sentenceSplit = normalized
            .split(RegExp(r'[。！？]+'))
            .map(_cleanPointLead)
            .where((s) => s.isNotEmpty)
            .toList();
        points = sentenceSplit.isNotEmpty ? sentenceSplit : [normalized];
      }
    }

    // 3) 仅把无显式编号的极短碎片（≤2 字）并回相邻要点；
    //    显式分点（如 1. 要点甲；2. 要点乙）哪怕 3 字也应保留独立采分点。
    final hasExplicitNumbering = numberedSplit.length >= 2;
    final merged = <String>[];
    for (final p in points) {
      if (!hasExplicitNumbering && merged.isNotEmpty && p.length <= 2) {
        merged[merged.length - 1] = '${merged.last}；$p';
      } else {
        merged.add(p);
      }
    }
    if (merged.length > 8) {
      final head = merged.sublist(0, 7);
      final tail = merged.sublist(7).join('；');
      return [...head, tail].map(restoreBlocks).toList();
    }
    return merged.map(restoreBlocks).toList();
  }

  static String _cleanPointLead(String raw) {
    return raw
        .trim()
        .replaceFirst(
            RegExp(
                r'^(?:[（(]\d+[）)]|\d+(?:\.(?!\d)|[）)、．])|[①②③④⑤⑥⑦⑧⑨⑩]|[一二三四五六七八九十]+[、．]|[-•·])\s*'),
            '')
        .replaceFirst(RegExp(r'[；;。，,\s]+$'), '')
        .trim();
  }

  /// 从单条采分点提取核心术语/短语（英文缩写、数值、中文 2~6 字实词段）。
  static List<String> extractKeywords(String pointText) {
    // 剥离常见 LaTeX 结构控制命令，避免把 begin/vmatrix/end 等命令词误当采分关键词
    final cleanedInput = pointText
        .replaceAll(RegExp(r'\\(?:begin|end)\{[^{}]*\}'), ' ')
        .replaceAll(
            RegExp(
                r'\\(?:d?t?frac|sqrt|left|right|text|mathrm|mathbf|boldsymbol|operatorname|cdot|times|quad|qquad|limits|displaystyle)\b'),
            ' ');
    final result = <String>[];
    final seen = <String>{};

    void addToken(String tok) {
      final t = tok.trim();
      if (t.length < 2) return;
      final key = t.toUpperCase();
      if (_stopWords.contains(t) || seen.contains(key)) return;
      seen.add(key);
      result.add(t);
    }

    // 1) 英文术语 / 缩写 / 化学式 / 数值（如 IgM, FSRS-5, PaCO2, 90%）
    for (final m in RegExp(r'[A-Za-z][A-Za-z0-9\-+]{1,16}|\d+(?:\.\d+)?%?')
        .allMatches(cleanedInput)) {
      addToken(m.group(0)!);
    }

    // 2) 中文短语：先按标点与常见虚词/介词切块，再抽关键片段
    final zhChunks = cleanedInput
        .split(RegExp(
            r'[，。！？；：、（）()【】《》“”"\s,.;:!?/\-—·]|(?:是指|指的是|称为|叫做|由于|因为|所以|可以|能够|以及|或者|并且|同时|主要|一般|通常|具有|包括|属于|通过|对于|关于|中的|的|了|与|和|及|在|是|为|有|被|对|将|把)'))
        .map((s) => s.trim())
        .where((s) => RegExp(r'[\u4e00-\u9fff]').hasMatch(s))
        .toList();

    for (final chunk in zhChunks) {
      final pureZh = chunk.replaceAll(RegExp(r'[^\u4e00-\u9fff]'), '');
      if (pureZh.length < 2) continue;
      if (pureZh.length <= 6) {
        addToken(pureZh);
      } else {
        // 长中文短语取首尾 3 字核心词，兼顾“主语+宾语”
        addToken(pureZh.substring(0, 3));
        addToken(pureZh.substring(pureZh.length - 3));
      }
    }

    // 兜底：整句太短或全被过滤时，取去标点后的原文
    if (result.isEmpty) {
      final clean = QuizService.stripPunct(pointText);
      if (clean.isNotEmpty) result.add(clean);
    }
    return result.take(6).toList();
  }

  /// 计算字符 Bigram 集合的召回覆盖率（用户作答覆盖了多少参考文本的 2-gram）。
  static double bigramRecall(String userClean, String refClean) {
    if (userClean.isEmpty || refClean.isEmpty) return 0;
    if (userClean == refClean || userClean.contains(refClean)) return 1.0;
    if (refClean.length == 1) return userClean.contains(refClean) ? 1.0 : 0.0;

    final userBigrams = <String>{};
    for (var i = 0; i < userClean.length - 1; i++) {
      userBigrams.add(userClean.substring(i, i + 2));
    }
    final refBigrams = <String>{};
    for (var i = 0; i < refClean.length - 1; i++) {
      refBigrams.add(refClean.substring(i, i + 2));
    }
    if (refBigrams.isEmpty) return 0;
    var hit = 0;
    for (final bg in refBigrams) {
      if (userBigrams.contains(bg)) hit++;
    }
    return hit / refBigrams.length;
  }

  /// 0ms 本地预评主入口。
  ///
  /// - [userAnswer] 为空串表示「口述/脑内回忆后直接看答案核对」，此时所有要点默认未勾选，
  ///   由用户按自己回忆情况一键勾选并评分。
  static SubjectiveEvalResult evaluate({
    required String referenceAnswer,
    required String userAnswer,
  }) {
    final rawPoints = splitKeyPoints(referenceAnswer);
    final userTrim = userAnswer.trim();
    final isOral = userTrim.isEmpty;
    final userClean = QuizService.stripPunct(userTrim);
    final refClean = QuizService.stripPunct(referenceAnswer);

    if (rawPoints.isEmpty) {
      return SubjectiveEvalResult(
        points: const [],
        coverage: 0,
        recommendedRating: 2,
        isOralRecall: isOral,
      );
    }

    final points = <SubjectivePoint>[];
    var scoreSum = 0.0;
    for (var i = 0; i < rawPoints.length; i++) {
      final text = rawPoints[i];
      final kws = extractKeywords(text);
      if (isOral) {
        points.add(SubjectivePoint(
          index: i,
          text: text,
          keywords: kws,
          hitKeywords: const [],
          autoHit: false,
          score: 0,
        ));
        continue;
      }

      final pointClean = QuizService.stripPunct(text);
      final hitKws = <String>[];
      for (final kw in kws) {
        final kwClean = QuizService.stripPunct(kw);
        if (kwClean.isNotEmpty && userClean.contains(kwClean)) {
          hitKws.add(kw);
        }
      }
      final kwRatio = kws.isEmpty ? 0.0 : hitKws.length / kws.length;
      final bgRatio = bigramRecall(userClean, pointClean);
      final combined = (kwRatio * 0.70 + bgRatio * 0.30).clamp(0.0, 1.0);
      final autoHit = combined >= 0.45 ||
          (kws.isNotEmpty && hitKws.length >= math.max(1, (kws.length * 0.5).ceil()));

      scoreSum += combined;
      points.add(SubjectivePoint(
        index: i,
        text: text,
        keywords: kws,
        hitKeywords: hitKws,
        autoHit: autoHit,
        score: combined,
      ));
    }

    if (isOral) {
      return SubjectiveEvalResult(
        points: points,
        coverage: 0,
        recommendedRating: 3, // 口述对照默认温和推荐「记得」，由用户自选
        isOralRecall: true,
      );
    }

    final exactFull = userClean.isNotEmpty && userClean == refClean;
    final pointHitRatio =
        points.where((p) => p.autoHit).length / points.length;
    final avgScore = scoreSum / points.length;
    final coverage = exactFull
        ? 1.0
        : (pointHitRatio * 0.55 + avgScore * 0.45).clamp(0.0, 1.0);

    return SubjectiveEvalResult(
      points: points,
      coverage: coverage,
      recommendedRating: SubjectiveEvalResult.recommendRatingForRatio(
        coverage,
        exactFull: exactFull,
      ),
      isOralRecall: false,
    );
  }

  /// 解析 AI 精批流式输出的首行定分协议（`SCORE: 8/10 | PASS`）。
  /// 在首行还未完整吐完时返回 null，一旦首行换行到达立即返回。
  static AiGradeHeader? parseAiGradeHeader(String rawText) {
    final trimmed = rawText.trimLeft();
    if (trimmed.isEmpty) return null;
    final nlIdx = trimmed.indexOf('\n');
    final firstLine = (nlIdx == -1 ? trimmed : trimmed.substring(0, nlIdx)).trim();
    final match = RegExp(
      r'^[\s*_>#`\-]*SCORE\s*[:：]\s*(\d+(?:\.\d+)?)\s*/\s*(\d+(?:\.\d+)?)\s*[|｜]\s*(PASS|FAIL)',
      caseSensitive: false,
    ).firstMatch(firstLine);
    if (match == null) return null;
    final score = double.tryParse(match.group(1)!) ?? 0;
    final maxScore = double.tryParse(match.group(2)!) ?? 10;
    final passed = match.group(3)!.toUpperCase() == 'PASS';
    final body = nlIdx == -1 ? '' : trimmed.substring(nlIdx + 1).trimLeft();
    return AiGradeHeader(
      score: score,
      maxScore: maxScore,
      passed: passed,
      body: body,
    );
  }
}