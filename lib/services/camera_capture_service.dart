import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../utils/draft_image_exporter.dart';
import '../utils/image_safety.dart';

/// 纸质草稿拍照 / 相册文件选图服务（零额外三方相机插件依赖）。
///
/// - Android 拍照走原生 `com.flashcard.app/camera` + `FileProvider`，拍完即删缓存原图；
/// - 双端（Android / Windows）均支持通过 `FilePicker` 选择已有图片。
class CameraCaptureService {
  CameraCaptureService._();

  static const MethodChannel _channel =
      MethodChannel('com.flashcard.app/camera');

  static bool get supportsCamera => Platform.isAndroid;

  /// Android 调用系统相机拍摄纸质草稿，返回压缩后的 JPEG 字节（取消或拒权返回 null）。
  static Future<Uint8List?> captureFromCamera() async {
    if (!supportsCamera) return null;
    final path = await _channel.invokeMethod<String>('capturePhoto');
    if (path == null || path.trim().isEmpty) return null;
    final file = File(path);
    if (!file.existsSync()) return null;
    try {
      final len = await file.length();
      if (len <= 0 || len > ImageSafety.maxRawImageBytes) {
        throw const FormatException('拍摄图片体积超出安全上限');
      }
      final raw = await file.readAsBytes();
      return await compute(DraftImageExporter.compressImageForIsolate, raw);
    } finally {
      try {
        if (file.existsSync()) await file.delete();
      } catch (_) {}
    }
  }

  /// 从相册或本地文件选择作答图片，返回压缩后的 JPEG 字节（取消返回 null）。
  static Future<Uint8List?> pickFromGalleryOrFiles() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: false,
      withData: false,
    );
    if (res == null || res.files.isEmpty) return null;
    final picked = res.files.single;
    Uint8List? raw;
    if (picked.path != null && picked.path!.isNotEmpty) {
      final f = File(picked.path!);
      if (!f.existsSync()) return null;
      final len = await f.length();
      if (len <= 0 || len > ImageSafety.maxRawImageBytes) {
        throw const FormatException('所选图片体积超出安全上限（最大 10 MB）');
      }
      raw = await f.readAsBytes();
    } else if (picked.bytes != null && picked.bytes!.isNotEmpty) {
      if (picked.bytes!.length > ImageSafety.maxRawImageBytes) {
        throw const FormatException('所选图片体积超出安全上限（最大 10 MB）');
      }
      raw = picked.bytes;
    }
    if (raw == null || raw.isEmpty) return null;
    return await compute(DraftImageExporter.compressImageForIsolate, raw);
  }
}
