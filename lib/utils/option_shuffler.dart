import 'dart:math';

import '../models/question.dart';
import 'answer_normalizer.dart';

/// 单道选择题的选项置换映射（展示下标 ↔ 原始下标）。
///
/// 约定：数据库与会话记录永远只保存**原始规范字母**（canonical），
/// UI 层仅在显示与点击时经此映射转换，确保统计、错题本、本地/AI 解析
/// 与断点续刷永不错位。
class OptionShuffleMap {
  OptionShuffleMap({required List<int> displayToOriginal})
      : displayToOriginal = List<int>.unmodifiable(displayToOriginal),
        originalToDisplay = List<int>.unmodifiable(
          _buildInverse(displayToOriginal),
        );

  /// `displayToOriginal[displayIdx] == originalIdx`
  final List<int> displayToOriginal;

  /// `originalToDisplay[originalIdx] == displayIdx`
  final List<int> originalToDisplay;

  static List<int> _buildInverse(List<int> d2o) {
    final len = d2o.length;
    final inv = List<int>.filled(len, -1);
    for (var d = 0; d < len; d++) {
      final orig = d2o[d];
      if (orig < 0 || orig >= len || inv[orig] != -1) {
        throw ArgumentError.value(d2o, 'displayToOriginal', '必须为 0..${len - 1} 的有效置换');
      }
      inv[orig] = d;
    }
    return inv;
  }

  /// 是否实际发生了位置变化。
  bool get isShuffled {
    for (var i = 0; i < displayToOriginal.length; i++) {
      if (displayToOriginal[i] != i) return true;
    }
    return false;
  }

  /// 将原始选项列表重排为展示顺序。
  List<String> applyOptions(List<String> originalOptions) {
    if (originalOptions.length != displayToOriginal.length) {
      return originalOptions;
    }
    return [
      for (final origIdx in displayToOriginal) originalOptions[origIdx],
    ];
  }

  /// 展示字母（如用户点击的 `'A'` 或 `'A,C'`）→ 原始规范字母。
  String displayAnswerToOriginal(String displayAnswer, {required bool isMulti}) {
    final norm = normalizeChoiceAnswer(displayAnswer).toUpperCase().trim();
    if (norm.isEmpty) return displayAnswer;
    if (!isMulti) {
      if (norm.length == 1) {
        final idx = norm.codeUnitAt(0) - 65;
        if (idx >= 0 && idx < displayToOriginal.length) {
          return String.fromCharCode(65 + displayToOriginal[idx]);
        }
      }
      return displayAnswer;
    }
    final mapped = <int>[];
    final passthrough = <String>[];
    for (final part in norm.split(RegExp(r'[,，、;；\s/]+'))) {
      final token = part.trim();
      if (token.isEmpty) continue;
      if (token.length == 1) {
        final idx = token.codeUnitAt(0) - 65;
        if (idx >= 0 && idx < displayToOriginal.length) {
          mapped.add(displayToOriginal[idx]);
          continue;
        }
      }
      passthrough.add(token);
    }
    if (mapped.isEmpty) return displayAnswer;
    mapped.sort();
    return [
      ...mapped.map((i) => String.fromCharCode(65 + i)),
      ...passthrough,
    ].join(',');
  }

  /// 原始规范字母 → 展示字母（如正确答案/历史作答回显）。
  String originalAnswerToDisplay(String originalAnswer, {required bool isMulti}) {
    final norm = normalizeChoiceAnswer(originalAnswer).toUpperCase().trim();
    if (norm.isEmpty) return originalAnswer;
    if (!isMulti) {
      if (norm.length == 1) {
        final idx = norm.codeUnitAt(0) - 65;
        if (idx >= 0 && idx < originalToDisplay.length) {
          return String.fromCharCode(65 + originalToDisplay[idx]);
        }
      }
      return originalAnswer;
    }
    final mapped = <int>[];
    final passthrough = <String>[];
    for (final part in norm.split(RegExp(r'[,，、;；\s/]+'))) {
      final token = part.trim();
      if (token.isEmpty) continue;
      if (token.length == 1) {
        final idx = token.codeUnitAt(0) - 65;
        if (idx >= 0 && idx < originalToDisplay.length) {
          mapped.add(originalToDisplay[idx]);
          continue;
        }
      }
      passthrough.add(token);
    }
    if (mapped.isEmpty) return originalAnswer;
    mapped.sort();
    return [
      ...mapped.map((i) => String.fromCharCode(65 + i)),
      ...passthrough,
    ].join(',');
  }

