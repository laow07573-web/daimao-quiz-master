/// 数学 PDF / DOCX 私用区（PUA `U+F000–U+F0FF`）乱码符号归一化器。
///
/// 国内高校高数 / 线代 / 概率论 PDF（尤其是 MathType / Word 公式编辑器导出件）
/// 会把希腊字母、矩阵括号碎片与关系符映射到 Windows `Symbol` / `MT Extra` 的私用区
/// `U+F020–U+F0FF`（如 ``→`λ`、``→`α`、``→`∈`、``→`×`、``→`≠`、``→`∴`、``→`∵`、
/// ``→`⇒`、``→`⇔`），直接抽取文字就会变成方块豆腐块 `□`。
library;

class MathPuaReport {
  const MathPuaReport({
    required this.puaCount,
    required this.matrixPieceCount,
    required this.hasHeavyMathLayout,
  });

  final int puaCount;
  final int matrixPieceCount;
  final bool hasHeavyMathLayout;
}

/// 文档数学符号与图文混排质量报告（供 PDF / DOCX 导入预警与引导切换解析模式）。
class DocumentMathQualityReport {
  const DocumentMathQualityReport({
    required this.puaCount,
    required this.matrixPieceCount,
    required this.tofuCount,
    required this.brokenFormulaCount,
    required this.inlineGraphicLines,
    required this.unsupportedMediaCount,
    required this.hasWarning,
    this.warningReason,
  });

  final int puaCount;
  final int matrixPieceCount;
  final int tofuCount;
  final int brokenFormulaCount;
  final int inlineGraphicLines;
  final int unsupportedMediaCount;
  final bool hasWarning;
  final String? warningReason;
}

class MathSymbolNormalizer {
  const MathSymbolNormalizer._();

  // 检测文字层丢变量字母导致的残缺等式/选项，例如：
  // `1 = 2 = 3`、`1＝ 2＝ 3`、`| 1| = | 2|`、`0 = A + B`（缺 R/Z/φ/I 等物理变量）
  static final RegExp _brokenChainEqPattern = RegExp(
    r'(?:^|[\s.．、\)）｜|︱])([0-3])\s*[=＝]\s*([0-3])\s*[=＝]\s*([0-3])(?=$|[\s\u25A0\u25A1\u25AF\u2612\uFFFD,;；。｜|︱A-Da-d])',
  );
  static final RegExp _brokenAbsEqPattern = RegExp(
    r'[|｜︱]\s*\d\s*[|｜︱]\s*[=＝]\s*[|｜︱]\s*\d\s*[|｜︱]',
  );
  static final RegExp _brokenZeroSumPattern = RegExp(
    r'(?:^|[\s.．、\)）])0\s*[=＝]\s*[A-Z]\s*\+\s*[A-Z](?:\s*\+\s*[A-Z])?(?=$|[\s,;；。])',
  );
  static final RegExp _emptyOptionsPattern = RegExp(
    r'(?:^|[\s\n])A\s*[\.、．][\s\n]+B\s*[\.、．][\s\n]+C\s*[\.、．]',
  );
  static final RegExp _tofuRunPattern = RegExp(r'\u25A1{2,}');

  /// 快速检测字符串是否含 Windows Symbol / MT Extra 私用区字符（`U+E000–U+F8FF`）
  /// 或 Unicode 数学字母数字符号（`U+1D400–U+1D7FF`，如 LaTeX/Word 导出的 `𝑥`、`𝑦`、`𝛼`）。
  static bool containsPua(String s) {
    for (var i = 0; i < s.length; i++) {
      final cu = s.codeUnitAt(i);
      if (cu >= 0xE000 && cu <= 0xF8FF) return true;
      // UTF-16 代理对 U+1D400..U+1D7FF：高代理 0xD835，低代理 0xDC00..0xDFFF
      if (cu == 0xD835 && i + 1 < s.length) {
        final lo = s.codeUnitAt(i + 1);
        if (lo >= 0xDC00 && lo <= 0xDFFF) return true;
      }
    }
    return false;
  }

