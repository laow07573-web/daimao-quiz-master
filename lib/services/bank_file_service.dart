import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../models/question.dart';
import '../models/question_bank.dart';
import '../models/question_image.dart';
import '../utils/answer_normalizer.dart' as answer_norm;
import '../utils/cloze_parser.dart';
import '../utils/image_occlusion.dart';
import '../utils/image_safety.dart';
import 'database_service.dart';

/// JSON 题库文件导入导出（v1.0.2）
///
/// 导入格式支持两种：
/// 1. 单题库：JSON 数组（题目列表）→ 建一个以文件名命名的题库
/// 2. 多题库分组：JSON 对象 { "题库名": [题目...], ... } → 分组建库
///
/// 题目字段（宽松兼容）：title/题干、options/选项（字符串数组或 "A. xxx" 带标签）、
/// correct_answer/answer/correctAnswer、analysis/解析、question_type/type、
/// knowledge_point/knowledgePoint/知识点
class BankFileService {
  static final DatabaseService _db = DatabaseService.instance;

  /// v1.0.2 改名「猫卷」：导出文件格式标记。
  /// 导入同时接受旧标记（daimao-flashcard-questions），旧版导出的题库文件仍可导入
  static const String formatMarker = 'maojuan-quiz-questions';
  static const String legacyFormatMarker = 'daimao-flashcard-questions';

  /// 解析 JSON 文件 → 返回 (组名 → 题目列表, 错误信息)。
  /// v1.0.2 设计审查修复：错误信息随返回值传递
  /// （此前用静态 lastError 全局变量，并发/重入会被覆盖）
  static Future<(Map<String, List<Question>>, String?)> parseJsonFile(
      String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return (<String, List<Question>>{}, '文件不存在: $filePath');
    }
    if (await file.length() > 50 * 1024 * 1024) {
      return (<String, List<Question>>{}, 'JSON 题库文件超过 50MB 上限，请拆分后导入');
    }
    final String raw;
    try {
      raw = await file.readAsString();
    } catch (e) {
      return (<String, List<Question>>{}, '读取文件失败: $e');
    }

    final dynamic data;
    try {
      data = jsonDecode(raw);
    } catch (e) {
      // v1.0.2 对齐里程碑：不是有效的 JSON 文件
      return (<String, List<Question>>{}, '不是有效的 JSON 文件: $e');
    }

