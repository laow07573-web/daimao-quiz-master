/// Word 原生公式（OMML `<m:oMath>`）→ 可读 LaTeX / Unicode 文本转换器。
///
/// 仅在包含结构化公式命令（分式、根号、上下标、矩阵、修饰符等）时包裹 `$...$`
/// 交给 `MathTextRenderer` 渲染；纯文本或简单表达式（如 `x+1`）保持原样输出，
/// 避免给普通文本添多余的定界符。
library;

import 'package:xml/xml.dart';

class OmmlConverter {
  const OmmlConverter._();

  static const int _maxDepth = 48;

  static final RegExp _structuredLatexPattern = RegExp(
    r'\\(?:frac|sqrt|begin|bar|vec|hat|dot|ddot|overline|widetilde)|[\^_]',
  );

  /// 将 `<m:oMath>`（或其子元素）转换为可读字符串或行内 `$...$` LaTeX。
  static String convertOmmlElement(XmlElement oMath) {
    final raw = _convertChildren(oMath, 0).trim();
    if (raw.isEmpty) return '';
    // 行内公式不得含真实换行（否则 MathTextRenderer 单 `$` 解析会中止）
    final collapsed = raw
        .replaceAll(RegExp(r'[\r\n]+'), ' ')
        .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
        .trim();
    if (collapsed.isEmpty) return '';
    if (_structuredLatexPattern.hasMatch(collapsed)) {
      return '\$$collapsed\$';
    }
    return collapsed.replaceAll(r'\$', r'$');
  }

  static String _convertChildren(XmlNode node, int depth) {
    if (depth > _maxDepth) return '';
    final buf = StringBuffer();
    for (final child in node.children.whereType<XmlElement>()) {
      buf.write(_convertNode(child, depth + 1));
    }
    return buf.toString();
  }

  static String _convertNode(XmlElement el, int depth) {
    if (depth > _maxDepth) return '';
    final local = el.name.local;
    switch (local) {
      case 't':
        return el.innerText.replaceAll(r'$', r'\$');
      case 'r':
        return _convertRun(el);
      case 'f':
        return _convertFraction(el, depth);
      case 'rad':
        return _convertRadical(el, depth);
      case 'sSup':
        return _convertSubSup(el, depth, hasSub: false, hasSup: true);
      case 'sSub':
        return _convertSubSup(el, depth, hasSub: true, hasSup: false);
      case 'sSubSup':
        return _convertSubSup(el, depth, hasSub: true, hasSup: true);
      case 'sPre':
        return _convertPreSubSup(el, depth);
      case 'nary':
        return _convertNary(el, depth);
      case 'd':
        return _convertDelimiter(el, depth);
      case 'm':
        return _convertMatrix(el, depth);
      case 'func':
        return _convertFunc(el, depth);
      case 'limLow':
        return _convertLim(el, depth, isLow: true);
      case 'limUpp':
        return _convertLim(el, depth, isLow: false);
      case 'bar':
        return _convertBar(el, depth);
      case 'acc':
        return _convertAcc(el, depth);
      case 'eqArr':
        return _convertEqArr(el, depth);
      case 'oMath':
      case 'oMathPara':
      case 'e':
      case 'num':
      case 'den':
      case 'sub':
      case 'sup':
      case 'deg':
      case 'lim':
      case 'fName':
      case 'box':
      case 'borderBox':
      case 'groupChr':
      case 'phant':
        return _convertChildren(el, depth);
      default:
        // 跳过格式属性节点（如 fPr/radPr/rPr/ctrlPr 等）与修订删除
        if (local.endsWith('Pr') || local == 'del') return '';
        return _convertChildren(el, depth);
    }
  }

  static String _convertRun(XmlElement r) {
    final buf = StringBuffer();
    for (final child in r.children.whereType<XmlElement>()) {
      if (child.name.local == 't') {
        buf.write(child.innerText.replaceAll(r'$', r'\$'));
      } else if (child.name.local == 'br') {
        buf.write(' ');
      } else if (child.name.local == 'tab') {
        buf.write(' ');
      }
    }
    return buf.toString();
  }

  static String _convertFraction(XmlElement el, int depth) {
    final numEl = _firstChild(el, 'num');
    final denEl = _firstChild(el, 'den');
    final numText = numEl == null ? '' : _convertChildren(numEl, depth).trim();
    final denText = denEl == null ? '' : _convertChildren(denEl, depth).trim();
    return '\\frac{$numText}{$denText}';
  }

  static String _convertRadical(XmlElement el, int depth) {
    final degEl = _firstChild(el, 'deg');
    final eEl = _firstChild(el, 'e');
    final radPr = _firstChild(el, 'radPr');
    final degHide = _boolAttrVal(_firstChild(radPr, 'degHide'));
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    final degText =
        (degEl == null || degHide) ? '' : _convertChildren(degEl, depth).trim();
    if (degText.isNotEmpty) {
      return '\\sqrt[$degText]{$body}';
    }
    return '\\sqrt{$body}';
  }

