import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/ink_annotation.dart';
import 'image_safety.dart';

/// 草稿笔迹导出与作答图片压缩/持久化工具。
///
/// 统一产出适合视觉大模型识图与 Markdown 笔记留档的高对比度 JPEG：
/// - 导出草稿笔迹时强制白底，并将暗色模式下使用的浅色笔迹自动反相为深墨色；
/// - 拍照/选图自动纠正 EXIF 方向并缩放至长边 ≤1280px，控制 Token 与磁盘占用。
class DraftImageExporter {
  DraftImageExporter._();

  /// 将手写批注笔迹渲染为白底高对比度 JPEG 字节。
  static Future<Uint8List> renderStrokesToJpeg(
    List<InkStroke> strokes, {
    double logicalWidth = 900,
    double logicalHeight = 1200,
    int quality = 86,
  }) async {
    if (strokes.isEmpty) {
      throw StateError('草稿纸上还没有笔迹');
    }

    // 计算归一化包围盒并适当留白，提高视觉模型 OCR 识别分辨率
    var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0;
    for (final s in strokes) {
      final b = s.bounds();
      if (b.left < minX) minX = b.left;
      if (b.top < minY) minY = b.top;
      if (b.right > maxX) maxX = b.right;
      if (b.bottom > maxY) maxY = b.bottom;
    }
    const pad = 0.04;
    minX = (minX - pad).clamp(0.0, 1.0);
    minY = (minY - pad).clamp(0.0, 1.0);
    maxX = (maxX + pad).clamp(0.0, 1.0);
    maxY = (maxY + pad).clamp(0.0, 1.0);

    final cropW = math.max(0.25, maxX - minX) * logicalWidth;
    final cropH = math.max(0.20, maxY - minY) * logicalHeight;
    final targetScale = (1200.0 / math.max(cropW, cropH)).clamp(1.0, 2.2);
    final outW = math.max(480, (cropW * targetScale).round());
    final outH = math.max(360, (cropH * targetScale).round());
    final sx = outW / cropW;
    final sy = outH / cropH;
    final scale = math.min(sx, sy);
    final drawW = cropW * scale;
    final drawH = cropH * scale;
    final offsetX = (outW - drawW) / 2.0 - minX * logicalWidth * scale;
    final offsetY = (outH - drawH) / 2.0 - minY * logicalHeight * scale;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
      Paint()..color = const Color(0xFFFFFFFF),
    );
    canvas.save();
    canvas.translate(offsetX, offsetY);
    canvas.scale(scale, scale);

    final size = Size(logicalWidth, logicalHeight);
    for (final s in strokes) {
      _paintStrokeForExport(canvas, size, s);
    }
    canvas.restore();

