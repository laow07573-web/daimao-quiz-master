import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/math_text_renderer.dart';
import '../utils/text_direction_helper.dart';
import 'math_display_box.dart';
import 'package:flutter/material.dart';
import '../services/debug_log_service.dart';

/// AI 回复渲染器：轻量富文本解析（自研，不依赖第三方 Markdown 包）
/// 支持：**加粗**、`行内代码`、```代码块```、- 列表、1. 有序列表、#/##/### 标题、
/// Markdown 表格（| a | b | / |---|---|）、以及单行/多行 LaTeX 数学公式块
/// （`$...$`、`$$...$$`、`\(...\)`、`\[...\]`、`\begin{...}...\end{...}`）。
/// v1.28 结构色 —— 答案(绿)/题眼(蓝)/避坑指南(红+浅底)/一句话记忆(蓝+浅底)
/// 关键词标记 —— `==关键词==` 蓝、`!!关键词!!` 红（未闭合时容错回退原文）。
class AiResponseWidget extends StatelessWidget {
  final String text;
  final double fontSize;
  final Color? color;

  const AiResponseWidget({
    super.key,
    required this.text,
    this.fontSize = 13,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final textColor = color ?? ac.textPrimary;
    final base = TextStyle(
      fontSize: fontSize,
      height: 1.6,
      color: textColor,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: _parseBlocks(_sanitize(text))
          .map((b) => _buildBlock(b, base, ac))
          .toList(),
    );
  }

  // ======================== 块级解析 ========================

  static final RegExp _beginEnvRegex = RegExp(r'\\begin\{([A-Za-z*]+)\}');

  /// 检测单行文本中是否打开了尚未闭合的多行数学块（跳过行内反引号代码块与转义定界符）。
  /// 返回 `(openIdx, closeToken, envNameOrNull)` 或 `null`。
  static (int, String, String?)? _findUnclosedDisplayMathStart(String line) {
    final codeRanges = _inlineCodeRanges(line);
    bool inCode(int idx) {
      for (final r in codeRanges) {
        if (idx >= r.$1 && idx < r.$2) return true;
      }
      return false;
    }

    // 1. \[ ...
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
    // 2. $$ ...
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
    // 3. \begin{env} ...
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
        final nextOpen = _indexOfUnescaped(line, openTag, scan);
        final nextClose = _indexOfUnescaped(line, endTag, scan);
        if (nextClose < 0) break;
        if (nextOpen >= 0 && nextOpen < nextClose) {
          depth++;
          scan = nextOpen + openTag.length;
        } else {
          depth--;
          scan = nextClose + endTag.length;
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

  List<_Block> _parseBlocks(String raw) {
    final blocks = <_Block>[];
    final lines = raw.split('\n');
    var i = 0;
    while (i < lines.length) {
      final rawLine = lines[i];
      final t = rawLine.replaceFirst(RegExp(r'^\s+'), '');
      if (t.isEmpty) {
        i++;
        continue;
      }

      // 围栏代码块 ```
      if (t.startsWith('```')) {
        final codeLines = <String>[];
        i++;
        while (i < lines.length &&
            !lines[i].replaceFirst(RegExp(r'^\s+'), '').startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        blocks.add(_CodeBlock(codeLines.join('\n')));
        continue;
      }

      // 独立多行展示公式块（\[...\]、$$...$$、\begin{...}...\end{...}）
      final openMath = _findUnclosedDisplayMathStart(t);
      if (openMath != null) {
        final (openIdx, closeToken, envName) = openMath;
        final openTag = envName != null ? '\\begin{$envName}' : null;
        final prefix = t.substring(0, openIdx).trimRight();
        if (prefix.isNotEmpty) {
          blocks.add(_TextBlock([_parseTextLine(prefix)]));
        }
        final buf = StringBuffer(t.substring(openIdx));
        String? suffix;
        var foundClose = false;
        var envDepth = 1;
        if (openTag != null) {
          var scan = openIdx + openTag.length;
          while (scan < t.length) {
            final no = _indexOfUnescaped(t, openTag, scan);
            final nc = _indexOfUnescaped(t, closeToken, scan);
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
        blocks.add(foundClose
            ? _MathBlock(formulaText)
            : _TextBlock([
                for (final l in formulaText.split('\n'))
                  if (l.trim().isNotEmpty) _parseTextLine(l.trimLeft()),
              ]));
        if (suffix != null) {
          blocks.add(_TextBlock([_parseTextLine(suffix)]));
        }
        continue;
      }

      // 表格块：| ... | 行 + 下一行分隔行 |---|
      if (t.startsWith('|') &&
          i + 1 < lines.length &&
          _isTableDivider(lines[i + 1].replaceFirst(RegExp(r'^\s+'), ''))) {
        final rows = <List<String>>[_splitTableRow(t)];
        i += 2;
        while (i < lines.length) {
          final l = lines[i].replaceFirst(RegExp(r'^\s+'), '');
          if (l.startsWith('|')) {
            rows.add(_splitTableRow(l));
            i++;
          } else {
            break;
          }
        }
        blocks.add(_TableBlock(rows));
        continue;
      }

      // 文本块：连续普通行聚合，遇到表格/代码块/未闭合多行公式块立即断块
      final textLines = <_TextLine>[];
      while (i < lines.length) {
        final line = lines[i].replaceFirst(RegExp(r'^\s+'), '');
        if (line.isEmpty) break;
        if (line.startsWith('```')) break;
        if (line.startsWith('|') &&
            i + 1 < lines.length &&
            _isTableDivider(lines[i + 1].replaceFirst(RegExp(r'^\s+'), ''))) {
          break;
        }
        if (_findUnclosedDisplayMathStart(line) != null) break;
        textLines.add(_parseTextLine(line));
        i++;
      }
      if (textLines.isNotEmpty) blocks.add(_TextBlock(textLines));
    }
    return blocks;
  }

  _TextLine _parseTextLine(String line) {
    // 结构标签（兼容新版教辅风格与旧版缓存解析）
    // 兼容 `**答案：** B`、`**答案：B**`、`答案：B`，同时绝不破坏正文公式里的 `**`（如 `$A^{**}$`）。
    final sec = RegExp(
      r'^(\*{0,2})(答案|题眼|解析|避坑指南|一句话记忆|解题思路|核心解析|参考要点|推导过程|选项辨析|原理与展开|作答识别|易错提醒|答对要点|遗漏/偏差|参考补充)[：:](\*{0,2})\s*',
    ).firstMatch(line);
    if (sec != null) {
      final hadLeadingBold = sec.group(1) == '**';
      final hadColonBold = sec.group(3) == '**';
      final name = sec.group(2)!;
      var rest = line.substring(sec.end).trimRight();
      // 仅当开头有 `**` 且标签冒号后没有闭合 `**`、同时整行以 `**` 结尾时，才剥离外层配对 `**`
      if (hadLeadingBold && !hadColonBold && rest.endsWith('**') && rest.length >= 2) {
        rest = rest.substring(0, rest.length - 2).trimRight();
      }
      return _TextLine('$name：', 0, rest, name);
    }

    var leading = '';
    var headingLevel = 0;
    if (line.startsWith('### ')) {
      headingLevel = 3;
      line = line.substring(4);
    } else if (line.startsWith('## ')) {
      headingLevel = 2;
      line = line.substring(3);
    } else if (line.startsWith('# ')) {
      headingLevel = 1;
      line = line.substring(2);
    } else if (line.startsWith('- ') || line.startsWith('* ')) {
      leading = '•  ';
      line = line.substring(2);
    } else {
      final ol = RegExp(r'^(\d+)\. ').firstMatch(line);
      if (ol != null) {
        leading = '${ol.group(1)}. ';
        line = line.substring(ol.end);
      }
    }
    return _TextLine(leading, headingLevel, line.trimRight());
  }

  bool _isTableDivider(String line) {
    if (!line.startsWith('|') || line.length < 4) return false;
    final rest =
        line.replaceAll('|', '').replaceAll('-', '').replaceAll(':', '').trim();
    return rest.isEmpty;
  }

  List<String> _splitTableRow(String line) {
    var s = line.trim();
    if (s.startsWith('|')) s = s.substring(1);
    if (s.endsWith('|') && !MathTextRenderer.isEscapedAt(s, s.length - 1)) {
      s = s.substring(0, s.length - 1);
    }
    final cells = <String>[];
    final buf = StringBuffer();
    var i = 0;
    while (i < s.length) {
      final ch = s[i];
      // 跳过所有 4 类完整数学定界符，避免 \( |x| \) / \begin{array}{|c|c|} 被误切列
      if (ch == r'$' ||
          s.startsWith(r'\(', i) ||
          s.startsWith(r'\[', i) ||
          s.startsWith(r'\begin{', i)) {
        final end = MathTextRenderer.findMathSpanEnd(s, i);
        if (end != -1) {
          buf.write(s.substring(i, end));
          i = end;
          continue;
        }
      }
      // 数学外部的转义竖线 `\|` 还原为 `|`
      if (ch == r'\' && i + 1 < s.length) {
        if (s[i + 1] == '|') {
          buf.write('|');
        } else {
          buf.write(ch);
          buf.write(s[i + 1]);
        }
        i += 2;
        continue;
      }
      if (ch == '|') {
        cells.add(buf.toString().trim());
        buf.clear();
        i++;
        continue;
      }
      buf.write(ch);
      i++;
    }
    cells.add(buf.toString().trim());
    return cells;
  }

  /// 在 `s` 中从 `from` 起寻找最早的合法数学公式起点（`$$` / `$` / `\(` / `\[` / `\begin{`）。
  static int _findNextMathStart(String s, int from) {
    var i = from;
    while (i < s.length) {
      if (s[i] == r'\') {
        if (s.startsWith(r'\(', i) ||
            s.startsWith(r'\[', i) ||
            s.startsWith(r'\begin{', i)) {
          if (MathTextRenderer.findMathSpanEnd(s, i) != -1) return i;
        }
        if (i + 1 < s.length) {
          i += 2;
          continue;
        }
      }
      if (s[i] == r'$') {
        if (MathTextRenderer.findMathSpanEnd(s, i) != -1) return i;
      }
      i++;
    }
    return -1;
  }

  /// 在跳过原子数学公式的前提下寻找行内 Markdown 闭合标记。
  static int _findMarkerSkippingMath(String s, String marker, int from) {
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

  // ======================== 块级渲染 ========================

  Widget _buildBlock(_Block block, TextStyle base, AppThemeColors ac) {
    if (block is _CodeBlock) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Container(
          width: double.infinity,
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
              block.code,
              style: base.copyWith(
                fontFamily: 'monospace',
                fontSize: (base.fontSize ?? fontSize) - 1,
                height: 1.5,
              ),
            ),
          ),
        ),
      );
    }

    if (block is _MathBlock) {
      final mathBase = base.copyWith(
        fontSize: (base.fontSize ?? fontSize) + 0.5,
        height: 1.35,
      );
      return MathDisplayBox(
        child: Text.rich(
          TextSpan(
            style: mathBase,
            children: MathTextRenderer.buildInlineSpans(
              block.latex,
              mathBase,
              display: true,
            ),
          ),
        ),
      );
    }

    if (block is _TableBlock) {
      final colCount = block.rows
          .fold<int>(0, (maxCols, r) => r.length > maxCols ? r.length : maxCols);
      if (colCount == 0) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Table(
            border: TableBorder.all(color: ac.border, width: MaoLine.width),
            defaultColumnWidth: const IntrinsicColumnWidth(),
            children: block.rows.take(30).toList().asMap().entries.map((e) {
              final isHead = e.key == 0;
              final rawRow = e.value;
              final cells = rawRow.length == colCount
                  ? rawRow
                  : rawRow.length > colCount
                      ? rawRow.sublist(0, colCount)
                      : [
                          ...rawRow,
                          for (var k = rawRow.length; k < colCount; k++) '',
                        ];
              return TableRow(
                children: cells.map((cell) {
                  final cellBase = base.copyWith(
                    fontSize: fontSize - 1,
                    height: 1.4,
                    fontWeight: isHead ? FontWeight.bold : FontWeight.normal,
                  );
                  return ConstrainedBox(
                    constraints:
                        const BoxConstraints(minWidth: 64, maxWidth: 220),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 4),
                      child: Text.rich(TextSpan(
                        style: cellBase,
                        children: _inline(cell, cellBase, ac),
                      )),
                    ),
                  );
                }).toList(),
              );
            }).toList(),
          ),
        ),
      );
    }

