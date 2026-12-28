import 'dart:collection';

import 'package:flutter/material.dart';

import 'math_symbol_normalizer.dart';
import 'text_direction_helper.dart';

/// 轻量纯 Flutter 行内 / 块级 LaTeX 数学公式渲染器。
///
/// 零第三方重依赖、快路径零分配（无 `$`/`\(`/ `\[` 时直接返回纯文本）：
/// - 支持 `$...$`、`$$...$$`、`\(...\)`、`\[...\]`；
/// - 支持常用希腊字母、数学运算符与关系符号（`\pm`, `\sigma`, `\mu`, `\sim`, `\log`,
///   `\lfloor`, `\rfloor`, `\times`, `\leq`, `\geq`, `\neq`, `\to`, `\infty` 等）；
/// - 支持 `\text{...}` / `\mathrm{...}` / `\mathbf{...}`；
/// - 支持 `\frac{分子}{分母}` 真堆叠分式（`WidgetSpan`）与 `\sqrt{...}` 根式；
/// - 支持 `^{...}` / `^x` 上标与 `_{...}` / `_x` 下标（优先原生 Unicode 上下标，
///   复杂表达式自动回落至紧凑偏移 `WidgetSpan`）；
/// - 对普通金额 `$100` 等单 `$` 或跨行文本具备安全防误判。
class MathTextRenderer {
  const MathTextRenderer._();

  static const int _maxFracDepth = 4;
  static final RegExp _cjkRegex = RegExp(r'[\u4e00-\u9fff]');

  static bool _isAsciiLetter(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);

  static bool _isHighSurrogate(int cu) => cu >= 0xD800 && cu <= 0xDBFF;
  static bool _isLowSurrogate(int cu) => cu >= 0xDC00 && cu <= 0xDFFF;

  static int _charLenAt(String s, int i) {
    if (i + 1 < s.length &&
        _isHighSurrogate(s.codeUnitAt(i)) &&
        _isLowSurrogate(s.codeUnitAt(i + 1))) {
      return 2;
    }
    return 1;
  }

  static bool containsMath(String text) =>
      MathSymbolNormalizer.containsPua(text) ||
      text.contains(r'$') ||
      text.contains(r'\(') ||
      text.contains(r'\[') ||
      text.contains(r'\begin{');

  static const int _maxInlineCacheEntries = 64;
  static final LinkedHashMap<(String, TextStyle?), List<InlineSpan>>
      _inlineSpanCache = LinkedHashMap();

  /// 将含 LaTeX 公式的文本转为 `InlineSpan` 列表，可直接用于 `Text.rich`。
  /// 命中 64 条 LRU 缓存时直接返回不可变列表，消除刷题切题与滚动期重复解析。
  static List<InlineSpan> buildInlineSpans(String text, TextStyle? baseStyle) {
    final normalized = MathSymbolNormalizer.containsPua(text)
        ? MathSymbolNormalizer.normalize(text)
        : text;
    if (!containsMath(normalized)) {
      return [TextSpan(text: normalized, style: baseStyle)];
    }

    final cacheKey = (normalized, baseStyle);
    final cached = _inlineSpanCache.remove(cacheKey);
    if (cached != null) {
      _inlineSpanCache[cacheKey] = cached;
      return cached;
    }

    final spans = <InlineSpan>[];
    final len = normalized.length;
    var cursor = 0;
    final scanState = _MathScanState();

    while (cursor < len) {
      final hit = _findNextMath(normalized, cursor, scanState);
      if (hit == null) {
        if (cursor < len) {
          spans.add(TextSpan(
              text: normalized.substring(cursor), style: baseStyle));
        }
        break;
      }
      if (hit.start > cursor) {
        spans.add(TextSpan(
            text: normalized.substring(cursor, hit.start), style: baseStyle));
      }
      spans.addAll(_renderMathExpr(hit.expr, baseStyle, display: hit.display));
      cursor = hit.end;
    }

    if (spans.isEmpty) {
      spans.add(TextSpan(text: normalized, style: baseStyle));
    }
    final result = List<InlineSpan>.unmodifiable(spans);
    _inlineSpanCache[cacheKey] = result;
    if (_inlineSpanCache.length > _maxInlineCacheEntries) {
      _inlineSpanCache.remove(_inlineSpanCache.keys.first);
    }
    return result;
  }

  /// 将纯公式表达式（不含 `$` 定界符）直接转为 `InlineSpan` 列表，
  /// 用于计算题实时预览与答案反馈，避免中文单位或符号泄露 `$`。
  static List<InlineSpan> buildFormulaSpans(
    String expr,
    TextStyle? baseStyle, {
    bool display = false,
  }) {
    final trimmed = expr.trim();
    if (trimmed.isEmpty) return const [];
    final formatted = _formatReadableFractions(trimmed);
    return _renderMathExpr(formatted, baseStyle, display: display);
  }

