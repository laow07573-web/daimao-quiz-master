import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';

/// 端上离线 OCR：把「图片字」页面（扫描件）认成文字层。
///
/// 为什么在 App 里做：真实题库里扫描版 PDF 很常见，字是画在图里的（无文字层），
/// 让用户先转 DOCX 或换视觉模型都太绕——识别就该发生在导入的那一下。
/// Android 走 ML Kit 中文识别（离线、免 Key、免流量）；其他平台暂无同款
/// 能力，返回 null 由调用方走视觉切题/OCR 工具退路（见 parseForPreview）。
///
/// 设计取舍：OCR 只负责「图 → 字」，**切题仍走现有 AI 通道**——这样任何
/// 文本模型（含 deepseek-chat）都能吃扫描件，不必强求视觉模型。
class OcrService {
  OcrService._();

  /// 当前平台是否支持端上 OCR（Android；Web 不适用）
  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  /// 识别一张页图（JPEG/PNG 字节）里的文字；不支持的平台返回 null。
  /// 失败（模型缺失等）同样返回 null——OCR 是尽力而为，不该让导入硬失败。
  ///
  /// 单张用途。**批量请复用 [OcrSession]**，别逐页调用本方法。
  static Future<String?> recognizeImage(Uint8List jpegBytes) async {
    final session = OcrSession();
    try {
      return await session.recognize(jpegBytes);
    } finally {
      await session.dispose();
    }
  }

  /// 多页识别文本 → 一份可直接喂 AI 切题的纯文本（页间空行分隔，
  /// 与 PDF 文字层抽取的 rawText 同构）。空页跳过。
  static String mergePageTexts(List<String> pages) {
    final buf = StringBuffer();
    for (final p in pages) {
      final t = p.trim();
      if (t.isEmpty) continue;
      buf
        ..writeln(t)
        ..writeln();
    }
    return buf.toString();
  }
}

/// 可复用的 OCR 会话：识别器与临时文件只建一次，逐页复用。
///
/// 旧实现每页都 `new TextRecognizer()` 再 `close()`。真机实测 470 页扫描件
/// 触发了 **470 次识别器创建、2820 次模型加载**（≈6 次/页），是「1 秒/页」
/// 的主要开销；复用后这部分只在会话开始付一次。
class OcrSession {
  static int _sessionSeq = 0;

  TextRecognizer? _recognizer;
  Directory? _tmpDir;
  File? _tmp;

  /// 识别一页；不支持的平台或识别异常返回 null（OCR 是尽力而为）。
  Future<String?> recognize(Uint8List jpegBytes) async {
    if (!OcrService.isSupported) return null;
    try {
      final recognizer =
          _recognizer ??= TextRecognizer(script: TextRecognitionScript.chinese);
      final dir = _tmpDir ??= await getTemporaryDirectory();
      // 每个会话独占临时文件：避免多会话并发互相覆写，同时单会话内逐页复用不堆垃圾
      final tmp = _tmp ??=
          File('${dir.path}/maojuan_ocr_${pid}_${_sessionSeq++}.jpg');
      await tmp.writeAsBytes(jpegBytes, flush: true);
      final recognized =
          await recognizer.processImage(InputImage.fromFilePath(tmp.path));
      return recognized.text;
    } catch (_) {
      return null;
    }
  }

  Future<void> dispose() async {
    try {
      await _recognizer?.close();
    } catch (_) {}
    _recognizer = null;
    try {
      _tmp?.deleteSync();
    } catch (_) {}
    _tmp = null;
  }
}
