import 'dart:io';

import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/math_text_renderer.dart';

/// 自研轻量 Markdown + Obsidian 富文本渲染器（专用于本地笔记）。
///
/// 相比 `flutter_markdown`，避免「中文全角标点紧跟闭合星号」解析失效，
/// 并原生支持 Obsidian 常用的 `==高亮==` 以及 `<span style="color:#...">` /
/// `<font color="...">` 自定义字体颜色。所有未闭合标记均容错回退原文。
class MarkdownNoteView extends StatelessWidget {
  const MarkdownNoteView({
    super.key,
    required this.text,
    this.fontSize = MaoType.body,
    this.selectable = true,
  });

  final String text;
  final double fontSize;
  final bool selectable;

  static const Map<String, Color> _namedColors = {
    'red': Color(0xFFE53935),
    'blue': Color(0xFF1E88E5),
    'green': Color(0xFF2E7D32),
    'orange': Color(0xFFEF6C00),
    'purple': Color(0xFF8E24AA),
    'teal': Color(0xFF00897B),
    'gray': Color(0xFF757575),
    'grey': Color(0xFF757575),
    'yellow': Color(0xFFF9A825),
    'pink': Color(0xFFD81B60),
    'black': Color(0xFF212121),
    'white': Color(0xFFFAFAFA),
  };

  /// 解析 CSS/HTML 颜色字符串（支持 `#RRGGBB`、`#RGB` 与常见颜色名）。
  @visibleForTesting
  static Color? parseColorToken(String raw) {
    final v = raw.trim().toLowerCase();
    if (v.isEmpty) return null;
    final named = _namedColors[v];
    if (named != null) return named;
    if (v.startsWith('#')) {
      final hex = v.substring(1);
      if (hex.length == 3 && RegExp(r'^[0-9a-f]{3}$').hasMatch(hex)) {
        final expanded = '${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
        return Color(int.parse('FF$expanded', radix: 16));
      }
      if (hex.length == 6 && RegExp(r'^[0-9a-f]{6}$').hasMatch(hex)) {
        return Color(int.parse('FF$hex', radix: 16));
      }
    }
    return null;
  }

