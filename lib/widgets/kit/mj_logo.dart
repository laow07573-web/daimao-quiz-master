import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/theme_service.dart';

/// Approved cat-ear paper mark, fitted without distorting its 544×512 viewBox.
class MJLogo extends StatelessWidget {
  const MJLogo({super.key, this.size = 24, this.color});

  final double size;

  /// Null follows the current theme accent, including the ink theme.
  final Color? color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _MJLogoPainter(color ?? AppThemeColors.of(context).accent),
        ),
      );
}

/// Exact approved SVG coordinates; generator exports the same commands to JSON.
class MJLogoGeometry {
  const MJLogoGeometry._();
  static const double width = 544;
  static const double height = 512;
  static const double tileRadiusRatio = 0.22;
  static const double markRatio = 1.26;
  static const Color accent = Color(0xFF5E6AD2);
  static const Color fold = Color(0xFFCBCFF4);
  static const Color ink = Color(0xFF0B0C0E);
  static const double eyeWidth = 22;
  static const double mouthWidth = 12;
  static const double lineWidth = 14;
  static const List<List<Object>> body = [
    ['M', 124, 178],
    ['L', 124, 84],
    ['Q', 124, 66, 139, 77],
    ['L', 236, 146],
    ['L', 308, 146],
    ['L', 405, 77],
    ['Q', 420, 66, 420, 84],
    ['L', 420, 342],
    ['L', 326, 436],
    ['L', 162, 436],
    ['Q', 124, 436, 124, 398],
    ['Z'],
  ];
  static const List<List<Object>> corner = [
    ['M', 326, 436],
    ['L', 326, 374],
    ['Q', 326, 342, 358, 342],
    ['L', 420, 342],
    ['Z'],
  ];
  static const List<List<Object>> eyes = [
    ['M', 190, 227],
    ['L', 224, 227],
    ['M', 320, 227],
    ['L', 354, 227],
  ];
  static const List<List<Object>> mouth = [
    ['M', 259, 264],
    ['L', 272, 277],
    ['L', 285, 264],
  ];
  static const List<List<Object>> lines = [
    ['M', 190, 329],
    ['L', 267, 329],
    ['M', 190, 367],
    ['L', 240, 367],
  ];

  /// Select whichever foreground has greater WCAG contrast against the fill.
  static Color detailColor(Color fill) {
    final luminance = fill.computeLuminance();
    final whiteContrast = 1.05 / (luminance + 0.05);
    final inkContrast = (luminance + 0.05) / (ink.computeLuminance() + 0.05);
    return whiteContrast >= inkContrast ? Colors.white : ink;
  }

  static Color foldColor(Color fill) =>
      fill == accent ? fold : Color.lerp(fill, detailColor(fill), 0.70)!;

  static Path path(List<List<Object>> commands) {
    final result = Path();
    for (final command in commands) {
      final p = command.skip(1).map((v) => (v as num).toDouble()).toList();
      switch (command.first) {
        case 'M':
          result.moveTo(p[0], p[1]);
          break;
        case 'L':
          result.lineTo(p[0], p[1]);
          break;
        case 'Q':
          result.quadraticBezierTo(p[0], p[1], p[2], p[3]);
          break;
        case 'Z':
          result.close();
          break;
      }
    }
    return result;
  }
}

class _MJLogoPainter extends CustomPainter {
  _MJLogoPainter(this.color);
  final Color color;
  static final _body = MJLogoGeometry.path(MJLogoGeometry.body);
  static final _corner = MJLogoGeometry.path(MJLogoGeometry.corner);
  static final _eyes = MJLogoGeometry.path(MJLogoGeometry.eyes);
  static final _mouth = MJLogoGeometry.path(MJLogoGeometry.mouth);
  static final _lines = MJLogoGeometry.path(MJLogoGeometry.lines);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(
        size.width / MJLogoGeometry.width, size.height / MJLogoGeometry.height);
    if (scale <= 0) return;
    canvas.save();
    canvas.translate((size.width - MJLogoGeometry.width * scale) / 2,
        (size.height - MJLogoGeometry.height * scale) / 2);
    canvas.scale(scale);
    canvas.drawPath(_body, Paint()..color = color);
    canvas.drawPath(_corner, Paint()..color = MJLogoGeometry.foldColor(color));
    final stroke = Paint()
      ..color = MJLogoGeometry.detailColor(color)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(_eyes, stroke..strokeWidth = MJLogoGeometry.eyeWidth);
    canvas.drawPath(_mouth, stroke..strokeWidth = MJLogoGeometry.mouthWidth);
    canvas.drawPath(_lines, stroke..strokeWidth = MJLogoGeometry.lineWidth);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MJLogoPainter oldDelegate) => oldDelegate.color != color;
}

/// 品牌标记（不垫底色、不加描边）。
///
/// 2026-10-07 真机反馈：此前这里会给标记垫一层描边方块（surfaceAlt 底 +
/// 1px 描边 + 内边距），于是启动页与首页问候卡上的标记被框住，实际绘制尺寸
/// 还要再扣掉内边距，看起来又小又闷。现在直接绘制标记本身，[box] 就是标记
/// 的实际边长，不再有承载它的那一层。
///
/// 若某处确实需要「有底色的方块」（例如背景与标记对比不足），请在该处自己
/// 包一层 [MJSurface]，而不是让品牌标记固定带框。
class MJLogoBadge extends StatelessWidget {
  const MJLogoBadge({super.key, this.box = 34});

