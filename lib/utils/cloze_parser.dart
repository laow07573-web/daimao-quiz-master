/// Cloze 挖空遮罩闪卡与复合材料题（A3/A4 病例 / 阅读理解）解析工具（P2）。
///
/// 语法兼容 Anki 与日常笔记：
///   - `{{c1::IgM}}` / `{{c1::IgM::五聚体提示}}`
///   - `{{IgM}}`（简写，按出现顺序自动编号）
///
/// 题库导入（JSON / AI / 手工编辑）零配置自动识别。
library;

/// Cloze 文本片段（纯文本或可点击揭露的遮罩空）。
class ClozeSegment {
  const ClozeSegment.text(this.text)
      : isBlank = false,
        index = -1,
        hint = null;

  const ClozeSegment.blank({
    required this.index,
    required this.text,
    this.hint,
  }) : isBlank = true;

  final bool isBlank;

  /// 遮罩空序号（0 起）；纯文本段为 -1
  final int index;

  /// 纯文本内容或遮罩空对应的正确答案文本
  final String text;

  /// 可选提示语（来自 `{{c1::答案::提示}}` 第三段）
  final String? hint;
}

class ClozeParser {
  const ClozeParser._();

  /// 匹配 `{{c1::answer}}`、`{{c1::answer::hint}}` 或简写 `{{answer}}`，
  /// 刻意排除配图占位符 `{{img:N}}` / `{{img:heart.png}}`，并支持单/两层平衡花括号（如 LaTeX `H_{2}O`、`\frac{1}{2}`）。
  static final RegExp _tokenRegex = RegExp(
    r'\{\{(?!img:[^{}]*\}\})(?:c(\d+)::)?((?:[^{}]|\{(?:[^{}]|\{[^{}]*\})*\})+?)\}\}',
    caseSensitive: false,
  );

  /// 文本中是否包含至少一个合法的 Cloze 挖空标记。
  static bool hasClozeSyntax(String text) => _tokenRegex.hasMatch(text);

  /// 将题干解析为交替的文本段与遮罩空段。
  static List<ClozeSegment> parse(String text) {
    final segments = <ClozeSegment>[];
    var cursor = 0;
    var blankIdx = 0;

    for (final m in _tokenRegex.allMatches(text)) {
      if (m.start > cursor) {
        segments.add(ClozeSegment.text(text.substring(cursor, m.start)));
      }
      final body = m.group(2)!.trim();
      final parts = body.split('::');
      final answer = parts.first.trim();
      final hint = parts.length > 1 && parts[1].trim().isNotEmpty
          ? parts[1].trim()
          : null;
      if (answer.isNotEmpty) {
        segments.add(ClozeSegment.blank(
          index: blankIdx++,
          text: answer,
          hint: hint,
        ));
      } else {
        segments.add(ClozeSegment.text(m.group(0)!));
      }
      cursor = m.end;
    }

    if (cursor < text.length) {
      segments.add(ClozeSegment.text(text.substring(cursor)));
    }
    return segments;
  }

  /// 提取全部遮罩空的答案文本列表（用于自动补齐 `correctAnswer`）。
  static List<String> extractAnswers(String text) => [
        for (final seg in parse(text))
          if (seg.isBlank) seg.text,
      ];

  /// 去除 `{{c1::...}}` 外壳还原纯文本（供搜索/通知预览/纯文本展示）。
  static String stripSyntax(String text) => parse(text).map((s) => s.text).join();
}