  /// 根据原始字母取出选项正文。
  String? optionTextForOriginalLetter(
      List<String> originalOptions, String letter) {
    final norm = normalizeChoiceAnswer(letter).toUpperCase().trim();
    if (norm.length != 1) return null;
    final idx = norm.codeUnitAt(0) - 65;
    if (idx < 0 || idx >= originalOptions.length) return null;
    return originalOptions[idx].trim();
  }

  /// 生成给本地/AI 解析卡片使用的紧凑映射提示，例如：
  /// `现A=原B · 现B=原D · 现C=原A · 现D=原C`
  String mappingHint() {
    if (!isShuffled) return '';
    return [
      for (var d = 0; d < displayToOriginal.length; d++)
        '现${String.fromCharCode(65 + d)}=原${String.fromCharCode(65 + displayToOriginal[d])}',
    ].join(' · ');
  }
}

/// 选项乱序生成器（纯函数、确定性、安全避开互引与尾项「以上都对」）。
class OptionShuffler {
  const OptionShuffler._();

  static final RegExp _crossRefPattern = RegExp(
    r'(?:^|[^A-Za-z])(?:[A-H]\s*[、和与及/]\s*[A-H]|选\s*[A-H]|同\s*[A-H]|除\s*[A-H]\s*外|仅\s*[A-H])',
    caseSensitive: false,
  );

  static final RegExp _pinnedTailPattern = RegExp(
    r'以上[都均皆全]|上述[都均皆全]|均正确|均不正确|全对|全错|都不对|均不对|all\s+of\s+the\s+above|none\s+of\s+the\s+above',
    caseSensitive: false,
  );

  static OptionShuffleMap identity(int length) => OptionShuffleMap(
        displayToOriginal: [for (var i = 0; i < length; i++) i],
      );

  /// 仅对可安全乱序的单选/多选题启用：排除互引选项（如「A和B都对」「除C外」）。
  static bool shouldSkipShuffle(Question q) {
    if (q.questionType != 'single_choice' && q.questionType != 'multi_choice') {
      return true;
    }
    if (q.options.length < 2 || q.options.length > 26) {
      return true;
    }
    for (final opt in q.options) {
      if (_crossRefPattern.hasMatch(opt)) return true;
    }
    return false;
  }

  /// 「以上都对 / 以上皆错 / all of the above」等汇总尾项固定留在最后一位。
  static bool isPinnedTailOption(String text) =>
      _pinnedTailPattern.hasMatch(text);

  /// 基于会话种子与题目 ID 确定性生成置换映射。
  static OptionShuffleMap buildForQuestion(Question q, {required int seed}) {
    final len = q.options.length;
    if (shouldSkipShuffle(q)) return identity(len);

    final pinTail = isPinnedTailOption(q.options.last);
    final shuffleLen = pinTail ? len - 1 : len;
    if (shuffleLen < 2) return identity(len);

    final qMix = (q.id ?? q.title.hashCode) & 0x7FFFFFFF;
    // xorshift32（纯 32 位位运算，VM / JS 行为完全一致）
    var x = ((seed & 0x7FFFFFFF) ^ ((qMix << 13) & 0x7FFFFFFF) ^ (qMix >> 5)) &
        0x7FFFFFFF;
    if (x == 0) x = 1;
    x ^= (x << 13) & 0x7FFFFFFF;
    x ^= x >> 17;
    x ^= (x << 5) & 0x7FFFFFFF;
    final rng = Random(x == 0 ? 1 : x);

    final perm = [for (var i = 0; i < len; i++) i];
    for (var i = shuffleLen - 1; i > 0; i--) {
      final j = rng.nextInt(i + 1);
      final tmp = perm[i];
      perm[i] = perm[j];
      perm[j] = tmp;
    }

    // 保证开启乱序后（可洗牌项 >= 2）确实产生可见变化
    var isIdent = true;
    for (var i = 0; i < shuffleLen; i++) {
      if (perm[i] != i) {
        isIdent = false;
        break;
      }
    }
    if (isIdent) {
      final j = 1 + rng.nextInt(shuffleLen - 1);
      final tmp = perm[0];
      perm[0] = perm[j];
      perm[j] = tmp;
    }

    return OptionShuffleMap(displayToOriginal: perm);
  }
}
