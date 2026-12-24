import 'dart:convert';

import '../utils/cloze_parser.dart';
import '../utils/question_image_tokens.dart';
import 'question.dart';

/// 笔记保存时自动捕获的完整题目信息快照。
///
/// 随 [QuestionNoteMeta] 一同存放在既有 `settings` 表的 `q_note_meta_<qid>` JSON 中
/// （零 Schema 变动，随加密备份全量迁移）。即使原题或所属题库后续被修改/删除，
/// 「我的笔记」与 Obsidian 导出依然能完整还原题干、材料、选项、答案、解析、章节、知识点与配图数。
class QuestionNoteSnapshot {
  const QuestionNoteSnapshot({
    required this.questionId,
    required this.bankId,
    required this.bankName,
    this.bankSubject,
    required this.questionType,
    required this.title,
    this.options = const [],
    required this.correctAnswer,
    this.analysis,
    this.material,
    this.chapter,
    this.knowledgePoint,
    this.source,
    this.imageCount = 0,
    this.capturedAt,
  });

  final int questionId;
  final int bankId;
  final String bankName;
  final String? bankSubject;
  final String questionType;
  final String title;
  final List<String> options;
  final String correctAnswer;
  final String? analysis;
  final String? material;
  final String? chapter;
  final String? knowledgePoint;
  final String? source;
  final int imageCount;
  final DateTime? capturedAt;

