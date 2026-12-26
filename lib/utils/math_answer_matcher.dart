import 'dart:math' as math;

/// P3 · 计算题 / 理工科数值等价与单位归一判分器（完全离线、0ms）。
///
/// 支持：
/// - 整数 / 小数 / 负号（含全角 `－` / `−`）
/// - 分数（`3/4` == `0.75`、`1/3` ≈ `0.333`）
/// - 百分数（`75%` == `0.75`）
/// - 科学计数法（`1.2e-3` == `1.2×10^-3` == `1.2*10⁻³` == `0.0012`）
/// - 常见数学常量/根号（`π` / `pi`、`2π`、`√2` / `sqrt(2)`）
/// - 单位归一（忽略空白与大小写差异，统一 `m/s²` / `m/s^2` / `m·s^-2` 等常见写法）
/// - 多问/多值答案按 `；`/`;`/`、` 逐段比对
class MathAnswerMatcher {
  const MathAnswerMatcher._();

  static final RegExp _partSep = RegExp(r'[；;、\n]+');

  /// 解析单个「数值 + 可选单位」表达式。失败返回 null。
  static ParsedQuantity? parseQuantity(String raw) {
    var s = _normalizeSymbols(raw).trim();
    if (s.isEmpty) return null;

    // 剥离常见前缀如 "x ="、"答："、"≈"
    s = s
        .replaceFirst(RegExp(r'^(?:答|解|结果)\s*[:：]\s*'), '')
        .replaceFirst(RegExp(r'^[A-Za-z]\s*[=≈]\s*'), '')
        .replaceFirst(RegExp(r'^[=≈]\s*'), '')
        .trim();
    if (s.isEmpty) return null;

    // 分离前缀数值表达式与尾部单位：
    // 数值部分允许：数字、小数点、正负号、分数线 /、科学计数 e/E、乘号 *、幂 ^、括号、pi、sqrt、%
    final m = RegExp(
      r'^([+\-]?(?:(?:\d+(?:\.\d+)?|\.\d+|pi|sqrt\(\d+(?:\.\d+)?\)|\(\s*[+\-]?\d+(?:\.\d+)?\s*\))(?:\s*(?:[*/^]|e[+\-]?)\s*[+\-]?(?:\d+(?:\.\d+)?|pi|sqrt\(\d+(?:\.\d+)?\)|\(\s*[+\-]?\d+(?:\.\d+)?\s*\)))*)(?:\s*%)?)(\s*.*)$',
      caseSensitive: false,
    ).firstMatch(s);
    if (m == null) return null;

    var expr = m.group(1)!.trim();
    var unit = m.group(2)!.trim();

    // 避免把 "m/s" 的 "/s" 误当成除法：若 expr 结尾没有右操作数则回退
    if (expr.endsWith('/') || expr.endsWith('*') || expr.endsWith('^')) {
      return null;
    }

    // 拒绝以运算符/括号/等号起头或含运算符号/数学函数/LaTeX 命令/代数变量的“伪单位”
    // （如 "2x + 1"、"2x^2"、"2e^x"、"2\cdot x"、"2+3"、"1=2"、"2 sin(x)"、"2 - y"），
    // 否则会与纯数值发生假阳性匹配或阻断符号表达式判分。
    if (unit.isNotEmpty) {
      if (unit.contains(r'\') ||
          RegExp(r'[+()=<>\[\]]|^[*/^]|(?<!\^)-').hasMatch(unit) ||
          RegExp(r'\^(?![+\-]?\d+(?![.\w]))').hasMatch(unit) ||
          RegExp(r'\b(?:sin|cos|tan|ln|log|sqrt|exp|abs)\b',
                  caseSensitive: false)
              .hasMatch(unit) ||
          RegExp(r'(?:^|[\s*/·])(?:[xyz])(?:$|[\s*/·^])').hasMatch(unit) ||
          RegExp(r'(?:^|[\s*/·])e\^', caseSensitive: false).hasMatch(unit)) {
        return null;
      }
    }

    // 处理形如 "9.8 m/s^2" 中单位里自带的 "/s^2" 被吸进 expr 的情况：
    // 若 unit 非空或 expr 含非法字母组合，校验数值可求值
    final value = _evalExpr(expr);
    if (value == null || !value.isFinite) return null;

    final normUnit = normalizeUnit(unit);
    return ParsedQuantity(value: value, unit: normUnit);
  }

  /// 判断两个计算题答案是否等价（含多段拆分、数值容差与单位归一）。
  static bool isEquivalent(
    String userAnswer,
    String correctAnswer, {
    double relTol = 1e-3,
    double absTol = 1e-4,
  }) {
    final uTrim = userAnswer.trim();
    final cTrim = correctAnswer.trim();
    if (uTrim.isEmpty || cTrim.isEmpty) return false;

    final uParts =
        uTrim.split(_partSep).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    final cParts =
        cTrim.split(_partSep).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (uParts.length != cParts.length || cParts.isEmpty) return false;

    for (var i = 0; i < cParts.length; i++) {
      if (!_singleEquivalent(uParts[i], cParts[i], relTol: relTol, absTol: absTol)) {
        return false;
      }
    }
    return true;
  }

  static bool _singleEquivalent(
    String userPart,
    String correctPart, {
    required double relTol,
    required double absTol,
  }) {
    final uNorm = _normalizeSymbols(userPart).replaceAll(' ', '').toLowerCase();
    final cNorm = _normalizeSymbols(correctPart).replaceAll(' ', '').toLowerCase();
    if (uNorm == cNorm) return true;

    final uq = parseQuantity(userPart);
    final cq = parseQuantity(correctPart);
    if (uq == null || cq == null) {
      // 回落到符号/微积分表达式等价求值（支持多项式、三角/对数、\frac、定积分 \int_a^b、求和 \sum）
      return _areExpressionsEquivalent(
        userPart,
        correctPart,
        relTol: relTol,
        absTol: absTol,
      );
    }

    // 若参考答案无单位，用户写了额外单位/文字（如 "2天内死亡" / "10 kg"）一律判错；
    // 若参考答案带单位而用户写了不同单位则判错；
    // 仅允许「参考答案有单位、用户只写纯数字」的备考简写。
    if (cq.unit.isEmpty && uq.unit.isNotEmpty) {
      return false;
    }
    if (uq.unit.isNotEmpty && cq.unit.isNotEmpty && uq.unit != cq.unit) {
      return false;
    }

    final diff = (uq.value - cq.value).abs();
    final scale = math.max(uq.value.abs(), cq.value.abs());
    return diff <= math.max(absTol, scale * relTol);
  }

  /// 标准化全角符号、上标数字、乘除号与数学常量写法。
  static String _normalizeSymbols(String raw) {
    var s = raw
        .replaceAll('－', '-')
        .replaceAll('−', '-')
        .replaceAll('—', '-')
        .replaceAll('＋', '+')
        .replaceAll('×', '*')
        .replaceAll('·', '*')
        .replaceAll('÷', '/')
        .replaceAll('／', '/')
        .replaceAll('（', '(')
        .replaceAll('）', ')')
        .replaceAll('％', '%')
        .replaceAll('π', 'pi')
        .replaceAll('Π', 'pi');

    // √2 或 √(2) → sqrt(2)
    s = s.replaceAllMapped(
      RegExp(r'√\s*\(([^()]+)\)'),
      (m) => 'sqrt(${m.group(1)})',
    );
    s = s.replaceAllMapped(
      RegExp(r'√\s*(\d+(?:\.\d+)?)'),
      (m) => 'sqrt(${m.group(1)})',
    );

    // 上标负号与数字（如 10⁻³、s⁻²、m²）→ ^-3、^-2、^2
    const supMap = {
      '⁰': '0',
      '¹': '1',
      '²': '2',
      '³': '3',
      '⁴': '4',
      '⁵': '5',
      '⁶': '6',
      '⁷': '7',
      '⁸': '8',
      '⁹': '9',
      '⁻': '-',
      '⁺': '+',
    };
    s = s.replaceAllMapped(RegExp(r'[⁰¹²³⁴⁵⁶⁷⁸⁹⁻⁺]+'), (m) {
      final decoded = m.group(0)!.split('').map((c) => supMap[c] ?? c).join();
      return '^$decoded';
    });

    // 隐式乘号：2pi → 2*pi、2sqrt(2) → 2*sqrt(2)
    s = s.replaceAllMapped(
      RegExp(r'(\d)(pi|sqrt)', caseSensitive: false),
      (m) => '${m.group(1)}*${m.group(2)}',
    );
    // 剥离千分位逗号（如 1,000 / 12,345.67 / 1,000,000），不误伤多空逗号分隔（如 1,2）
    final thousandsRe = RegExp(r'(?<=\d),(?=\d{3}(?:[^\d]|$))');
    while (thousandsRe.hasMatch(s)) {
      s = s.replaceAll(thousandsRe, '');
    }
    return s;
  }

  /// 单位字符串归一（例如 `m/s²`、`m / s^2`、`m*s^-2` 统一为 `m/s^2`）。
  static String normalizeUnit(String raw) {
    if (raw.trim().isEmpty) return '';
    var u = _normalizeSymbols(raw).replaceAll(RegExp(r'\s+'), '').toLowerCase();
    // 常见中文单位映射
    u = u
        .replaceAll('摄氏度', '°c')
        .replaceAll('℃', '°c')
        .replaceAll('毫米汞柱', 'mmhg')
        .replaceAll('千帕', 'kpa')
        .replaceAll('帕斯卡', 'pa')
        .replaceAll('焦耳', 'j')
        .replaceAll('牛顿', 'n')
        .replaceAll('米/秒^2', 'm/s^2')
        .replaceAll('米/秒', 'm/s')
        .replaceAll('摩尔/升', 'mol/l')
        .replaceAll('m*s^-2', 'm/s^2')
        .replaceAll('m*s^-1', 'm/s')
        .replaceAll('mol*l^-1', 'mol/l')
        .replaceAll('g*l^-1', 'g/l')
        .replaceAll('mg*dl^-1', 'mg/dl');
    return u;
  }

  /// 轻量安全数学表达式求值（支持百分号、分数、乘除、幂、科学计数法、pi、sqrt）。
  static double? _evalExpr(String expr) {
    var s = expr.replaceAll(' ', '').toLowerCase();
    if (s.isEmpty) return null;

    var isPercent = false;
    if (s.endsWith('%')) {
      isPercent = true;
      s = s.substring(0, s.length - 1);
    }

    // 展开 pi 与 sqrt(n)
    s = s.replaceAllMapped(RegExp(r'sqrt\((\d+(?:\.\d+)?)\)'), (m) {
      final v = double.tryParse(m.group(1)!);
      if (v == null || v < 0) return 'NaN';
      return math.sqrt(v).toString();
    });
    s = s.replaceAll('pi', math.pi.toString());

    // 展开乘幂 a^b（如 10^-3、2^3）
    while (true) {
      final powMatch = RegExp(
        r'(\d+(?:\.\d+)?)\^\(?([+\-]?\d+(?:\.\d+)?)\)?',
      ).firstMatch(s);
      if (powMatch == null) break;
      final base = double.tryParse(powMatch.group(1)!);
      final exp = double.tryParse(powMatch.group(2)!);
      if (base == null || exp == null) return null;
      final res = math.pow(base, exp).toDouble();
      s = s.replaceRange(powMatch.start, powMatch.end, res.toString());
    }

    // 展开单数字括号（如 "(2)*(3)"、"2*(-3)"），避免整串剥外括号把 "(2)*(3)" 破坏为 "2)*(3"
    s = s.replaceAllMapped(
      RegExp(r'\(([+\-]?\d+(?:\.\d+)?(?:e[+\-]?\d+)?)\)'),
      (m) => m.group(1)!,
    );

    // 顺序解析 * /（左结合）
    final tokens = <String>[];
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if ((ch == '*' || ch == '/') && buf.isNotEmpty) {
        tokens.add(buf.toString());
        tokens.add(ch);
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    if (buf.isNotEmpty) tokens.add(buf.toString());
    if (tokens.isEmpty) return null;

    final firstVal = double.tryParse(tokens.first);
    if (firstVal == null) return null;
    double acc = firstVal;
    for (var i = 1; i + 1 < tokens.length; i += 2) {
      final op = tokens[i];
      final rhs = double.tryParse(tokens[i + 1]);
      if (rhs == null) return null;
      if (op == '*') {
        acc *= rhs;
      } else if (op == '/') {
        if (rhs == 0) return null;
        acc /= rhs;
      }
    }

    return isPercent ? acc / 100.0 : acc;
  }

  // ══════════════════════════════════════════════════════════════════
  // 符号表达式 & 微积分（定积分/求和/初等函数）离线等价判分引擎
  // ══════════════════════════════════════════════════════════════════

  /// 将 LaTeX 数学写法归一为可解析的代数表达式，支持 `\frac{}{}`、`\sqrt{}`、
  /// `\int_{a}^{b} f(x) dx`（辛普森数值积分）、`\sum_{k=a}^{b} f(k)` 等。
  static String _latexToPlainExpr(String raw) {
    var s = raw.trim();
    s = s.replaceAll(r'$$', '').replaceAll(r'$', '');
    s = s
        .replaceFirst(RegExp(r'^(?:答|解|结果)\s*[:：]\s*'), '')
        .replaceFirst(RegExp(r'^[A-Za-z]\s*=\s*'), '');
    s = _normalizeSymbols(s);
    s = s
        .replaceAll(r'\left', '')
        .replaceAll(r'\right', '')
        .replaceAll(r'\,', ' ')
        .replaceAll(r'\;', ' ')
        .replaceAll(r'\!', '')
        .replaceAll(r'\cdot', '*')
        .replaceAll(r'\times', '*')
        .replaceAll(r'\div', '/')
        .replaceAll(r'\int', '∫')
        .replaceAll(r'\sum', '∑')
        .replaceAll(r'\infty', '∞')
        .replaceAll(r'\leq', '≤')
        .replaceAll(r'\le', '≤')
        .replaceAll(r'\geq', '≥')
        .replaceAll(r'\ge', '≥')
        .replaceAll(r'\pm', '±')
        .replaceAll(r'\rightarrow', '→')
        .replaceAll(r'\to', '→')
        .replaceAll(r'\partial', '∂')
        .replaceAll(r'\alpha', 'α')
        .replaceAll(r'\beta', 'β')
        .replaceAll(r'\gamma', 'γ')
        .replaceAll(r'\theta', 'θ')
        .replaceAll(r'\lambda', 'λ')
        .replaceAll(r'\mu', 'μ')
        .replaceAll(r'\sigma', 'σ')
        .replaceAll(r'\Delta', 'Δ')
        .replaceAll(r'\Omega', 'Ω')
        .replaceAll(r'\pi', 'pi')
        .replaceAll(r'\sin', 'sin')
        .replaceAll(r'\cos', 'cos')
        .replaceAll(r'\tan', 'tan')
        .replaceAll(r'\ln', 'ln')
        .replaceAll(r'\log', 'log')
        .replaceAll(r'\exp', 'exp')
        .replaceAll(r'\abs', 'abs');

    for (var guard = 0; guard < 12; guard++) {
      final idx = s.indexOf(r'\frac');
      if (idx < 0) break;
      final first = _extractBracedGroup(s, idx + 5);
      if (first == null) break;
      final second = _extractBracedGroup(s, first.$2);
      if (second == null) break;
      s = s.replaceRange(idx, second.$2, '((${first.$1})/(${second.$1}))');
    }

    for (var guard = 0; guard < 12; guard++) {
      final idx = s.indexOf(r'\sqrt');
      if (idx < 0) break;
      final grp = _extractBracedGroup(s, idx + 5);
      if (grp == null) break;
      s = s.replaceRange(idx, grp.$2, 'sqrt(${grp.$1})');
    }

    // 平衡括号转换可读根号 √(...) → sqrt(...) 与单字母 √x → sqrt(x)
    for (var guard = 0; guard < 12; guard++) {
      final idx = s.indexOf('√');
      if (idx < 0) break;
      final grp = _extractGroupAny(s, idx + 1, openChar: '(', closeChar: ')');
      if (grp != null) {
        s = s.replaceRange(idx, grp.$2, 'sqrt(${grp.$1})');
        continue;
      }
      final m = RegExp(r'^√\s*([a-zA-Z]|\d+(?:\.\d+)?)').firstMatch(s.substring(idx));
      if (m != null) {
        s = s.replaceRange(idx, idx + m.end, 'sqrt(${m.group(1)})');
        continue;
      }
      break;
    }

    // 换底对数 log_(b)(x) / log_{b}(x) → ((ln(x))/(ln(b)))
    for (var guard = 0; guard < 8; guard++) {
      final idx = s.indexOf('log_');
      if (idx < 0) break;
      final baseGrp = _extractBracedGroup(s, idx + 4) ??
          _extractGroupAny(s, idx + 4, openChar: '(', closeChar: ')');
      if (baseGrp == null) break;
      final argGrp = _extractGroupAny(s, baseGrp.$2, openChar: '(', closeChar: ')') ??
          _extractBracedGroup(s, baseGrp.$2);
      if (argGrp == null) break;
      s = s.replaceRange(
          idx, argGrp.$2, '((ln(${argGrp.$1}))/(ln(${baseGrp.$1})))');
    }

    for (var guard = 0; guard < 20; guard++) {
      final idx = s.indexOf('^{');
      if (idx < 0) break;
      final grp = _extractBracedGroup(s, idx + 1);
      if (grp == null) break;
      s = s.replaceRange(idx, grp.$2, '^(${grp.$1})');
    }

    // 处理未加括号的初等函数写法：\sin x → sin(x)、\ln x → ln(x)
    s = s.replaceAllMapped(
      RegExp(
        r'\b(sin|cos|tan|ln|log|exp)\s+([a-zA-Z]|\d+(?:\.\d+)?)\b',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}(${m.group(2)})',
    );

    return s.trim();
  }

  static (String, int)? _extractGroupAny(
    String s,
    int start, {
    required String openChar,
    required String closeChar,
  }) {
    var i = start;
    while (i < s.length && s[i] == ' ') {
      i++;
    }
    if (i >= s.length || s[i] != openChar) return null;
    var depth = 0;
    final contentStart = i + 1;
    for (; i < s.length; i++) {
      if (s[i] == openChar) {
        depth++;
      } else if (s[i] == closeChar) {
        depth--;
        if (depth == 0) {
          return (s.substring(contentStart, i), i + 1);
        }
      }
    }
    return null;
  }

  static (String, int)? _extractBracedGroup(String s, int start) {
    var i = start;
    while (i < s.length && s[i] == ' ') {
      i++;
    }
    if (i >= s.length || s[i] != '{') return null;
    var depth = 0;
    final contentStart = i + 1;
    for (; i < s.length; i++) {
      if (s[i] == '{') {
        depth++;
      } else if (s[i] == '}') {
        depth--;
        if (depth == 0) {
          return (s.substring(contentStart, i), i + 1);
        }
      }
    }
    return null;
  }

  static bool _areExpressionsEquivalent(
    String userRaw,
    String correctRaw, {
    required double relTol,
    required double absTol,
  }) {
    if (userRaw.contains('□')) return false;

    final uExpr = _preprocessCalculus(_latexToPlainExpr(userRaw));
    final cExpr = _preprocessCalculus(_latexToPlainExpr(correctRaw));
    if (uExpr.isEmpty || cExpr.isEmpty) return false;
    final uCompact = uExpr.replaceAll(' ', '').toLowerCase();
    final cCompact = cExpr.replaceAll(' ', '').toLowerCase();
    if (uCompact == cCompact) return true;

    final stripConstRe = RegExp(r'\+\s*[cC]$');
    final uNoC = uExpr.replaceFirst(stripConstRe, '').trim();
    final cNoC = cExpr.replaceFirst(stripConstRe, '').trim();
    final bothHaveC =
        stripConstRe.hasMatch(uExpr) && stripConstRe.hasMatch(cExpr);
    final lhs = bothHaveC ? uNoC : uExpr;
    final rhs = bothHaveC ? cNoC : cExpr;

    final vars = <String>{
      ..._extractVariables(lhs),
      ..._extractVariables(rhs),
    };
    if (vars.length > 3) return false;

    if (vars.isEmpty) {
      final uv = _evalMathAst(lhs, const {});
      final cv = _evalMathAst(rhs, const {});
      if (uv == null || cv == null || !uv.isFinite || !cv.isFinite) {
        return false;
      }
      final diff = (uv - cv).abs();
      final scale = math.max(uv.abs(), cv.abs());
      return diff <= math.max(absTol, scale * relTol);
    }

    const sampleTable = [
      [0.731, 1.419, 2.173],
      [1.293, 0.617, 1.841],
      [2.117, 1.931, 0.523],
      [0.419, 2.371, 1.129],
      [1.773, 0.913, 2.617],
      [3.147, 1.579, 0.831],
    ];
    final varList = vars.toList()..sort();
    var validSamples = 0;
    for (final row in sampleTable) {
      final env = <String, double>{};
      for (var i = 0; i < varList.length; i++) {
        env[varList[i]] = row[i];
      }
      final uv = _evalMathAst(lhs, env);
      final cv = _evalMathAst(rhs, env);
      if (uv == null || cv == null) return false;
      if (!uv.isFinite || !cv.isFinite) continue;
      final diff = (uv - cv).abs();
      final scale = math.max(uv.abs(), cv.abs());
      if (diff > math.max(absTol, scale * relTol)) {
        return false;
      }
      validSamples++;
    }
    return validSamples >= 3;
  }

  static (String, int)? _readCalculusBound(String s, int start) {
    var i = start;
    while (i < s.length && s[i] == ' ') {
      i++;
    }
    if (i >= s.length) return null;
    if (s[i] == '{') return _extractBracedGroup(s, i);
    if (s[i] == '(') {
      return _extractGroupAny(s, i, openChar: '(', closeChar: ')');
    }
    final m = RegExp(r'^[+\-\w\.]+').firstMatch(s.substring(i));
    if (m == null) return null;
    return (m.group(0)!, i + m.end);
  }

  static String _preprocessCalculus(String expr) {
    var s = expr;
    final intStartRe = RegExp(r'(?:\\int|∫)\s*_');
    for (var guard = 0; guard < 4; guard++) {
      final m = intStartRe.firstMatch(s);
      if (m == null) break;
      final lowerGrp = _readCalculusBound(s, m.end);
      if (lowerGrp == null) break;
      var pos = lowerGrp.$2;
      while (pos < s.length && s[pos] == ' ') {
        pos++;
      }
      if (pos >= s.length || s[pos] != '^') break;
      final upperGrp = _readCalculusBound(s, pos + 1);
      if (upperGrp == null) break;
      final tail = s.substring(upperGrp.$2);
      final bodyMatch =
          RegExp(r'^\s*(.+?)\s*d([a-zA-Z])(?:\b|$)').firstMatch(tail);
      if (bodyMatch == null) break;
      final body = bodyMatch.group(1)!.trim();
      final variable = bodyMatch.group(2)!.toLowerCase();
      final a = _evalMathAst(lowerGrp.$1.trim(), const {});
      final b = _evalMathAst(upperGrp.$1.trim(), const {});
      if (a == null || b == null || !a.isFinite || !b.isFinite) break;
      final val = _simpsonIntegrate(body, variable, a, b);
      if (val == null || !val.isFinite) break;
      s = s.replaceRange(m.start, upperGrp.$2 + bodyMatch.end, '($val)');
    }

    final sumStartRe = RegExp(r'(?:\\sum|∑)\s*_');
    final sm = sumStartRe.firstMatch(s);
    if (sm != null) {
      final lowerGrp = _readCalculusBound(s, sm.end);
      if (lowerGrp != null) {
        final assignMatch =
            RegExp(r'^\s*([a-zA-Z])\s*=\s*(.+)$').firstMatch(lowerGrp.$1);
        var pos = lowerGrp.$2;
        while (pos < s.length && s[pos] == ' ') {
          pos++;
        }
        if (assignMatch != null && pos < s.length && s[pos] == '^') {
          final upperGrp = _readCalculusBound(s, pos + 1);
          if (upperGrp != null) {
            final vName = assignMatch.group(1)!.toLowerCase();
            final startVal =
                _evalMathAst(assignMatch.group(2)!.trim(), const {});
            final endVal = _evalMathAst(upperGrp.$1.trim(), const {});
            final body = s.substring(upperGrp.$2).trim();
            if (startVal != null && endVal != null && body.isNotEmpty) {
              final lo = startVal.round();
              final hi = endVal.round();
              if (hi >= lo && hi - lo <= 500) {
                var total = 0.0;
                var ok = true;
                for (var k = lo; k <= hi; k++) {
                  final term = _evalMathAst(body, {vName: k.toDouble()});
                  if (term == null || !term.isFinite) {
                    ok = false;
                    break;
                  }
                  total += term;
                }
                if (ok) {
                  s = s.replaceRange(sm.start, s.length, '($total)');
                }
              }
            }
          }
        }
      }
    }
    return s;
  }

  static double? _simpsonIntegrate(
      String body, String variable, double a, double b) {
    if (a == b) return 0.0;
    const n = 64;
    final h = (b - a) / n;
    var sum = 0.0;
    for (var i = 0; i <= n; i++) {
      final x = a + i * h;
      final fx = _evalMathAst(body, {variable: x});
      if (fx == null || !fx.isFinite) return null;
      final weight = (i == 0 || i == n) ? 1 : (i.isOdd ? 4 : 2);
      sum += weight * fx;
    }
    return sum * h / 3.0;
  }

  static Set<String> _extractVariables(String expr) {
    const reserved = {
      'sin',
      'cos',
      'tan',
      'ln',
      'log',
      'sqrt',
      'exp',
      'abs',
      'pi',
      'e',
    };
    final vars = <String>{};
    for (final m in RegExp(r'[a-zA-Z]+').allMatches(expr)) {
      final tok = m.group(0)!.toLowerCase();
      if (reserved.contains(tok)) continue;
      if (tok.length == 1) {
        vars.add(tok);
      } else {
        return {'_invalid_1', '_invalid_2', '_invalid_3', '_invalid_4'};
      }
    }
    return vars;
  }

  static double? _evalMathAst(String expr, Map<String, double> env) {
    try {
      final parser = _MathExprParser(expr, env);
      final value = parser.parseExpression();
      if (!parser.isAtEnd) return null;
      return value;
    } catch (_) {
      return null;
    }
  }
}

class _MathExprParser {
  final String _s;
  final Map<String, double> _env;
  int _pos = 0;

  _MathExprParser(String raw, this._env) : _s = _prepareImplicitMul(raw);

  bool get isAtEnd {
    _skipWs();
    return _pos >= _s.length;
  }

  static String _prepareImplicitMul(String raw) {
    var s = raw.replaceAll(' ', '');
    while (true) {
      final a = s.indexOf('|');
      if (a < 0) break;
      final b = s.indexOf('|', a + 1);
      if (b < 0) break;
      s = '${s.substring(0, a)}abs(${s.substring(a + 1, b)})${s.substring(b + 1)}';
    }
    s = s.replaceAllMapped(
      RegExp(r'(\d)(?!e[+\-]?\d)([a-zA-Z(])', caseSensitive: false),
      (m) => '${m.group(1)}*${m.group(2)}',
    );
    s = s.replaceAllMapped(
      RegExp(r'(\))([0-9a-zA-Z(])'),
      (m) => '${m.group(1)}*${m.group(2)}',
    );
    s = s.replaceAllMapped(
      RegExp(r'(?<![a-zA-Z])([a-zA-Z])\('),
      (m) => '${m.group(1)}*(',
    );
    return s;
  }

  void _skipWs() {
    while (_pos < _s.length && _s[_pos] == ' ') {
      _pos++;
    }
  }

  double parseExpression() {
    var left = _parseTerm();
    while (true) {
      _skipWs();
      if (_pos >= _s.length) break;
      final ch = _s[_pos];
      if (ch == '+') {
        _pos++;
        left += _parseTerm();
      } else if (ch == '-') {
        _pos++;
        left -= _parseTerm();
      } else {
        break;
      }
    }
    return left;
  }

  double _parseTerm() {
    var left = _parseUnary();
    while (true) {
      _skipWs();
      if (_pos >= _s.length) break;
      final ch = _s[_pos];
      if (ch == '*') {
        _pos++;
        left *= _parseUnary();
      } else if (ch == '/') {
        _pos++;
        left /= _parseUnary();
      } else {
        break;
      }
    }
    return left;
  }

  double _parseUnary() {
    _skipWs();
    if (_pos < _s.length && _s[_pos] == '+') {
      _pos++;
      return _parseUnary();
    }
    if (_pos < _s.length && _s[_pos] == '-') {
      _pos++;
      return -_parseUnary();
    }
    return _parsePower();
  }

  double _parsePower() {
    final base = _parsePrimary();
    _skipWs();
    if (_pos < _s.length && _s[_pos] == '^') {
      _pos++;
      final exp = _parseUnary();
      return math.pow(base, exp).toDouble();
    }
    return base;
  }

  double _parsePrimary() {
    _skipWs();
    if (_pos >= _s.length) throw const FormatException('unexpected eof');
    if (_s[_pos] == '(') {
      _pos++;
      final val = parseExpression();
      _skipWs();
      if (_pos >= _s.length || _s[_pos] != ')') {
        throw const FormatException('unclosed paren');
      }
      _pos++;
      return val;
    }

    final numMatch = RegExp(r'^(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+\-]?\d+)?')
        .firstMatch(_s.substring(_pos));
    if (numMatch != null) {
      _pos += numMatch.end;
      return double.parse(numMatch.group(0)!);
    }

    final idMatch = RegExp(r'^[a-zA-Z]+').firstMatch(_s.substring(_pos));
    if (idMatch != null) {
      final name = idMatch.group(0)!.toLowerCase();
      _pos += idMatch.end;
      if (name == 'pi') return math.pi;
      if (name == 'e' && (_pos >= _s.length || _s[_pos] != '(')) {
        return math.e;
      }
      if (_pos < _s.length && _s[_pos] == '(') {
        _pos++;
        final arg = parseExpression();
        _skipWs();
        if (_pos >= _s.length || _s[_pos] != ')') {
          throw const FormatException('unclosed func');
        }
        _pos++;
        return switch (name) {
          'sin' => math.sin(arg),
          'cos' => math.cos(arg),
          'tan' => math.tan(arg),
          'ln' => math.log(arg),
          'log' => math.log(arg) / math.ln10,
          'sqrt' => math.sqrt(arg),
          'exp' => math.exp(arg),
          'abs' => arg.abs(),
          _ => throw FormatException('unknown fn $name'),
        };
      }
      if (_env.containsKey(name)) return _env[name]!;
      throw FormatException('unknown id $name');
    }

    throw FormatException('unexpected char ${_s[_pos]}');
  }
}

class ParsedQuantity {
  const ParsedQuantity({required this.value, required this.unit});

  final double value;
  final String unit;
}