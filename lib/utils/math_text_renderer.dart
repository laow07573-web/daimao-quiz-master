import 'dart:collection';

import 'package:flutter/material.dart';

import 'math_symbol_normalizer.dart';
import 'text_direction_helper.dart';

/// 轻量纯 Flutter 行内 / 块级 LaTeX 数学公式渲染器。
///
/// 零第三方重依赖、快路径零分配（无数学标记时直接返回纯文本）：
/// - 支持 `$...$`、`$$...$$`、`\(...\)`、`\[...\]`、`\begin{...}...\end{...}`；
/// - 支持常用希腊字母、双线体 (`\mathbb`)、数学运算符与关系符号；
/// - 支持 `\frac`/`\dfrac`/`\tfrac`/`\cfrac` 真堆叠分式、`\binom` 二项式系数与 `\sqrt[n]{...}` 根式；
/// - 支持 `pmatrix`/`bmatrix`/`vmatrix`/`Vmatrix`/`Bmatrix`/`matrix`/`smallmatrix`/`cases`/`dcases`/`rcases`/`array`
///   与 `aligned`/`align`/`align*`/`gather`/`gather*`/`gathered`/`equation`/`equation*`/`split`/`multline`/`multline*`/`eqnarray`；
/// - 使用自绘堆叠重音符渲染 `\vec`/`\hat`/`\widehat`/`\tilde`/`\widetilde`/`\dot`/`\ddot`/`\overline`/`\bar`/`\overrightarrow` 等，
///   彻底避免 MiSans 缺失组合变音符导致分离、虚线圆 `◌` 或豆腐块 `□`；
/// - 对普通金额 `$100 到 $200` 等单 `$` 具备安全防误判；
/// - 兼容裸写常见 LaTeX 命令（如 `\frac{1}{2}`、`\sqrt{3}`、`\sum_{i=1}^n`）而不显示原始源码。
class MathTextRenderer {
  const MathTextRenderer._();

  static const int _maxFracDepth = 4;
  static const int _maxMathDepth = 16;
  static final RegExp _cjkRegex = RegExp(r'[\u4e00-\u9fff]');

  /// 矩阵/分段/表格环境（带边框或括号）。
  static const Set<String> matrixEnvs = {
    'pmatrix',
    'bmatrix',
    'vmatrix',
    'Bmatrix',
    'matrix',
    'smallmatrix',
    'cases',
    'dcases',
    'rcases',
    'Vmatrix',
    'array',
  };

  /// 多行对齐/公式组环境（逐行排版）。
  static const Set<String> alignEnvs = {
    'aligned',
    'align',
    'align*',
    'gather',
    'gather*',
    'gathered',
    'equation',
    'equation*',
    'split',
    'multline',
    'multline*',
    'eqnarray',
    'eqnarray*',
  };

  /// 全部可识别的 LaTeX 环境名。
  static bool isSupportedEnv(String name) =>
      matrixEnvs.contains(name) || alignEnvs.contains(name);

  /// 无需 `$` 包裹也能安全识别的明确 LaTeX 裸命令起点。
  static final RegExp _bareLatexPattern = RegExp(
    r'\\(?:frac|dfrac|tfrac|cfrac|sqrt|binom|dbinom|tbinom|overline|underline|overrightarrow|overleftarrow|overleftrightarrow|boxed|overset|underset|stackrel|vec|hat|widehat|tilde|widetilde|dot|ddot|bar)\s*[\{\[]|'
    r'\\(?:sum|prod|int|iint|iiint|oint|lim|max|min|sup|inf)\s*(?:_|\^|\\limits)|'
    r'\\(?:cdot|cdots|ldots|vdots|ddots|times|div|pm|mp|leq|geq|leqslant|geqslant|neq|approx|equiv|sim|simeq|cong|propto|infty|partial|nabla|forall|exists|nexists|in|notin|subset|subseteq|supset|supseteq|cup|cap|setminus|emptyset|varnothing|Rightarrow|Leftarrow|Leftrightarrow|implies|iff|rightarrow|leftarrow|leftrightarrow|mapsto|therefore|because|angle|perp|parallel|triangle|alpha|beta|gamma|delta|epsilon|varepsilon|zeta|eta|theta|vartheta|iota|kappa|lambda|mu|nu|xi|pi|rho|sigma|tau|upsilon|phi|varphi|chi|psi|omega|Gamma|Delta|Theta|Lambda|Xi|Pi|Sigma|Phi|Psi|Omega)(?![A-Za-z])',
  );

  /// 含控制字符（如 `\n`）时的行内扫描正则，用于识别 `\[` / `$$` / `\begin{` 结束。
  static final RegExp _rowBreakPattern = RegExp(r'\\\\\*?(?:\[[^\]]*\])?');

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

  static bool _isSpace(int cu) =>
      cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D;