  static String _convertSubSup(
    XmlElement el,
    int depth, {
    required bool hasSub,
    required bool hasSup,
  }) {
    final eEl = _firstChild(el, 'e');
    final base = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    final out = StringBuffer(_wrapAtomIfNeeded(base));
    if (hasSub) {
      final subEl = _firstChild(el, 'sub');
      final subText =
          subEl == null ? '' : _convertChildren(subEl, depth).trim();
      if (subText.isNotEmpty) {
        out.write('_${_wrapScriptArg(subText)}');
      }
    }
    if (hasSup) {
      final supEl = _firstChild(el, 'sup');
      final supText =
          supEl == null ? '' : _convertChildren(supEl, depth).trim();
      if (supText.isNotEmpty) {
        out.write('^${_wrapScriptArg(supText)}');
      }
    }
    return out.toString();
  }

  static String _convertPreSubSup(XmlElement el, int depth) {
    final subEl = _firstChild(el, 'sub');
    final supEl = _firstChild(el, 'sup');
    final eEl = _firstChild(el, 'e');
    final subText = subEl == null ? '' : _convertChildren(subEl, depth).trim();
    final supText = supEl == null ? '' : _convertChildren(supEl, depth).trim();
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    final prefix = StringBuffer('{}');
    if (subText.isNotEmpty) prefix.write('_${_wrapScriptArg(subText)}');
    if (supText.isNotEmpty) prefix.write('^${_wrapScriptArg(supText)}');
    return '$prefix$body';
  }

  static String _convertNary(XmlElement el, int depth) {
    final pr = _firstChild(el, 'naryPr');
    final chrVal = _valAttr(_firstChild(pr, 'chr'));
    // OOXML 规范：m:nary 未显式指定 m:chr 时缺省为积分号 ∫
    final op = (chrVal == null || chrVal.isEmpty) ? '∫' : chrVal;
    final subHide = _boolAttrVal(_firstChild(pr, 'subHide'));
    final supHide = _boolAttrVal(_firstChild(pr, 'supHide'));

    final subEl = _firstChild(el, 'sub');
    final supEl = _firstChild(el, 'sup');
    final eEl = _firstChild(el, 'e');

    final subText =
        (subEl == null || subHide) ? '' : _convertChildren(subEl, depth).trim();
    final supText =
        (supEl == null || supHide) ? '' : _convertChildren(supEl, depth).trim();
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();

    final out = StringBuffer(op);
    if (subText.isNotEmpty) out.write('_${_wrapScriptArg(subText)}');
    if (supText.isNotEmpty) out.write('^${_wrapScriptArg(supText)}');
    if (body.isNotEmpty) out.write(' $body');
    return out.toString();
  }

  static String _convertDelimiter(XmlElement el, int depth) {
    final pr = _firstChild(el, 'dPr');
    final begChrEl = _firstChild(pr, 'begChr');
    final endChrEl = _firstChild(pr, 'endChr');
    final sepChrEl = _firstChild(pr, 'sepChr');

    final beg = begChrEl == null ? '(' : (_valAttr(begChrEl) ?? '');
    final end = endChrEl == null ? ')' : (_valAttr(endChrEl) ?? '');
    final sep = sepChrEl == null ? ',' : (_valAttr(sepChrEl) ?? ',');

    final eNodes = [
      for (final child in el.children.whereType<XmlElement>())
        if (child.name.local == 'e') child,
    ];

    // Word 常用 `<m:d><m:e><m:m>...</m:m></m:e></m:d>` 表达矩阵/行列式/分段函数，直接按定界符选环境避免双括号
    if (eNodes.length == 1) {
      final innerEls = eNodes.single.children
          .whereType<XmlElement>()
          .where((c) => !c.name.local.endsWith('Pr'))
          .toList();
      if (innerEls.length == 1 && innerEls.single.name.local == 'm') {
        final env = switch ((beg, end)) {
          ('[', ']') => 'bmatrix',
          ('|', '|') => 'vmatrix',
          ('‖', '‖') => 'Vmatrix',
          ('{', '') => 'cases',
          ('{', '}') => 'Bmatrix',
          _ => 'pmatrix',
        };
        return _convertMatrix(innerEls.single, depth, env: env);
      }
      if (beg == '{' && end.isEmpty && innerEls.length == 1 && innerEls.single.name.local == 'eqArr') {
        final rows = _collectEqArrRows(innerEls.single, depth);
        if (rows.isNotEmpty) {
          return '\\begin{cases} ${rows.join(r' \\ ')} \\end{cases}';
        }
      }
    }

    final parts = [for (final e in eNodes) _convertChildren(e, depth).trim()];
    return '$beg${parts.join(sep)}$end';
  }

