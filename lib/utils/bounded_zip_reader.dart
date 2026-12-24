import 'dart:io' show RawZLibFilter;
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// 有界读取 ZIP 条目字节：即使 ZIP 文件头声明的 `uncompressedSize` 被伪造得很小，
/// 也会在 DEFLATE 流式解压过程中按 [maxBytes] 实时熔断，防止压缩炸弹 OOM。
Uint8List readArchiveFileBounded(
  ArchiveFile file,
  int maxBytes, {
  String label = '压缩包条目',
}) {
  if (file.size < 0 || file.size > maxBytes) {
    throw FormatException('$label 声明解压体积超限');
  }

  final rawStream = file.rawContent;
  if (rawStream == null) {
    final c = file.content;
    if (c is! List<int>) return Uint8List(0);
    if (c.length > maxBytes) {
      throw FormatException('$label 解压体积超限');
    }
    return c is Uint8List ? c : Uint8List.fromList(c);
  }

  rawStream.reset();
  final compression = file.compressionType;

  if (compression == ArchiveFile.STORE || !file.isCompressed) {
    if (rawStream.length > maxBytes) {
      throw FormatException('$label 解压体积超限');
    }
    final out = rawStream.toUint8List();
    if (out.length > maxBytes) {
      throw FormatException('$label 解压体积超限');
    }
    return out;
  }

  if (compression != ArchiveFile.DEFLATE) {
    throw FormatException('$label 使用了不支持的压缩算法');
  }

  final compressed = rawStream.toUint8List();
  final filter = RawZLibFilter.inflateFilter(raw: true);
  final builder = BytesBuilder(copy: false);
  var total = 0;

  const chunkSize = 16384;
  var offset = 0;
  while (offset < compressed.length) {
    final end = (offset + chunkSize <= compressed.length)
        ? offset + chunkSize
        : compressed.length;
    filter.process(compressed, offset, end);
    offset = end;

    while (true) {
      final chunk = filter.processed(flush: false, end: false);
      if (chunk == null || chunk.isEmpty) break;
      total += chunk.length;
      if (total > maxBytes) {
        throw FormatException('$label 实际解压体积超限（疑似压缩炸弹）');
      }
      builder.add(chunk);
    }
  }

  while (true) {
    final chunk = filter.processed(flush: true, end: true);
    if (chunk == null || chunk.isEmpty) break;
    total += chunk.length;
    if (total > maxBytes) {
      throw FormatException('$label 实际解压体积超限（疑似压缩炸弹）');
    }
    builder.add(chunk);
  }

  return builder.takeBytes();
}
