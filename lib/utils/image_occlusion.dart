import 'dart:convert';

/// P3 · 图片遮挡题（Image Occlusion）的单个矩形遮罩框（归一化坐标 0..1）。
///
/// 坐标归一化到图片显示宽高，保证在手机竖屏、平板、Windows 宽屏下
/// 遮罩框始终精准贴合原图标注位置。
class OcclusionBox {
  const OcclusionBox({
    required this.id,
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    this.label = '',
    this.imageIndex = 0,
  });

  final String id;
  final double x;
  final double y;
  final double w;
  final double h;

  /// 可选文字说明（例如「左心室」/「二尖瓣」，揭开时可作辅助提示）
  final String label;

  /// 所属配图槽位（对应 `question.images` 中的下标，默认第 0 张）
  final int imageIndex;

  Map<String, dynamic> toMap() {
    final safeX = x.isFinite ? x.clamp(0.0, 1.0) : 0.0;
    final safeY = y.isFinite ? y.clamp(0.0, 1.0) : 0.0;
    final safeW = w.isFinite ? w.clamp(0.01, 1.0) : 0.01;
    final safeH = h.isFinite ? h.clamp(0.01, 1.0) : 0.01;
    return {
      'id': id,
      'x': double.parse(safeX.toStringAsFixed(4)),
      'y': double.parse(safeY.toStringAsFixed(4)),
      'w': double.parse(safeW.toStringAsFixed(4)),
      'h': double.parse(safeH.toStringAsFixed(4)),
      if (label.isNotEmpty) 'label': label,
      if (imageIndex != 0) 'imageIndex': imageIndex,
    };
  }

  static OcclusionBox? fromMap(Map<String, dynamic> map, int fallbackIdx) {
    final rawX = map['x'];
    final rawY = map['y'];
    final rawW = map['w'];
    final rawH = map['h'];
    if (rawX is! num || rawY is! num || rawW is! num || rawH is! num) {
      return null;
    }
    final x = rawX.toDouble();
    final y = rawY.toDouble();
    final w = rawW.toDouble();
    final h = rawH.toDouble();
    if (!x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite) return null;
    if (w <= 0 || h <= 0) return null;
    final cx = x.clamp(0.0, 0.99);
    final cy = y.clamp(0.0, 0.99);
    final rawId = (map['id'] ?? '').toString().trim();
    final rawImgIdxField = map['imageIndex'];
    final rawImgIdx = rawImgIdxField is num ? rawImgIdxField.toInt() : 0;
    return OcclusionBox(
      id: rawId.isEmpty ? 'occ_$fallbackIdx' : rawId,
      x: cx,
      y: cy,
      w: w.clamp(0.01, 1.0 - cx),
      h: h.clamp(0.01, 1.0 - cy),
      label: (map['label'] ?? '').toString().trim(),
      imageIndex: rawImgIdx < 0 ? 0 : rawImgIdx,
    );
  }

  /// 从 JSON 字符串解析遮罩框列表；空串或非法 JSON 安全返回空表。
  static List<OcclusionBox> decodeList(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final out = <OcclusionBox>[];
      final seenIds = <String>{};
      for (var i = 0; i < decoded.length; i++) {
        final item = decoded[i];
        if (item is Map) {
          final box = fromMap(Map<String, dynamic>.from(item), i);
          if (box != null) {
            var id = box.id;
            if (!seenIds.add(id)) {
              id = '${box.id}_${i}_${seenIds.length}';
              seenIds.add(id);
              out.add(OcclusionBox(
                id: id,
                x: box.x,
                y: box.y,
                w: box.w,
                h: box.h,
                label: box.label,
                imageIndex: box.imageIndex,
              ));
            } else {
              out.add(box);
            }
          }
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String? encodeList(List<OcclusionBox> boxes) {
    if (boxes.isEmpty) return null;
    return jsonEncode([for (final b in boxes) b.toMap()]);
  }
}