  static String _convertMatrix(
    XmlElement el,
    int depth, {
    String env = 'pmatrix',
  }) {
    final rows = <String>[];
    for (final child in el.children.whereType<XmlElement>()) {
      if (child.name.local != 'mr') continue;
      final cells = <String>[];
      for (final cell in child.children.whereType<XmlElement>()) {
        if (cell.name.local != 'e') continue;
        cells.add(_convertChildren(cell, depth).trim());
      }
      if (cells.isNotEmpty) {
        rows.add(cells.join(' & '));
      }
    }
    if (rows.isEmpty) return '';
    return '\\begin{$env} ${rows.join(r' \\ ')} \\end{$env}';
  }

  static List<String> _collectEqArrRows(XmlElement el, int depth) {
    final rows = <String>[];
    for (final child in el.children.whereType<XmlElement>()) {
      if (child.name.local != 'e') continue;
      final t = _convertChildren(child, depth).trim();
      if (t.isNotEmpty) rows.add(t);
    }
    return rows;
  }

  static String _convertEqArr(XmlElement el, int depth) =>
      _collectEqArrRows(el, depth).join(' ; ');

  static String _convertFunc(XmlElement el, int depth) {
    final nameEl = _firstChild(el, 'fName');
    final eEl = _firstChild(el, 'e');
    final name = nameEl == null ? '' : _convertChildren(nameEl, depth).trim();
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    if (name.isEmpty) return body;
    if (body.isEmpty) return name;
    return '$name $body';
  }

  static String _convertLim(XmlElement el, int depth, {required bool isLow}) {
    final eEl = _firstChild(el, 'e');
    final limEl = _firstChild(el, 'lim');
    final base = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    final limText = limEl == null ? '' : _convertChildren(limEl, depth).trim();
    if (limText.isEmpty) return base;
    final op = isLow ? '_' : '^';
    return '${_wrapAtomIfNeeded(base)}$op${_wrapScriptArg(limText)}';
  }

  static String _convertBar(XmlElement el, int depth) {
    final eEl = _firstChild(el, 'e');
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    if (body.isEmpty) return '';
    return '\\bar{$body}';
  }

  static String _convertAcc(XmlElement el, int depth) {
    final pr = _firstChild(el, 'accPr');
    final chr = _valAttr(_firstChild(pr, 'chr')) ?? '\u0302';
    final eEl = _firstChild(el, 'e');
    final body = eEl == null ? '' : _convertChildren(eEl, depth).trim();
    if (body.isEmpty) return '';
    return switch (chr) {
      '\u20D7' || '\u20D6' || '\u20E1' || '→' || '⃗' => '\\vec{$body}',
      '\u0304' || '\u0305' || '\u203E' || '¯' || '‾' => '\\bar{$body}',
      '\u0307' || '˙' => '\\dot{$body}',
      '\u0308' || '¨' => '\\ddot{$body}',
      '\u0302' || '^' || 'ˆ' => '\\hat{$body}',
      '\u0303' || '~' || '˜' => '\\widetilde{$body}',
      _ => '\\hat{$body}',
    };
  }

  static bool _isBalancedWrapped(String s, String open, String close) {
    if (s.length < 2 || !s.startsWith(open) || !s.endsWith(close)) return false;
    var depth = 0;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == r'\' && i + 1 < s.length) {
        i++;
        continue;
      }
      if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0 && i < s.length - 1) return false;
      }
    }
    return depth == 0;
  }

  static String _wrapAtomIfNeeded(String s) {
    if (s.isEmpty) return '';
    if (s.runes.length == 1) return s;
    if (RegExp(r'^[A-Za-z0-9\\]+$').hasMatch(s)) return s;
    if (_isBalancedWrapped(s, '{', '}') || _isBalancedWrapped(s, '(', ')')) {
      return s;
    }
    return '{$s}';
  }

  static String _wrapScriptArg(String s) {
    if (s.isEmpty) return '';
    if (s.runes.length == 1) return s;
    if (_isBalancedWrapped(s, '{', '}')) return s;
    return '{$s}';
  }

  static XmlElement? _firstChild(XmlElement? parent, String localName) {
    if (parent == null) return null;
    for (final child in parent.children.whereType<XmlElement>()) {
      if (child.name.local == localName) return child;
    }
    return null;
  }

  static String? _valAttr(XmlElement? el) {
    if (el == null) return null;
    for (final attr in el.attributes) {
      if (attr.name.local == 'val') return attr.value;
    }
    return null;
  }

  /// OOXML `CT_OnOff`：元素存在但省略 `m:val` 属性（如 `<m:degHide/>`）按 `true` 处理。
  static bool _boolAttrVal(XmlElement? el) {
    if (el == null) return false;
    final raw = _valAttr(el);
    if (raw == null) return true;
    final v = raw.trim().toLowerCase();
    return v == '1' || v == 'true' || v == 'on';
  }
}
