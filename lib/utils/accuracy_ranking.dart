/// 正确率排行的统一排序：正确率降序 → 作答量降序 → 名称升序。
///
/// 排行数据由 `getBankAccuracies()` / `getAccuracyByKnowledgePoint()` 提供，
/// 两条 SQL 的 ORDER BY 分别是「无」和「按作答量」——直接 `take(8)` 渲染时
/// 看起来毫无顺序（用户反馈「这里的排名怎么没有排啊」）。排序放在 UI 层，
/// 不改查询：错题本按章节分组也复用同一份知识点统计，需要保留作答量顺序。
library;

/// 对排行行排序并返回新列表，不修改调用方数据。
///
/// 行结构：`{'name': String, 'total': num, 'correct': num, 'accuracy': num}`。
List<Map<String, dynamic>> rankAccuracyRows(
  Iterable<Map<String, dynamic>> rows,
) {
  final ranked = rows.toList();
  ranked.sort((a, b) {
    final byAccuracy = _number(b['accuracy']).compareTo(_number(a['accuracy']));
    if (byAccuracy != 0) return byAccuracy;
    // 正确率相同时多作答的排前面，避免 1 题 100% 压过 50 题 100%。
    final byTotal = _number(b['total']).compareTo(_number(a['total']));
    if (byTotal != 0) return byTotal;
    return (a['name'] as String? ?? '').compareTo(b['name'] as String? ?? '');
  });
  return ranked;
}

double _number(Object? value) => (value as num?)?.toDouble() ?? 0;