  /// 将单行 Markdown/HTML 内联标记解析为 `InlineSpan` 列表（支持嵌套）。
  @visibleForTesting
  static List<InlineSpan> parseInlineSpans(
    String input,
    TextStyle baseStyle, {
    required bool isDark,
  }) {
    final spans = <InlineSpan>[];
    final buf = StringBuffer();
    final highlightBg = isDark
        ? const Color(0xFF5C4B12).withOpacity(0.92)
        : const Color(0xFFFFF176).withOpacity(0.75);
    final highlightFg = isDark ? const Color(0xFFFFF3B0) : const Color(0xFF2A2100);
    final codeBg = isDark ? const Color(0xFF2B2D30) : const Color(0xFFEEECE6);

    void flush() {
      if (buf.isNotEmpty) {
        final chunk = buf.toString();
        if (MathTextRenderer.containsMath(chunk)) {
          spans.addAll(MathTextRenderer.buildInlineSpans(chunk, baseStyle));
        } else {
          spans.add(TextSpan(text: chunk, style: baseStyle));
        }
        buf.clear();
      }
    }

    var i = 0;
    while (i < input.length) {
      // 1. <span style="...color: ...">...</span>
      if (input.startsWith('<span', i)) {
        final m = RegExp(
          r'^<span\b[^>]*?style\s*=\s*["\x27][^"\x27]*?color\s*:\s*([^;"\x27\s]+)[^"\x27]*["\x27][^>]*>(.*?)</span>',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(input.substring(i));
        if (m != null) {
          final parsedColor = parseColorToken(m.group(1)!);
          if (parsedColor != null) {
            flush();
            final innerStyle = baseStyle.copyWith(color: parsedColor);
            spans.addAll(
              parseInlineSpans(m.group(2)!, innerStyle, isDark: isDark),
            );
            i += m.end;
            continue;
          }
        }
      }

      // 2. <font color="...">...</font>
      if (input.startsWith('<font', i)) {
        final m = RegExp(
          r'^<font\b[^>]*?color\s*=\s*["\x27]([^"\x27]+)["\x27][^>]*>(.*?)</font>',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(input.substring(i));
        if (m != null) {
          final parsedColor = parseColorToken(m.group(1)!);
          if (parsedColor != null) {
            flush();
            final innerStyle = baseStyle.copyWith(color: parsedColor);
            spans.addAll(
              parseInlineSpans(m.group(2)!, innerStyle, isDark: isDark),
            );
            i += m.end;
            continue;
          }
        }
      }

      // 3. ==高亮==
      if (input.startsWith('==', i)) {
        final close = input.indexOf('==', i + 2);
        if (close > i + 2) {
          flush();
          final inner = input.substring(i + 2, close);
          final innerStyle = baseStyle.copyWith(
            backgroundColor: highlightBg,
            color: highlightFg,
            fontWeight: baseStyle.fontWeight ?? FontWeight.w600,
          );
          spans.addAll(
            parseInlineSpans(inner, innerStyle, isDark: isDark),
          );
          i = close + 2;
          continue;
        }
      }

      // 4. **加粗**
      if (input.startsWith('**', i)) {
        final close = input.indexOf('**', i + 2);
        if (close > i + 2) {
          flush();
          final inner = input.substring(i + 2, close);
          final innerStyle = baseStyle.copyWith(fontWeight: FontWeight.w700);
          spans.addAll(parseInlineSpans(inner, innerStyle, isDark: isDark));
          i = close + 2;
          continue;
        }
      }

      // 5. ~~删除线~~
      if (input.startsWith('~~', i)) {
        final close = input.indexOf('~~', i + 2);
        if (close > i + 2) {
          flush();
          final inner = input.substring(i + 2, close);
          final innerStyle = baseStyle.copyWith(
            decoration: TextDecoration.lineThrough,
            color: baseStyle.color?.withOpacity(0.75),
          );
          spans.addAll(parseInlineSpans(inner, innerStyle, isDark: isDark));
          i = close + 2;
          continue;
        }
      }

      // 6. `行内代码`
      if (input[i] == '`') {
        final close = input.indexOf('`', i + 1);
        if (close > i + 1) {
          flush();
          final code = input.substring(i + 1, close);
          spans.add(
            TextSpan(
              text: code,
              style: baseStyle.copyWith(
                fontFamily: 'monospace',
                backgroundColor: codeBg,
                fontSize: (baseStyle.fontSize ?? MaoType.body) * 0.92,
              ),
            ),
          );
          i = close + 1;
          continue;
        }
      }

      // 7. *斜体*（避开 ** 已处理）
      if (input[i] == '*' && (i + 1 >= input.length || input[i + 1] != '*')) {
        final close = input.indexOf('*', i + 1);
        if (close > i + 1) {
          flush();
          final inner = input.substring(i + 1, close);
          final innerStyle = baseStyle.copyWith(fontStyle: FontStyle.italic);
          spans.addAll(parseInlineSpans(inner, innerStyle, isDark: isDark));
          i = close + 1;
          continue;
        }
      }

      buf.write(input[i]);
      i++;
    }

    flush();
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseStyle = TextStyle(
      fontSize: fontSize,
      height: 1.65,
      color: ac.textPrimary,
    );

    final blocks = _buildBlocks(context, text, baseStyle, ac, isDark);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: blocks,
    );
    return selectable ? SelectionArea(child: content) : content;
  }

  List<Widget> _buildBlocks(
    BuildContext context,
    String raw,
    TextStyle baseStyle,
    AppThemeColors ac,
    bool isDark,
  ) {
    final normalized = raw.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    final widgets = <Widget>[];
    var i = 0;

    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        widgets.add(const SizedBox(height: 6));
        i++;
        continue;
      }

      // 代码块 ```
      if (trimmed.startsWith('```')) {
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        widgets.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(MaoSpace.sm),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF1F2124) : const Color(0xFFF3F1EC),
              borderRadius: BorderRadius.circular(MaoRadius.small),
              border: Border.all(color: ac.border, width: MaoLine.width),
            ),
            child: Text(
              codeLines.join('\n'),
              style: baseStyle.copyWith(
                fontFamily: 'monospace',
                fontSize: fontSize * 0.9,
                height: 1.5,
              ),
            ),
          ),
        );
        continue;
      }

      // 分割线 ---
      if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(trimmed)) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 1, color: ac.border),
          ),
        );
        i++;
        continue;
      }

      // 本地图片块 ![alt](path)
      final imgMatch = RegExp(r'^!\[([^\]]*)\]\(([^)]+)\)$').firstMatch(trimmed);
      if (imgMatch != null) {
        final alt = imgMatch.group(1)!.trim();
        var rawTarget = imgMatch.group(2)!.trim();
        if (rawTarget.startsWith('file:///') ||
            rawTarget.startsWith('file://')) {
          try {
            rawTarget = Uri.parse(rawTarget).toFilePath();
          } catch (_) {}
        }
        final file = File(rawTarget);
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: file.existsSync()
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      GestureDetector(
                        onTap: () => showDialog<void>(
                          context: context,
                          builder: (ctx) => Dialog(
                            backgroundColor: Colors.black,
                            insetPadding: const EdgeInsets.all(12),
                            child: Stack(
                              children: [
                                InteractiveViewer(
                                  maxScale: 4,
                                  child: Center(child: Image.file(file)),
                                ),
                                Positioned(
                                  top: 8,
                                  right: 8,
                                  child: IconButton(
                                    icon: const Icon(Icons.close,
                                        color: Colors.white),
                                    onPressed: () => Navigator.pop(ctx),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius:
                                BorderRadius.circular(MaoRadius.small),
                            border: Border.all(
                              color: ac.border,
                              width: MaoLine.width,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          constraints: const BoxConstraints(maxHeight: 260),
                          child: Image.file(file, fit: BoxFit.contain),
                        ),
                      ),
                      if (alt.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          alt,
                          style: MaoType.microStyle
                              .copyWith(color: ac.textTertiary),
                        ),
                      ],
                    ],
                  )
                : Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.small),
                      border: Border.all(
                        color: ac.border,
                        width: MaoLine.width,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.broken_image_outlined,
                            size: 16, color: ac.textTertiary),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            alt.isNotEmpty ? '图片已移除：$alt' : '本地图片已移除',
                            style: MaoType.microStyle
                                .copyWith(color: ac.textTertiary),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        );
        i++;
        continue;
      }

      // 标题 # / ## / ###
      final hMatch = RegExp(r'^(#{1,3})\s+(.*)$').firstMatch(line);
      if (hMatch != null) {
        final level = hMatch.group(1)!.length;
        final headingText = hMatch.group(2)!;
        final scale = switch (level) {
          1 => 1.32,
          2 => 1.18,
          _ => 1.06,
        };
        widgets.add(
          Padding(
            padding: EdgeInsets.only(top: level == 1 ? 8 : 6, bottom: 2),
            child: Text.rich(
              TextSpan(
                children: parseInlineSpans(
                  headingText,
                  baseStyle.copyWith(
                    fontSize: fontSize * scale,
                    fontWeight: FontWeight.w700,
                    height: 1.4,
                  ),
                  isDark: isDark,
                ),
              ),
            ),
          ),
        );
        i++;
        continue;
      }

      // 引用块 >
      if (line.trimLeft().startsWith('> ')) {
        final quoteLines = <String>[];
        while (i < lines.length && lines[i].trimLeft().startsWith('> ')) {
          quoteLines.add(lines[i].trimLeft().substring(2));
          i++;
        }
        widgets.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
            decoration: BoxDecoration(
              color: ac.surfaceAlt,
              border: Border(
                left: BorderSide(color: ac.accent, width: 3),
              ),
            ),
            child: Text.rich(
              TextSpan(
                children: parseInlineSpans(
                  quoteLines.join('\n'),
                  baseStyle.copyWith(color: ac.textSecondary),
                  isDark: isDark,
                ),
              ),
            ),
          ),
        );
        continue;
      }

      // 无序列表 - / *
      final ulMatch = RegExp(r'^\s*[-*]\s+(.*)$').firstMatch(line);
      if (ulMatch != null) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '• ',
                  style: baseStyle.copyWith(
                    color: ac.accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: parseInlineSpans(
                        ulMatch.group(1)!,
                        baseStyle,
                        isDark: isDark,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // 有序列表 1.
      final olMatch = RegExp(r'^\s*(\d+)\.\s+(.*)$').firstMatch(line);
      if (olMatch != null) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${olMatch.group(1)}. ',
                  style: baseStyle.copyWith(
                    color: ac.accent,
                    fontWeight: FontWeight.w600,
                    fontFeatures: MaoType.tabular,
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: parseInlineSpans(
                        olMatch.group(2)!,
                        baseStyle,
                        isDark: isDark,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // 普通段落行
      widgets.add(
        Text.rich(
          TextSpan(
            children: parseInlineSpans(line, baseStyle, isDark: isDark),
          ),
        ),
      );
      i++;
    }

    return widgets;
  }
}
