import 'dart:typed_data';

import 'package:image/image.dart' as img;

class ImageInspection {
  final String mime;
  final int width;
  final int height;

  const ImageInspection({
    required this.mime,
    required this.width,
    required this.height,
  });
}

/// 图片安全校验（魔数 + 大小 + 仅解析文件头的像素尺寸上限校验，防超大分辨率像素炸弹 OOM）。
class ImageSafety {
  ImageSafety._();

  static const int maxRawImageBytes = 10 * 1024 * 1024;
  static const int maxDecodedEdge = 8192;
  static const int maxDecodedPixels = 25 * 1000 * 1000;
  static const int maxFrames = 120;

  static ImageInspection? inspect(
    Uint8List bytes, {
    int maxBytes = maxRawImageBytes,
  }) {
    if (bytes.isEmpty || bytes.length > maxBytes) return null;
    final mime = detectMime(bytes);
    if (mime == null) return null;

    try {
      final decoder = img.findDecoderForData(bytes);
      final info = decoder?.startDecode(bytes);
      if (info == null) return null;
      if (info.width <= 0 ||
          info.height <= 0 ||
          info.width > maxDecodedEdge ||
          info.height > maxDecodedEdge) {
        return null;
      }
      final frames = info.numFrames > 0 ? info.numFrames : 1;
      if (frames > maxFrames) return null;
      final pixels = info.width * info.height;
      if (pixels <= 0 || pixels > maxDecodedPixels) return null;
      final totalPixels = pixels * frames;
      if (totalPixels <= 0 || totalPixels > maxDecodedPixels) return null;
      return ImageInspection(mime: mime, width: info.width, height: info.height);
    } catch (_) {
      return null;
    }
  }

  static String? detectMime(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38 &&
        (bytes[4] == 0x37 || bytes[4] == 0x39) &&
        bytes[5] == 0x61) {
      return 'image/gif';
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return 'image/bmp';
    }
    return null;
  }
}
