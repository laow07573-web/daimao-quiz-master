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

class MathSymbolNormalizer {
  const MathSymbolNormalizer._();

  /// 快速检测字符串是否含 Windows Symbol / MT Extra 私用区字符（`U+F000–U+F0FF`）。
  static bool containsPua(String s) {
    for (var i = 0; i < s.length; i++) {
      final cu = s.codeUnitAt(i);
      if (cu >= 0xF000 && cu <= 0xF0FF) return true;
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

  static bool _isBracketPiece(int cu) =>
      (cu >= 0xF0E6 && cu <= 0xF0FE && cu != 0xF0F1 && cu != 0xF0F2);

  /// 归一化 Windows Symbol / MT Extra 私用区字符为标准 Unicode 数学符号。
  /// 无 PUA 字符时直接返回原字符串（零分配快路径）。
  static String normalize(String input) {
    if (!containsPua(input)) return input;

    final out = StringBuffer();
    final len = input.length;

    for (var i = 0; i < len; i++) {
      final cu = input.codeUnitAt(i);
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
    // 位于行首/句首，或后面紧跟空白、矩阵/等式特征时按「∵」解释
    final prev = i > 0 ? s[i - 1] : '\n';
    final next = i + 1 < s.length ? s[i + 1] : '';
    if (prev == '\n' ||
        prev == '\r' ||
        prev == ' ' ||
        prev == '\t' ||
        prev == '，' ||
        prev == ',' ||
        prev == '。' ||
        next == ' ' ||
        next == 'A' ||
        next == 'B' ||
        next == 'λ' ||
        next == '\uF06C') {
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
    0xF06A: 'ϕ',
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
