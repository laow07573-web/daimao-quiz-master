/// 精密仪表视觉套件（AppUiStyle.telemetry · Nothing OS 启发）。
///
/// 仅在用户主动切换到「精密仪表」风格时启用，不影响默认「瑞士精密」与「温暖纸品」：
/// - [DotMatrixText]：5×7 圆形点阵大数（用于关键指标读数，绝不用于正文/题干）
/// - [TelemetryBrandMark]：3×3 精密点阵品牌标
/// - [TelemetryFocalDisc]：高反差反白圆形主仪表盘（复刻「体感 15°」视觉锚点）
/// - [TelemetryArcGauge]：1px 同心弧线微图表（刷题量/进度）
/// - [TelemetryDotMatrixGrid]：均匀点阵密度图（学习时长/活跃度）
/// - [TelemetryOrbitGauge]：1px 极简罗盘/轨道指针图（最长连击）
/// - [TelemetryDotBarChart]：7 日点阵柱图（首页本周节奏）
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';

// ════════════════════════════════════════════════════════════
// 1. 5×7 圆形点阵数字（Ndot 风格）
// ════════════════════════════════════════════════════════════

/// 5×7 圆形点阵字符渲染器。
///
/// 专为大号数值读数设计（0-9、`.`、`%`、`:`、`,`、`+`、`-`、`/`、`h`、`m`、`d`、`A-Z`）。
/// 若包含无法点阵化的中文后缀，请使用 [suffix] 以 MiSans 紧贴基线排布。
class DotMatrixText extends StatelessWidget {
  const DotMatrixText(
    this.text, {
    super.key,
    this.dotSize = 4.2,
    this.dotGap = 1.0,
    this.charGap = 4.6,
    this.color,
    this.accentColor,
    this.suffix,
    this.suffixColor,
  });

  final String text;
  final double dotSize;
  final double dotGap;
  final double charGap;
  final Color? color;

  /// 若提供，将 `%` / `°` 等符号着为强调色（可选）
  final Color? accentColor;

  /// 中文或文字后缀（以常规 MiSans 紧贴点阵底部基线显示）
  final String? suffix;
  final Color? suffixColor;

  static const Map<String, List<String>> _glyphs = {
    '0': [
      '.###.',
      '#...#',
      '#..##',
      '#.#.#',
      '##..#',
      '#...#',
      '.###.',
    ],
    '1': [
      '..#.',
      '.##.',
      '..#.',
      '..#.',
      '..#.',
      '..#.',
      '.###',
    ],
    '2': [
      '.###.',
      '#...#',
      '....#',
      '..##.',
      '.#...',
      '#....',
      '#####',
    ],
    '3': [
      '.###.',
      '#...#',
      '....#',
      '..##.',
      '....#',
      '#...#',
      '.###.',
    ],
    '4': [
      '...#.',
      '..##.',
      '.#.#.',
      '#..#.',
      '#####',
      '...#.',
      '...#.',
    ],
    '5': [
      '#####',
      '#....',
      '####.',
      '....#',
      '....#',
      '#...#',
      '.###.',
    ],
    '6': [
      '.###.',
      '#....',
      '####.',
      '#...#',
      '#...#',
      '#...#',
      '.###.',
    ],
    '7': [
      '#####',
      '....#',
      '...#.',
      '..#..',
      '.#...',
      '.#...',
      '.#...',
    ],
    '8': [
      '.###.',
      '#...#',
      '#...#',
      '.###.',
      '#...#',
      '#...#',
      '.###.',
    ],
    '9': [
      '.###.',
      '#...#',
      '#...#',
      '.####',
      '....#',
      '...#.',
      '.##..',
    ],
    '.': [
      '..',
      '..',
      '..',
      '..',
      '..',
      '##',
      '##',
    ],
    ',': [
      '..',
      '..',
      '..',
      '..',
      '.#',
      '.#',
      '#.',
    ],
    ':': [
      '.',
      '#',
      '.',
      '.',
      '.',
      '#',
      '.',
    ],
    '-': [
      '....',
      '....',
      '....',
      '####',
      '....',
      '....',
      '....',
    ],
    '+': [
      '.....',
      '..#..',
      '..#..',
      '#####',
      '..#..',
      '..#..',
      '.....',
    ],
    '/': [
      '....#',
      '...#.',
      '...#.',
      '..#..',
      '.#...',
      '.#...',
      '#....',
    ],
    '%': [
      '##..#',
      '##.#.',
      '..#..',
      '.#...',
      '#..##',
      '...##',
      '.....',
    ],
    'h': [
      '#....',
      '#....',
      '####.',
      '#...#',
      '#...#',
      '#...#',
      '#...#',
    ],
    'm': [
      '.....',
      '.....',
      '##.##',
      '#.#.#',
      '#.#.#',
      '#...#',
      '#...#',
    ],
    'd': [
      '....#',
      '....#',
      '.####',
      '#...#',
      '#...#',
      '#...#',
      '.####',
    ],
    's': [
      '.....',
      '.....',
      '.####',
      '#....',
      '.###.',
      '....#',
      '####.',
    ],
    ' ': [
      '..',
      '..',
      '..',
      '..',
      '..',
      '..',
      '..',
    ],
  };

