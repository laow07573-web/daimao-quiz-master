import 'dart:io';

import 'package:flutter/material.dart';
import 'kit/mj_kit.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/draft_image_exporter.dart';
import '../utils/math_text_renderer.dart';
import '../utils/text_direction_helper.dart';
import 'math_display_box.dart';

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
    Color? codeBg,
  }) {
    final spans = <InlineSpan>[];
    final buf = StringBuffer();
    final highlightBg = isDark
        ? const Color(0xFF5C4B12).withOpacity(0.92)
        : const Color(0xFFFFF176).withOpacity(0.75);
    final highlightFg = isDark ? const Color(0xFFFFF3B0) : const Color(0xFF2A2100);
    final resolvedCodeBg =
        codeBg ?? (isDark ? const Color(0xFF2B2D30) : const Color(0xFFEEECE6));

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
      // 0. 原子公式保护：$$...$$ / \[...\] / \(...\) / \begin{...}...\end{...} / $...$
      //    内部不解析 Markdown 语法，避免 $A^* + B^*$ 或 \begin{pmatrix} a^* \end{pmatrix} 被拆断破坏。
      String? mathEnd;
      if (input.startsWith(r'$$', i) ||
          input.startsWith(r'\[', i) ||
          input.startsWith(r'\(', i) ||
          input.startsWith(r'\begin{', i) ||
          (input[i] == r'$' && !MathTextRenderer.isEscapedAt(input, i))) {
        final end = MathTextRenderer.findMathSpanEnd(input, i);
        if (end != -1) mathEnd = input.substring(i, end);
      }
      if (mathEnd != null) {
        buf.write(mathEnd);
        i += mathEnd.length;
        continue;
      }

      // 1. <span style="...color: ...">...</span>（大小写不敏感 + 深度平衡 + 不误匹配 background-color）
      if (i + 5 <= input.length &&
          input.substring(i, i + 5).toLowerCase() == '<span') {
        final openMatch = RegExp(
          r'^<span\b[^>]*?style\s*=\s*["\x27]([^"\x27]*)["\x27][^>]*>',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(input.substring(i));
        if (openMatch != null) {
          final colorMatch = RegExp(
            r'(?:^|[;\s])color\s*:\s*([^;\s]+)',
            caseSensitive: false,
          ).firstMatch(openMatch.group(1)!);
          final parsedColor =
              colorMatch != null ? parseColorToken(colorMatch.group(1)!) : null;
          if (parsedColor != null) {
            final closeRange = _findBalancedTagClose(
              input,
              i + openMatch.end,
              'span',
            );
            if (closeRange != null) {
              flush();
              final innerStyle = baseStyle.copyWith(color: parsedColor);
              spans.addAll(
                parseInlineSpans(
                  input.substring(i + openMatch.end, closeRange.$1),
                  innerStyle,
                  isDark: isDark,
                  codeBg: resolvedCodeBg,
                ),
              );
              i = closeRange.$2;
              continue;
            }
          }
        }
      }

      // 2. <font color="...">...</font>（大小写不敏感 + 深度平衡）
      if (i + 5 <= input.length &&
          input.substring(i, i + 5).toLowerCase() == '<font') {
        final openMatch = RegExp(
          r'^<font\b[^>]*?color\s*=\s*["\x27]([^"\x27]+)["\x27][^>]*>',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(input.substring(i));
        if (openMatch != null) {
          final parsedColor = parseColorToken(openMatch.group(1)!);
          if (parsedColor != null) {
            final closeRange = _findBalancedTagClose(
              input,
              i + openMatch.end,
              'font',
            );
            if (closeRange != null) {
              flush();
              final innerStyle = baseStyle.copyWith(color: parsedColor);
              spans.addAll(
                parseInlineSpans(
                  input.substring(i + openMatch.end, closeRange.$1),
                  innerStyle,
                  isDark: isDark,
                  codeBg: resolvedCodeBg,
                ),
              );
              i = closeRange.$2;
              continue;
            }
          }
        }
      }

      // 3. ==高亮==
      if (input.startsWith('==', i)) {
        final close = _findClosingSkippingMath(input, '==', i + 2);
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
        final close = _findClosingSkippingMath(input, '**', i + 2);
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
        final close = _findClosingSkippingMath(input, '~~', i + 2);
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
                backgroundColor: resolvedCodeBg,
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
        final close = _findClosingSkippingMath(input, '*', i + 1);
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
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(MaoSpace.sm),
            decoration: BoxDecoration(
              color: ac.surfaceAlt,
              borderRadius:
                  BorderRadius.circular(ac.isTelemetry ? 12 : MaoRadius.small),
              border: Border.all(color: ac.border, width: MaoLine.width),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                codeLines.join('\n'),
                style: baseStyle.copyWith(
                  fontFamily: 'monospace',
                  fontSize: fontSize * 0.9,
                  height: 1.5,
                ),
              ),
            ),
          ),
        );
        continue;
      }

      // 多行展示公式块（$$...$$、\[...\]、\begin{...}...\end{...}）
      final openMath = _findUnclosedDisplayMathStart(trimmed);
      if (openMath != null) {
        final (openIdx, closeToken, envName) = openMath;
        final openTag = envName != null ? '\\begin{$envName}' : null;
        final prefix = trimmed.substring(0, openIdx).trimRight();
        if (prefix.isNotEmpty) {
          widgets.add(
            Text.rich(
              TextSpan(
                children: parseInlineSpans(
                  prefix,
                  baseStyle,
                  isDark: isDark,
                  codeBg: ac.surfaceAlt,
                ),
              ),
              textDirection: detectTextDirection(prefix),
            ),
          );
        }
        final buf = StringBuffer(trimmed.substring(openIdx));
        String? suffix;
        var foundClose = false;
        var envDepth = 1;
        if (openTag != null) {
          var scan = openIdx + openTag.length;
          while (scan < trimmed.length) {
            final no = _indexOfUnescaped(trimmed, openTag, scan);
            final nc = _indexOfUnescaped(trimmed, closeToken, scan);
            if (nc < 0) {
              if (no >= 0) {
                envDepth++;
                scan = no + openTag.length;
                continue;
              }
              break;
            }
            if (no >= 0 && no < nc) {
              envDepth++;
              scan = no + openTag.length;
            } else {
              envDepth--;
              scan = nc + closeToken.length;
            }
          }
        }
        var guard = 0;
        i++;
        while (i < lines.length && guard < 60) {
          final cur = lines[i];
          buf.write('\n');
          if (openTag == null) {
            final closeIdx = _indexOfUnescaped(cur, closeToken, 0);
            if (closeIdx >= 0) {
              final endPos = closeIdx + closeToken.length;
              buf.write(cur.substring(0, endPos));
              final tail = cur.substring(endPos).trim();
              if (tail.isNotEmpty) suffix = tail;
              foundClose = true;
              i++;
              break;
            }
          } else {
            var scan = 0;
            var closedAt = -1;
            while (scan < cur.length) {
              final no = _indexOfUnescaped(cur, openTag, scan);
              final nc = _indexOfUnescaped(cur, closeToken, scan);
              if (nc < 0) {
                if (no >= 0) {
                  envDepth++;
                  scan = no + openTag.length;
                  continue;
                }
                break;
              }
              if (no >= 0 && no < nc) {
                envDepth++;
                scan = no + openTag.length;
              } else {
                envDepth--;
                scan = nc + closeToken.length;
                if (envDepth == 0) {
                  closedAt = scan;
                  break;
                }
              }
            }
            if (closedAt >= 0) {
              buf.write(cur.substring(0, closedAt));
              final tail = cur.substring(closedAt).trim();
              if (tail.isNotEmpty) suffix = tail;
              foundClose = true;
              i++;
              break;
            }
          }
          buf.write(cur);
          i++;
          guard++;
        }
        final formulaText = buf.toString();
        if (foundClose) {
          final mathStyle = baseStyle.copyWith(
            fontSize: fontSize + 0.5,
            height: 1.35,
          );
          widgets.add(
            MathDisplayBox(
              child: Text.rich(
                TextSpan(
                  style: mathStyle,
                  children: MathTextRenderer.buildInlineSpans(
                    formulaText,
                    mathStyle,
                    display: true,
                  ),
                ),
              ),
            ),
          );
        } else {
          widgets.add(Text(formulaText, style: baseStyle));
        }
        if (suffix != null) {
          widgets.add(
            Text.rich(
              TextSpan(
                children: parseInlineSpans(
                  suffix,
                  baseStyle,
                  isDark: isDark,
                  codeBg: ac.surfaceAlt,
                ),
              ),
              textDirection: detectTextDirection(suffix),
            ),
          );
        }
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

      // 本地图片块 ![alt](path)（通过 _SafeNoteImage 缓存路径解析，避免每次 rebuild 同步查盘）
      final imgMatch = RegExp(r'^!\[([^\]]*)\]\(([^)]+)\)$').firstMatch(trimmed);
      if (imgMatch != null) {
        final alt = imgMatch.group(1)!.trim();
        final rawTarget = imgMatch.group(2)!.trim();
        widgets.add(
          _SafeNoteImage(
            rawTarget: rawTarget,
            alt: alt,
            ac: ac,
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
                  codeBg: ac.surfaceAlt,
                ),
              ),
              textDirection: detectTextDirection(headingText),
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
                  codeBg: ac.surfaceAlt,
                ),
              ),
              textDirection: detectTextDirection(quoteLines.join('\n')),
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
                        codeBg: ac.surfaceAlt,
                      ),
                    ),
                    textDirection: detectTextDirection(ulMatch.group(1)!),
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
                        codeBg: ac.surfaceAlt,
                      ),
                    ),
                    textDirection: detectTextDirection(olMatch.group(2)!),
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
            children: parseInlineSpans(
              line,
              baseStyle,
              isDark: isDark,
              codeBg: ac.surfaceAlt,
            ),
          ),
          textDirection: detectTextDirection(line),
        ),
      );
      i++;
    }

    return widgets;
  }

  static final RegExp _beginEnvRegex = RegExp(r'\\begin\{([A-Za-z*]+)\}');

  static int _findClosingSkippingMath(String s, String marker, int from) {
    var i = from;
    while (i <= s.length - marker.length) {
      if (s[i] == r'$' ||
          s.startsWith(r'\(', i) ||
          s.startsWith(r'\[', i) ||
          s.startsWith(r'\begin{', i)) {
        final mathEnd = MathTextRenderer.findMathSpanEnd(s, i);
        if (mathEnd != -1) {
          i = mathEnd;
          continue;
        }
      }
      if (s.startsWith(marker, i)) return i;
      i++;
    }
    return -1;
  }

  static (int, String, String?)? _findUnclosedDisplayMathStart(String line) {
    final codeRanges = _inlineCodeRanges(line);
    bool inCode(int idx) {
      for (final r in codeRanges) {
        if (idx >= r.$1 && idx < r.$2) return true;
      }
      return false;
    }

    var pos = 0;
    while (pos < line.length) {
      final idx = line.indexOf(r'\[', pos);
      if (idx < 0) break;
      if (!inCode(idx) && !MathTextRenderer.isEscapedAt(line, idx)) {
        final close = _indexOfUnescaped(line, r'\]', idx + 2);
        if (close < 0) return (idx, r'\]', null);
        pos = close + 2;
        continue;
      }
      pos = idx + 2;
    }
    pos = 0;
    while (pos < line.length) {
      final idx = line.indexOf(r'$$', pos);
      if (idx < 0) break;
      if (!inCode(idx) && !MathTextRenderer.isEscapedAt(line, idx)) {
        final close = _indexOfUnescaped(line, r'$$', idx + 2);
        if (close < 0) return (idx, r'$$', null);
        pos = close + 2;
        continue;
      }
      pos = idx + 2;
    }
    for (final m in _beginEnvRegex.allMatches(line)) {
      if (inCode(m.start) || MathTextRenderer.isEscapedAt(line, m.start)) {
        continue;
      }
      final env = m.group(1)!;
      if (!MathTextRenderer.isSupportedEnv(env)) continue;
      final endTag = '\\end{$env}';
      final openTag = '\\begin{$env}';
      var depth = 1;
      var scan = m.end;
      while (scan < line.length && depth > 0) {
        final no = _indexOfUnescaped(line, openTag, scan);
        final nc = _indexOfUnescaped(line, endTag, scan);
        if (nc < 0) break;
        if (no >= 0 && no < nc) {
          depth++;
          scan = no + openTag.length;
        } else {
          depth--;
          scan = nc + endTag.length;
        }
      }
      if (depth > 0) {
        return (m.start, endTag, env);
      }
    }
    return null;
  }

  static List<(int, int)> _inlineCodeRanges(String line) {
    final ranges = <(int, int)>[];
    var i = 0;
    while (i < line.length) {
      if (line[i] == '`') {
        final close = line.indexOf('`', i + 1);
        if (close < 0) break;
        ranges.add((i, close + 1));
        i = close + 1;
        continue;
      }
      i++;
    }
    return ranges;
  }

  static int _indexOfUnescaped(String s, String token, int from) {
    var pos = from;
    while (pos <= s.length - token.length) {
      final idx = s.indexOf(token, pos);
      if (idx < 0) return -1;
      if (!MathTextRenderer.isEscapedAt(s, idx)) return idx;
      pos = idx + 1;
    }
    return -1;
  }

  /// 查找嵌套同名 HTML 标签的配对闭合标签范围 `(innerEnd, afterClose)`。
  static (int, int)? _findBalancedTagClose(
    String input,
    int contentStart,
    String tagName,
  ) {
    final pattern = RegExp(
      '<(/?)$tagName\\b[^>]*>',
      caseSensitive: false,
    );
    var depth = 1;
    for (final m in pattern.allMatches(input, contentStart)) {
      if (m.group(1) == '/') {
        depth--;
        if (depth == 0) {
          return (m.start, m.end);
        }
      } else {
        depth++;
      }
    }
    return null;
  }
}