    final now = DateTime.now().toIso8601String();
    final groups = <String, List<Question>>{};
    try {
      if (data is List) {
        // 单题库：数组
        final questions = _parseQuestions(data, now);
        if (questions.isEmpty) {
          return (<String, List<Question>>{}, '文件中没有有效题目');
        }
        final baseName = filePath.split(RegExp(r'[\\/]')).last
            .replaceAll(RegExp(r'\.json$', caseSensitive: false), '');
        groups[baseName] = questions;
      } else if (data is Map) {
        // v1.0.2 对齐里程碑：本软件导出的 .json（format 标记 + questions 数组）→ 单题库；
        // 有 questions 键但缺 format 标记 → 提示缺少 format 标记
        if (data.containsKey('questions')) {
          final marker = data['format'];
          if (marker != formatMarker && marker != legacyFormatMarker) {
            return (<String, List<Question>>{}, '不是猫卷题库文件（缺少 format 标记）');
          }
          if (data['questions'] is List) {
            final questions = _parseQuestions(data['questions'] as List, now);
            if (questions.isNotEmpty) {
              groups[data['name']?.toString() ?? '错题导出'] = questions;
            }
          }
        }
        // 分组：{ 组名: [...] }
        if (groups.isEmpty) {
          for (final entry in data.entries) {
            if (entry.value is! List) continue;
            final questions = _parseQuestions(entry.value as List, now);
            if (questions.isEmpty) continue;
            groups['${entry.key}'] = questions;
          }
        }
        if (groups.isEmpty) {
          return (<String, List<Question>>{}, '文件中没有有效题目分组');
        }
      } else {
        return (<String, List<Question>>{}, 'JSON 顶层应为数组或对象');
      }
    } catch (e) {
      return (<String, List<Question>>{}, '题库内容格式异常: $e');
    }
    return (groups, null);
  }

  static List<Question> _parseQuestions(List list, String now) {
    final questions = <Question>[];
    var groupSeq = 0;
    for (final item in list) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);

      // P2 复合材料题 / 病例串题：{ material/passage/背景材料: "...", questions/sub_questions/小题: [...] }
      final subRaw = map['questions'] ?? map['sub_questions'] ?? map['小题'];
      final sharedMaterial = (_first(map, [
                'material',
                'passage',
                'case',
                'shared_stem',
                '材料',
                '病例',
                '背景材料',
              ]) ??
              '')
          .toString()
          .trim();
      if (subRaw is List && sharedMaterial.isNotEmpty) {
        groupSeq++;
        final groupKey = (_first(map, ['group_key', 'groupKey', 'group_id']) ??
                'grp_${now.hashCode.abs()}_${sharedMaterial.hashCode.abs()}_$groupSeq')
            .toString();
        final sharedOptions = map['options'] ?? map['选项'] ?? map['shared_options'];
        final sharedKp =
            (_first(map, ['knowledge_point', 'knowledgePoint', '知识点']) ?? '')
                .toString()
                .trim();
        final sharedChapter =
            (_first(map, ['chapter', '章节']) ?? '').toString().trim();

        var order = 0;
        for (final sub in subRaw) {
          if (sub is! Map) continue;
          final subMap = Map<String, dynamic>.from(sub);
          subMap.putIfAbsent('material', () => sharedMaterial);
          subMap.putIfAbsent('group_key', () => groupKey);
          order++;
          subMap.putIfAbsent('group_order', () => order);
          if (sharedOptions != null &&
              subMap['options'] == null &&
              subMap['选项'] == null) {
            subMap['options'] = sharedOptions;
          }
          if (sharedKp.isNotEmpty &&
              subMap['knowledge_point'] == null &&
              subMap['知识点'] == null) {
            subMap['knowledge_point'] = sharedKp;
          }
          if (sharedChapter.isNotEmpty &&
              subMap['chapter'] == null &&
              subMap['章节'] == null) {
            subMap['chapter'] = sharedChapter;
          }
          final q = _parseQuestion(subMap, now);
          if (q != null) questions.add(q);
        }
        continue;
      }

      final q = _parseQuestion(map, now);
      if (q != null) questions.add(q);
    }
    return questions;
  }

  static Question? _parseQuestion(Map<String, dynamic> m, String now) {
    final titleRaw = _first(m, ['title', '题干', 'question']);
    final title = titleRaw?.toString() ?? '';
    if (title.trim().isEmpty) return null;

    final rawOptions = m['options'] ?? m['选项'] ?? m['choices'];
    var options = <String>[];
    if (rawOptions is List) {
      options =
          rawOptions.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList();
    } else if (rawOptions is String && rawOptions.trim().isNotEmpty) {
      // "A. xxx\nB. yyy" 或 "A.xxx B.yyy"（同行）拆段：在前缀 "X." 前断开
      options = rawOptions
          .split(RegExp(r'\n'))
          .expand((line) => line.split(RegExp(r'(?=[A-Z][\.、．]\s)')))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    // 逐项剥选项前缀：结合整组前缀一致性与已知拉丁学名双名守卫，
    // 既正常剥离 "A. apple / B. decrease"，也防止误剥 "E. coli" / "S. aureus" 等拉丁学名。
    final knownLatinBinomial = RegExp(
      r'^\s*[A-Z]\.\s*(?:coli|aureus|pylori|tuberculosis|aeruginosa|pneumoniae|'
      r'subtilis|difficile|pallidum|gonorrhoeae|albicans|influenzae|enteritidis|'
      r'typhi|cholerae|pestis|anthracis|botulinum|tetani|perfringens|diphtheriae|'
      r'pertussis|meningitidis|epidermidis|faecalis|pyogenes|mutans|salivarius|'
      r'trachomatis|burgdorferi|fragilis|melanogaster|elegans|cerevisiae|thaliana)\b',
    );
    final generalLatinBinomial = RegExp(r'^\s*[A-Z]\.\s+[a-z][a-z\-]+\b');
    var prefixedCount = 0;
    for (var i = 0; i < options.length; i++) {
      final expected = i < 26 ? String.fromCharCode(65 + i) : null;
      if (expected != null &&
          RegExp('^\\s*$expected[\\.、．\\)）]\\s*').hasMatch(options[i])) {
        prefixedCount++;
      }
    }
    final strippedOptions = <String>[];
    for (var i = 0; i < options.length; i++) {
      final o = options[i];
      final expected = i < 26 ? String.fromCharCode(65 + i) : null;
      if (expected != null) {
        final match = RegExp('^\\s*$expected[\\.、．\\)）]\\s*').firstMatch(o);
        if (match != null) {
          final isLoneLatin = prefixedCount == 1 &&
              options.length >= 2 &&
              generalLatinBinomial.hasMatch(o);
          if (knownLatinBinomial.hasMatch(o) || isLoneLatin) {
            strippedOptions.add(o);
            continue;
          }
          final cleaned = o.substring(match.end).trim();
          if (cleaned.isNotEmpty) strippedOptions.add(cleaned);
          continue;
        }
      }
      strippedOptions.add(o);
    }
    options = strippedOptions;

    final rawAnswer =
        (_first(m, ['correct_answer', 'answer', 'correctAnswer', '答案']) ?? '')
            .toString()
            .trim();

    final typeRaw =
        (_first(m, ['question_type', 'type', '题型']) ?? '').toString().toLowerCase();
    String? declaredType;
    if (typeRaw.contains('multi') || typeRaw.contains('多选')) {
      declaredType = 'multi_choice';
    } else if (typeRaw.contains('single') || typeRaw.contains('单选')) {
      declaredType = 'single_choice';
    } else if (typeRaw.contains('true') ||
        typeRaw.contains('判断') ||
        typeRaw.contains('是非')) {
      declaredType = 'true_false';
    } else if (typeRaw.contains('occlusion') ||
        typeRaw.contains('图遮') ||
        typeRaw.contains('图片遮挡')) {
      declaredType = 'image_occlusion';
    } else if (typeRaw.contains('calc') ||
        typeRaw.contains('计算') ||
        typeRaw.contains('推导')) {
      declaredType = 'calc';
    } else if (typeRaw.contains('cloze') ||
        typeRaw.contains('挖空') ||
        typeRaw.contains('遮罩') ||
        typeRaw.contains('闪卡')) {
      declaredType = 'cloze';
    } else if (typeRaw.contains('fill') || typeRaw.contains('填空')) {
      declaredType = 'fill_blank';
    } else if (typeRaw.contains('ming') ||
        typeRaw.contains('名解') ||
        typeRaw.contains('名词')) {
      declaredType = 'ming_jie';
    } else if (typeRaw.contains('jian') || typeRaw.contains('简答')) {
      declaredType = 'jian_da';
    } else if (typeRaw.contains('jie') ||
        typeRaw.contains('问答') ||
        typeRaw.contains('解答')) {
      declaredType = 'jie_da';
    }

    // 先判题型、再归一答案：选择题才做「A、C → A,C」「AC → A,C」；
    // 填空/名解/简答/问答的答案必须保留原文——大写与标点替换会毁掉答案
    // （如「YELLOW,TCBS」被改写成变形，判分侧永远对不上）。
    final titleStr = title.toString().trim();
    final hasCloze = ClozeParser.hasClozeSyntax(titleStr);
    final choiceAnswer = _normalizeChoiceAnswer(rawAnswer);
    final isTrueFalseText = const {
      '对',
      '错',
      '正确',
      '错误',
      '是',
      '否',
      'true',
      'false',
      't',
      'f',
      '√',
      '×',
      '✓',
      '✗',
    }.contains(rawAnswer.toLowerCase());
    final questionType = declaredType ??
        (hasCloze
            ? 'cloze'
            : (options.isEmpty
                ? (isTrueFalseText ? 'true_false' : 'fill_blank')
                : (choiceAnswer.contains(',') ? 'multi_choice' : 'single_choice')));
    final isChoice =
        questionType == 'single_choice' || questionType == 'multi_choice';
    var correctAnswer = isChoice ? choiceAnswer : rawAnswer;
    if (questionType == 'cloze' && correctAnswer.isEmpty && hasCloze) {
      correctAnswer = ClozeParser.extractAnswers(titleStr).join('；');
    }

    final analysis = (_first(m, ['analysis', '解析']) ?? '').toString();
    final kp = (_first(m, ['knowledge_point', 'knowledgePoint', '知识点']) ?? '')
        .toString();
    final chapter = (_first(m, ['chapter', '章节']) ?? '').toString().trim();
    final material = (_first(m, [
              'material',
              'passage',
              'case',
              'shared_stem',
              '材料',
              '病例',
              '背景材料',
            ]) ??
            '')
        .toString()
        .trim();
    final groupKey =
        (_first(m, ['group_key', 'groupKey', 'group_id']) ?? '').toString().trim();
    final rawOrder = _first(m, ['group_order', 'groupOrder']);
    final groupOrder = rawOrder is num
        ? rawOrder.toInt()
        : int.tryParse(rawOrder?.toString() ?? '');

    // P3 图片遮挡框：兼容 occlusion_json 字符串或 occlusions 列表
    String? occlusionJson;
    final rawOcc = m['occlusion_json'] ?? m['occlusions'] ?? m['遮挡框'];
    if (rawOcc is String && rawOcc.trim().isNotEmpty) {
      occlusionJson =
          OcclusionBox.encodeList(OcclusionBox.decodeList(rawOcc));
    } else if (rawOcc is List) {
      final boxes = <OcclusionBox>[];
      for (var i = 0; i < rawOcc.length; i++) {
        final item = rawOcc[i];
        if (item is Map) {
          final b = OcclusionBox.fromMap(Map<String, dynamic>.from(item), i);
          if (b != null) boxes.add(b);
        }
      }
      occlusionJson = OcclusionBox.encodeList(boxes);
    }

    final finalType = (declaredType == null && occlusionJson != null)
        ? 'image_occlusion'
        : questionType;

    return Question(
      bankId: 0, // 导入时由调用方设置
      title: titleStr,
      options: options,
      correctAnswer: correctAnswer,
      analysis: analysis.isEmpty ? null : analysis,
      questionType: finalType,
      knowledgePoint: kp.isEmpty ? null : kp,
      chapter: chapter.isEmpty ? null : chapter,
      material: material.isEmpty ? null : material,
      groupKey: groupKey.isEmpty ? null : groupKey,
      groupOrder: groupOrder,
      occlusionJson: occlusionJson,
      createdAt: now,
      // v12 配图：图片是题目的一部分，随 JSON 往返（无此键的旧文件照常）
      images: _parseImages(m['images']),
    );
  }

  /// 选择题答案归一：大写 + 分隔符统一为英文逗号；连续字母串 "AC" → A,C。
  ///
  /// 只给 single_choice / multi_choice 用；文字类答案（填空、名解、简答、
  /// 问答）不要经过这里，否则大小写与标点会被改写。
  static String _normalizeChoiceAnswer(String raw) =>
      answer_norm.normalizeChoiceAnswer(raw);

  /// v12 配图解析：`images: [{position, mime, width, height, data_b64}]`。
  /// 未知/损坏条目跳过（不整题报废）；data_b64 亦兼容 data
  static List<QuestionImage> _parseImages(dynamic raw) {
    if (raw is! List) return const [];
    final out = <QuestionImage>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final data = item['data_b64'] ?? item['data'];
      if (data is! String || data.isEmpty) continue;
      if (data.length > (ImageSafety.maxRawImageBytes * 4 ~/ 3) + 16) continue;
      final Uint8List bytes;
      try {
        bytes = base64Decode(data);
      } catch (_) {
        continue;
      }
      final info = ImageSafety.inspect(bytes);
      if (info == null) continue;
      out.add(QuestionImage(
        position: (item['position'] as num?)?.toInt() ?? out.length,
        mime: info.mime,
        width: info.width,
        height: info.height,
        anchor: item['anchor'] is String ? item['anchor'] as String : null,
        content: bytes,
      ));
    }
    return out;
  }

  static dynamic _first(Map m, List<String> keys) {
    for (final k in keys) {
      if (m.containsKey(k) && m[k] != null) return m[k];
    }
    return null;
  }

  /// 导入 JSON 文件（分组建库）：返回 (成功组数, 导入题目数, 错误信息, 改名组数)。
  /// [existingNames] 非空时同名组自动加后缀（防重复导入建重复题库）
  static Future<(int, int, String?, int)> importJsonFile(String filePath,
      {Set<String>? existingNames}) async {
    final (groups, err) = await parseJsonFile(filePath);
    if (groups.isEmpty) return (0, 0, err, 0);
    final now = DateTime.now().toIso8601String();
    final taken = existingNames ?? <String>{};
    var bankCount = 0;
    var questionCount = 0;
    var renamedCount = 0;
    for (final entry in groups.entries) {
      var name = entry.key;
      // v1.0.2 七项改进：同名自动改名（X(2)/X(3)...）
      if (taken.contains(name)) {
        var i = 2;
        while (taken.contains('$name($i)')) {
          i++;
        }
        name = '$name($i)';
        renamedCount++;
      }
      taken.add(name);
      final bankId = await _db.insertBank(QuestionBank(
        name: name,
        fileSource: 'json',
        createdAt: now,
      ));
      final questions = entry.value
          .map((q) => q.copyWith(bankId: bankId))
          .toList();
      await _db.insertQuestions(questions);
      await _db.updateBankQuestionCount(bankId, questions.length);
      bankCount++;
      questionCount += questions.length;
    }
    return (bankCount, questionCount, null, renamedCount);
  }

  /// 导出题库为 JSON 文件（v1.0.2 扩展：带 format 标记 + 题库名，
  /// 保留打标签后的 knowledge_point / analysis 等整理后字段，可被导入直接入库）。
  /// 返回文件路径；失败返回 null。
  static Future<String?> exportBank(int bankId, String bankName, String destPath) async {
    final questions = await _db.getQuestionsByBank(bankId);
    if (questions.isEmpty) return null;
    // v12：配图随题导出（图片是题目的一部分，分享/再导入都不丢图）
    final imageMap = await _db
        .getImagesForQuestions(questions.map((q) => q.id ?? -1).toList());
    final list = questions.map((q) {
      final images = imageMap[q.id] ?? const <QuestionImage>[];
      return {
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
                if (img.anchor != null) 'anchor': img.anchor,
                'data_b64': base64Encode(img.content),
              },
          ],
      };
    }).toList();
    final json = const JsonEncoder.withIndent('  ').convert({
      'format': formatMarker,
      'name': bankName,
      'count': list.length,
      'questions': list,
    });
    final file = File(destPath);
    await file.writeAsString(json);
    return file.path;
  }
}