  /// 标记边长（不再是「外框边长」）。
  final double box;

  @override
  Widget build(BuildContext context) => MJLogo(size: box);
}

/// 启动编排专用猫卷 Logo：折角猫耳自底线落墨印出 + 折角展开 + 笔画顺序书写 + 轻眨一眼。
/// 传入 [progress]（0..1）；当 [progress] == 1 时像素与静态 [MJLogo] 完全一致。
class MJAnimatedLogo extends StatelessWidget {
  const MJAnimatedLogo({
    super.key,
    required this.progress,
    this.size = 104,
    this.color,
  });

  final double progress;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _MJAnimatedLogoPainter(
            color: color ?? AppThemeColors.of(context).accent,
            progress: progress.clamp(0.0, 1.0),
          ),
        ),
      );
}

class _MJAnimatedLogoPainter extends CustomPainter {
  _MJAnimatedLogoPainter({required this.color, required this.progress});

  final Color color;
  final double progress;

  static final _body = MJLogoGeometry.path(MJLogoGeometry.body);
  static final _corner = MJLogoGeometry.path(MJLogoGeometry.corner);
  static final _eyes = MJLogoGeometry.path(MJLogoGeometry.eyes);
  static final _mouth = MJLogoGeometry.path(MJLogoGeometry.mouth);
  static final _lines = MJLogoGeometry.path(MJLogoGeometry.lines);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(
        size.width / MJLogoGeometry.width, size.height / MJLogoGeometry.height);
    if (scale <= 0 || progress <= 0) return;

    canvas.save();
    canvas.translate((size.width - MJLogoGeometry.width * scale) / 2,
        (size.height - MJLogoGeometry.height * scale) / 2);
    canvas.scale(scale);

    // 1) 纸面主体自下而上裁切印出 (0.00 -> 0.42)
    final bodyT = Curves.easeOutCubic.transform((progress / 0.42).clamp(0.0, 1.0));
    if (bodyT > 0) {
      canvas.save();
      final topClip = 436.0 - (436.0 - 66.0) * bodyT;
      canvas.clipRect(Rect.fromLTRB(110, topClip, 434, 448));
      canvas.drawPath(_body, Paint()..color = color);
      canvas.restore();
    }

    // 2) 右下折角沿折痕展开 (0.20 -> 0.52)
    final cornerT =
        Curves.easeOutCubic.transform(((progress - 0.20) / 0.32).clamp(0.0, 1.0));
    if (cornerT > 0) {
      canvas.save();
      // 以折角直角点 (326, 342) 为锚点展开
      canvas.translate(326, 342);
      canvas.scale(0.35 + 0.65 * cornerT);
      canvas.translate(-326, -342);
      canvas.drawPath(
        _corner,
        Paint()..color = MJLogoGeometry.foldColor(color).withOpacity(cornerT),
      );
      canvas.restore();
    }

    final detailColor = MJLogoGeometry.detailColor(color);
    final stroke = Paint()
      ..color = detailColor
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // 3) 眼、嘴、纸面横线顺序落笔 (0.34 -> 0.78)
    final eyesT =
        Curves.easeOutCubic.transform(((progress - 0.34) / 0.22).clamp(0.0, 1.0));
    if (eyesT > 0) {
      // 尾段 (0.82 -> 0.96) 轻眨一次眼：仅收窄笔宽再恢复，不改变几何位置
      var blinkFactor = 1.0;
      if (progress > 0.82 && progress < 0.96) {
        final bp = (progress - 0.82) / 0.14;
        blinkFactor = 1.0 - 0.68 * math.sin(bp * math.pi);
      }
      _drawPartial(
        canvas,
        _eyes,
        eyesT,
        stroke..strokeWidth = MJLogoGeometry.eyeWidth * blinkFactor,
      );
    }

    final mouthT =
        Curves.easeOutCubic.transform(((progress - 0.46) / 0.18).clamp(0.0, 1.0));
    if (mouthT > 0) {
      _drawPartial(
        canvas,
        _mouth,
        mouthT,
        stroke..strokeWidth = MJLogoGeometry.mouthWidth,
      );
    }

    final linesT =
        Curves.easeOutCubic.transform(((progress - 0.56) / 0.24).clamp(0.0, 1.0));
    if (linesT > 0) {
      _drawPartial(
        canvas,
        _lines,
        linesT,
        stroke..strokeWidth = MJLogoGeometry.lineWidth,
      );
    }

    canvas.restore();
  }

  void _drawPartial(Canvas canvas, Path path, double t, Paint paint) {
    if (t >= 1.0) {
      canvas.drawPath(path, paint);
      return;
    }
    for (final metric in path.computeMetrics()) {
      final len = metric.length * t;
      if (len > 0) {
        canvas.drawPath(metric.extractPath(0, len), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_MJAnimatedLogoPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.progress != progress;
}