  /// 纯公式渲染组件（不经 `$` 分隔符扫描）。
  static Widget buildFormulaText(
    String expr, {
    TextStyle? style,
    bool display = false,
    int? maxLines,
    TextOverflow? overflow,
    TextAlign? textAlign,
    TextDirection? textDirection,
  }) {
    final spans = buildFormulaSpans(expr, style, display: display);
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: maxLines,
      overflow: overflow ?? TextOverflow.clip,
      textAlign: textAlign,
      textDirection: textDirection ?? detectTextDirection(expr),
    );
  }

  /// 将可读分式 `(分子)/(分母)` 转为 `\frac{分子}{分母}` 以便预览真堆叠分式。
  /// 带循环上限防止异常括号导致卡死；跳过函数调用（`sin(x)/(2)`）、指数（`e^(x)/(2)`）
  /// 与空括号（`()/()`）。
  static String _formatReadableFractions(String input) {
    var s = input;
    var searchFrom = 0;
    for (var guard = 0; guard < 16; guard++) {
      final sepIdx = s.indexOf(')/(', searchFrom);
      if (sepIdx < 0) break;

      // 从 sepIdx 处的 ')' 向前匹配对应的 '('
      var depth = 0;
      var numStart = -1;
      for (var i = sepIdx; i >= 0; i--) {
        if (s[i] == ')') {
          depth++;
        } else if (s[i] == '(') {
          depth--;
          if (depth == 0) {
            numStart = i;
            break;
          }
        }
      }

      // 从 sepIdx + 2 处的 '(' 向后匹配对应的 ')'
      depth = 0;
      var denEnd = -1;
      for (var i = sepIdx + 2; i < s.length; i++) {
        if (s[i] == '(') {
          depth++;
        } else if (s[i] == ')') {
          depth--;
          if (depth == 0) {
            denEnd = i;
            break;
          }
        }
      }

      if (numStart < 0 || denEnd < 0) {
        searchFrom = sepIdx + 3;
        continue;
      }
      // 跳过函数参数或指数括号：sin(x)/(2)、f(x)/(2)、e^(x)/(2) 等
      if (numStart > 0 && RegExp(r'[A-Za-z^_]').hasMatch(s[numStart - 1])) {
        searchFrom = sepIdx + 3;
        continue;
      }
      final numExpr = s.substring(numStart + 1, sepIdx);
      final denExpr = s.substring(sepIdx + 3, denEnd);
      if (numExpr.isEmpty || denExpr.isEmpty) {
        searchFrom = sepIdx + 3;
        continue;
      }
      s = s.replaceRange(numStart, denEnd + 1, r'\frac{' '$numExpr}{$denExpr}');
      searchFrom = 0;
    }
    return s;
  }

  /// 便捷渲染组件：无公式时退化为普通 `Text`（零开销），有公式时用 `Text.rich`。
  /// 自动识别阿拉伯语/希伯来语等 RTL 文本并设置正确的 `TextDirection`。
  static Widget buildText(
    String text, {
    TextStyle? style,
    int? maxLines,
    TextOverflow? overflow,
    TextAlign? textAlign,
    TextDirection? textDirection,
  }) {
    final clean = MathSymbolNormalizer.containsPua(text)
        ? MathSymbolNormalizer.normalize(text)
        : text;
    final dir = textDirection ?? detectTextDirection(clean);
    if (!containsMath(clean)) {
      return Text(
        clean,
        style: style,
        maxLines: maxLines,
        overflow: overflow,
        textAlign: textAlign,
        textDirection: dir,
      );
    }
    return Text.rich(
      TextSpan(style: style, children: buildInlineSpans(clean, style)),
      maxLines: maxLines,
      overflow: overflow ?? TextOverflow.clip,
      textAlign: textAlign,
      textDirection: dir,
    );
  }

  static const Set<String> _matrixEnvs = {
    'pmatrix',
    'bmatrix',
    'vmatrix',
    'Bmatrix',
    'matrix',
    'cases',
    'Vmatrix',
  };

  static _MathMatch? _findNextMath(String s, int from, _MathScanState state) {
    final len = s.length;
    var i = from;
    while (i < len) {
      final ch = s.codeUnitAt(i);
      // 转义 \$ 跳过
      if (ch == 0x5C && i + 1 < len) {
        final next = s.codeUnitAt(i + 1);
        if (next == 0x24) {
          i += 2;
          continue;
        }
        // \begin{pmatrix|bmatrix|vmatrix|Vmatrix|Bmatrix|matrix|cases}...\end{...}
        if (next == 0x62 && s.startsWith(r'\begin{', i)) {
          final envArg = _readArg(s, i + 6);
          final envName = envArg.content.trim();
          if (_matrixEnvs.contains(envName)) {
            final endTag = '\\end{$envName}';
            final endPos = s.indexOf(endTag, envArg.nextIndex);
            if (endPos != -1) {
              return _MathMatch(
                i,
                endPos + endTag.length,
                s.substring(i, endPos + endTag.length),
                display: envName != 'cases',
              );
            }
          }
        }
        // \( ... \)
        if (next == 0x28 && !state.noParenClose) {
          final close = s.indexOf(r'\)', i + 2);
          if (close == -1) {
            state.noParenClose = true;
          } else {
            final expr = s.substring(i + 2, close).trim();
            if (expr.isNotEmpty) {
              return _MathMatch(i, close + 2, expr, display: false);
            }
          }
        }
        // \[ ... \]
        if (next == 0x5B && !state.noBracketClose) {
          final close = s.indexOf(r'\]', i + 2);
          if (close == -1) {
            state.noBracketClose = true;
          } else {
            final expr = s.substring(i + 2, close).trim();
            if (expr.isNotEmpty) {
              return _MathMatch(i, close + 2, expr, display: true);
            }
          }
        }
      }

      if (ch == 0x24) {
        // $$ ... $$
        if (i + 1 < len && s.codeUnitAt(i + 1) == 0x24) {
          if (!state.noDoubleDollarClose) {
            final close = s.indexOf(r'$$', i + 2);
            if (close == -1) {
              state.noDoubleDollarClose = true;
            } else {
              final expr = s.substring(i + 2, close).trim();
              if (expr.isNotEmpty) {
                return _MathMatch(i, close + 2, expr, display: true);
              }
            }
          }
          i += 2;
          continue;
        }
        // 单 $ ... $：不跨行、紧跟开 $ 不为空白、闭合 $ 前不为空白、防货币误判
        if (i + 1 < len && !_isSpace(s.codeUnitAt(i + 1))) {
          var close = i + 1;
          var found = -1;
          while (close < len) {
            final c = s.codeUnitAt(close);
            if (c == 0x0A || c == 0x0D) break; // 不跨行
            if (c == 0x5C && close + 1 < len) {
              close += 2;
              continue;
            }
            if (c == 0x24) {
              if (close > i + 1 && !_isSpace(s.codeUnitAt(close - 1))) {
                found = close;
              }
              break;
            }
            close++;
          }
          if (found != -1) {
            final expr = s.substring(i + 1, found);
            if (_looksLikeMath(expr)) {
              return _MathMatch(i, found + 1, expr, display: false);
            }
          }
        }
      }
      i++;
    }
    return null;
  }

  static bool _isSpace(int cu) => cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D;

  /// 防货币误判：如「价格 $100 到 $200」中间含中文且不含反斜杠/上下标时不判作公式；
  /// 但允许 `$U_线$`、`$I_总$`、`$R_{等效}$` 等理工科中文下标公式。
  static bool _looksLikeMath(String expr) {
    if (expr.isEmpty) return false;
    final hasCjk = _cjkRegex.hasMatch(expr);
    if (!hasCjk) return true;
    return expr.contains(r'\') || RegExp(r'[A-Za-z][_^]').hasMatch(expr);
  }

  // ── 公式内部解析 → InlineSpan ──────────────────────────────────────────

  static List<InlineSpan> _renderMathExpr(
    String expr,
    TextStyle? baseStyle, {
    required bool display,
    int depth = 0,
  }) {
    final style = baseStyle ?? const TextStyle(fontSize: 15);
    final spans = <InlineSpan>[];
    final buf = StringBuffer();
    final len = expr.length;
    var i = 0;

    void flushText() {
      if (buf.isNotEmpty) {
        spans.add(TextSpan(text: buf.toString(), style: style));
        buf.clear();
      }
    }

    void appendSingleSpace() {
      if (buf.isNotEmpty) {
        if (!buf.toString().endsWith(' ')) buf.write(' ');
      } else if (spans.isNotEmpty) {
        final last = spans.last;
        if (last is TextSpan && (last.text?.endsWith(' ') ?? false)) {
          return;
        }
        buf.write(' ');
      } else {
        buf.write(' ');
      }
    }

    while (i < len) {
      final ch = expr[i];

      // 忽略多余花括号分组 { ... }
      if (ch == '{' || ch == '}') {
        i++;
        continue;
      }

      // 上标 ^ / 下标 _（支持 {...} 与 (...)；相邻 _ 与 ^ 合并为上下堆叠）
      if (ch == '^' || ch == '_') {
        final isSuper = ch == '^';
        final arg1 = _readScriptArg(expr, i + 1);
        i = arg1.nextIndex;
        final plain1 = _toPlainMath(arg1.content);

        // 检查紧邻的另一侧上下标（如 ∫_(0)^(1) / \int_{0}^{1} / ∑_{k=1}^{4}）
        final peek = _skipSpaces(expr, i);
        if (peek < len && expr[peek] == (isSuper ? '_' : '^')) {
          final arg2 = _readScriptArg(expr, peek + 1);
          i = arg2.nextIndex;
          final plain2 = _toPlainMath(arg2.content);
          final supText = isSuper ? plain1 : plain2;
          final subText = isSuper ? plain2 : plain1;
          if (supText.isNotEmpty || subText.isNotEmpty) {
            flushText();
            final fontSize = style.fontSize ?? 15.0;
            final limitStyle = style.copyWith(
              fontSize: (fontSize * 0.66).clamp(9.0, 18.0),
              height: 1.05,
            );
            spans.add(WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(
                padding: const EdgeInsets.only(left: 1, right: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (supText.isNotEmpty) Text(supText, style: limitStyle),
                    if (subText.isNotEmpty) Text(subText, style: limitStyle),
                  ],
                ),
              ),
            ));
          }
          continue;
        }

        final unicode = _toUnicodeScript(plain1, isSuper: isSuper);
        if (unicode != null) {
          buf.write(unicode);
        } else if (plain1.isNotEmpty) {
          flushText();
          final fontSize = style.fontSize ?? 15.0;
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Transform.translate(
              offset: Offset(0, isSuper ? -fontSize * 0.28 : fontSize * 0.22),
              child: Text(
                plain1,
                style: style.copyWith(
                  fontSize: (fontSize * 0.72).clamp(9.5, 24.0),
                  height: 1.0,
                ),
              ),
            ),
          ));
        }
        continue;
      }

      // LaTeX 命令 \cmd
      if (ch == r'\') {
        if (i + 1 >= len) break;
        final nextCharLen = _charLenAt(expr, i + 1);
        final nextCu = expr.codeUnitAt(i + 1);
        // 转义单符号 \% \_ \{ \} \, \; \: \! \\
        if (nextCharLen > 1 || !_isAsciiLetter(nextCu)) {
          final next = expr.substring(i + 1, i + 1 + nextCharLen);
          switch (next) {
            case ',':
            case ';':
            case ':':
            case ' ':
              appendSingleSpace();
            case '!':
              break;
            case r'\':
              buf.write('\n');
            default:
              buf.write(next);
          }
          i += 1 + nextCharLen;
          continue;
        }

        // 读取字母命令名
        var end = i + 1;
        while (end < len && _isAsciiLetter(expr.codeUnitAt(end))) {
          end++;
        }
        final cmd = expr.substring(i + 1, end);
        i = end;

        // 跳过命令后的单个可选空格（如 \pm 1\sigma）
        if (cmd == 'left' || cmd == 'right' || cmd == 'big' || cmd == 'Big') {
          continue;
        }

        // \begin{pmatrix|bmatrix|vmatrix|Bmatrix|matrix|cases} ... \end{...}
        if (cmd == 'begin') {
          final envArg = _readArg(expr, i);
          final envName = envArg.content.trim();
          final endTag = '\\end{$envName}';
          final endPos = _findBalancedEnvEnd(expr, envName, envArg.nextIndex);
          if (endPos != -1 && _matrixEnvs.contains(envName)) {
            final body = expr.substring(envArg.nextIndex, endPos).trim();
            i = endPos + endTag.length;
            flushText();
            spans.add(_buildMatrixSpan(envName, body, style, display: display));
            continue;
          }
          i = envArg.nextIndex;
          continue;
        }

        // \overline{x} / \bar{x}（共轭矩阵 / 均值横线）
        if (cmd == 'overline' || cmd == 'bar') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          final inner = _toPlainMath(arg.content);
          flushText();
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: Container(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: style.color ?? const Color(0xFF111111),
                    width: 1.0,
                  ),
                ),
              ),
              padding: const EdgeInsets.only(top: 1),
              child: Text(inner, style: style.copyWith(height: 1.05)),
            ),
          ));
          continue;
        }

        // \vec{x} / \hat{x} / \dot{x} / \ddot{x} / \widetilde{x} 组合修饰符
        if (cmd == 'vec' ||
            cmd == 'hat' ||
            cmd == 'dot' ||
            cmd == 'ddot' ||
            cmd == 'widetilde') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          final combining = switch (cmd) {
            'vec' => '\u20D7',
            'hat' => '\u0302',
            'dot' => '\u0307',
            'ddot' => '\u0308',
            'widetilde' => '\u0303',
            _ => '\u0302',
          };
          buf.write('${_toPlainMath(arg.content)}$combining');
          continue;
        }

        // \frac{a}{b} / \dfrac{a}{b} / \tfrac{a}{b}（带深度上限防深层嵌套卡死）
        if (cmd == 'frac' || cmd == 'dfrac' || cmd == 'tfrac') {
          final numArg = _readArg(expr, i);
          final denArg = _readArg(expr, numArg.nextIndex);
          i = denArg.nextIndex;
          if (depth >= _maxFracDepth) {
            buf.write(
                '(${_toPlainMath(numArg.content)})/(${_toPlainMath(denArg.content)})');
          } else {
            flushText();
            spans.add(_buildFractionSpan(
              numArg.content,
              denArg.content,
              style,
              display: display,
              depth: depth + 1,
            ));
          }
          continue;
        }

        // \sqrt[n]{x} 或 \sqrt{x}
        if (cmd == 'sqrt') {
          String? rootIdx;
          var pos = _skipSpaces(expr, i);
          if (pos < len && expr[pos] == '[') {
            final rb = expr.indexOf(']', pos + 1);
            if (rb != -1) {
              rootIdx = _toPlainMath(expr.substring(pos + 1, rb));
              pos = rb + 1;
            }
          }
          final radArg = _readArg(expr, pos);
          i = radArg.nextIndex;
          if (rootIdx != null) {
            final sup = _toUnicodeScript(rootIdx, isSuper: true);
            buf.write(sup ?? rootIdx);
          }
          final inner = _toPlainMath(radArg.content);
          buf.write(inner.length <= 2 ? '√$inner' : '√($inner)');
          continue;
        }

        // \text{...} / \mathrm{...} / \mathbf{...} / \mathit{...} / \operatorname{...}
        if (cmd == 'text' ||
            cmd == 'mathrm' ||
            cmd == 'mathbf' ||
            cmd == 'mathit' ||
            cmd == 'operatorname' ||
            cmd == 'boldsymbol') {
          final textArg = _readArg(expr, i);
          i = textArg.nextIndex;
          final inner = textArg.content
              .replaceAll(r'\%', '%')
              .replaceAll(r'\_', '_');
          if (cmd == 'mathbf' || cmd == 'boldsymbol') {
            flushText();
            spans.add(TextSpan(
              text: inner,
              style: style.copyWith(fontWeight: FontWeight.w700),
            ));
          } else {
            buf.write(inner);
          }
          continue;
        }

        // 常见函数名
        if (_functionNames.contains(cmd)) {
          buf.write(cmd);
          continue;
        }

        // 希腊字母 & 数学符号表
        final sym = _symbols[cmd];
        if (sym != null) {
          buf.write(sym);
          // 符号后紧跟空格且下个字符不是字母/数字时避免多出空格
          continue;
        }

        // 未知命令安全回落：不显示反斜杠，保留可读名
        buf.write(cmd);
        continue;
      }

      // 普通字符（保留 UTF-16 代理对完整性）
      final clen = _charLenAt(expr, i);
      buf.write(clen == 1 ? ch : expr.substring(i, i + clen));
      i += clen;
    }

    flushText();
    return spans;
  }

  static WidgetSpan _buildMatrixSpan(
    String envName,
    String body,
    TextStyle style, {
    required bool display,
  }) {
    final rawRows = body
        .split(RegExp(r'\\\\'))
        .map((r) => r.trim())
        .where((r) => r.isNotEmpty)
        .toList();
    final rows = [
      for (final r in rawRows) r.split('&').map((c) => c.trim()).toList(),
    ];
    final maxCols = rows.fold<int>(
      0,
      (m, r) => r.length > m ? r.length : m,
    );
    final fg = style.color ?? const Color(0xFF111111);
    final fontSize = style.fontSize ?? 15.0;
    final cellStyle = style.copyWith(
      fontSize: display ? fontSize * 0.94 : fontSize * 0.86,
      height: 1.2,
    );

    final grid = Table(
      defaultColumnWidth: const IntrinsicColumnWidth(),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        for (final r in rows)
          TableRow(
            children: [
              for (var c = 0; c < maxCols; c++)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 2,
                  ),
                  child: Align(
                    alignment: envName == 'cases'
                        ? Alignment.centerLeft
                        : Alignment.center,
                    child: c < r.length
                        ? Text.rich(
                            TextSpan(
                              style: cellStyle,
                              children: _renderMathExpr(
                                r[c],
                                cellStyle,
                                display: false,
                                depth: 1,
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
            ],
          ),
      ],
    );

    final borderSide = BorderSide(color: fg.withOpacity(0.82), width: 1.2);
    final BoxDecoration deco;
    switch (envName) {
      case 'pmatrix':
        deco = BoxDecoration(
          border: Border(left: borderSide, right: borderSide),
          borderRadius: BorderRadius.horizontal(
            left: Radius.elliptical(6, (rows.length * 10.0).clamp(12.0, 28.0)),
            right: Radius.elliptical(6, (rows.length * 10.0).clamp(12.0, 28.0)),
          ),
        );
      case 'bmatrix':
        deco = BoxDecoration(
          border: Border(left: borderSide, right: borderSide),
        );
      case 'vmatrix':
        deco = BoxDecoration(
          border: Border(left: borderSide, right: borderSide),
        );
      case 'Vmatrix':
        final doubleSide = BorderSide(color: fg.withOpacity(0.82), width: 2.0);
        deco = BoxDecoration(
          border: Border(left: doubleSide, right: doubleSide),
        );
      case 'cases':
        deco = BoxDecoration(
          border: Border(
            left: BorderSide(color: fg.withOpacity(0.88), width: 1.8),
          ),
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(6),
            bottomLeft: Radius.circular(6),
          ),
        );
      case 'Bmatrix':
        deco = BoxDecoration(
          border: Border(left: borderSide, right: borderSide),
          borderRadius: BorderRadius.circular(5),
        );
      default:
        deco = const BoxDecoration();
    }

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
        child: DecoratedBox(
          decoration: deco,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: grid,
          ),
        ),
      ),
    );
  }

  static WidgetSpan _buildFractionSpan(
    String numRaw,
    String denRaw,
    TextStyle baseStyle, {
    required bool display,
    required int depth,
  }) {
    final fontSize = baseStyle.fontSize ?? 15.0;
    final fracStyle = baseStyle.copyWith(
      fontSize: (fontSize * (display ? 0.86 : 0.78)).clamp(10.0, 22.0),
      height: 1.15,
    );
    final lineColor = baseStyle.color ?? const Color(0xFF222222);

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Text.rich(
                  TextSpan(
                    style: fracStyle,
                    children: _renderMathExpr(
                      numRaw,
                      fracStyle,
                      display: false,
                      depth: depth,
                    ),
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
              Container(
                height: 1.0,
                margin: const EdgeInsets.symmetric(vertical: 1.5),
                color: lineColor.withOpacity(0.85),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Text.rich(
                  TextSpan(
                    style: fracStyle,
                    children: _renderMathExpr(
                      denRaw,
                      fracStyle,
                      display: false,
                      depth: depth,
                    ),
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static int _skipSpaces(String s, int i) {
    while (i < s.length && s.codeUnitAt(i) == 0x20) {
      i++;
    }
    return i;
  }

  /// 读取命令参数：`{...}`（支持嵌套花括号）或单个 token（`\cmd` 或单字符）。
  static _ArgResult _readArg(String s, int start) {
    final i = _skipSpaces(s, start);
    if (i >= s.length) return _ArgResult('', i);
    if (s[i] == '{') {
      var depth = 0;
      var j = i;
      while (j < s.length) {
        if (s[j] == r'\' && j + 1 < s.length) {
          j += 2;
          continue;
        }
        if (s[j] == '{') {
          depth++;
        } else if (s[j] == '}') {
          depth--;
          if (depth == 0) {
            return _ArgResult(s.substring(i + 1, j), j + 1);
          }
        }
        j++;
      }
      return _ArgResult(s.substring(i + 1), s.length);
    }
    if (s[i] == r'\' && i + 1 < s.length) {
      var j = i + 1;
      while (j < s.length && _isAsciiLetter(s.codeUnitAt(j))) {
        j++;
      }
      if (j == i + 1) {
        // 非字母转义命令如 \% \_ \{，按完整转义单元读取
        j = i + 1 + _charLenAt(s, i + 1);
      }
      return _ArgResult(s.substring(i, j), j);
    }
    final clen = _charLenAt(s, i);
    return _ArgResult(s.substring(i, i + clen), i + clen);
  }

  /// 读取上下标参数：除了 `{...}` 与单 token 外，额外支持平衡圆括号 `(...)`。
  static _ArgResult _readScriptArg(String s, int start) {
    final i = _skipSpaces(s, start);
    if (i < s.length && s[i] == '(') {
      var depth = 0;
      for (var j = i; j < s.length; j++) {
        if (s[j] == '(') {
          depth++;
        } else if (s[j] == ')') {
          depth--;
          if (depth == 0) {
            return _ArgResult(s.substring(i + 1, j), j + 1);
          }
        }
      }
      return _ArgResult(s.substring(i + 1), s.length);
    }
    return _readArg(s, start);
  }

  static int _findBalancedEnvEnd(String expr, String envName, int start) {
    final openTag = '\\begin{$envName}';
    final closeTag = '\\end{$envName}';
    var depth = 1;
    var pos = start;
    while (pos < expr.length) {
      final nextOpen = expr.indexOf(openTag, pos);
      final nextClose = expr.indexOf(closeTag, pos);
      if (nextClose < 0) return -1;
      if (nextOpen >= 0 && nextOpen < nextClose) {
        depth++;
        pos = nextOpen + openTag.length;
      } else {
        depth--;
        if (depth == 0) return nextClose;
        pos = nextClose + closeTag.length;
      }
    }
    return -1;
  }

  /// 将简单内部公式转为纯 Unicode 串（供上下标 / 根号内部使用）。
  static String _toPlainMath(String expr, {int depth = 0}) {
    if (depth > 8) return expr.replaceAll('{', '').replaceAll('}', '').trim();
    final buf = StringBuffer();
    var i = 0;
    while (i < expr.length) {
      final ch = expr[i];
      if (ch == '{' || ch == '}') {
        i++;
        continue;
      }
      if ((ch == '^' || ch == '_') && i + 1 < expr.length) {
        final isSuper = ch == '^';
        final arg = _readArg(expr, i + 1);
        i = arg.nextIndex;
        final inner = _toPlainMath(arg.content, depth: depth + 1);
        final unicode = _toUnicodeScript(inner, isSuper: isSuper);
        if (unicode != null) {
          buf.write(unicode);
        } else {
          buf.write(isSuper ? '^($inner)' : '_($inner)');
        }
        continue;
      }
      if (ch == r'\' && i + 1 < expr.length) {
        final nextCharLen = _charLenAt(expr, i + 1);
        final nextCu = expr.codeUnitAt(i + 1);
        if (nextCharLen > 1 || !_isAsciiLetter(nextCu)) {
          final next = expr.substring(i + 1, i + 1 + nextCharLen);
          if (next == ',' || next == ';' || next == ':' || next == ' ') {
            if (!buf.toString().endsWith(' ')) buf.write(' ');
          } else if (next != '!') {
            buf.write(next);
          }
          i += 1 + nextCharLen;
          continue;
        }
        var end = i + 1;
        while (end < expr.length && _isAsciiLetter(expr.codeUnitAt(end))) {
          end++;
        }
        final cmd = expr.substring(i + 1, end);
        i = end;
        if (cmd == 'frac' || cmd == 'dfrac' || cmd == 'tfrac') {
          final numArg = _readArg(expr, i);
          final denArg = _readArg(expr, numArg.nextIndex);
          i = denArg.nextIndex;
          final numP = _toPlainMath(numArg.content, depth: depth + 1);
          final denP = _toPlainMath(denArg.content, depth: depth + 1);
          buf.write(numP.length == 1 && denP.length == 1
              ? '$numP/$denP'
              : '($numP)/($denP)');
        } else if (cmd == 'sqrt') {
          String? rootIdx;
          var pos = _skipSpaces(expr, i);
          if (pos < expr.length && expr[pos] == '[') {
            final rb = expr.indexOf(']', pos + 1);
            if (rb != -1) {
              rootIdx = _toPlainMath(expr.substring(pos + 1, rb),
                  depth: depth + 1);
              pos = rb + 1;
            }
          }
          final radArg = _readArg(expr, pos);
          i = radArg.nextIndex;
          if (rootIdx != null) {
            buf.write(_toUnicodeScript(rootIdx, isSuper: true) ?? rootIdx);
          }
          final inner = _toPlainMath(radArg.content, depth: depth + 1);
          buf.write(inner.length <= 2 ? '√$inner' : '√($inner)');
        } else if (cmd == 'text' ||
            cmd == 'mathrm' ||
            cmd == 'mathbf' ||
            cmd == 'operatorname' ||
            cmd == 'boldsymbol') {
          final a = _readArg(expr, i);
          i = a.nextIndex;
          buf.write(_toPlainMath(a.content, depth: depth + 1));
        } else if (cmd == 'bar' ||
            cmd == 'overline' ||
            cmd == 'vec' ||
            cmd == 'hat' ||
            cmd == 'dot' ||
            cmd == 'ddot' ||
            cmd == 'widetilde') {
          final a = _readArg(expr, i);
          i = a.nextIndex;
          final combining = switch (cmd) {
            'bar' || 'overline' => '\u0304',
            'vec' => '\u20D7',
            'hat' => '\u0302',
            'dot' => '\u0307',
            'ddot' => '\u0308',
            'widetilde' => '\u0303',
            _ => '',
          };
          buf.write('${_toPlainMath(a.content, depth: depth + 1)}$combining');
        } else if (cmd == 'circ') {
          buf.write('°');
        } else {
          buf.write(_symbols[cmd] ?? cmd);
        }
        continue;
      }
      final clen = _charLenAt(expr, i);
      buf.write(clen == 1 ? ch : expr.substring(i, i + clen));
      i += clen;
    }
    return buf.toString().trim();
  }

  static String? _toUnicodeScript(String s, {required bool isSuper}) {
    if (s.isEmpty) return null;
    final table = isSuper ? _superMap : _subMap;
    final buf = StringBuffer();
    for (final rune in s.runes) {
      final ch = String.fromCharCode(rune);
      if (ch == ' ') continue;
      final mapped = table[ch];
      if (mapped == null) return null;
      buf.write(mapped);
    }
    return buf.toString();
  }

  static const Set<String> _functionNames = {
    'log',
    'ln',
    'lg',
    'sin',
    'cos',
    'tan',
    'cot',
    'sec',
    'csc',
    'arcsin',
    'arccos',
    'arctan',
    'lim',
    'max',
    'min',
    'sup',
    'inf',
    'exp',
    'det',
    'dim',
    'mod',
  };

  static const Map<String, String> _symbols = {
    // 希腊字母（小写）
    'alpha': 'α',
    'beta': 'β',
    'gamma': 'γ',
    'delta': 'δ',
    'epsilon': 'ε',
    'varepsilon': 'ε',
    'zeta': 'ζ',
    'eta': 'η',
    'theta': 'θ',
    'vartheta': 'ϑ',
    'iota': 'ι',
    'kappa': 'κ',
    'lambda': 'λ',
    'mu': 'μ',
    'nu': 'ν',
    'xi': 'ξ',
    'pi': 'π',
    'rho': 'ρ',
    'sigma': 'σ',
    'tau': 'τ',
    'upsilon': 'υ',
    'phi': 'φ',
    'varphi': 'φ',
    'chi': 'χ',
    'psi': 'ψ',
    'omega': 'ω',
    // 希腊字母（大写）
    'Gamma': 'Γ',
    'Delta': 'Δ',
    'Theta': 'Θ',
    'Lambda': 'Λ',
    'Xi': 'Ξ',
    'Pi': 'Π',
    'Sigma': 'Σ',
    'Phi': 'Φ',
    'Psi': 'Ψ',
    'Omega': 'Ω',
    // 运算符与关系符
    'pm': '±',
    'mp': '∓',
    'times': '×',
    'div': '÷',
    'cdot': '·',
    'ast': '∗',
    'star': '⋆',
    'circ': '°',
    'degree': '°',
    'leq': '≤',
    'le': '≤',
    'geq': '≥',
    'ge': '≥',
    'neq': '≠',
    'ne': '≠',
    'approx': '≈',
    'equiv': '≡',
    'sim': '∼',
    'simeq': '≃',
    'cong': '≅',
    'propto': '∝',
    'll': '≪',
    'gg': '≫',
    'infty': '∞',
    'to': '→',
    'rightarrow': '→',
    'leftarrow': '←',
    'leftrightarrow': '↔',
    'Rightarrow': '⇒',
    'Leftarrow': '⇐',
    'Leftrightarrow': '⇔',
    'iff': '⇔',
    'implies': '⇒',
    'uparrow': '↑',
    'downarrow': '↓',
    'in': '∈',
    'notin': '∉',
    'ni': '∋',
    'subset': '⊂',
    'subseteq': '⊆',
    'supset': '⊃',
    'supseteq': '⊇',
    'cup': '∪',
    'cap': '∩',
    'emptyset': '∅',
    'varnothing': '∅',
    'forall': '∀',
    'exists': '∃',
    'neg': '¬',
    'land': '∧',
    'lor': '∨',
    'partial': '∂',
    'nabla': '∇',
    'sum': '∑',
    'prod': '∏',
    'int': '∫',
    'oint': '∮',
    'lfloor': '⌊',
    'rfloor': '⌋',
    'lceil': '⌈',
    'rceil': '⌉',
    'langle': '⟨',
    'rangle': '⟩',
    'ldots': '…',
    'cdots': '⋯',
    'vdots': '⋮',
    'ddots': '⋱',
    'dots': '…',
    'therefore': '∴',
    'because': '∵',
    'angle': '∠',
    'perp': '⊥',
    'parallel': '∥',
    'triangle': '△',
    'square': '□',
    'Box': '□',
    'blacksquare': '■',
    'mid': '|',
    'quad': '  ',
    'qquad': '    ',
  };

  static const Map<String, String> _superMap = {
    '0': '⁰',
    '1': '¹',
    '2': '²',
    '3': '³',
    '4': '⁴',
    '5': '⁵',
    '6': '⁶',
    '7': '⁷',
    '8': '⁸',
    '9': '⁹',
    '+': '⁺',
    '-': '⁻',
    '=': '⁼',
    '(': '⁽',
    ')': '⁾',
    'n': 'ⁿ',
    'i': 'ⁱ',
    '°': '°',
  };

  // 仅保留各平台字体通用覆盖的安全下标字符，避免 Phonetic Extensions 字母在 Android 出豆腐块。
  static const Map<String, String> _subMap = {
    '0': '₀',
    '1': '₁',
    '2': '₂',
    '3': '₃',
    '4': '₄',
    '5': '₅',
    '6': '₆',
    '7': '₇',
    '8': '₈',
    '9': '₉',
    '+': '₊',
    '-': '₋',
    '=': '₌',
    '(': '₍',
    ')': '₎',
  };
}

class _MathScanState {
  bool noParenClose = false;
  bool noBracketClose = false;
  bool noDoubleDollarClose = false;
}

class _MathMatch {
  const _MathMatch(this.start, this.end, this.expr, {required this.display});
  final int start;
  final int end;
  final String expr;
  final bool display;
}

class _ArgResult {
  const _ArgResult(this.content, this.nextIndex);
  final String content;
  final int nextIndex;
}