  static bool containsMath(String text) {
    if (MathSymbolNormalizer.containsPua(text)) return true;
    if (text.contains(r'$') ||
        text.contains(r'\(') ||
        text.contains(r'\[') ||
        text.contains(r'\begin{')) {
      return true;
    }
    if (text.contains(r'\') && _bareLatexPattern.hasMatch(text)) {
      return true;
    }
    return false;
  }

  static const int _maxInlineCacheEntries = 96;
  static final LinkedHashMap<(String, TextStyle?), List<InlineSpan>>
      _inlineSpanCache = LinkedHashMap();

  /// 将含 LaTeX 公式的文本转为 `InlineSpan` 列表，可直接用于 `Text.rich`。
  /// 命中 96 条 LRU 缓存时直接返回不可变列表，消除刷题切题与滚动期重复解析。
  static List<InlineSpan> buildInlineSpans(
    String text,
    TextStyle? baseStyle, {
    bool display = false,
  }) {
    final normalized = MathSymbolNormalizer.containsPua(text)
        ? MathSymbolNormalizer.normalize(text)
        : text;
    if (!containsMath(normalized)) {
      return [TextSpan(text: normalized, style: baseStyle)];
    }

    if (!display) {
      final cacheKey = (normalized, baseStyle);
      final cached = _inlineSpanCache.remove(cacheKey);
      if (cached != null) {
        _inlineSpanCache[cacheKey] = cached;
        return cached;
      }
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
            text: _unescapeOutsideMath(normalized.substring(cursor)),
            style: baseStyle,
          ));
        }
        break;
      }
      if (hit.start > cursor) {
        spans.add(TextSpan(
          text: _unescapeOutsideMath(normalized.substring(cursor, hit.start)),
          style: baseStyle,
        ));
      }
      if (hit.expr.isNotEmpty) {
        spans.addAll(
          _renderMathExpr(hit.expr, baseStyle, display: display || hit.display),
        );
      }
      cursor = hit.end;
    }

    if (spans.isEmpty) {
      spans.add(TextSpan(text: normalized, style: baseStyle));
    }
    final result = List<InlineSpan>.unmodifiable(spans);
    if (!display) {
      final cacheKey = (normalized, baseStyle);
      _inlineSpanCache[cacheKey] = result;
      if (_inlineSpanCache.length > _maxInlineCacheEntries) {
        _inlineSpanCache.remove(_inlineSpanCache.keys.first);
      }
    }
    return result;
  }

  /// 将数学块外面的转义 `\$` 还原为普通 `$`。
  static String _unescapeOutsideMath(String raw) =>
      raw.contains(r'\$') ? raw.replaceAll(r'\$', r'$') : raw;

  /// 将纯公式表达式（不含 `$` 定界符）直接转为 `InlineSpan` 列表，
  /// 用于计算题实时预览与答案反馈，避免中文单位或符号泄露 `$`。
  static List<InlineSpan> buildFormulaSpans(
    String expr,
    TextStyle? baseStyle, {
    bool display = false,
  }) {
    final normalized = MathSymbolNormalizer.containsPua(expr)
        ? MathSymbolNormalizer.normalize(expr)
        : expr;
    final trimmed = normalized.trim();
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
  static String _formatReadableFractions(String input) {
    var s = input;
    var searchFrom = 0;
    for (var guard = 0; guard < 16; guard++) {
      final sepIdx = s.indexOf(')/(', searchFrom);
      if (sepIdx < 0) break;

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

  /// 对外复用的数学定界符结束位置查找（供 `AiResponseWidget` / `MarkdownNoteView` 统一保护）。
  ///
  /// 传入定界符起点 `start`（`$` / `$$` / `\(` / `\[` / `\begin{env}`），
  /// 返回闭合后的下一字符下标；若未构成合法数学片段则返回 `-1`。
  static int findMathSpanEnd(String s, int start) {
    final len = s.length;
    if (start < 0 || start >= len) return -1;

    // $$ ... $$
    if (s.startsWith(r'$$', start) && !isEscapedAt(s, start)) {
      final close = _indexOfUnescaped(s, r'$$', start + 2);
      return close >= 0 ? close + 2 : -1;
    }
    // \( ... \)
    if (s.startsWith(r'\(', start) && !isEscapedAt(s, start)) {
      final close = _indexOfUnescaped(s, r'\)', start + 2);
      return close >= 0 ? close + 2 : -1;
    }
    // \[ ... \]
    if (s.startsWith(r'\[', start) && !isEscapedAt(s, start)) {
      final close = _indexOfUnescaped(s, r'\]', start + 2);
      return close >= 0 ? close + 2 : -1;
    }
    // \begin{env} ... \end{env}（支持嵌套）
    if (s.startsWith(r'\begin{', start) && !isEscapedAt(s, start)) {
      final envArg = _readArg(s, start + 6);
      final envName = envArg.content.trim();
      if (isSupportedEnv(envName)) {
        final endTag = '\\end{$envName}';
        final endPos = _findBalancedEnvEnd(s, envName, envArg.nextIndex);
        if (endPos >= 0) return endPos + endTag.length;
      }
      return -1;
    }
    // 单 $ ... $（防货币误判、不跨行、正确处理 \\$ 与 $$）
    if (s.codeUnitAt(start) == 0x24 && !isEscapedAt(s, start)) {
      if (start + 1 >= len || s.codeUnitAt(start + 1) == 0x0A || s.codeUnitAt(start + 1) == 0x0D) {
        return -1;
      }
      var close = start + 1;
      while (close < len) {
        final c = s.codeUnitAt(close);
        if (c == 0x0A || c == 0x0D) return -1;
        if (c == 0x5C && close + 1 < len) {
          close += 2;
          continue;
        }
        if (c == 0x24) {
          // 碰到 $$ 时直接跳过两个 $，绝不把第二个 $ 当作单 $ 闭合
          if (close + 1 < len && s.codeUnitAt(close + 1) == 0x24) {
            close += 2;
            continue;
          }
          if (close > start + 1) {
            final rawExpr = s.substring(start + 1, close);
            final trimmed = rawExpr.trim();
            final hadOuterSpace =
                _isSpace(s.codeUnitAt(start + 1)) || _isSpace(s.codeUnitAt(close - 1));
            if (trimmed.isNotEmpty &&
                (!hadOuterSpace || _hasStrongMathMarker(trimmed)) &&
                _looksLikeMath(trimmed)) {
              return close + 1;
            }
          }
          return -1;
        }
        close++;
      }
    }
    return -1;
  }

  /// 判断下标 `idx` 处字符是否被奇数个反斜杠转义（正确区分 `\$` 与 `\\$`）。
  static bool isEscapedAt(String s, int idx) {
    var count = 0;
    for (var i = idx - 1; i >= 0 && s.codeUnitAt(i) == 0x5C; i--) {
      count++;
    }
    return count.isOdd;
  }

  static int _indexOfUnescaped(String s, String token, int from) {
    var pos = from;
    while (pos <= s.length - token.length) {
      final idx = s.indexOf(token, pos);
      if (idx < 0) return -1;
      if (!isEscapedAt(s, idx)) return idx;
      pos = idx + 1;
    }
    return -1;
  }

  static bool _hasStrongMathMarker(String expr) =>
      expr.contains(r'\') ||
      expr.contains('^') ||
      expr.contains('_') ||
      expr.contains('=') ||
      expr.contains('<') ||
      expr.contains('>') ||
      expr.contains('≤') ||
      expr.contains('≥') ||
      expr.contains('±') ||
      expr.contains('×') ||
      expr.contains('÷');

  static _MathMatch? _findNextMath(String s, int from, _MathScanState state) {
    final len = s.length;
    var i = from;
    while (i < len) {
      final ch = s.codeUnitAt(i);
      if (ch == 0x5C && i + 1 < len) {
        final next = s.codeUnitAt(i + 1);
        // 双反斜杠 `\\` 视为字面量对，防止把 `\\$x$` 的 `$` 当成被转义
        if (next == 0x5C) {
          i += 2;
          continue;
        }
        // 转义 \$ 跳过（后续由 _unescapeOutsideMath 还原为 $）
        if (next == 0x24) {
          i += 2;
          continue;
        }
        // \begin{...}...\end{...}（支持嵌套）
        if (next == 0x62 && s.startsWith(r'\begin{', i)) {
          final envArg = _readArg(s, i + 6);
          final envName = envArg.content.trim();
          if (isSupportedEnv(envName)) {
            final endTag = '\\end{$envName}';
            final endPos = _findBalancedEnvEnd(s, envName, envArg.nextIndex);
            if (endPos != -1) {
              return _MathMatch(
                i,
                endPos + endTag.length,
                s.substring(i, endPos + endTag.length),
                display: envName != 'cases' &&
                    envName != 'dcases' &&
                    envName != 'rcases' &&
                    envName != 'smallmatrix',
              );
            }
          }
        }
        // \( ... \)
        if (next == 0x28 && !state.noParenClose) {
          final close = _indexOfUnescaped(s, r'\)', i + 2);
          if (close == -1) {
            state.noParenClose = true;
          } else {
            final expr = s.substring(i + 2, close).trim();
            return _MathMatch(i, close + 2, expr, display: false);
          }
        }
        // \[ ... \]
        if (next == 0x5B && !state.noBracketClose) {
          final close = _indexOfUnescaped(s, r'\]', i + 2);
          if (close == -1) {
            state.noBracketClose = true;
          } else {
            final expr = s.substring(i + 2, close).trim();
            return _MathMatch(i, close + 2, expr, display: true);
          }
        }

        // 裸 LaTeX 命令回退（如 AI 未包裹 $ 直接输出 \frac{1}{2} / \sqrt{3} / \alpha）
        final bareMatch = _matchBareLatexAt(s, i);
        if (bareMatch != null) {
          return bareMatch;
        }
      }

      if (ch == 0x24) {
        // $$ ... $$
        if (i + 1 < len && s.codeUnitAt(i + 1) == 0x24) {
          if (!state.noDoubleDollarClose) {
            final close = _indexOfUnescaped(s, r'$$', i + 2);
            if (close == -1) {
              state.noDoubleDollarClose = true;
            } else {
              final expr = s.substring(i + 2, close).trim();
              return _MathMatch(i, close + 2, expr, display: true);
            }
          }
          i += 2;
          continue;
        }
        // 单 $ ... $
        final end = findMathSpanEnd(s, i);
        if (end != -1) {
          final expr = s.substring(i + 1, end - 1).trim();
          return _MathMatch(i, end, expr, display: false);
        }
      }
      i++;
    }
    return null;
  }

  /// 在无定界符上下文中安全提取单个裸 LaTeX 命令及其参数。
  static _MathMatch? _matchBareLatexAt(String s, int start) {
    final len = s.length;
    var end = start + 1;
    while (end < len && _isAsciiLetter(s.codeUnitAt(end))) {
      end++;
    }
    if (end == start + 1) return null;
    final cmd = s.substring(start + 1, end);

    // 2 参数命令：\frac, \dfrac, \tfrac, \cfrac, \binom, \dbinom, \tbinom, \overset, \underset, \stackrel
    if (const {
      'frac',
      'dfrac',
      'tfrac',
      'cfrac',
      'binom',
      'dbinom',
      'tbinom',
      'overset',
      'underset',
      'stackrel',
    }.contains(cmd)) {
      final a1 = _readArg(s, end);
      final a2 = _readArg(s, a1.nextIndex);
      if (a1.content.isNotEmpty && a2.content.isNotEmpty) {
        return _MathMatch(
          start,
          a2.nextIndex,
          s.substring(start, a2.nextIndex),
          display: false,
        );
      }
      return null;
    }

    // \sqrt[n]{x} or \sqrt{x}
    if (cmd == 'sqrt') {
      var pos = _skipSpaces(s, end);
      if (pos < len && s[pos] == '[') {
        final rb = s.indexOf(']', pos + 1);
        if (rb != -1) pos = _skipSpaces(s, rb + 1);
      }
      if (pos < len && s[pos] == '{') {
        final a1 = _readArg(s, pos);
        if (a1.content.isNotEmpty) {
          return _MathMatch(
            start,
            a1.nextIndex,
            s.substring(start, a1.nextIndex),
            display: false,
          );
        }
      }
      return null;
    }

    // 单参数修饰命令
    if (const {
      'overline',
      'underline',
      'overrightarrow',
      'overleftarrow',
      'overleftrightarrow',
      'boxed',
      'vec',
      'hat',
      'widehat',
      'tilde',
      'widetilde',
      'dot',
      'ddot',
      'bar',
    }.contains(cmd)) {
      final pos = _skipSpaces(s, end);
      if (pos < len && s[pos] == '{') {
        final a1 = _readArg(s, pos);
        if (a1.content.isNotEmpty) {
          return _MathMatch(
            start,
            a1.nextIndex,
            s.substring(start, a1.nextIndex),
            display: false,
          );
        }
      }
      return null;
    }

    // 大型算符带上下限：\sum_{...}^{...}, \int_0^1, \lim_{x\to 0}
    if (const {
      'sum',
      'prod',
      'int',
      'iint',
      'iiint',
      'oint',
      'lim',
      'max',
      'min',
      'sup',
      'inf',
    }.contains(cmd)) {
      var pos = _skipSpaces(s, end);
      var sawScript = false;
      if (s.startsWith(r'\limits', pos)) {
        pos = _skipSpaces(s, pos + 7);
        sawScript = true;
      }
      while (pos < len && (s[pos] == '_' || s[pos] == '^')) {
        sawScript = true;
        final a = _readScriptArg(s, pos + 1);
        pos = _skipSpaces(s, a.nextIndex);
      }
      if (sawScript) {
        return _MathMatch(
          start,
          pos,
          s.substring(start, pos).trimRight(),
          display: false,
        );
      }
      return null;
    }

    // 明确无歧义的独立符号命令（排除 \to 等紧跟字母的误匹配）
    if (_bareSymbolAllowList.contains(cmd)) {
      return _MathMatch(start, end, '\\$cmd', display: false);
    }

    return null;
  }

  static const Set<String> _bareSymbolAllowList = {
    'cdot',
    'cdots',
    'ldots',
    'vdots',
    'ddots',
    'times',
    'div',
    'pm',
    'mp',
    'leq',
    'geq',
    'leqslant',
    'geqslant',
    'neq',
    'approx',
    'equiv',
    'sim',
    'simeq',
    'cong',
    'propto',
    'infty',
    'partial',
    'nabla',
    'forall',
    'exists',
    'nexists',
    'in',
    'notin',
    'subset',
    'subseteq',
    'supset',
    'supseteq',
    'cup',
    'cap',
    'setminus',
    'emptyset',
    'varnothing',
    'Rightarrow',
    'Leftarrow',
    'Leftrightarrow',
    'implies',
    'iff',
    'rightarrow',
    'leftarrow',
    'leftrightarrow',
    'mapsto',
    'therefore',
    'because',
    'angle',
    'perp',
    'parallel',
    'triangle',
    'alpha',
    'beta',
    'gamma',
    'delta',
    'epsilon',
    'varepsilon',
    'zeta',
    'eta',
    'theta',
    'vartheta',
    'iota',
    'kappa',
    'lambda',
    'mu',
    'nu',
    'xi',
    'pi',
    'rho',
    'sigma',
    'tau',
    'upsilon',
    'phi',
    'varphi',
    'chi',
    'psi',
    'omega',
    'Gamma',
    'Delta',
    'Theta',
    'Lambda',
    'Xi',
    'Pi',
    'Sigma',
    'Phi',
    'Psi',
    'Omega',
  };

  /// 防货币误判：如「价格 $100 到 $200」中间含中文且无数学符号时不判作公式；
  /// 允许 `$U_线$`、`$电压_{有效}$`、`$总功率 = UI$` 等理工科中文公式。
  static bool _looksLikeMath(String expr) {
    if (expr.isEmpty) return false;
    final hasCjk = _cjkRegex.hasMatch(expr);
    if (!hasCjk) return true;
    return _hasStrongMathMarker(expr);
  }

  // ── 公式内部解析 → InlineSpan ──────────────────────────────────────────

  static List<InlineSpan> _renderMathExpr(
    String expr,
    TextStyle? baseStyle, {
    required bool display,
    int depth = 0,
  }) {
    final style = baseStyle ?? const TextStyle(fontSize: 15);
    if (depth >= _maxMathDepth) {
      return [TextSpan(text: _toPlainMath(expr), style: style)];
    }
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

      // 块级/多行 LaTeX 内的原始换行与制表符折叠为单个空格
      if (ch == '\n' || ch == '\r' || ch == '\t') {
        appendSingleSpace();
        i++;
        continue;
      }

      // LaTeX 不换行空格 `~`
      if (ch == '~') {
        appendSingleSpace();
        i++;
        continue;
      }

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
        // 转义单符号 \% \_ \{ \} \, \; \: \! \| \\
        if (nextCharLen > 1 || !_isAsciiLetter(nextCu)) {
          final next = expr.substring(i + 1, i + 1 + nextCharLen);
          i += 1 + nextCharLen;
          switch (next) {
            case ',':
            case ';':
            case ':':
            case ' ':
              appendSingleSpace();
            case '!':
              break;
            case '|':
              buf.write('‖');
            case r'\':
              // 消费可选 `*[4pt]` 换行间距参数
              i = _consumeRowBreakArgs(expr, i);
              buf.write('\n');
            default:
              buf.write(next);
          }
          continue;
        }

        // 读取字母命令名
        var end = i + 1;
        while (end < len && _isAsciiLetter(expr.codeUnitAt(end))) {
          end++;
        }
        final cmd = expr.substring(i + 1, end);
        i = end;

        // 定界符缩放命令（含 `\left.` / `\right.` / `\middle.` 隐形定界符）
        if (_delimiterSizers.contains(cmd)) {
          final peek = _skipSpaces(expr, i);
          if (peek < len && expr[peek] == '.') {
            i = peek + 1;
          }
          continue;
        }

        // 纯样式/无输出布局指令
        if (_ignoredCommands.contains(cmd)) {
          continue;
        }

        // 显式间距指令
        if (cmd == 'enspace' ||
            cmd == 'thinspace' ||
            cmd == 'medspace' ||
            cmd == 'thickspace') {
          appendSingleSpace();
          continue;
        }

        // 消费 1 个参数并忽略的布局命令
        if (_ignoredOneArgCommands.contains(cmd)) {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          continue;
        }

        // \textcolor{color}{content}
        if (cmd == 'textcolor') {
          final colorArg = _readArg(expr, i);
          final textArg = _readArg(expr, colorArg.nextIndex);
          i = textArg.nextIndex;
          flushText();
          spans.addAll(_renderMathExpr(
            textArg.content,
            style,
            display: display,
            depth: depth + 1,
          ));
          continue;
        }

        // \tag{n}
        if (cmd == 'tag') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          buf.write(' (${_toPlainMath(arg.content)})');
          continue;
        }

        // \not 后接常见关系符的否定合并
        if (cmd == 'not') {
          final peek = _skipSpaces(expr, i);
          if (peek < len && expr[peek] == '=') {
            buf.write('≠');
            i = peek + 1;
            continue;
          }
          if (sStartsWithCommand(expr, peek, 'in')) {
            buf.write('∉');
            i = peek + 3;
            continue;
          }
          if (sStartsWithCommand(expr, peek, 'equiv')) {
            buf.write('≢');
            i = peek + 6;
            continue;
          }
          if (sStartsWithCommand(expr, peek, 'subset')) {
            buf.write('⊄');
            i = peek + 7;
            continue;
          }
          if (sStartsWithCommand(expr, peek, 'approx')) {
            buf.write('≉');
            i = peek + 7;
            continue;
          }
          buf.write('¬');
          continue;
        }

        // \begin{...} ... \end{...}
        if (cmd == 'begin') {
          final envArg = _readArg(expr, i);
          final envName = envArg.content.trim();
          final endTag = '\\end{$envName}';
          final endPos = _findBalancedEnvEnd(expr, envName, envArg.nextIndex);
          if (endPos != -1 && isSupportedEnv(envName)) {
            var bodyStart = envArg.nextIndex;
            // array 环境先消费列定义 `{|c|c|}`
            if (envName == 'array') {
              final specPeek = _skipSpaces(expr, bodyStart);
              if (specPeek < endPos && expr[specPeek] == '{') {
                bodyStart = _readArg(expr, specPeek).nextIndex;
              }
            }
            final body = expr.substring(bodyStart, endPos).trim();
            i = endPos + endTag.length;
            flushText();
            if (alignEnvs.contains(envName)) {
              spans.add(_buildAlignSpan(
                body,
                style,
                display: display,
                depth: depth + 1,
              ));
            } else {
              spans.add(_buildMatrixSpan(
                envName,
                body,
                style,
                display: display,
                depth: depth + 1,
              ));
            }
            continue;
          }
          i = envArg.nextIndex;
          continue;
        }

        // \overline{x} / \bar{x} / \underline{x} / \boxed{x} / \cancel{x}
        if (cmd == 'overline' || cmd == 'bar') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.add(_buildDecoratedBox(
            arg.content,
            style,
            depth: depth + 1,
            topLine: true,
          ));
          continue;
        }
        if (cmd == 'underline') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.add(_buildDecoratedBox(
            arg.content,
            style,
            depth: depth + 1,
            bottomLine: true,
          ));
          continue;
        }
        if (cmd == 'boxed') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.add(_buildDecoratedBox(
            arg.content,
            style,
            depth: depth + 1,
            fullBox: true,
          ));
          continue;
        }
        if (cmd == 'cancel' || cmd == 'bcancel' || cmd == 'xcancel') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.addAll(_renderMathExpr(
            arg.content,
            style.copyWith(decoration: TextDecoration.lineThrough),
            display: false,
            depth: depth + 1,
          ));
          continue;
        }

        // 顶部重音符（全部自绘堆叠，避免 MiSans 缺失组合变音符 U+0302..0308 / U+20D7）
        if (_accentMarks.containsKey(cmd)) {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.add(_buildAccentSpan(
            arg.content,
            _accentMarks[cmd]!,
            style,
            depth: depth + 1,
          ));
          continue;
        }

        // \overbrace{x} / \underbrace{x}
        if (cmd == 'overbrace' || cmd == 'underbrace') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          flushText();
          spans.addAll(_renderMathExpr(
            arg.content,
            style,
            display: false,
            depth: depth + 1,
          ));
          continue;
        }

        // \overset{top}{base} / \stackrel{top}{base} / \underset{bot}{base}
        if (cmd == 'overset' || cmd == 'stackrel' || cmd == 'underset') {
          final a1 = _readArg(expr, i);
          final a2 = _readArg(expr, a1.nextIndex);
          i = a2.nextIndex;
          flushText();
          spans.add(_buildStackSpan(
            base: a2.content,
            label: a1.content,
            onTop: cmd != 'underset',
            style: style,
            depth: depth + 1,
          ));
          continue;
        }

        // \xrightarrow[sub]{sup} / \xleftarrow[sub]{sup}
        if (cmd == 'xrightarrow' || cmd == 'xleftarrow') {
          String? sub;
          var pos = _skipSpaces(expr, i);
          if (pos < len && expr[pos] == '[') {
            final rb = expr.indexOf(']', pos + 1);
            if (rb != -1) {
              sub = expr.substring(pos + 1, rb).trim();
              pos = rb + 1;
            }
          }
          final supArg = _readArg(expr, pos);
          i = supArg.nextIndex;
          flushText();
          spans.add(_buildArrowLabelSpan(
            arrow: cmd == 'xrightarrow' ? '⟶' : '⟵',
            sup: supArg.content.trim(),
            sub: sub,
            style: style,
          ));
          continue;
        }

        // \frac / \dfrac / \tfrac / \cfrac
        if (cmd == 'frac' ||
            cmd == 'dfrac' ||
            cmd == 'tfrac' ||
            cmd == 'cfrac') {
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

        // \binom / \dbinom / \tbinom
        if (cmd == 'binom' || cmd == 'dbinom' || cmd == 'tbinom') {
          final topArg = _readArg(expr, i);
          final botArg = _readArg(expr, topArg.nextIndex);
          i = botArg.nextIndex;
          flushText();
          spans.add(_buildBinomSpan(
            topArg.content,
            botArg.content,
            style,
            depth: depth + 1,
          ));
          continue;
        }

        // \pmod{m} / \bmod
        if (cmd == 'pmod') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          buf.write(' (mod ${_toPlainMath(arg.content)})');
          continue;
        }
        if (cmd == 'bmod') {
          buf.write(' mod ');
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
              pos = _skipSpaces(expr, rb + 1);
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

        // \mathbb{R} 等黑板粗体（优先标准 Unicode，未收录回落粗体）
        if (cmd == 'mathbb') {
          final arg = _readArg(expr, i);
          i = arg.nextIndex;
          final raw = arg.content.trim();
          final bb = _blackboardMap[raw];
          if (bb != null) {
            buf.write(bb);
          } else {
            flushText();
            spans.addAll(_renderMathExpr(
              raw,
              style.copyWith(fontWeight: FontWeight.w700),
              display: false,
              depth: depth + 1,
            ));
          }
          continue;
        }

        // 文本/字体包装指令（递归渲染内部公式，避免 `\boldsymbol{\alpha}` 泄露）
        if (_textWrapperCommands.contains(cmd)) {
          final textArg = _readArg(expr, i);
          i = textArg.nextIndex;
          final isBoldWrap = cmd == 'mathbf' ||
              cmd == 'boldsymbol' ||
              cmd == 'bm' ||
              cmd == 'textbf' ||
              cmd == 'bf';
          final isItalicWrap = cmd == 'textit' || cmd == 'mathit' || cmd == 'it';
          final innerStyle = isBoldWrap
              ? style.copyWith(fontWeight: FontWeight.w700)
              : isItalicWrap
                  ? style.copyWith(fontStyle: FontStyle.italic)
                  : style;
          final isPureText = cmd == 'text' ||
              cmd == 'textrm' ||
              cmd == 'textbf' ||
              cmd == 'textit' ||
              cmd == 'textsf' ||
              cmd == 'texttt' ||
              cmd == 'mbox' ||
              cmd == 'hbox';
          if (isPureText && !textArg.content.contains(r'$')) {
            final cleanText = textArg.content
                .replaceAll(r'\%', '%')
                .replaceAll(r'\_', '_')
                .replaceAll(r'\#', '#')
                .replaceAll(r'\&', '&')
                .replaceAll(r'\{', '{')
                .replaceAll(r'\}', '}')
                .replaceAll(r'\$', r'$');
            if (isBoldWrap || isItalicWrap) {
              flushText();
              spans.add(TextSpan(text: cleanText, style: innerStyle));
            } else {
              buf.write(cleanText);
            }
          } else {
            flushText();
            final innerSpans = textArg.content.contains(r'$')
                ? buildInlineSpans(textArg.content, innerStyle)
                : _renderMathExpr(
                    textArg.content,
                    innerStyle,
                    display: false,
                    depth: depth + 1,
                  );
            spans.addAll(innerSpans);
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
          continue;
        }

        // 未知命令安全回落：去掉反斜杠保留可读名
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

  static bool sStartsWithCommand(String expr, int pos, String name) {
    final target = '\\$name';
    if (!expr.startsWith(target, pos)) return false;
    final after = pos + target.length;
    return after >= expr.length || !_isAsciiLetter(expr.codeUnitAt(after));
  }

  static int _consumeRowBreakArgs(String expr, int i) {
    var pos = i;
    if (pos < expr.length && expr[pos] == '*') pos++;
    pos = _skipSpaces(expr, pos);
    if (pos < expr.length && expr[pos] == '[') {
      final rb = expr.indexOf(']', pos + 1);
      if (rb != -1) pos = rb + 1;
    }
    return pos;
  }

  static WidgetSpan _buildDecoratedBox(
    String raw,
    TextStyle style, {
    required int depth,
    bool topLine = false,
    bool bottomLine = false,
    bool fullBox = false,
  }) {
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Builder(
        builder: (context) {
          final fg = style.color ??
              DefaultTextStyle.of(context).style.color ??
              const Color(0xFF111111);
          final side = BorderSide(color: fg.withOpacity(0.88), width: 1.0);
          return Container(
            decoration: BoxDecoration(
              border: fullBox
                  ? Border.all(color: fg.withOpacity(0.8), width: 1.0)
                  : Border(
                      top: topLine ? side : BorderSide.none,
                      bottom: bottomLine ? side : BorderSide.none,
                    ),
              borderRadius: fullBox ? BorderRadius.circular(2) : null,
            ),
            padding: fullBox
                ? const EdgeInsets.symmetric(horizontal: 4, vertical: 1)
                : EdgeInsets.only(
                    top: topLine ? 1 : 0, bottom: bottomLine ? 1 : 0),
            child: Text.rich(
              TextSpan(
                style: style.copyWith(height: 1.08),
                children: _renderMathExpr(
                  raw,
                  style.copyWith(height: 1.08),
                  display: false,
                  depth: depth,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 自绘顶部重音符号（→ / ← / ↔ / ^ / ~ / · / ··），完全不依赖 MiSans 缺失的组合变音符。
  /// 使用 Stack 让基础字母作为首个子节点以保持行内文字基线齐平。
  static WidgetSpan _buildAccentSpan(
    String raw,
    String mark,
    TextStyle style, {
    required int depth,
  }) {
    final fontSize = style.fontSize ?? 15.0;
    final markStyle = style.copyWith(
      fontSize: (fontSize * (mark.length > 1 ? 0.56 : 0.64)).clamp(8.0, 14.0),
      height: 0.72,
      fontWeight: FontWeight.w600,
      letterSpacing: mark == '··' ? -1.5 : null,
    );
    final topPad = (fontSize * 0.36).clamp(5.0, 8.0);
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.topCenter,
        children: [
          Padding(
            padding: EdgeInsets.only(top: topPad),
            child: Text.rich(
              TextSpan(
                style: style.copyWith(height: 1.05),
                children: _renderMathExpr(
                  raw,
                  style.copyWith(height: 1.05),
                  display: false,
                  depth: depth,
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            child: Text(mark, style: markStyle),
          ),
        ],
      ),
    );
  }

  static WidgetSpan _buildStackSpan({
    required String base,
    required String label,
    required bool onTop,
    required TextStyle style,
    required int depth,
  }) {
    final fontSize = style.fontSize ?? 15.0;
    final labelStyle = style.copyWith(
      fontSize: (fontSize * 0.65).clamp(8.5, 13.0),
      height: 1.0,
    );
    final labelWidget = Text.rich(
      TextSpan(
        style: labelStyle,
        children: _renderMathExpr(
          label,
          labelStyle,
          display: false,
          depth: depth + 1,
        ),
      ),
    );
    final baseWidget = Text.rich(
      TextSpan(
        style: style.copyWith(height: 1.05),
        children: _renderMathExpr(
          base,
          style.copyWith(height: 1.05),
          display: false,
          depth: depth,
        ),
      ),
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: onTop
              ? [labelWidget, baseWidget]
              : [baseWidget, labelWidget],
        ),
      ),
    );
  }

  static WidgetSpan _buildArrowLabelSpan({
    required String arrow,
    required String sup,
    String? sub,
    required TextStyle style,
  }) {
    final fontSize = style.fontSize ?? 15.0;
    final labelStyle = style.copyWith(
      fontSize: (fontSize * 0.65).clamp(8.5, 13.0),
      height: 1.05,
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (sup.isNotEmpty) Text(_toPlainMath(sup), style: labelStyle),
            Text(arrow, style: style.copyWith(height: 0.9)),
            if (sub != null && sub.isNotEmpty)
              Text(_toPlainMath(sub), style: labelStyle),
          ],
        ),
      ),
    );
  }

  /// 按环境深度 0 与花括号深度 0 切分矩阵/对齐环境的行（`\\` / `\\[4pt]`）。
  static List<String> _splitEnvRows(String body) {
    final rows = <String>[];
    var envDepth = 0;
    var braceDepth = 0;
    var start = 0;
    var i = 0;
    final len = body.length;
    while (i < len) {
      final ch = body.codeUnitAt(i);
      if (ch == 0x5C && i + 1 < len) {
        if (body.startsWith(r'\begin{', i)) {
          envDepth++;
          final envArg = _readArg(body, i + 6);
          i = envArg.nextIndex;
          continue;
        }
        if (body.startsWith(r'\end{', i)) {
          if (envDepth > 0) envDepth--;
          final envArg = _readArg(body, i + 4);
          i = envArg.nextIndex;
          continue;
        }
        if (envDepth == 0 && braceDepth == 0 && body.codeUnitAt(i + 1) == 0x5C) {
          final m = _rowBreakPattern.matchAsPrefix(body, i);
          if (m != null) {
            final row = body.substring(start, i).trim();
            if (row.isNotEmpty) rows.add(row);
            i = m.end;
            start = i;
            continue;
          }
        }
        i += 2;
        continue;
      }
      if (ch == 0x7B) {
        braceDepth++;
      } else if (ch == 0x7D && braceDepth > 0) {
        braceDepth--;
      }
      i++;
    }
    final tail = body.substring(start).trim();
    if (tail.isNotEmpty) rows.add(tail);
    return rows;
  }

  /// 按环境深度 0 与花括号深度 0 切分矩阵/对齐环境的列（忽略 `\&` 并还原为 `&`）。
  static List<String> _splitEnvCells(String row) {
    final cells = <String>[];
    var envDepth = 0;
    var braceDepth = 0;
    var start = 0;
    var i = 0;
    final len = row.length;
    while (i < len) {
      final ch = row.codeUnitAt(i);
      if (ch == 0x5C && i + 1 < len) {
        if (row.startsWith(r'\begin{', i)) {
          envDepth++;
          final envArg = _readArg(row, i + 6);
          i = envArg.nextIndex;
          continue;
        }
        if (row.startsWith(r'\end{', i)) {
          if (envDepth > 0) envDepth--;
          final envArg = _readArg(row, i + 4);
          i = envArg.nextIndex;
          continue;
        }
        i += 2;
        continue;
      }
      if (ch == 0x7B) {
        braceDepth++;
      } else if (ch == 0x7D && braceDepth > 0) {
        braceDepth--;
      } else if (ch == 0x26 && envDepth == 0 && braceDepth == 0) {
        cells.add(row.substring(start, i).replaceAll(r'\&', '&').trim());
        start = i + 1;
      }
      i++;
    }
    cells.add(row.substring(start).replaceAll(r'\&', '&').trim());
    return cells;
  }

  static WidgetSpan _buildAlignSpan(
    String body,
    TextStyle style, {
    required bool display,
    required int depth,
  }) {
    final cleaned = body.replaceAll(RegExp(r'\\(?:nonumber|notag)\b'), '');
    final rawRows = _splitEnvRows(cleaned);
    final rows = [for (final r in rawRows) _splitEnvCells(r)];
    final maxCols = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    final cellStyle = style.copyWith(height: 1.25);

    if (maxCols <= 1) {
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final r in rawRows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text.rich(
                  TextSpan(
                    style: cellStyle,
                    children: _renderMathExpr(
                      r,
                      cellStyle,
                      display: display,
                      depth: depth,
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Table(
        defaultColumnWidth: const IntrinsicColumnWidth(),
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          for (final r in rows)
            TableRow(
              children: [
                for (var c = 0; c < maxCols; c++)
                  Padding(
                    padding: EdgeInsets.only(
                      left: c == 0 ? 0 : 4,
                      right: c == maxCols - 1 ? 0 : 4,
                      top: 2,
                      bottom: 2,
                    ),
                    child: Align(
                      alignment:
                          c == 0 ? Alignment.centerRight : Alignment.centerLeft,
                      child: c < r.length
                          ? Text.rich(
                              TextSpan(
                                style: cellStyle,
                                children: _renderMathExpr(
                                  r[c],
                                  cellStyle,
                                  display: display,
                                  depth: depth,
                                ),
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  static WidgetSpan _buildMatrixSpan(
    String envName,
    String body,
    TextStyle style, {
    required bool display,
    required int depth,
  }) {
    final rawRows = _splitEnvRows(body);
    final rows = [for (final r in rawRows) _splitEnvCells(r)];
    final maxCols = rows.fold<int>(
      0,
      (m, r) => r.length > m ? r.length : m,
    );
    final fontSize = style.fontSize ?? 15.0;
    final cellStyle = style.copyWith(
      fontSize: envName == 'smallmatrix'
          ? fontSize * 0.78
          : (display ? fontSize * 0.94 : fontSize * 0.86),
      height: 1.2,
    );

    final isCasesLike = envName == 'cases' || envName == 'dcases';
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
                    alignment: isCasesLike || envName == 'rcases'
                        ? Alignment.centerLeft
                        : Alignment.center,
                    child: c < r.length
                        ? Text.rich(
                            TextSpan(
                              style: cellStyle,
                              children: _renderMathExpr(
                                r[c],
                                cellStyle,
                                display: envName == 'dcases',
                                depth: depth,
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

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Builder(
        builder: (context) {
          final fg = style.color ??
              DefaultTextStyle.of(context).style.color ??
              const Color(0xFF111111);
          final borderSide = BorderSide(color: fg.withOpacity(0.82), width: 1.2);
          final BoxDecoration deco;
          switch (envName) {
            case 'pmatrix':
              deco = BoxDecoration(
                border: Border(left: borderSide, right: borderSide),
                borderRadius: BorderRadius.horizontal(
                  left: Radius.elliptical(
                      6, (rows.length * 10.0).clamp(12.0, 28.0)),
                  right: Radius.elliptical(
                      6, (rows.length * 10.0).clamp(12.0, 28.0)),
                ),
              );
            case 'bmatrix':
            case 'vmatrix':
              deco = BoxDecoration(
                border: Border(left: borderSide, right: borderSide),
              );
            case 'Vmatrix':
              final doubleSide =
                  BorderSide(color: fg.withOpacity(0.82), width: 2.0);
              deco = BoxDecoration(
                border: Border(left: doubleSide, right: doubleSide),
              );
            case 'cases':
            case 'dcases':
              deco = BoxDecoration(
                border: Border(
                  left: BorderSide(color: fg.withOpacity(0.88), width: 1.8),
                ),
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(6),
                  bottomLeft: Radius.circular(6),
                ),
              );
            case 'rcases':
              deco = BoxDecoration(
                border: Border(
                  right: BorderSide(color: fg.withOpacity(0.88), width: 1.8),
                ),
                borderRadius: const BorderRadius.only(
                  topRight: Radius.circular(6),
                  bottomRight: Radius.circular(6),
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
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
            child: DecoratedBox(
              decoration: deco,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: grid,
              ),
            ),
          );
        },
      ),
    );
  }

  static WidgetSpan _buildBinomSpan(
    String topRaw,
    String botRaw,
    TextStyle baseStyle, {
    required int depth,
  }) {
    final fontSize = baseStyle.fontSize ?? 15.0;
    final subStyle = baseStyle.copyWith(
      fontSize: (fontSize * 0.80).clamp(10.0, 20.0),
      height: 1.15,
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Builder(
        builder: (context) {
          final fg = baseStyle.color ??
              DefaultTextStyle.of(context).style.color ??
              const Color(0xFF111111);
          final borderSide = BorderSide(color: fg.withOpacity(0.82), width: 1.1);
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(left: borderSide, right: borderSide),
                borderRadius: const BorderRadius.horizontal(
                  left: Radius.elliptical(5, 16),
                  right: Radius.elliptical(5, 16),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text.rich(
                      TextSpan(
                        style: subStyle,
                        children: _renderMathExpr(topRaw, subStyle,
                            display: false, depth: depth),
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text.rich(
                      TextSpan(
                        style: subStyle,
                        children: _renderMathExpr(botRaw, subStyle,
                            display: false, depth: depth),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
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

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Builder(
        builder: (context) {
          final lineColor = baseStyle.color ??
              DefaultTextStyle.of(context).style.color ??
              const Color(0xFF222222);
          return Padding(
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
          );
        },
      ),
    );
  }

  static int _skipSpaces(String s, int i) {
    while (i < s.length && _isSpace(s.codeUnitAt(i))) {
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
      if (ch == '\n' || ch == '\r' || ch == '\t' || ch == '~') {
        if (!buf.toString().endsWith(' ')) buf.write(' ');
        i++;
        continue;
      }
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
          i += 1 + nextCharLen;
          if (next == ',' || next == ';' || next == ':' || next == ' ') {
            if (!buf.toString().endsWith(' ')) buf.write(' ');
          } else if (next == r'\') {
            i = _consumeRowBreakArgs(expr, i);
            if (!buf.toString().endsWith(' ')) buf.write(' ');
          } else if (next == '|') {
            buf.write('‖');
          } else if (next != '!') {
            buf.write(next);
          }
          continue;
        }
        var end = i + 1;
        while (end < expr.length && _isAsciiLetter(expr.codeUnitAt(end))) {
          end++;
        }
        final cmd = expr.substring(i + 1, end);
        i = end;
        if (_delimiterSizers.contains(cmd)) {
          final peek = _skipSpaces(expr, i);
          if (peek < expr.length && expr[peek] == '.') i = peek + 1;
          continue;
        }
        if (_ignoredCommands.contains(cmd)) continue;
        if (_ignoredOneArgCommands.contains(cmd)) {
          i = _readArg(expr, i).nextIndex;
          continue;
        }
        if (cmd == 'frac' ||
            cmd == 'dfrac' ||
            cmd == 'tfrac' ||
            cmd == 'cfrac') {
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
        } else if (cmd == 'mathbb') {
          final a = _readArg(expr, i);
          i = a.nextIndex;
          final raw = a.content.trim();
          buf.write(_blackboardMap[raw] ?? raw);
        } else if (_textWrapperCommands.contains(cmd)) {
          final a = _readArg(expr, i);
          i = a.nextIndex;
          buf.write(_toPlainMath(a.content, depth: depth + 1));
        } else if (_accentMarks.containsKey(cmd) ||
            cmd == 'bar' ||
            cmd == 'overline' ||
            cmd == 'underline' ||
            cmd == 'boxed') {
          final a = _readArg(expr, i);
          i = a.nextIndex;
          buf.write(_toPlainMath(a.content, depth: depth + 1));
        } else if (cmd == 'circ') {
          buf.write('°');
        } else if (_functionNames.contains(cmd)) {
          buf.write(cmd);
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

  static const Set<String> _delimiterSizers = {
    'left',
    'right',
    'big',
    'Big',
    'bigg',
    'Bigg',
    'bigl',
    'bigr',
    'Bigl',
    'Bigr',
    'biggl',
    'biggr',
    'Biggl',
    'Biggr',
    'bigm',
    'Bigm',
    'middle',
  };

  static const Set<String> _ignoredCommands = {
    'displaystyle',
    'textstyle',
    'scriptstyle',
    'scriptscriptstyle',
    'limits',
    'nolimits',
    'nonumber',
    'notag',
  };

  static const Set<String> _ignoredOneArgCommands = {
    'phantom',
    'hphantom',
    'vphantom',
    'hspace',
    'vspace',
    'kern',
    'mkern',
    'color',
    'label',
  };

  static const Set<String> _textWrapperCommands = {
    'text',
    'textrm',
    'textbf',
    'textit',
    'textsf',
    'texttt',
    'mbox',
    'hbox',
    'mathrm',
    'mathbf',
    'mathit',
    'mathsf',
    'mathtt',
    'operatorname',
    'boldsymbol',
    'bm',
    'mathcal',
    'mathfrak',
    'mathscr',
    'rm',
    'bf',
    'it',
    'sf',
    'tt',
    'cal',
  };

  static const Map<String, String> _accentMarks = {
    'vec': '→',
    'overrightarrow': '→',
    'overleftarrow': '←',
    'overleftrightarrow': '↔',
    'hat': '^',
    'widehat': '^',
    'tilde': '~',
    'widetilde': '~',
    'dot': '·',
    'ddot': '··',
  };

  static const Map<String, String> _blackboardMap = {
    'R': 'ℝ',
    'Z': 'ℤ',
    'N': 'ℕ',
    'Q': 'ℚ',
    'C': 'ℂ',
    'P': 'ℙ',
    'E': '𝔼',
    'F': '𝔽',
    'H': 'ℍ',
  };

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
    'sinh',
    'cosh',
    'tanh',
    'arcsin',
    'arccos',
    'arctan',
    'arg',
    'deg',
    'gcd',
    'ker',
    'rank',
    'tr',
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
    'varpi': 'ϖ',
    'rho': 'ρ',
    'varrho': 'ϱ',
    'sigma': 'σ',
    'varsigma': 'ς',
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
    'Upsilon': 'Υ',
    'Phi': 'Φ',
    'Psi': 'Ψ',
    'Omega': 'Ω',
    // 运算符与关系符
    'pm': '±',
    'mp': '∓',
    'times': '×',
    'div': '÷',
    'cdot': '·',
    'bullet': '•',
    'diamond': '◇',
    'ast': '∗',
    'star': '⋆',
    'oplus': '⊕',
    'otimes': '⊗',
    'odot': '⊙',
    'ominus': '⊖',
    'bigoplus': '⨁',
    'bigotimes': '⨂',
    'circ': '°',
    'degree': '°',
    'prime': '′',
    'dagger': '†',
    'ddagger': '‡',
    'leq': '≤',
    'le': '≤',
    'leqslant': '≤',
    'geq': '≥',
    'ge': '≥',
    'geqslant': '≥',
    'neq': '≠',
    'ne': '≠',
    'approx': '≈',
    'equiv': '≡',
    'triangleq': '≜',
    'doteq': '≐',
    'asymp': '≍',
    'sim': '∼',
    'simeq': '≃',
    'cong': '≅',
    'propto': '∝',
    'prec': '≺',
    'succ': '≻',
    'preceq': '⪯',
    'succeq': '⪰',
    'll': '≪',
    'gg': '≫',
    'infty': '∞',
    'to': '→',
    'rightarrow': '→',
    'longrightarrow': '⟶',
    'leftarrow': '←',
    'longleftarrow': '⟵',
    'leftrightarrow': '↔',
    'longleftrightarrow': '⟷',
    'Rightarrow': '⇒',
    'Longrightarrow': '⟹',
    'Leftarrow': '⇐',
    'Longleftarrow': '⟸',
    'Leftrightarrow': '⇔',
    'Longleftrightarrow': '⟺',
    'rightleftharpoons': '⇌',
    'hookrightarrow': '↪',
    'mapsto': '↦',
    'longmapsto': '⟼',
    'iff': '⇔',
    'implies': '⇒',
    'impliedby': '⇐',
    'uparrow': '↑',
    'downarrow': '↓',
    'Uparrow': '⇑',
    'Downarrow': '⇓',
    'in': '∈',
    'notin': '∉',
    'ni': '∋',
    'subset': '⊂',
    'subseteq': '⊆',
    'supset': '⊃',
    'supseteq': '⊇',
    'cup': '∪',
    'cap': '∩',
    'bigcup': '⋃',
    'bigcap': '⋂',
    'setminus': '∖',
    'backslash': '\\',
    'emptyset': '∅',
    'varnothing': '∅',
    'forall': '∀',
    'exists': '∃',
    'nexists': '∄',
    'neg': '¬',
    'lnot': '¬',
    'land': '∧',
    'wedge': '∧',
    'lor': '∨',
    'vee': '∨',
    'partial': '∂',
    'nabla': '∇',
    'ell': 'ℓ',
    'hbar': 'ℏ',
    'Re': 'ℜ',
    'Im': 'ℑ',
    'aleph': 'ℵ',
    'sum': '∑',
    'prod': '∏',
    'int': '∫',
    'iint': '∬',
    'iiint': '∭',
    'oint': '∮',
    'oiint': '∯',
    'lfloor': '⌊',
    'rfloor': '⌋',
    'lceil': '⌈',
    'rceil': '⌉',
    'langle': '⟨',
    'rangle': '⟩',
    'vert': '|',
    'lvert': '|',
    'rvert': '|',
    'Vert': '‖',
    'lVert': '‖',
    'rVert': '‖',
    'colon': ':',
    'ldots': '…',
    'cdots': '⋯',
    'dotsb': '⋯',
    'dotsc': '…',
    'dotsi': '⋯',
    'dotsm': '⋯',
    'vdots': '⋮',
    'ddots': '⋱',
    'dots': '…',
    'therefore': '∴',
    'because': '∵',
    'angle': '∠',
    'perp': '⊥',
    'bot': '⊥',
    'top': '⊤',
    'parallel': '∥',
    'triangle': '△',
    'square': '□',
    'Box': '□',
    'blacksquare': '■',
    'mid': '|',
    'quad': '  ',
    'qquad': '    ',
  };

  // 仅保留 MiSans 原生覆盖的上下标字形；其余字符自动回退至紧凑偏移 WidgetSpan，杜绝豆腐块。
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
    'n': 'ⁿ',
    'i': 'ⁱ',
    '°': '°',
  };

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
