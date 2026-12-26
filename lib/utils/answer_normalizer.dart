/// 选择题答案的字母归一。
///
/// 入口有两个：AI 解析（模型常把答案写成「A. 因为…」）与 JSON 题库导入。
/// 判分侧也用它做兜底，避免旧数据里已经存成「A. 因为…」的答案永远判错。
/// 只处理选项字母；填空/名解/简答等文本答案不要经过这里。
library;

/// 把选择题答案归一成 `A` 或 `A,C`。
///
/// 容忍：
/// - 纯字母：`A`、`ABD`、`ba`
/// - 分隔符：`A、C`、`A，C`、`A C`
/// - 前缀：`答案：A`、`正确答案是B`
/// - 带解释：`A. 因为…`、`A、C。因为…`
///
/// 不是选择题写法（如「肽聚糖」「黄色；TCBS」）原样返回。
String normalizeChoiceAnswer(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return s;
  // 单字母（扩展至 A–Z，兼容超 8 选项单选）
  if (RegExp(r'^[A-Za-z]$').hasMatch(s)) return s.toUpperCase();
  // 纯字母（含连写）：ABD → A,B,D（仅限同大小写 A–H，避免把 DNA/ATP/Head 等英文词拆成多选）
  if (RegExp(r'^(?:[A-H]{2,}|[a-h]{2,})$').hasMatch(s)) return _sortLetters(s);
  // 字母 + 分隔符：A、C / A C / A,I,J（用互斥分支避免 \s 重复嵌套引发指数回溯）
  if (RegExp(r'^[A-Za-z](?:(?:\s*[,，、;；/|]\s*|\s+)[A-Za-z])+$')
      .hasMatch(s)) {
    return _sortLetters(s);
  }
  final extracted = extractChoiceLetters(s);
  return extracted ?? s;
}

/// 从「答案：A. 因为…」这类文本里提取开头的选项字母，失败返回 null。
String? extractChoiceLetters(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  final patterns = <RegExp>[
    // 答案：A / 答案：AC / 正确答案是B / 答案为 A和C / A、B及C
    RegExp(
        r'^(?:正确)?答案\s*(?:是|为)?\s*[:：]?\s*((?:[A-H]{2,}|[a-h]{2,}(?!\s*[:：]))|[A-Za-z](?:(?:\s*(?:[,，、;；/|]|和|及)\s*|\s+)[A-Za-z])*)(?![A-Za-z])'),
    // A. 因为… / A、C。因为… / A) 因为… / A、因为… / A和C。因为…
    // 多字母连写仅认全大写 [A-H]{2,}，避免把 "Head: injury" / "Age: 20" / "Bad. reason" 误拆为多选。
    // 注意：`、` 同时是选项分隔符，仅当其后不跟选项字母时才视为结尾标点，
    // 避免把纯多选 "A、C" / "A、B、C" 回溯截断掉最后一个选项。
    RegExp(
        r'^([A-H]{2,}|[A-Za-z](?:(?:\s*(?:[,，、;；/|]|和|及)\s*|\s+)[A-Za-z])*)\s*(?:[.．:：。\)）]|、(?!\s*[A-Za-z]))'),
    // （A）因为…
    RegExp(r'^[（(]\s*([A-Za-z])\s*[)）]'),
  ];
  for (final re in patterns) {
    final m = re.firstMatch(s);
    if (m == null) continue;
    final letters = _sortLetters(m.group(1)!);
    if (letters.isNotEmpty) return letters;
  }
  return null;
}

String _sortLetters(String source) {
  final letters = RegExp(r'[A-Za-z]')
      .allMatches(source)
      .map((m) => m.group(0)!.toUpperCase())
      .toSet()
      .toList()
    ..sort();
  return letters.join(',');
}
