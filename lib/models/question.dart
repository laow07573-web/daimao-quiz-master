import 'dart:convert';

import '../utils/image_occlusion.dart';
import 'question_image.dart';

class Question {
  final int? id;
  final int bankId;
  final String title;
  final List<String> options; // ["热带假丝酵母菌", "新型隐球菌", ...] — 无前缀
  final String correctAnswer; // "A" / "B" / "A,C" / "对" / "错"
  final String? analysis;
  final String questionType; // single_choice, multi_choice, true_false
  final String? source;
  final String? knowledgePoint; // 知识点（v1.0.2: schema v5）
  final String? chapter; // 题库章节（F5: 从文件标题行检测）
  final String? material; // P2 复合材料题/A3-A4病例/阅读理解共用材料正文
  final String? groupKey; // P2 共用材料的分组标识（同组小题连贯出题、共享材料）
  final int? groupOrder; // P2 组内小题序号（1 起）
  final String? occlusionJson; // P3 图片遮挡框 JSON（归一化矩形列表）
  final String createdAt;

  /// 配图（v12）：题目内容的一部分，文本流里用 `{{img:N}}` 标位置。
  /// 不进 toMap/fromMap（独立表），按需由 DatabaseService 装载/随 insert 落库。
  final List<QuestionImage> images;

  Question({
    this.id,
    required this.bankId,
    required this.title,
    this.options = const [],
    required this.correctAnswer,
    this.analysis,
    this.questionType = 'single_choice',
    this.source,
    this.knowledgePoint,
    this.chapter,
    this.material,
    this.groupKey,
    this.groupOrder,
    this.occlusionJson,
    required this.createdAt,
    this.images = const [],
  });

  bool get hasMaterial => material != null && material!.trim().isNotEmpty;

  bool get isCloze => questionType == 'cloze';

  bool get isImageOcclusion => questionType == 'image_occlusion';

  bool get isCalc => questionType == 'calc';

  List<OcclusionBox> get occlusionBoxes =>
      OcclusionBox.decodeList(occlusionJson);

  /// 题型中文标签（v1.0.2 设计审查修复：页面中两套映射收敛到此）
  String get typeLabel => switch (questionType) {
        'multi_choice' => '多选',
        'fill_blank' => '填空',
        'cloze' => '挖空',
        'image_occlusion' => '图遮',
        'calc' => '计算',
        'true_false' => '判断',
        'ming_jie' => '名解',
        'jian_da' => '简答',
        'jie_da' => '问答',
        _ => '单选',
      };

  /// 带前缀的选项文本列表：["A. 热带假丝酵母菌", "B. 新型隐球菌", ...]
  List<String> get optionsWithLabels {
    return options.asMap().entries.map((e) {
      final label = _indexToLabel(e.key);
      return '$label. ${e.value}';
    }).toList();
  }

  /// 根据索引获取标签（0→A, 1→B, ... 25→Z）
  static String _indexToLabel(int index) {
    return String.fromCharCode(65 + index);
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'bank_id': bankId,
      'title': title,
      'options': jsonEncode(options),
      'correct_answer': correctAnswer,
      'analysis': analysis,
      'question_type': questionType,
      'source': source,
      'knowledge_point': knowledgePoint,
      'chapter': chapter,
      'material': material,
      'group_key': groupKey,
      'group_order': groupOrder,
      'occlusion_json': occlusionJson,
      'created_at': createdAt,
    };
  }

  factory Question.fromMap(Map<String, dynamic> map) {
    List<String> opts;
    try {
      final raw = map['options'];
      if (raw is String && raw.isNotEmpty) {
        opts = (jsonDecode(raw) as List).map((e) => e.toString()).toList();
      } else if (raw is List) {
        opts = raw.map((e) => e.toString()).toList();
      } else {
        // 兼容旧数据：从 option_a/b/c/d 列读取
        opts = [
          if (map['option_a'] != null && map['option_a'].toString().isNotEmpty)
            map['option_a'].toString(),
          if (map['option_b'] != null && map['option_b'].toString().isNotEmpty)
            map['option_b'].toString(),
          if (map['option_c'] != null && map['option_c'].toString().isNotEmpty)
            map['option_c'].toString(),
          if (map['option_d'] != null && map['option_d'].toString().isNotEmpty)
            map['option_d'].toString(),
        ];
      }
    } catch (_) {
      opts = [];
    }

    return Question(
      id: map['id'] as int?,
      bankId: map['bank_id'] as int,
      title: map['title'] as String,
      options: opts,
      correctAnswer: map['correct_answer'] as String? ?? '',
      analysis: map['analysis'] as String?,
      questionType: map['question_type'] as String? ?? 'single_choice',
      source: map['source'] as String?,
      knowledgePoint: map['knowledge_point'] as String?,
      chapter: map['chapter'] as String?,
      material: map['material'] as String?,
      groupKey: map['group_key'] as String?,
      groupOrder: (map['group_order'] as num?)?.toInt(),
      occlusionJson: map['occlusion_json'] as String?,
      createdAt: map['created_at'] as String? ?? DateTime.now().toIso8601String(),
    );
  }

  Question copyWith({
    int? id,
    int? bankId,
    String? title,
    List<String>? options,
    String? correctAnswer,
    String? analysis,
    String? questionType,
    String? source,
    String? knowledgePoint,
    String? chapter,
    String? material,
    String? groupKey,
    int? groupOrder,
    String? occlusionJson,
    String? createdAt,
    List<QuestionImage>? images,
  }) {
    return Question(
      id: id ?? this.id,
      bankId: bankId ?? this.bankId,
      title: title ?? this.title,
      options: options ?? this.options,
      correctAnswer: correctAnswer ?? this.correctAnswer,
      analysis: analysis ?? this.analysis,
      questionType: questionType ?? this.questionType,
      source: source ?? this.source,
      knowledgePoint: knowledgePoint ?? this.knowledgePoint,
      chapter: chapter ?? this.chapter,
      material: material ?? this.material,
      groupKey: groupKey ?? this.groupKey,
      groupOrder: groupOrder ?? this.groupOrder,
      occlusionJson: occlusionJson ?? this.occlusionJson,
      createdAt: createdAt ?? this.createdAt,
      images: images ?? this.images,
    );
  }
}