  /// 计算整个点阵串的绘制尺寸
  Size _measure(String str) {
    final step = dotSize + dotGap;
    final h = 7 * dotSize + 6 * dotGap;
    if (str.isEmpty) return Size(0, h);
    var totalW = 0.0;
    var count = 0;
    for (final rune in str.runes) {
      final ch = String.fromCharCode(rune);
      final glyph = _glyphs[ch] ?? _glyphs[ch.toLowerCase()];
      if (glyph == null) continue;
      if (count > 0) totalW += charGap;
      final cols = glyph.first.length;
      totalW += cols * dotSize + math.max(0, cols - 1) * dotGap;
      count++;
    }
    if (count == 0) return Size(step, h);
    return Size(totalW, h);
  }

  /// 是否全部字符都能被点阵字库渲染
  static bool canRenderAll(String s) {
    if (s.isEmpty) return false;
    for (final rune in s.runes) {
      final ch = String.fromCharCode(rune);
      if (!_glyphs.containsKey(ch) && !_glyphs.containsKey(ch.toLowerCase())) {
        return false;
      }
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final fg = color ?? ac.textPrimary;
    final sfxColor = suffixColor ?? fg.withOpacity(0.72);
    final semantic = suffix == null ? text : '$text$suffix';

    // 若文本含中文（例如「4天23时」），将数字段与中文段拆分混排：
    // 数字走点阵，中文单位走清晰 MiSans，兼顾精密观感与可读性。
    if (!canRenderAll(text)) {
      final tokens = RegExp(r'[0-9.,:%+\-/hmsd]+|[^0-9.,:%+\-/hmsd]+')
          .allMatches(text)
          .map((m) => m.group(0)!)
          .toList();
      final unitSize = (7 * dotSize + 6 * dotGap) * 0.42;
      return Semantics(
        label: semantic,
        excludeSemantics: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (var i = 0; i < tokens.length; i++) ...[
              if (i > 0) const SizedBox(width: 3),
              if (canRenderAll(tokens[i]))
                DotMatrixText(
                  tokens[i],
                  dotSize: dotSize,
                  dotGap: dotGap,
                  charGap: charGap,
                  color: fg,
                  accentColor: accentColor,
                )
              else
                Padding(
                  padding: const EdgeInsets.only(bottom: 1),
                  child: Text(
                    tokens[i],
                    style: MaoType.captionStyle.copyWith(
                      fontSize: unitSize.clamp(11.0, 16.0),
                      fontWeight: FontWeight.w500,
                      color: sfxColor,
                      height: 1.0,
                    ),
                  ),
                ),
            ],
            if (suffix != null && suffix!.isNotEmpty) ...[
              const SizedBox(width: 4),
              Padding(
                padding: const EdgeInsets.only(bottom: 1),
                child: Text(
                  suffix!.trim(),
                  style: MaoType.captionStyle.copyWith(
                    fontSize: unitSize.clamp(11.0, 16.0),
                    fontWeight: FontWeight.w500,
                    color: sfxColor,
                    height: 1.0,
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    }

    final size = _measure(text);
    final dotWidget = CustomPaint(
      size: size,
      painter: _DotMatrixPainter(
        text: text,
        dotSize: dotSize,
        dotGap: dotGap,
        charGap: charGap,
        color: fg,
        accentColor: accentColor,
      ),
    );

    if (suffix == null || suffix!.isEmpty) {
      return Semantics(
        label: semantic,
        excludeSemantics: true,
        child: dotWidget,
      );
    }

    final unitSize = (size.height * 0.42).clamp(11.0, 16.0);
    return Semantics(
      label: semantic,
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          dotWidget,
          const SizedBox(width: 4),
          Padding(
            padding: const EdgeInsets.only(bottom: 1),
            child: Text(
              suffix!.trim(),
              style: MaoType.captionStyle.copyWith(
                fontSize: unitSize,
                fontWeight: FontWeight.w500,
                color: sfxColor,
                height: 1.0,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DotMatrixPainter extends CustomPainter {
  const _DotMatrixPainter({
    required this.text,
    required this.dotSize,
    required this.dotGap,
    required this.charGap,
    required this.color,
    this.accentColor,
  });

  final String text;
  final double dotSize;
  final double dotGap;
  final double charGap;
  final Color color;
  final Color? accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = dotSize / 2;
    final step = dotSize + dotGap;
    final paint = Paint()..style = PaintingStyle.fill;

    var offsetX = 0.0;
    var rendered = 0;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      final glyph =
          DotMatrixText._glyphs[ch] ?? DotMatrixText._glyphs[ch.toLowerCase()];
      if (glyph == null) continue;
      if (rendered > 0) offsetX += charGap;
      paint.color = (accentColor != null && ch == '%') ? accentColor! : color;
      final cols = glyph.first.length;
      for (var row = 0; row < glyph.length; row++) {
        final line = glyph[row];
        for (var col = 0; col < line.length; col++) {
          if (line[col] == '#') {
            canvas.drawCircle(
              Offset(offsetX + col * step + radius, row * step + radius),
              radius,
              paint,
            );
          }
        }
      }
      offsetX += cols * dotSize + math.max(0, cols - 1) * dotGap;
      rendered++;
    }
  }

  @override
  bool shouldRepaint(_DotMatrixPainter old) =>
      old.text != text ||
      old.dotSize != dotSize ||
      old.dotGap != dotGap ||
      old.charGap != charGap ||
      old.color != color ||
      old.accentColor != accentColor;
}

// ════════════════════════════════════════════════════════════
// 2. 品牌点阵标（3×3 圆点，右下强调红点）
// ════════════════════════════════════════════════════════════

class TelemetryBrandMark extends StatelessWidget {
  const TelemetryBrandMark({super.key, this.size = 18});

  final double size;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _BrandMatrixPainter(
          primary: ac.textPrimary,
          accent: ac.accent,
        ),
      ),
    );
  }
}

class _BrandMatrixPainter extends CustomPainter {
  const _BrandMatrixPainter({required this.primary, required this.accent});

  final Color primary;
  final Color accent;

  // 3×3 猫耳点阵（左右耳 + 底盘 + 中心红点）
  static const _pattern = [
    [1, 0, 1],
    [1, 2, 1],
    [1, 1, 1],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final cell = size.width / 3;
    final r = cell * 0.34;
    final pMain = Paint()..color = primary;
    final pAcc = Paint()..color = accent;
    for (var row = 0; row < 3; row++) {
      for (var col = 0; col < 3; col++) {
        final v = _pattern[row][col];
        if (v == 0) continue;
        canvas.drawCircle(
          Offset(col * cell + cell / 2, row * cell + cell / 2),
          r,
          v == 2 ? pAcc : pMain,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_BrandMatrixPainter old) =>
      old.primary != primary || old.accent != accent;
}

// ════════════════════════════════════════════════════════════
// 3. 反白圆形主仪表盘（Nothing 风格视觉锚点）
// ════════════════════════════════════════════════════════════

/// 圆形反白主指标盘：深色模式下纯白圆盘配黑点阵大数，浅色模式下纯墨圆盘配白点阵大数。
class TelemetryFocalDisc extends StatelessWidget {
  const TelemetryFocalDisc({
    super.key,
    required this.label,
    required this.value,
    this.caption,
    this.diameter,
  });

  final String label;
  final String value;
  final String? caption;
  final double? diameter;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final bg = ac.textPrimary;
    final fg = ac.background;

    Widget buildDisc(double d) {
      final shortVal = value.length <= 3;
      final dotSize = shortVal
          ? (d / 24).clamp(3.8, 6.2)
          : (d / 38).clamp(3.0, 4.8);
      return Container(
        width: d,
        height: d,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
        ),
        padding: EdgeInsets.all(d * 0.12),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.captionStyle.copyWith(
                color: fg.withOpacity(0.72),
                fontSize: (d * 0.088).clamp(11.0, 14.0),
                fontWeight: FontWeight.w500,
              ),
            ),
            SizedBox(height: d * 0.06),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: DotMatrixText(
                value,
                dotSize: dotSize,
                dotGap: dotSize * 0.24,
                charGap: dotSize * 0.95,
                color: fg,
                accentColor: ac.accent,
              ),
            ),
            if (caption != null && caption!.isNotEmpty) ...[
              SizedBox(height: d * 0.055),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(
                      color: ac.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      caption!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.microStyle.copyWith(
                        color: fg.withOpacity(0.65),
                        fontSize: (d * 0.068).clamp(9.5, 11.5),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    if (diameter != null) return Center(child: buildDisc(diameter!));
    return LayoutBuilder(
      builder: (context, c) {
        final d = math.min(
          c.maxWidth.isFinite ? c.maxWidth : 172.0,
          c.maxHeight.isFinite ? c.maxHeight : 172.0,
        );
        return Center(child: buildDisc(d.clamp(120.0, 200.0)));
      },
    );
  }
}

// ════════════════════════════════════════════════════════════
// 4. 1px 极简几何微图表（同心弧 / 点阵网格 / 罗盘轨道）
// ════════════════════════════════════════════════════════════

/// 同心半弧线微图表（复刻 UV 指数同心弧线穹顶，带单红终点锚点）
class TelemetryArcGauge extends StatelessWidget {
  const TelemetryArcGauge({
    super.key,
    required this.ratio,
    this.height = 68,
    this.animate = true,
  });

  final double ratio;
  final double height;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final clamped = ratio.clamp(0.0, 1.0);
    Widget buildGauge(double v) => SizedBox(
          height: height,
          width: double.infinity,
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _ArcGaugePainter(
                ratio: v,
                lineColor: ac.textPrimary,
                dimColor: ac.textTertiary.withOpacity(0.32),
                accent: ac.accent,
              ),
            ),
          ),
        );
    if (!animate) return buildGauge(clamped);
    final dur = MaoMotion.effective(context, MaoMotion.flourish);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: clamped),
      duration: dur,
      curve: MaoMotion.inkCurve,
      builder: (context, v, _) => buildGauge(v),
    );
  }
}

class _ArcGaugePainter extends CustomPainter {
  const _ArcGaugePainter({
    required this.ratio,
    required this.lineColor,
    required this.dimColor,
    required this.accent,
  });

  final double ratio;
  final Color lineColor;
  final Color dimColor;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final baseY = size.height - 6;
    final maxR = math.min(size.width * 0.42, size.height - 10);
    if (maxR <= 6) return;

    const rings = 5;
    final activeRings = (ratio * rings).ceil().clamp(0, rings);

    // 底部水平细线
    canvas.drawLine(
      Offset(cx - maxR - 6, baseY),
      Offset(cx + maxR + 6, baseY),
      Paint()
        ..color = dimColor
        ..strokeWidth = 1.0,
    );

    // 5 层同心椭圆/半圆细线穹顶
    for (var i = 1; i <= rings; i++) {
      final frac = i / rings;
      final rx = maxR * (0.48 + 0.52 * frac);
      final ry = maxR * frac;
      final rect = Rect.fromCenter(
        center: Offset(cx, baseY),
        width: rx * 2,
        height: ry * 2,
      );
      final isActive = i <= activeRings;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = isActive ? 1.15 : 0.85
        ..color = isActive
            ? lineColor.withOpacity(0.35 + 0.65 * (i / rings))
            : dimColor;
      canvas.drawArc(rect, math.pi, math.pi, false, paint);
    }

    // 强调红游标点落在当前进度弧顶
    final angle = math.pi + math.pi * ratio.clamp(0.06, 0.94);
    final dotX = cx + maxR * math.cos(angle);
    final dotY = baseY + maxR * math.sin(angle);
    canvas.drawCircle(Offset(dotX, dotY), 3.2, Paint()..color = accent);
  }

  @override
  bool shouldRepaint(_ArcGaugePainter old) =>
      old.ratio != ratio ||
      old.lineColor != lineColor ||
      old.dimColor != dimColor ||
      old.accent != accent;
}

/// 均匀点阵密度图（复刻「空气质量」点阵矩阵，左侧亮白、前沿一列点红、其余淡灰）
class TelemetryDotMatrixGrid extends StatelessWidget {
  const TelemetryDotMatrixGrid({
    super.key,
    required this.ratio,
    this.columns = 11,
    this.rows = 5,
    this.height = 68,
  });

  final double ratio;
  final int columns;
  final int rows;
  final double height;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _DotGridPainter(
            ratio: ratio.clamp(0.0, 1.0),
            columns: columns,
            rows: rows,
            activeColor: ac.textPrimary,
            dimColor: ac.textTertiary.withOpacity(0.30),
            accent: ac.accent,
          ),
        ),
      ),
    );
  }
}

class _DotGridPainter extends CustomPainter {
  const _DotGridPainter({
    required this.ratio,
    required this.columns,
    required this.rows,
    required this.activeColor,
    required this.dimColor,
    required this.accent,
  });