  /// 统计文本中 PUA 乱码与矩阵括号碎片密度，用于判断是否为高数/线代重公式文档。
  static MathPuaReport analyzePua(String raw) {
    var puaCount = 0;
    var matrixPieceCount = 0;
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      if (cu >= 0xF000 && cu <= 0xF0FF) {
        puaCount++;
        if (_isBracketPiece(cu)) {
          matrixPieceCount++;
        }
      }
    }
    final heavy = puaCount >= 12 || matrixPieceCount >= 6;
    return MathPuaReport(
      puaCount: puaCount,
      matrixPieceCount: matrixPieceCount,
      hasHeavyMathLayout: heavy,
    );
  }

  /// 综合评估文档数学排版质量（PUA 乱码、豆腐块缺字、丢字母残缺等式、
  /// 行内公式图片/矢量墨迹、DOCX 跳过的不支持 WMF/EMF 媒体）。
  static DocumentMathQualityReport analyzeDocumentQuality(
    String raw, {
    int inlineGraphicLines = 0,
    int unsupportedMediaCount = 0,
    bool isPdf = true,
  }) {
    var puaCount = 0;
    var matrixPieceCount = 0;
    var tofuCount = 0;
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      if (cu >= 0xF000 && cu <= 0xF0FF) {
        puaCount++;
        if (_isBracketPiece(cu)) {
          matrixPieceCount++;
        } else if (cu != 0xF04C &&
            cu != 0xF051 &&
            !_puaMap.containsKey(cu)) {
          tofuCount++;
        }
      } else if (cu == 0xFFFD || cu == 0x25AF || cu == 0x2612) {
        tofuCount++;
      } else if (cu >= 0xE000 && cu <= 0xF8FF) {
        tofuCount++;
      }
    }
    // 仅统计连续 2 个以上的 □ 豆腐块，避免误伤单个填空框/项目符号 □/■
    for (final m in _tofuRunPattern.allMatches(raw)) {
      tofuCount += m.end - m.start;
    }

    var brokenFormulaCount = 0;
    // 无 split 分配的逐行扫描
    var lineStart = 0;
    while (lineStart <= raw.length) {
      final nl = raw.indexOf('\n', lineStart);
      final lineEnd = nl < 0 ? raw.length : nl;
      final t = raw.substring(lineStart, lineEnd).trim();
      if (t.isNotEmpty) {
        for (final m in _brokenChainEqPattern.allMatches(t)) {
          // 排除 0=0=0 / 1=1=1 等合法连等
          if (!(m.group(1) == m.group(2) && m.group(2) == m.group(3))) {
            brokenFormulaCount++;
          }
        }
        brokenFormulaCount += _brokenAbsEqPattern.allMatches(t).length;
        brokenFormulaCount += _brokenZeroSumPattern.allMatches(t).length;
      }
      if (nl < 0) break;
      lineStart = nl + 1;
    }
    // 支持跨行与同行空选项检测（A.\nB.\nC.）
    brokenFormulaCount += _emptyOptionsPattern.allMatches(raw).length;

    final reasons = <String>[];
    if (puaCount >= 12 || matrixPieceCount >= 6) {
      reasons.add('旧公式字体符号（$puaCount 处）');
    }
    if (tofuCount >= 6) {
      reasons.add('豆腐块缺字乱码（$tofuCount 处）');
    }
    if (brokenFormulaCount >= 3) {
      reasons.add('疑似丢字母残缺等式/空选项（$brokenFormulaCount 处）');
    }
    if (inlineGraphicLines >= 8) {
      reasons.add('行内公式图形/符号缺失（$inlineGraphicLines 行）');
    }
    if (unsupportedMediaCount > 0) {
      reasons.add('跳过不支持的旧式 WMF/EMF 公式图（$unsupportedMediaCount 张）');
    }

    final hasWarning = reasons.isNotEmpty;
    final advice = isPdf
        ? '建议切换「整页视觉」或「在线 OCR」重新导入'
        : '建议切换「在线 OCR」或另存为 PDF 后使用「整页视觉」重新导入';
    final warningReason =
        hasWarning ? '检测到${reasons.join('、')}，$advice' : null;

    return DocumentMathQualityReport(
      puaCount: puaCount,
      matrixPieceCount: matrixPieceCount,
      tofuCount: tofuCount,
      brokenFormulaCount: brokenFormulaCount,
      inlineGraphicLines: inlineGraphicLines,
      unsupportedMediaCount: unsupportedMediaCount,
      hasWarning: hasWarning,
      warningReason: warningReason,
    );
  }

  static bool _isBracketPiece(int cu) =>
      (cu >= 0xF0E6 && cu <= 0xF0FE && cu != 0xF0F1 && cu != 0xF0F2);

  /// 归一化 Windows Symbol / MT Extra / 残余私用区字符与 Unicode 数学字母数字符号
  /// 为标准 Unicode / ASCII 数学符号。无异常码位时直接返回原字符串（零分配快路径）。
  static String normalize(String input) {
    if (!containsPua(input)) return input;

    final out = StringBuffer();
    final len = input.length;

    for (var i = 0; i < len; i++) {
      final cu = input.codeUnitAt(i);

      // Unicode Mathematical Alphanumeric Symbols (U+1D400..U+1D7FF, surrogate pair 0xD835 + 0xDC00..0xDFFF)
      if (cu == 0xD835 && i + 1 < len) {
        final lo = input.codeUnitAt(i + 1);
        if (lo >= 0xDC00 && lo <= 0xDFFF) {
          final cp = 0x10000 + ((cu - 0xD800) << 10) + (lo - 0xDC00);
          final ascii = _mapMathAlphanumeric(cp);
          if (ascii != null) {
            out.write(ascii);
          } else {
            out.writeCharCode(cu);
            out.writeCharCode(lo);
          }
          i++;
          continue;
        }
      }

      if (cu >= 0xE000 && cu <= 0xF8FF && (cu < 0xF000 || cu > 0xF0FF)) {
        // WPS/Founder/Apple Symbol 等其余 PUA 豆腐块安全清理
        out.write(' ');
        continue;
      }

      if (cu < 0xF000 || cu > 0xF0FF) {
        out.writeCharCode(cu);
        continue;
      }

      // 常见上下文歧义字符处理：
      // 1) 0xF04C：Symbol 中为 Λ，MT Extra 中为 ⋯（\cdots）
      if (cu == 0xF04C) {
        out.write(_resolve0xF04C(input, i));
        continue;
      }
      // 2) 0xF051：Symbol 中为 Θ，MT Extra/WPS 中常用作 ∵（because）
      if (cu == 0xF051) {
        out.write(_resolve0xF051(input, i));
        continue;
      }

      // 矩阵/大括号垂直拼接碎片：用单个空格占位避免连字，绝不保留 tofu 方块
      if (_isBracketPiece(cu)) {
        out.write(' ');
        continue;
      }

      final mapped = _puaMap[cu];
      if (mapped != null) {
        out.write(mapped);
      } else {
        // 未收录的 U+F000..U+F0FF 字符直接清理，杜绝方块 □ 泄露
        out.write(' ');
      }
    }

    return out
        .toString()
        .replaceAll(RegExp(r'[ \t]{2,}'), ' ');
  }

  /// 将 Unicode 数学字母数字符号（`U+1D400–U+1D7FF`）折叠为 MiSans 原生支持的 ASCII/希腊字符。
  static String? _mapMathAlphanumeric(int cp) {
    // 粗/斜/手写/花体/双线/无衬线/等宽 拉丁字母 A-Z (26) / a-z (26)
    const upperA = 0x41;
    const lowerA = 0x61;
    // Bold (1D400..1D433), Italic (1D434..1D467), Bold Italic (1D468..1D49B),
    // Script (1D49C..1D4CF), Bold Script (1D4D0..1D503), Fraktur (1D504..1D537),
    // Double-struck (1D538..1D56B), Bold Fraktur (1D56C..1D59F),
    // Sans (1D5A0..1D5D3), Sans Bold (1D5D4..1D607), Sans Italic (1D608..1D63B),
    // Sans Bold Italic (1D63C..1D66F), Monospace (1D670..1D6A3)
    if (cp >= 0x1D400 && cp <= 0x1D6A3) {
      final offset = (cp - 0x1D400) % 52;
      return offset < 26
          ? String.fromCharCode(upperA + offset)
          : String.fromCharCode(lowerA + (offset - 26));
    }
    // Dotless i / j
    if (cp == 0x1D6A4) return 'i';
    if (cp == 0x1D6A5) return 'j';
    // Mathematical Greek: Bold / Italic / Bold Italic / Sans Bold / Sans Bold Italic
    // Each block spans 58 code points: 25 upper + nabla + 25 lower + partial + 6 variants
    const greekUpper = 'ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΘΣΤΥΦΧΨΩ';
    const greekLower = 'αβγδεζηθικλμνξοπρςστυφχψω';
    const greekVariants = 'ϵϑϰϕϱϖ';
    if (cp >= 0x1D6A8 && cp <= 0x1D7C9) {
      final idx = (cp - 0x1D6A8) % 58;
      if (idx < 25) return greekUpper[idx];
      if (idx == 25) return '∇';
      if (idx >= 26 && idx < 51) return greekLower[idx - 26];
      if (idx == 51) return '∂';
      final vIdx = idx - 52;
      if (vIdx >= 0 && vIdx < greekVariants.length) {
        final ch = greekVariants[vIdx];
        return ch == 'ϕ' ? 'φ' : ch;
      }
    }
    // Mathematical Digits 0-9: Bold/Double-struck/Sans/Sans Bold/Mono
    if (cp >= 0x1D7CE && cp <= 0x1D7FF) {
      return String.fromCharCode(0x30 + ((cp - 0x1D7CE) % 10));
    }
    return null;
  }

  static String _resolve0xF04C(String s, int i) {
    final prev = i > 0 ? s[i - 1] : '';
    final next = i + 1 < s.length ? s[i + 1] : '';
    final near = (i >= 2 ? s.substring(i - 2, i) : s.substring(0, i)) +
        (i + 3 <= s.length ? s.substring(i + 1, i + 3) : s.substring(i + 1));

    // 若前后为逗号、加号、省略列表模式，更可能是 ⋯（\cdots）
    if (prev == ',' ||
        next == ',' ||
        prev == '+' ||
        next == '+' ||
        near.contains('1,') ||
        near.contains(',1') ||
        near.contains('+ ')) {
      return '⋯';
    }
    return 'Λ';
  }

  static String _resolve0xF051(String s, int i) {
    // 跳过前置空白后，在行首或紧跟句读标点（含逗号）时按「∵」解释，其余场景（如 sin Θ）保留「Θ」
    var j = i - 1;
    while (j >= 0 && (s[j] == ' ' || s[j] == '\t')) {
      j--;
    }
    final prev = j >= 0 ? s[j] : '\n';
    if (prev == '\n' ||
        prev == '\r' ||
        prev == '。' ||
        prev == '；' ||
        prev == ';' ||
        prev == '：' ||
        prev == ':' ||
        prev == ',' ||
        prev == '，') {
      return '∵';
    }
    return 'Θ';
  }

  /// Windows Symbol / MT Extra 私用区标准映射表
  static const Map<int, String> _puaMap = {
    // 运算符 / 标点
    0xF020: ' ',
    0xF021: '!',
    0xF022: '∀',
    0xF023: '#',
    0xF024: '∃',
    0xF025: '%',
    0xF026: '&',
    0xF027: '∋',
    0xF028: '(',
    0xF029: ')',
    0xF02A: '*',
    0xF02B: '+',
    0xF02C: ',',
    0xF02D: '−',
    0xF02E: '.',
    0xF02F: '/',
    0xF030: '0',
    0xF031: '1',
    0xF032: '2',
    0xF033: '3',
    0xF034: '4',
    0xF035: '5',
    0xF036: '6',
    0xF037: '7',
    0xF038: '8',
    0xF039: '9',
    0xF03A: ':',
    0xF03B: ';',
    0xF03C: '<',
    0xF03D: '=',
    0xF03E: '>',
    0xF03F: '?',
    0xF040: '≅',

    // 大写希腊字母与 MT Extra 省略号
    0xF041: 'Α',
    0xF042: 'Β',
    0xF043: 'Χ',
    0xF044: 'Δ',
    0xF045: 'Ε',
    0xF046: 'Φ',
    0xF047: 'Γ',
    0xF048: 'Η',
    0xF049: 'Ι',
    0xF04A: 'ϑ',
    0xF04B: 'Κ',
    // 0xF04C 由上下文处理（Λ / ⋯）
    0xF04D: '⋮',
    0xF04E: 'Ν',
    0xF04F: '⋱',
    0xF050: 'Π',
    // 0xF051 由上下文处理（∵ / Θ）
    0xF052: 'Ρ',
    0xF053: 'Σ',
    0xF054: 'Τ',
    0xF055: 'Υ',
    0xF056: 'ς',
    0xF057: 'Ω',
    0xF058: 'Ξ',
    0xF059: 'Ψ',
    0xF05A: 'Ζ',
    0xF05B: '[',
    0xF05C: '∴',
    0xF05D: ']',
    0xF05E: '⊥',
    0xF05F: '_',
    0xF060: '‾',

    // 小写希腊字母
    0xF061: 'α',
    0xF062: 'β',
    0xF063: 'χ',
    0xF064: 'δ',
    0xF065: 'ε',
    0xF066: 'φ',
    0xF067: 'γ',
    0xF068: 'η',
    0xF069: 'ι',
    0xF06A: 'φ',
    0xF06B: 'κ',
    0xF06C: 'λ',
    0xF06D: 'μ',
    0xF06E: 'ν',
    0xF06F: 'ο',
    0xF070: 'π',
    0xF071: 'θ',
    0xF072: 'ρ',
    0xF073: 'σ',
    0xF074: 'τ',
    0xF075: 'υ',
    0xF076: 'ϖ',
    0xF077: 'ω',
    0xF078: 'ξ',
    0xF079: 'ψ',
    0xF07A: 'ζ',
    0xF07B: '{',
    0xF07C: '|',
    0xF07D: '}',
    0xF07E: '∼',

    // 数学关系 / 集合 / 微积分符号
    0xF0A1: 'ϒ',
    0xF0A2: '′',
    0xF0A3: '≤',
    0xF0A4: '/',
    0xF0A5: '∞',
    0xF0A6: 'ƒ',
    0xF0AB: '↔',
    0xF0AC: '←',
    0xF0AD: '↑',
    0xF0AE: '→',
    0xF0AF: '↓',
    0xF0B0: '°',
    0xF0B1: '±',
    0xF0B2: '″',
    0xF0B3: '≥',
    0xF0B4: '×',
    0xF0B5: '∝',
    0xF0B6: '∂',
    0xF0B7: '·',
    0xF0B8: '÷',
    0xF0B9: '≠',
    0xF0BA: '≡',
    0xF0BB: '≈',
    0xF0BC: '…',
    0xF0BD: '|',
    0xF0BE: '—',
    0xF0C0: 'ℵ',
    0xF0C1: 'ℑ',
    0xF0C2: 'ℜ',
    0xF0C3: '℘',
    0xF0C4: '⊗',
    0xF0C5: '⊕',
    0xF0C6: '∅',
    0xF0C7: '∩',
    0xF0C8: '∪',
    0xF0C9: '⊃',
    0xF0CA: '⊇',
    0xF0CB: '⊄',
    0xF0CC: '⊂',
    0xF0CD: '⊆',
    0xF0CE: '∈',
    0xF0CF: '∉',
    0xF0D0: '∠',
    0xF0D1: '∇',
    0xF0D5: '∏',
    0xF0D6: '√',
    0xF0D7: '·',
    0xF0D8: '¬',
    0xF0D9: '∧',
    0xF0DA: '∨',
    0xF0DB: '⇔',
    0xF0DC: '⇐',
    0xF0DD: '⇑',
    0xF0DE: '⇒',
    0xF0DF: '⇓',
    0xF0E0: '◊',
    0xF0E1: '⟨',
    0xF0E5: '∑',
    0xF0F1: '⟩',
    0xF0F2: '∫',
  };
}