    final lines = (block as _TextBlock).lines;
    final hasRtl =
        lines.any((l) => detectTextDirection(l.content) == TextDirection.rtl);
    if (hasRtl) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final L in lines)
            Builder(builder: (_) {
              final double sz = L.headingLevel == 1
                  ? fontSize + 6
                  : L.headingLevel == 2
                      ? fontSize + 4
                      : L.headingLevel == 3
                          ? fontSize + 2
                          : fontSize;
              final sec = _sectionStyle(L.section, ac);
              final TextStyle ls = base.copyWith(
                fontSize: sz,
                fontWeight:
                    L.headingLevel > 0 || sec.bold ? FontWeight.bold : null,
                color: sec.color ?? base.color,
                backgroundColor: sec.background,
              );
              final lineDir = detectTextDirection(L.content);
              return Text.rich(
                TextSpan(style: ls, children: [
                  if (L.leading.isNotEmpty) TextSpan(text: L.leading),
                  ..._inline(L.content, ls, ac),
                ]),
                textDirection: lineDir,
              );
            }),
        ],
      );
    }

    final spans = <InlineSpan>[];
    for (var idx = 0; idx < lines.length; idx++) {
      final L = lines[idx];
      final double sz = L.headingLevel == 1
          ? fontSize + 6
          : L.headingLevel == 2
              ? fontSize + 4
              : L.headingLevel == 3
                  ? fontSize + 2
                  : fontSize;
      final sec = _sectionStyle(L.section, ac);
      final TextStyle ls = base.copyWith(
        fontSize: sz,
        fontWeight: L.headingLevel > 0 || sec.bold ? FontWeight.bold : null,
        color: sec.color ?? base.color,
        backgroundColor: sec.background,
      );
      spans.add(TextSpan(style: ls, children: [
        if (L.leading.isNotEmpty) TextSpan(text: L.leading),
        ..._inline(L.content, ls, ac),
      ]));
      if (idx < lines.length - 1) {
        spans.add(const TextSpan(text: '\n'));
      }
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text.rich(TextSpan(children: spans)),
    );
  }

  /// 结构标签 → 颜色/字重/底色（v1.28）
  _SectionStyle _sectionStyle(String? section, AppThemeColors ac) {
    switch (section) {
      case '答案':
      case '答对要点':
        return _SectionStyle(color: ac.success, bold: true);
      case '题眼':
      case '解题思路':
      case '核心解析':
      case '参考要点':
        return _SectionStyle(color: ac.info, bold: true);
      case '解析':
      case '推导过程':
      case '选项辨析':
      case '原理与展开':
      case '作答识别':
      case '参考补充':
        return const _SectionStyle(bold: true);
      case '避坑指南':
      case '易错提醒':
      case '遗漏/偏差':
        return _SectionStyle(
            color: ac.danger, bold: true, background: ac.dangerSoft);
      case '一句话记忆':
        return _SectionStyle(
            color: ac.info, bold: true, background: ac.infoSoft);
      default:
        return const _SectionStyle();
    }
  }

  /// 行内解析：**加粗**、`代码`、==蓝关键词==、!!红关键词!! 与原子数学公式交替扫描。
  /// 支持嵌套标记；闭合搜索跳过公式内部，避免 `$A^{**}$` / `\(a!!\)` 撕裂定界符。
  List<InlineSpan> _inline(
    String s,
    TextStyle base,
    AppThemeColors ac, {
    int depth = 0,
  }) {
    if (depth > 4) {
      return MathTextRenderer.containsMath(s)
          ? MathTextRenderer.buildInlineSpans(s, base)
          : [TextSpan(text: s, style: base)];
    }
    final spans = <InlineSpan>[];
    var i = 0;

    int? findNext(int from) {
      final cands = <int>[
        s.indexOf('**', from),
        s.indexOf('`', from),
        s.indexOf('==', from),
        s.indexOf('!!', from),
        _findNextMathStart(s, from),
      ].where((p) => p != -1).toList();
      if (cands.isEmpty) return null;
      cands.sort();
      return cands.first;
    }

    void addMathText(String chunk, TextStyle style) {
      if (chunk.isEmpty) return;
      if (MathTextRenderer.containsMath(chunk)) {
        spans.addAll(MathTextRenderer.buildInlineSpans(chunk, style));
      } else {
        spans.add(TextSpan(text: chunk, style: style));
      }
    }

    while (i < s.length) {
      final next = findNext(i);
      if (next == null) {
        addMathText(s.substring(i), base);
        break;
      }
      if (next > i) addMathText(s.substring(i, next), base);

      if (s[next] == r'$' ||
          s.startsWith(r'\(', next) ||
          s.startsWith(r'\[', next) ||
          s.startsWith(r'\begin{', next)) {
        final close = MathTextRenderer.findMathSpanEnd(s, next);
        if (close != -1) {
          addMathText(s.substring(next, close), base);
          i = close;
          continue;
        }
      }

      final isBold = s.startsWith('**', next);
      final isCode = !isBold && s.startsWith('`', next);
      final isBlueKw = !isBold && !isCode && s.startsWith('==', next);
      final markerLen = isCode ? 1 : 2;
      final closeMarker = isBold
          ? '**'
          : isCode
              ? '`'
              : isBlueKw
                  ? '=='
                  : '!!';
      final close = isCode
          ? s.indexOf('`', next + 1)
          : _findMarkerSkippingMath(s, closeMarker, next + markerLen);
      if (close == -1) {
        addMathText(s.substring(next), base);
        break;
      }
      final content = s.substring(next + markerLen, close);
      if (isBold) {
        spans.addAll(
          _inline(content, base.copyWith(fontWeight: FontWeight.bold), ac,
              depth: depth + 1),
        );
      } else if (isCode) {
        spans.add(TextSpan(
          text: content,
          style: base.copyWith(
            fontFamily: 'monospace',
            fontSize: (base.fontSize ?? 13) - 1,
            backgroundColor: ac.surfaceAlt,
          ),
        ));
      } else if (isBlueKw) {
        spans.addAll(
          _inline(
            content,
            base.copyWith(color: ac.info, fontWeight: FontWeight.bold),
            ac,
            depth: depth + 1,
          ),
        );
      } else {
        spans.addAll(
          _inline(
            content,
            base.copyWith(color: ac.danger, fontWeight: FontWeight.bold),
            ac,
            depth: depth + 1,
          ),
        );
      }
      i = close + closeMarker.length;
    }
    return spans;
  }

  String _sanitize(String raw) {
    final result = raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll('\uFEFF', '')
        .replaceAll('\u200B', '')
        .replaceAll('\u200C', '')
        .replaceAll('\u200D', '');
    final logger = DebugLogService.instance;
    final removed = raw.length - result.length;
    if (removed > 0) {
      logger.logSanitize(raw.length, result.length, removed);
    }
    return result;
  }
}

// ======================== 块类型（库顶层） ========================

abstract class _Block {}

class _TextBlock extends _Block {
  final List<_TextLine> lines;
  _TextBlock(this.lines);
}

class _TextLine {
  final String leading;
  final int headingLevel;
  final String content;
  final String? section;
  _TextLine(this.leading, this.headingLevel, this.content, [this.section]);
}

class _TableBlock extends _Block {
  final List<List<String>> rows;
  _TableBlock(this.rows);
}

class _CodeBlock extends _Block {
  final String code;
  _CodeBlock(this.code);
}

class _MathBlock extends _Block {
  final String latex;
  _MathBlock(this.latex);
}

class _SectionStyle {
  final Color? color;
  final Color? background;
  final bool bold;
  const _SectionStyle({this.color, this.background, this.bold = false});
}