  final double ratio;
  final int columns;
  final int rows;
  final Color activeColor;
  final Color dimColor;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final activeCols = (ratio * columns).round().clamp(0, columns);
    final stepX = math.min(12.0, (size.width - 8) / math.max(1, columns - 1));
    final stepY = math.min(11.0, (size.height - 12) / math.max(1, rows - 1));
    final gridW = stepX * (columns - 1);
    final gridH = stepY * (rows - 1);
    final startX = (size.width - gridW) / 2;
    final startY = (size.height - gridH) / 2;

    final paint = Paint()..style = PaintingStyle.fill;
    for (var c = 0; c < columns; c++) {
      final isFrontier = activeCols > 0 && c == activeCols - 1;
      final isActive = c < activeCols;
      for (var r = 0; r < rows; r++) {
        final isPeakDot = isFrontier && r == 0;
        paint.color = isPeakDot
            ? accent
            : isActive
                ? activeColor
                : dimColor;
        canvas.drawCircle(
          Offset(startX + c * stepX, startY + r * stepY),
          isPeakDot ? 2.4 : (isActive ? 1.85 : 1.35),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DotGridPainter old) =>
      old.ratio != ratio ||
      old.columns != columns ||
      old.rows != rows ||
      old.activeColor != activeColor ||
      old.dimColor != dimColor ||
      old.accent != accent;
}

/// 1px 罗盘轨道图（复刻「风速罗盘」与「日出曲线」——极细圆环 + 单红指针刻度）
class TelemetryOrbitGauge extends StatelessWidget {
  const TelemetryOrbitGauge({
    super.key,
    required this.ratio,
    this.tag,
    this.height = 68,
  });

  final double ratio;
  final String? tag;
  final double height;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _OrbitGaugePainter(
            ratio: ratio.clamp(0.0, 1.0),
            lineColor: ac.textPrimary.withOpacity(0.62),
            dimColor: ac.textTertiary.withOpacity(0.32),
            accent: ac.accent,
          ),
        ),
      ),
    );
  }
}