  factory QuestionNoteSnapshot.fromQuestion(
    Question q, {
    required String bankName,
    String? bankSubject,
    int? imageCount,
    DateTime? capturedAt,
  }) {
    return QuestionNoteSnapshot(
      questionId: q.id ?? 0,
      bankId: q.bankId,
      bankName: bankName,
      bankSubject: bankSubject,
      questionType: q.questionType,
      title: q.title,
      options: List<String>.unmodifiable(q.options),
      correctAnswer: q.correctAnswer,
      analysis: q.analysis,
      material: q.material,
      chapter: q.chapter,
      knowledgePoint: q.knowledgePoint,
      source: q.source,
      imageCount: imageCount ?? q.images.length,
      capturedAt: capturedAt ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toMap() => {
        'question_id': questionId,
        'bank_id': bankId,
        'bank_name': bankName,
        if (bankSubject != null && bankSubject!.trim().isNotEmpty)
          'bank_subject': bankSubject!.trim(),
        'question_type': questionType,
        'title': title,
        'options': options,
        'correct_answer': correctAnswer,
        if (analysis != null && analysis!.trim().isNotEmpty)
          'analysis': analysis,
        if (material != null && material!.trim().isNotEmpty)
          'material': material,
        if (chapter != null && chapter!.trim().isNotEmpty) 'chapter': chapter,
        if (knowledgePoint != null && knowledgePoint!.trim().isNotEmpty)
          'knowledge_point': knowledgePoint,
        if (source != null && source!.trim().isNotEmpty) 'source': source,
        if (imageCount > 0) 'image_count': imageCount,
        if (capturedAt != null) 'captured_at': capturedAt!.toIso8601String(),
      };

  static QuestionNoteSnapshot? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final title = raw['title'];
    if (title is! String) return null;
    final qid = raw['question_id'];
    final bid = raw['bank_id'];
    final optsRaw = raw['options'];
    final opts = optsRaw is List
        ? optsRaw.map((e) => e.toString()).toList(growable: false)
        : const <String>[];
    final imgRaw = raw['image_count'];
    final imgCount = imgRaw is int ? imgRaw : int.tryParse('$imgRaw') ?? 0;
    final capRaw = raw['captured_at'];
    return QuestionNoteSnapshot(
      questionId: qid is int ? qid : int.tryParse('$qid') ?? 0,
      bankId: bid is int ? bid : int.tryParse('$bid') ?? 0,
      bankName: (raw['bank_name'] as String?)?.trim().isNotEmpty == true
          ? (raw['bank_name'] as String).trim()
          : '已归档题库',
      bankSubject: _nonEmpty(raw['bank_subject']),
      questionType: (raw['question_type'] as String?)?.trim().isNotEmpty == true
          ? (raw['question_type'] as String).trim()
          : 'single_choice',
      title: title,
      options: opts,
      correctAnswer: (raw['correct_answer'] as String?) ?? '',
      analysis: _nonEmpty(raw['analysis']),
      material: _nonEmpty(raw['material']),
      chapter: _nonEmpty(raw['chapter']),
      knowledgePoint: _nonEmpty(raw['knowledge_point']),
      source: _nonEmpty(raw['source']),
      imageCount: imgCount < 0 ? 0 : imgCount,
      capturedAt: capRaw is String ? DateTime.tryParse(capRaw) : null,
    );
  }

  static String? _nonEmpty(dynamic v) {
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  /// 从快照重建完整 [Question] 对象（原题被删后用于展示与导出）。
  Question toQuestion() => Question(
        id: questionId,
        bankId: bankId,
        title: title,
        options: options,
        correctAnswer: correctAnswer,
        analysis: analysis,
        questionType: questionType,
        source: source,
        knowledgePoint: knowledgePoint,
        chapter: chapter,
        material: material,
        createdAt: (capturedAt ?? DateTime.now()).toIso8601String(),
      );

  /// 生成完整原题 Markdown 块（供侧滑笔记本「插入原题」使用）。
  String toMarkdownBlock({bool includeAnswer = true}) {
    final q = toQuestion();
    final metaParts = <String>[
      q.typeLabel,
      if (bankName.trim().isNotEmpty) bankName.trim(),
      if (chapter != null && chapter!.trim().isNotEmpty) chapter!.trim(),
      if (knowledgePoint != null && knowledgePoint!.trim().isNotEmpty)
        knowledgePoint!.trim(),
      if (imageCount > 0) '原题含 $imageCount 张配图',
    ];
    final buf = StringBuffer()
      ..writeln('### 原题（${metaParts.join(' · ')}）');

    if (material != null && material!.trim().isNotEmpty) {
      buf.writeln();
      for (final line in stripImageTokens(material!).trim().split('\n')) {
        buf.writeln('> 材料：$line');
      }
    }

    final cleanStem = ClozeParser.stripSyntax(stripImageTokens(title)).trim();
    buf.writeln();
    buf.writeln(cleanStem);

    if (options.isNotEmpty) {
      buf.writeln();
      for (var i = 0; i < options.length; i++) {
        final letter = String.fromCharCode(65 + i);
        buf.writeln('- **$letter.** ${stripImageTokens(options[i]).trim()}');
      }
    }

    if (includeAnswer) {
      buf.writeln();
      buf.writeln(
        '**参考答案：** ${correctAnswer.trim().isEmpty ? '（未填写）' : correctAnswer.trim()}',
      );
      if (analysis != null && analysis!.trim().isNotEmpty) {
        buf.writeln();
        buf.writeln('> **题库解析：**');
        for (final line in stripImageTokens(analysis!).trim().split('\n')) {
          buf.writeln('> $line');
        }
      }
    }

    return buf.toString().trimRight();
  }
}

/// 单题本地笔记的元数据（星级重要度、更新时间、自定义学科归类、完整题目快照）。
/// 存放在既有 `settings` 表中（键 `q_note_meta_<questionId>`），零 Schema 改动。
class QuestionNoteMeta {
  const QuestionNoteMeta({
    this.stars = 0,
    this.updatedAt,
    this.customSubject,
    this.snapshot,
  });

  /// 重要度评分：0 表示未评级，1~5 表示星级。
  final int stars;

  /// 最近一次保存/修改时间。
  final DateTime? updatedAt;

  /// 可选自定义学科（用于归类调整或后续扩展）。
  final String? customSubject;

  /// 完整题目信息快照（保证原题改动或删除后笔记仍携带完整题目上下文）。
  final QuestionNoteSnapshot? snapshot;

  int get clampedStars => stars.clamp(0, 5);

  QuestionNoteMeta copyWith({
    int? stars,
    DateTime? updatedAt,
    String? customSubject,
    bool clearCustomSubject = false,
    QuestionNoteSnapshot? snapshot,
    bool clearSnapshot = false,
  }) {
    return QuestionNoteMeta(
      stars: (stars ?? this.stars).clamp(0, 5),
      updatedAt: updatedAt ?? this.updatedAt,
      customSubject:
          clearCustomSubject ? null : (customSubject ?? this.customSubject),
      snapshot: clearSnapshot ? null : (snapshot ?? this.snapshot),
    );
  }

  Map<String, dynamic> toMap() => {
        'stars': clampedStars,
        if (updatedAt != null) 'updated_at': updatedAt!.toIso8601String(),
        if (customSubject != null && customSubject!.trim().isNotEmpty)
          'custom_subject': customSubject!.trim(),
        if (snapshot != null) 'snapshot': snapshot!.toMap(),
      };

  String toJson() => jsonEncode(toMap());

  static QuestionNoteMeta fromJson(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const QuestionNoteMeta();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const QuestionNoteMeta();
      final s = decoded['stars'];
      final stars = s is int ? s : int.tryParse('$s') ?? 0;
      final ts = decoded['updated_at'];
      final updatedAt = ts is String ? DateTime.tryParse(ts) : null;
      final cs = decoded['custom_subject'];
      final customSubject =
          cs is String && cs.trim().isNotEmpty ? cs.trim() : null;
      final snap = QuestionNoteSnapshot.fromMap(decoded['snapshot']);
      return QuestionNoteMeta(
        stars: stars.clamp(0, 5),
        updatedAt: updatedAt,
        customSubject: customSubject,
        snapshot: snap,
      );
    } catch (_) {
      return const QuestionNoteMeta();
    }
  }
}

/// 完整的单题本地笔记记录（含关联题目、题库信息、完整快照与合并后的有效学科）。
class QuestionNoteRecord {
  const QuestionNoteRecord({
    required this.question,
    required this.bankName,
    this.bankSubject,
    required this.content,
    this.stars = 0,
    this.updatedAt,
    this.customSubject,
    required this.effectiveSubject,
    this.snapshot,
    this.isArchivedQuestion = false,
  });

  final Question question;
  final String bankName;
  final String? bankSubject;
  final String content;
  final int stars;
  final DateTime? updatedAt;
  final String? customSubject;
  final String effectiveSubject;
  final QuestionNoteSnapshot? snapshot;

  /// 当原题已从题库删除、当前记录依赖保存时的快照完整还原时为 true。
  final bool isArchivedQuestion;

  String get typeLabel => question.typeLabel;

  int get imageCount => snapshot?.imageCount ?? question.images.length;
}

/// 解析笔记的最终学科名：
/// customSubject > bankSubject > bankName > 未分类，最后应用用户合并映射。
String resolveEffectiveSubject({
  String? customSubject,
  String? bankSubject,
  required String bankName,
  Map<String, String> merges = const {},
}) {
  final raw = (customSubject != null && customSubject.trim().isNotEmpty)
      ? customSubject.trim()
      : (bankSubject != null && bankSubject.trim().isNotEmpty)
          ? bankSubject.trim()
          : (bankName.trim().isNotEmpty ? bankName.trim() : '未分类');
  var current = raw;
  final visited = <String>{};
  while (merges.containsKey(current) && visited.add(current)) {
    final target = merges[current]!.trim();
    if (target.isEmpty) break;
    current = target;
  }
  return current;
}
