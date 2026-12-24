import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/services/ai_service.dart';

/// PDF / 扫描件导入的两个真机问题（2026-10-21）：
/// 1. 部分分块 AI 返回空响应，整块题目被丢弃；
/// 2. 选择题因为选项丢了/被并进题干，被判成填空题，判分永远错。
///
/// 这里只测纯函数部分（拆块 / 拆内联选项 / 答案归一 / 题型口径），
/// 请求层的重试与拆半重试用 fake 客户端另测。
void main() {
  group('内联选项拆回', () {
    test('题干里并排的 A./B./C./D. 拆成选项', () {
      final r = AIService.splitInlineOptions(
          '关于细菌细胞壁，下列说法错误的是 A. 肽聚糖是主要成分 B. 革兰阳性菌壁厚 C. 革兰阴性菌有外膜 D. 支原体有细胞壁');
      expect(r, isNotNull);
      expect(r!.$1, '关于细菌细胞壁，下列说法错误的是');
      expect(r.$2, [
        '肽聚糖是主要成分',
        '革兰阳性菌壁厚',
        '革兰阴性菌有外膜',
        '支原体有细胞壁',
      ]);
    });

    test('全角顿号/括号前缀也能拆', () {
      final r = AIService.splitInlineOptions('下列哪项正确（ ）A、甲 B、乙 C、丙');
      expect(r, isNotNull);
      expect(r!.$2.length, 3);
    });

    test('标签不连续时不动（防止把正文里的字母当选项）', () {
      expect(AIService.splitInlineOptions('见 A. 图与 C. 表，下列说法正确的是'), isNull);
    });

    test('只有一个标签不拆', () {
      expect(AIService.splitInlineOptions('关于 A. 选项的说法，哪项正确'), isNull);
    });
  });

  group('选项字母答案归一', () {
    test('中文顿号/全角逗号/空格都归一成英文逗号', () {
      expect(AIService.normalizeChoiceAnswer('A、C'), 'A,C');
      expect(AIService.normalizeChoiceAnswer('a，c'), 'A,C');
      expect(AIService.normalizeChoiceAnswer('A C'), 'A,C');
      expect(AIService.normalizeChoiceAnswer('D'), 'D');
    });

    test('文本答案原样保留（不能被大写或拆开）', () {
      expect(AIService.normalizeChoiceAnswer('对'), '对');
      expect(AIService.normalizeChoiceAnswer('黄色；TCBS'), '黄色；TCBS');
      expect(AIService.normalizeChoiceAnswer('肽聚糖'), '肽聚糖');
    });

    test('连写字母答案拆开并排序（ABD → A,B,D）', () {
      expect(AIService.normalizeChoiceAnswer('ABD'), 'A,B,D');
      expect(AIService.normalizeChoiceAnswer('ba'), 'A,B');
      expect(AIService.normalizeChoiceAnswer('ABCD'), 'A,B,C,D');
    });

    test('带解释/前缀的答案只取开头选项字母（A. 因为… → A）', () {
      expect(AIService.normalizeChoiceAnswer('A. 因为细菌有荚膜'), 'A');
      expect(AIService.normalizeChoiceAnswer('A、C。因为两者都正确'), 'A,C');
      expect(AIService.normalizeChoiceAnswer('答案：B'), 'B');
      expect(AIService.normalizeChoiceAnswer('正确答案是C'), 'C');
      expect(AIService.normalizeChoiceAnswer('（D）以上均对'), 'D');
    });

    test('解释里的字母不能当答案（不是前缀写法就原样保留）', () {
      expect(AIService.normalizeChoiceAnswer('因为A所以B'), '因为A所以B');
    });
  });

  group('判断题答案归一', () {
    test('常见符号/英文都能归一成对/错', () {
      expect(AIService.normalizeTrueFalseAnswer('√'), '对');
      expect(AIService.normalizeTrueFalseAnswer('✓'), '对');
      expect(AIService.normalizeTrueFalseAnswer('正确'), '对');
      expect(AIService.normalizeTrueFalseAnswer('T'), '对');
      expect(AIService.normalizeTrueFalseAnswer('TRUE'), '对');
      expect(AIService.normalizeTrueFalseAnswer('×'), '错');
      expect(AIService.normalizeTrueFalseAnswer('错误'), '错');
      expect(AIService.normalizeTrueFalseAnswer('F'), '错');
      expect(AIService.normalizeTrueFalseAnswer('false'), '错');
    });

    test('不是判断题答案时返回 null', () {
      expect(AIService.normalizeTrueFalseAnswer('肽聚糖'), isNull);
      expect(AIService.normalizeTrueFalseAnswer('A'), isNull);
    });
  });

  group('题型判定口径', () {
    String infer(String aiType, String answer, List<String> options) =>
        AIService.inferQuestionType(
            aiType: aiType, answer: answer, options: options);

    test('答案只有字母、选项却丢了：仍是单选，不能判成填空', () {
      expect(infer('fill_blank', 'A', const []), 'single_choice');
      expect(infer('', 'B', const []), 'single_choice');
    });

    test('模型说填空但答案多字母：多选', () {
      expect(infer('fill_blank', 'A,C', const []), 'multi_choice');
      expect(infer('multi_choice', 'A,C', const ['甲', '乙', '丙']), 'multi_choice');
    });

    test('有选项的正常单选不受影响', () {
      expect(infer('single_choice', 'C', const ['甲', '乙', '丙', '丁']), 'single_choice');
    });

    test('判断题与主观题保持原判', () {
      expect(infer('true_false', '对', const []), 'true_false');
      expect(infer('', '；错', const []), 'fill_blank');
      expect(infer('ming_jie', '一段释义', const []), 'ming_jie');
      expect(infer('jian_da', '参考答案', const []), 'jian_da');
      expect(infer('jie_da', '参考答案', const []), 'jie_da');
    });

    test('文本答案的填空题仍是填空', () {
      expect(infer('', '黄色；TCBS', const []), 'fill_blank');
      expect(infer('fill_blank', '肽聚糖', const []), 'fill_blank');
    });
  });

  group('无题号文档切块', () {
    test('块尾的「答案/解析」行不会被切到下一块（否则答案对不上题）', () {
      // 无题号、无「1.」起始行 → 走按段落切块的退路。
      final paragraphs = <String>[];
      for (var i = 0; i < 60; i++) {
        paragraphs.add('第$i段题干内容：${'某' * 40}');
        if (i % 4 == 3) paragraphs.add('答案：${String.fromCharCode(65 + i % 4)}');
      }
      final chunks = AIService.splitTextIntoQuestionChunks(
          paragraphs.join('\n'),
          maxChars: 400);
      expect(chunks.length, greaterThan(1));
      for (final chunk in chunks) {
        final first = chunk.split('\n').first.trim();
        expect(first.startsWith('答案'), isFalse,
            reason: '答案行被切到了块首，题目已经不在同一块里：$first');
      }
      // 每个答案行都必须还留在某一块里（不能被静默丢掉）
      final joined = chunks.join('\n');
      final answers = paragraphs.where((p) => p.startsWith('答案')).toList();
      for (final a in answers) {
        expect(joined.contains(a), isTrue, reason: '答案行丢失：$a');
      }
    });
  });

  group('失败分块拆半', () {
    test('优先切在下一题题号上，且两半都不丢题号', () {
      final chunk = [
        '1. 第一题题干',
        'A. 甲 B. 乙',
        '答案：A',
        '',
        '2. 第二题题干',
        'A. 丙 B. 丁',
        '答案：B',
      ].join('\n');
      final halves = AIService.splitChunkInHalf(chunk);
      expect(halves, isNotNull);
      expect(halves!.$1.contains('1. 第一题题干'), isTrue);
      expect(halves.$2.startsWith('2. 第二题题干'), isTrue);
    });

    test('太短的块不拆', () {
      expect(AIService.splitChunkInHalf('1. 题'), isNull);
    });
  });
}