class _OrbitGaugePainter extends CustomPainter {
  const _OrbitGaugePainter({
    required this.ratio,
    required this.lineColor,
    required this.dimColor,
    required this.accent,
  });

  final double ratio;
  final Color lineColor;
  final Color dimColor;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = math.min(size.width, size.height) * 0.42;
    if (r <= 6) return;

    // 外圈 1px 细线
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = dimColor,
    );

    // 活跃进度弧段
    if (ratio > 0) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: r),
        -math.pi / 2,
        math.pi * 2 * ratio,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25
          ..color = lineColor,
      );
    }

    // 四个正交微刻度
    final tickPaint = Paint()
      ..color = dimColor
      ..strokeWidth = 1.0;
    for (var i = 0; i < 4; i++) {
      final a = i * math.pi / 2;
      canvas.drawLine(
        Offset(center.dx + (r - 4) * math.cos(a),
            center.dy + (r - 4) * math.sin(a)),
        Offset(center.dx + r * math.cos(a), center.dy + r * math.sin(a)),
        tickPaint,
      );
    }

    // 强调红指针刻度 + 端点圆点
    final needleAngle = -math.pi / 2 + math.pi * 2 * ratio;
    final inner = Offset(
      center.dx + (r - 10) * math.cos(needleAngle),
      center.dy + (r - 10) * math.sin(needleAngle),
    );
    final outer = Offset(
      center.dx + (r + 2) * math.cos(needleAngle),
      center.dy + (r + 2) * math.sin(needleAngle),
    );
    canvas.drawLine(
      inner,
      outer,
      Paint()
        ..color = accent
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(outer, 2.5, Paint()..color = accent);
  }

  @override
  bool shouldRepaint(_OrbitGaugePainter old) =>
      old.ratio != ratio ||
      old.lineColor != lineColor ||
      old.dimColor != dimColor ||
      old.accent != accent;
}

