import 'package:flutter/material.dart';

/// 判断码元是否属于从右向左书写的强 RTL 文字区块
/// （阿拉伯语、希伯来语、叙利亚语、提格雷/曼代等常见 RTL 文字及阿拉伯语表现形式）。
bool isRtlCodeUnit(int cu) {
  return (cu >= 0x0590 && cu <= 0x05FF) || // Hebrew
      (cu >= 0x0600 && cu <= 0x06FF) || // Arabic
      (cu >= 0x0700 && cu <= 0x074F) || // Syriac
      (cu >= 0x0750 && cu <= 0x077F) || // Arabic Supplement
      (cu >= 0x0780 && cu <= 0x07BF) || // Thaana
      (cu >= 0x07C0 && cu <= 0x07FF) || // N'Ko
      (cu >= 0x0870 && cu <= 0x089F) || // Arabic Extended-B
      (cu >= 0x08A0 && cu <= 0x08FF) || // Arabic Extended-A
      (cu >= 0xFB50 && cu <= 0xFDFF) || // Arabic Presentation Forms-A
      (cu >= 0xFE70 && cu <= 0xFEFE); // Arabic Presentation Forms-B (排除 U+FEFF BOM)
}

/// 判断码元是否属于强从左向右文字区块（拉丁、希腊、西里尔、中日韩文字）。
bool isStrongLtrCodeUnit(int cu) {
  return (cu >= 0x0041 && cu <= 0x005A) || // A-Z
      (cu >= 0x0061 && cu <= 0x007A) || // a-z
      (cu >= 0x00C0 && cu <= 0x024F) || // Latin Extended
      (cu >= 0x0370 && cu <= 0x03FF) || // Greek
      (cu >= 0x0400 && cu <= 0x04FF) || // Cyrillic
      (cu >= 0x3040 && cu <= 0x30FF) || // Hiragana & Katakana
      (cu >= 0x3400 && cu <= 0x4DBF) || // CJK Extension A
      (cu >= 0x4E00 && cu <= 0x9FFF) || // CJK Unified Ideographs
      (cu >= 0xAC00 && cu <= 0xD7AF); // Hangul
}

final RegExp _noiseTokens = RegExp(
  r'\{\{img:\d+\}\}|\{\{c\d+::|\}\}|\\[a-zA-Z]+',
);

/// 自动识别文本排版方向（RTL / LTR）。
///
/// 规则兼顾混合场景：
/// - 阿拉伯语含数字/时间/括号（如 `6. ستقلع الرحلة الأخيرة في (ساعة) 21:00`）→ RTL
/// - 阿拉伯语夹杂少量英文缩写（如 `ما هو API في البرمجة؟`）→ RTL
/// - 中文题干询问阿拉伯语单词（如 `阿拉伯语「مرحبا」是什么意思？`）→ LTR
/// - 纯中文 / 英文 / 数学公式 → LTR
TextDirection detectTextDirection(String text) {
  if (text.isEmpty) return TextDirection.ltr;
  final cleaned = text.replaceAll(_noiseTokens, '');
  var rtlCount = 0;
  var ltrCount = 0;
  TextDirection? firstStrong;

  for (var i = 0; i < cleaned.length; i++) {
    final cu = cleaned.codeUnitAt(i);
    if (isRtlCodeUnit(cu)) {
      rtlCount++;
      firstStrong ??= TextDirection.rtl;
    } else if (isStrongLtrCodeUnit(cu)) {
      ltrCount++;
      firstStrong ??= TextDirection.ltr;
    }
  }

  if (rtlCount == 0) return TextDirection.ltr;
  if (rtlCount >= ltrCount) return TextDirection.rtl;
  if (firstStrong == TextDirection.rtl &&
      rtlCount >= 3 &&
      ltrCount < rtlCount * 2) {
    return TextDirection.rtl;
  }
  return TextDirection.ltr;
}

/// 快速判断文本是否包含任何 RTL 字符（供输入/排版路径做低开销短路）。
bool containsRtlText(String text) {
  for (var i = 0; i < text.length; i++) {
    if (isRtlCodeUnit(text.codeUnitAt(i))) return true;
  }
  return false;
}
