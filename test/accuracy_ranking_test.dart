import 'package:flashcard_app/utils/accuracy_ranking.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('rankAccuracyRows', () {
    test('按正确率降序排列，不再按查询返回顺序', () {
      final rows = [
        {'name': '免疫题库', 'total': 9, 'correct': 0, 'accuracy': 0.0},
        {'name': '第三章', 'total': 5, 'correct': 5, 'accuracy': 100.0},
        {'name': '第一章', 'total': 10, 'correct': 9, 'accuracy': 90.0},
        {'name': '细胞学', 'total': 3, 'correct': 2, 'accuracy': 66.7},
      ];

      final ranked = rankAccuracyRows(rows);

      expect(
        ranked.map((r) => r['name']),
        ['第三章', '第一章', '细胞学', '免疫题库'],
      );
    });

    test('正确率相同时作答量多的在前，再按名称升序', () {
      final ranked = rankAccuracyRows([
        {'name': '乙', 'total': 3, 'correct': 3, 'accuracy': 100.0},
        {'name': '甲', 'total': 12, 'correct': 12, 'accuracy': 100.0},
        {'name': '甲甲', 'total': 12, 'correct': 12, 'accuracy': 100.0},
      ]);

      expect(ranked.map((r) => r['name']), ['甲', '甲甲', '乙']);
    });

    test('不修改调用方列表', () {
      final rows = [
        {'name': '低', 'total': 1, 'correct': 0, 'accuracy': 0.0},
        {'name': '高', 'total': 1, 'correct': 1, 'accuracy': 100.0},
      ];

      rankAccuracyRows(rows);

      expect(rows.first['name'], '低');
    });

    test('缺字段的脏数据按 0 处理，不抛异常', () {
      final ranked = rankAccuracyRows([
        {'name': '正常', 'total': 2, 'correct': 1, 'accuracy': 50.0},
        {'name': '缺字段'},
      ]);

      expect(ranked.map((r) => r['name']), ['正常', '缺字段']);
    });
  });
}