class _SafeNoteImage extends StatefulWidget {
  const _SafeNoteImage({
    required this.rawTarget,
    required this.alt,
    required this.ac,
  });

  final String rawTarget;
  final String alt;
  final AppThemeColors ac;

  @override
  State<_SafeNoteImage> createState() => _SafeNoteImageState();
}

class _SafeNoteImageState extends State<_SafeNoteImage> {
  File? _file;

  @override
  void initState() {
    super.initState();
    _file = DraftImageExporter.resolveSafeNoteAttachment(widget.rawTarget);
  }

  @override
  void didUpdateWidget(covariant _SafeNoteImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rawTarget != widget.rawTarget) {
      _file = DraftImageExporter.resolveSafeNoteAttachment(widget.rawTarget);
    }
  }

  Widget _placeholder() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: widget.ac.surfaceAlt,
          borderRadius: BorderRadius.circular(MaoRadius.small),
          border: Border.all(
            color: widget.ac.border,
            width: MaoLine.width,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.broken_image_outlined,
                size: 16, color: widget.ac.textTertiary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                widget.alt.isNotEmpty
                    ? '图片已移除：${widget.alt}'
                    : '本地图片已移除',
                style:
                    MaoType.microStyle.copyWith(color: widget.ac.textTertiary),
              ),
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final file = _file;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: file != null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GestureDetector(
                  onTap: () => showMaoDialog<void>(
                    context: context,
                    builder: (ctx) => Dialog(
                      backgroundColor: Colors.black,
                      insetPadding: const EdgeInsets.all(12),
                      child: Stack(
                        children: [
                          InteractiveViewer(
                            maxScale: 4,
                            child: Center(
                              child: Image.file(
                                file,
                                errorBuilder: (_, __, ___) => _placeholder(),
                              ),
                            ),
                          ),
                          Positioned(
                            top: 8,
                            right: 8,
                            child: IconButton(
                              icon:
                                  const Icon(Icons.close, color: Colors.white),
                              onPressed: () => Navigator.pop(ctx),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(MaoRadius.small),
                      border: Border.all(
                        color: widget.ac.border,
                        width: MaoLine.width,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    constraints: const BoxConstraints(maxHeight: 260),
                    child: Image.file(
                      file,
                      fit: BoxFit.contain,
                      cacheWidth: (MediaQuery.sizeOf(context).width *
                              MediaQuery.devicePixelRatioOf(context))
                          .round()
                          .clamp(480, 1280),
                      errorBuilder: (_, __, ___) => _placeholder(),
                    ),
                  ),
                ),
                if (widget.alt.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    widget.alt,
                    style: MaoType.microStyle
                        .copyWith(color: widget.ac.textTertiary),
                  ),
                ],
              ],
            )
          : _placeholder(),
    );
  }
}