    final picture = recorder.endRecording();
    ui.Image? uiImg;
    try {
      uiImg = await picture.toImage(outW, outH);
      final byteData =
          await uiImg.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        throw StateError('草稿画布编码失败');
      }
      final pngBytes = byteData.buffer.asUint8List();
      final decoded = img.decodePng(pngBytes);
      if (decoded == null) {
        throw const FormatException('草稿画布解码失败');
      }
      return Uint8List.fromList(img.encodeJpg(decoded, quality: quality));
    } finally {
      uiImg?.dispose();
      picture.dispose();
    }
  }

  static void _paintStrokeForExport(Canvas canvas, Size size, InkStroke s) {
    final raw = Color(s.color);
    // 暗色主题下浅色笔迹在白底上几乎不可见，自动转为深炭墨色
    final luminance = raw.computeLuminance();
    final baseColor = luminance > 0.78 ? const Color(0xFF111827) : raw;
    final color = s.penType == PenType.highlighter
        ? baseColor.withAlpha((255 * 0.35).round())
        : baseColor;

    if (s.pointCount == 1) {
      final pt = s.pointAt(0);
      canvas.drawCircle(
        Offset(pt.dx * size.width, pt.dy * size.height),
        math.max(1.2, s.width / 2),
        Paint()
          ..style = PaintingStyle.fill
          ..color = color,
      );
      return;
    }
    if (s.isEmpty) return;

    if (s.widths != null && s.widths!.length == s.pointCount) {
      final ws = s.widths!;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color;
      var prev = Offset(s.pts[0] * size.width, s.pts[1] * size.height);
      for (var i = 1; i < s.pointCount; i++) {
        final cur =
            Offset(s.pts[i * 2] * size.width, s.pts[i * 2 + 1] * size.height);
        paint.strokeWidth = ((ws[i - 1] + ws[i]) / 2).clamp(1.0, 48.0);
        canvas.drawLine(prev, cur, paint);
        prev = cur;
      }
      return;
    }

    final path = Path();
    var prev = s.pointAt(0);
    path.moveTo(prev.dx * size.width, prev.dy * size.height);
    for (var i = 1; i < s.pointCount; i++) {
      final cur = s.pointAt(i);
      final mid = Offset((prev.dx + cur.dx) / 2, (prev.dy + cur.dy) / 2);
      path.quadraticBezierTo(
        prev.dx * size.width,
        prev.dy * size.height,
        mid.dx * size.width,
        mid.dy * size.height,
      );
      prev = cur;
    }
    path.lineTo(prev.dx * size.width, prev.dy * size.height);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = math.max(1.2, s.width)
        ..color = color,
    );
  }

  /// 允许的笔记附件图片扩展名白名单
  static const Set<String> allowedAttachmentExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
  };

  /// 单张笔记附件默认体积上限（20 MiB）
  static const int maxAttachmentBytes = 20 * 1024 * 1024;

  /// 测试用：覆盖笔记附件根目录
  @visibleForTesting
  static Directory? overrideAttachmentRootForTest;

  static String? _cachedAttachmentsRootPath;

  /// 返回（必要时创建）并缓存 `note_attachments/` 根目录。
  static Future<Directory> ensureNoteAttachmentsRoot({
    Directory? baseDirOverride,
  }) async {
    if (baseDirOverride == null && overrideAttachmentRootForTest != null) {
      final overrideDir = overrideAttachmentRootForTest!;
      if (!overrideDir.existsSync()) {
        await overrideDir.create(recursive: true);
      }
      _cachedAttachmentsRootPath = overrideDir.path;
      return overrideDir;
    }
    final baseDir =
        baseDirOverride ?? await getApplicationSupportDirectory();
    final dir = Directory(p.join(baseDir.path, 'note_attachments'));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    if (baseDirOverride == null) {
      _cachedAttachmentsRootPath = dir.path;
    }
    return dir;
  }

  /// 安全解析笔记中引用的本地图片附件（防任意文件读取、符号链接逃逸与 Windows UNC/SMB 外连）。
  ///
  /// 仅当路径满足以下全部条件时返回规范 [File]，否则返回 `null`：
  /// 1. 非网络 URL（`http://`/`https://`）且非 UNC/网络路径（`\\`、`//`、非空 host 的 `file://host/...`）；
  /// 2. 扩展名在图片白名单内；
  /// 3. 已配置或传入受信任根目录（`allowedRoot` / 缓存根目录），且 `resolveSymbolicLinksSync()` 后的规范路径严格位于其内；
  /// 4. 文件存在且大小在 `(0, maxBytes]` 范围内。
  static File? resolveSafeNoteAttachment(
    String rawTarget, {
    Directory? allowedRoot,
    int maxBytes = maxAttachmentBytes,
  }) {
    var raw = rawTarget.trim();
    if (raw.isEmpty) return null;
    final lower = raw.toLowerCase();
    if (lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('data:') ||
        raw.startsWith(r'\\') ||
        raw.startsWith('//')) {
      return null;
    }
    if (lower.startsWith('file://')) {
      try {
        final uri = Uri.parse(raw);
        if (uri.host.isNotEmpty && uri.host.toLowerCase() != 'localhost') {
          return null;
        }
        raw = uri.toFilePath();
      } catch (_) {
        return null;
      }
    }
    // 再次拦截解码后的 UNC 路径
    if (raw.startsWith(r'\\') || raw.startsWith('//')) return null;

    final ext = p.extension(raw).toLowerCase();
    if (!allowedAttachmentExtensions.contains(ext)) return null;

    final rootPath =
        allowedRoot?.path ?? overrideAttachmentRootForTest?.path ?? _cachedAttachmentsRootPath;
    if (rootPath == null || rootPath.isEmpty) return null;

    final rootDir = Directory(rootPath);
    if (!rootDir.existsSync()) return null;

    final file = File(raw);
    try {
      final canonicalRoot = rootDir.resolveSymbolicLinksSync();
      // 先做词法路径前缀校验，避免对越界路径触发 existsSync()/文件系统探测
      final normalizedCandidate = p.normalize(p.absolute(file.path));
      final normalizedRoot = p.normalize(p.absolute(rootDir.path));
      if (!p.isWithin(normalizedRoot, normalizedCandidate) &&
          !p.isWithin(canonicalRoot, normalizedCandidate)) {
        return null;
      }
      if (!file.existsSync()) return null;
      final canonicalFile = file.resolveSymbolicLinksSync();
      if (!p.isWithin(canonicalRoot, canonicalFile)) {
        return null;
      }
      final len = file.lengthSync();
      if (len <= 0 || len > maxBytes) return null;
      return File(canonicalFile);
    } catch (_) {
      return null;
    }
  }

  /// 解码、纠正 EXIF 旋转、按长边等比缩放并压缩为 JPEG。
  static Uint8List compressImageToJpeg(
    Uint8List rawBytes, {
    int maxSide = 1280,
    int quality = 85,
  }) {
    final safeInfo = ImageSafety.inspect(rawBytes);
    if (safeInfo == null) {
      throw const FormatException('不支持的图片格式或图片尺寸超出安全上限');
    }
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null) {
      throw const FormatException('图片解码失败，请改用 JPG、PNG 或 WebP 图片');
    }
    var processed = img.bakeOrientation(decoded);
    final longSide = math.max(processed.width, processed.height);
    if (longSide > maxSide) {
      processed = processed.width >= processed.height
          ? img.copyResize(processed, width: maxSide)
          : img.copyResize(processed, height: maxSide);
    }
    return Uint8List.fromList(img.encodeJpg(processed, quality: quality));
  }

  /// 供 `compute()` 后台 Isolate 调用的单参数 JPEG 压缩入口，避免大图阻塞主线程。
  static Uint8List compressImageForIsolate(Uint8List rawBytes) =>
      compressImageToJpeg(rawBytes);

  /// 将作答/草稿 JPEG 持久化至应用支持目录 `note_attachments/`，供 Markdown 笔记引用与导出。
  static Future<String> saveNoteAttachmentImage(
    Uint8List jpegBytes, {
    required int questionId,
    Directory? baseDirOverride,
  }) async {
    final dir = await ensureNoteAttachmentsRoot(baseDirOverride: baseDirOverride);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final filePath = p.join(dir.path, 'q${questionId}_$ts.jpg');
    final file = File(filePath);
    await file.writeAsBytes(jpegBytes, flush: true);
    return p.normalize(file.path).replaceAll('\\', '/');
  }
}