// ════════════════════════════════════════════════════════════
// 5. 7 日点阵柱图（首页本周节奏专用）
// ════════════════════════════════════════════════════════════

/// 7 日垂直点阵柱图：每天以 7 颗等距圆点表达相对活跃度，今日列着强调红。
class TelemetryDotBarChart extends StatelessWidget {
  const TelemetryDotBarChart({
    super.key,
    required this.labels,
    required this.values,
    required this.todayIndex,
  });

  final List<String> labels;
  final List<int> values;
  final int todayIndex;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    var maxVal = 1;
    for (final v in values) {
      if (v > maxVal) maxVal = v;
    }
    const maxDots = 7;

    final dur = MaoMotion.effective(context, MaoMotion.flourish);
    return RepaintBoundary(
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0, end: 1),
        duration: dur,
        curve: MaoMotion.inkCurve,
        builder: (context, progress, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: maxDots * 11.5,
              width: double.infinity,
              child: CustomPaint(
                painter: _TelemetryDotBarPainter(
                  count: labels.length,
                  values: values,
                  maxVal: maxVal,
                  maxDots: maxDots,
                  todayIndex: todayIndex,
                  progress: progress,
                  accent: ac.accent,
                  activeColor: ac.textPrimary,
                  dimColor: ac.textTertiary.withOpacity(0.22),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                for (var i = 0; i < labels.length; i++)
                  Expanded(
                    child: Text(
                      labels[i],
                      maxLines: 1,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.visible,
                      style: MaoType.microStyle.copyWith(
                        color: i == todayIndex ? ac.accent : ac.textSecondary,
                        fontWeight:
                            i == todayIndex ? FontWeight.w600 : FontWeight.w400,
                        fontSize: 10,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _TelemetryDotBarPainter extends CustomPainter {
  const _TelemetryDotBarPainter({
    required this.count,
    required this.values,
    required this.maxVal,
    required this.maxDots,
    required this.todayIndex,
    required this.progress,
    required this.accent,
    required this.activeColor,
    required this.dimColor,
  });

  final int count;
  final List<int> values;
  final int maxVal;
  final int maxDots;
  final int todayIndex;
  final double progress;
  final Color accent;
  final Color activeColor;
  final Color dimColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (count <= 0 || size.isEmpty) return;
    final colW = size.width / count;
    final rowH = size.height / maxDots;
    final paint = Paint()..style = PaintingStyle.fill;
    for (var i = 0; i < count; i++) {
      final v = i < values.length ? values[i] : 0;
      final targetLit =
          v <= 0 ? 0 : ((v / maxVal) * maxDots).ceil().clamp(1, maxDots);
      final lit = (targetLit * progress).round();
      final isToday = i == todayIndex;
      final cx = colW * (i + 0.5);
      for (var row = 0; row < maxDots; row++) {
        final active = row < lit;
        paint.color = active ? (isToday ? accent : activeColor) : dimColor;
        final cy = size.height - rowH * (row + 0.5);
        canvas.drawCircle(Offset(cx, cy), active ? 3.25 : 2.25, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_TelemetryDotBarPainter old) =>
      old.count != count ||
      old.maxVal != maxVal ||
      old.todayIndex != todayIndex ||
      old.progress != progress ||
      old.accent != accent ||
      old.activeColor != activeColor ||
      old.dimColor != dimColor ||
      old.values != values;
}
