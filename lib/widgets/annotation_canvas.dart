import '../services/theme_service.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../models/ink_annotation.dart';
import '../services/pen_channel.dart';
import '../services/pen_pressure_windows.dart';
import 'annotation_controller.dart';

/// 手写批注画布（v1.0.3 手写批注，REQ-013 流畅性）
///
/// 叠放在题目内容之上：
/// - [interactive] = true（批注模式中）：Listener 接收指针，滚动已由外层锁死
/// - [interactive] = false（只读回显）：IgnorePointer 穿透，仅渲染已存批注
///
/// 渲染：二次贝塞尔中点平滑 + 圆头笔帽；荧光笔半透明；选中笔迹虚线包围盒。
class AnnotationCanvas extends StatefulWidget {
  const AnnotationCanvas({
    super.key,
    required this.controller,
    required this.interactive,
    this.frameFilter,
  });

  final AnnotationController controller;
  final bool interactive;

  /// v1.0.3 画布扩区：只渲染指定坐标基准的笔迹（'question'/'page'）；
  /// null = 全部渲染（窄屏单画布场景）。
  final String? frameFilter;

  @override
  State<AnnotationCanvas> createState() => _AnnotationCanvasState();
}

class _AnnotationCanvasState extends State<AnnotationCanvas> {
  // 当前追踪的指针 ID 与落笔时的工具（防止多指误触撕裂笔迹，也防书写中切工具导致同指针立即擦除）
  int? _activePointer;
  AnnoTool? _activeTool;
  // 手写笔防误触（掌压抑制）与倒置/Windows Ink 橡皮端临时擦除
  bool _stylusDown = false;
  int _lastStylusMs = 0;
  bool _tempEraser = false;
  // 选择工具的按下锚点 / 拖动参考点（画布局部坐标）
  Offset? _selectAnchor;
  Offset _lastSelectPos = Offset.zero;

  AnnotationController get c => widget.controller;

  @override
  void didUpdateWidget(covariant AnnotationCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.interactive && !widget.interactive) {
      if (_activePointer != null || _selectAnchor != null) {
        c.cancelStroke();
        _activePointer = null;
        _activeTool = null;
        _selectAnchor = null;
      }
      _stylusDown = false;
      _tempEraser = false;
    }
  }

  Size get _canvasSize =>
      (context.findRenderObject() as RenderBox?)?.size ?? Size.zero;

  Offset _normalize(Offset local) {
    final size = _canvasSize;
    if (size.width == 0 || size.height == 0) return Offset.zero;
    return Offset(
      (local.dx / size.width).clamp(0.0, 1.0),
      (local.dy / size.height).clamp(0.0, 1.0),
    );
  }

  /// 压感取值：
  /// 1. Windows 上用原生侧旁听 WM_POINTER 取到的真笔压（Windows Ink 驱动走这条）；
  /// 2. 少数驱动只喂 Wintab，退而取 Wintab 的读数；
  /// 3. 都没有（鼠标）→ Flutter 上报值或 1.0，由控制器用速度模拟粗细。
  double _pressure(double raw) {
    // 0 也算有效读数——笔尖刚接触板面时压力就是从 0 起跳的。
    final pen = PenChannel.latest();
    if (pen != null) return pen;
    // Windows 上引擎恒报 0，但鼠标按下的默认值可能是 1.0，所以 Wintab
    // 有数据时优先用它，避免被引擎的占位值挡住。
    final w = WintabPressure.instance?.latest();
    if (w != null) return w;
    return raw > 0 ? raw : 1.0;
  }

  void _onDown(PointerDownEvent e) {
    // 鼠标右键/中键不落墨，仅响应主键
    if (e.kind == PointerDeviceKind.mouse && e.buttons != kPrimaryMouseButton) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final isStylus = e.kind == PointerDeviceKind.stylus ||
        e.kind == PointerDeviceKind.invertedStylus;
    if (isStylus) {
      _stylusDown = true;
      _lastStylusMs = nowMs;
    } else if (e.kind == PointerDeviceKind.touch &&
        (_stylusDown || nowMs - _lastStylusMs < 400)) {
      // 防误触：手写笔落笔期间或刚抬笔 400ms 内忽略手掌触控
      return;
    }
    if (_activePointer != null) return;
    _activePointer = e.pointer;
    _tempEraser = e.kind == PointerDeviceKind.invertedStylus ||
        (isStylus && PenChannel.isEraserActive);
    _activeTool = _tempEraser ? AnnoTool.eraser : c.tool;
    final size = _canvasSize;
    switch (_activeTool!) {
      case AnnoTool.pen:
        c.beginStroke(_normalize(e.localPosition), _pressure(e.pressure),
            timeMs: e.timeStamp.inMilliseconds);
      case AnnoTool.eraser:
        c.beginEraseGesture();
        c.eraseAt(e.localPosition, size, force: _tempEraser);
      case AnnoTool.select:
        c.beginMoveGesture();
        // down 只记锚点，up 时无位移才算 tap 选择（拖动交给 move 逻辑）；
        // _lastSelectPos 同步到落点（否则首个 move 的 delta 相对 (0,0)，
        // 选中笔迹会被瞬间甩飞）
        _selectAnchor = e.localPosition;
        _lastSelectPos = e.localPosition;
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (_activePointer != e.pointer) return;
    if (!_tempEraser && _activeTool != c.tool) {
      // 书写/拖动中途切换工具：终止当前手势并清理残留草稿，需下次落笔才启用新工具
      c.cancelStroke();
      _activePointer = null;
      _activeTool = null;
      _tempEraser = false;
      _selectAnchor = null;
      return;
    }
    final size = _canvasSize;
    switch (_activeTool!) {
      case AnnoTool.pen:
        c.extendStroke(_normalize(e.localPosition), _pressure(e.pressure),
            timeMs: e.timeStamp.inMilliseconds);
      case AnnoTool.eraser:
        c.eraseAt(e.localPosition, size, force: _tempEraser);
      case AnnoTool.select:
        if (_selectAnchor == null) return;
        if (c.selectedIndex != null) {
          // 拖动选中笔迹：按本次事件位移增量平移
          final delta = e.localPosition - _lastSelectPos;
          c.moveSelected(delta, size);
          _lastSelectPos = _lastSelectPos + delta;
        } else {
          // 未选中：拖动中做热区预选（命中即选中，可继续拖）
          if (c.selectAt(e.localPosition, size)) {
            _lastSelectPos = e.localPosition;
          }
        }
    }
  }

  void _onUp(PointerUpEvent e) {
    if (e.kind == PointerDeviceKind.stylus ||
        e.kind == PointerDeviceKind.invertedStylus) {
      _stylusDown = false;
      _lastStylusMs = DateTime.now().millisecondsSinceEpoch;
    }
    if (_activePointer != e.pointer) return;
    final usedTool = _activeTool;
    _activePointer = null;
    _activeTool = null;
    _tempEraser = false;
    switch (usedTool) {
      case AnnoTool.pen:
        c.endStroke();
      case AnnoTool.eraser:
      case null:
        break;
      case AnnoTool.select:
        if (_selectAnchor != null) {
          final moved = (e.localPosition - _selectAnchor!).distance;
          // tap（位移 < 8px）：命中选择；未命中清除选中
          if (moved < 8) {
            c.selectAt(e.localPosition, _canvasSize);
          }
        }
        _selectAnchor = null;
    }
  }

  void _onCancel(PointerCancelEvent e) {
    if (e.kind == PointerDeviceKind.stylus ||
        e.kind == PointerDeviceKind.invertedStylus) {
      _stylusDown = false;
    }
    if (_activePointer != null && _activePointer != e.pointer) return;
    _activePointer = null;
    _activeTool = null;
    _tempEraser = false;
    c.cancelStroke();
    _selectAnchor = null;
  }

  MouseCursor _cursorForTool(AnnoTool tool) {
    switch (tool) {
      case AnnoTool.pen:
      case AnnoTool.eraser:
        return SystemMouseCursors.precise;
      case AnnoTool.select:
        return SystemMouseCursors.grab;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final canvas = Listener(
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onCancel,
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: CustomPaint(
              painter: _CommittedInkPainter(c, widget.frameFilter, ac),
              size: Size.infinite,
            ),
          ),
          RepaintBoundary(
            child: CustomPaint(
              painter: _LiveInkPainter(c, widget.frameFilter),
              size: Size.infinite,
            ),
          ),
        ],
      ),
    );
    if (!widget.interactive) return IgnorePointer(child: canvas);
    // v1.27 需求纠偏：批注模式下禁止左右滑动切题——画布不识别横向拖动，
    // 全部指针事件归书写/擦除/选择；切题仅非批注态生效（外层滚动区手势）。
    return AnimatedBuilder(
      animation: c,
      builder: (_, child) => MouseRegion(
        cursor: _cursorForTool(c.tool),
        child: child,
      ),
      child: canvas,
    );
  }
}

/// 已提交笔迹渲染器（仅在落笔完成/撤销/擦除/选择变化时重绘）
class _CommittedInkPainter extends CustomPainter {
  _CommittedInkPainter(this.controller, this.frameFilter, this.ac)
      : super(repaint: controller);

  final AppThemeColors ac;
  final AnnotationController controller;
  final String? frameFilter;

  bool _visible(InkStroke s) => frameFilter == null || s.frame == frameFilter;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in controller.strokes) {
      if (_visible(s)) _paintStroke(canvas, size, s);
    }
    // 选中笔迹：虚线包围盒 + 淡蓝底高亮（REQ-010 选择反馈；
    // v1.0.3 增强：细线不明显 → 加粗虚线 + 底色填充）
    final i = controller.selectedIndex;
    if (i != null &&
        i < controller.strokes.length &&
        _visible(controller.strokes[i])) {
      final b = controller.strokes[i].bounds();
      final rect = Rect.fromLTWH(
        b.left * size.width - 6,
        b.top * size.height - 6,
        b.width * size.width + 12,
        b.height * size.height + 12,
      );
      // 淡蓝底色填充（选中区域一目了然）
      canvas.drawRect(
        rect,
        Paint()..color = ac.accent.withOpacity(0.10),
      );
      // 虚线描边（宽 2.2 更醒目）
      canvas.drawPath(_dashRect(rect, 7, 5),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2
            ..color = ac.accent);
    }
  }

  /// 矩形虚线路径（dash 长/间隔）
  Path _dashRect(Rect rect, double dash, double gap) {
    final path = Path();
    void edge(Offset a, Offset b) {
      final len = (b - a).distance;
      var t = 0.0;
      var on = true;
      while (t < len) {
        final seg = on ? dash : gap;
        final end = (t + seg).clamp(0.0, len).toDouble();
        if (on) {
          path.moveTo(
              a.dx + (b.dx - a.dx) * (t / len), a.dy + (b.dy - a.dy) * (t / len));
          path.lineTo(
              a.dx + (b.dx - a.dx) * (end / len), a.dy + (b.dy - a.dy) * (end / len));
        }
        t = end;
        on = !on;
      }
    }
    edge(rect.topLeft, rect.topRight);
    edge(rect.topRight, rect.bottomRight);
    edge(rect.bottomRight, rect.bottomLeft);
    edge(rect.bottomLeft, rect.topLeft);
    return path;
  }

  void _paintStroke(Canvas canvas, Size size, InkStroke s) {
    final color = _strokeColor(s);
    if (s.pointCount == 1) {
      // 单点笔迹（点一下）：画圆点
      final p = s.pointAt(0);
      final paint = Paint()
        ..style = PaintingStyle.fill
        ..color = color;
      canvas.drawCircle(
          Offset(p.dx * size.width, p.dy * size.height),
          s.width > 1 ? s.width / 2 : 1,
          paint);
      return;
    }
    if (s.isEmpty) return;
    // 变宽笔迹（压感 / 速度模拟）：逐段插值绘制，见 _paintVariableStroke
    if (s.widths != null && s.widths!.length == s.pointCount) {
      _paintVariableStroke(canvas, size, s, color);
      return;
    }
    final path = Path();
    var prev = s.pointAt(0);
    path.moveTo(prev.dx * size.width, prev.dy * size.height);
    for (int i = 1; i < s.pointCount; i++) {
      final cur = s.pointAt(i);
      final mid = Offset((prev.dx + cur.dx) / 2, (prev.dy + cur.dy) / 2);
      path.quadraticBezierTo(
          prev.dx * size.width, prev.dy * size.height,
          mid.dx * size.width, mid.dy * size.height);
      prev = cur;
    }
    path.lineTo(prev.dx * size.width, prev.dy * size.height);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = s.width
      ..color = color;
    canvas.drawPath(path, paint);
  }

  /// 变宽笔迹（压感 / 速度模拟）：逐段按两端宽度画线。
  ///
  /// 控制器已把点抽稀到 ~1px 间距，圆头笔帽让相邻段自然接成连续粗细带；
  /// 段数多时仍只是一次 drawLine / 段，远低于一帧的绘制预算。
  void _paintVariableStroke(
      Canvas canvas, Size size, InkStroke s, Color color) {
    final ws = s.widths!;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;
    var prev = Offset(s.pts[0] * size.width, s.pts[1] * size.height);
    for (int i = 1; i < s.pointCount; i++) {
      final cur =
          Offset(s.pts[i * 2] * size.width, s.pts[i * 2 + 1] * size.height);
      paint.strokeWidth = ((ws[i - 1] + ws[i]) / 2).clamp(0.6, 64.0);
      canvas.drawLine(prev, cur, paint);
      prev = cur;
    }
  }

  Color _strokeColor(InkStroke s) {
    final c = Color(s.color);
    // 荧光笔半透明（REQ-008 粗头笔，划重点不遮挡内容）
    return s.penType == PenType.highlighter
        ? c.withAlpha((255 * kAnnoHighlighterAlpha).round())
        : c;
  }

  @override
  bool shouldRepaint(_CommittedInkPainter oldDelegate) =>
      oldDelegate.controller != controller ||
      oldDelegate.frameFilter != frameFilter ||
      oldDelegate.ac != ac;
}

/// 正在书写笔迹的轻量渲染器（监听独立的 liveListenable，不牵连已提交层）
class _LiveInkPainter extends CustomPainter {
  _LiveInkPainter(this.controller, this.frameFilter)
      : super(repaint: controller.liveListenable);

  final AnnotationController controller;
  final String? frameFilter;

  @override
  void paint(Canvas canvas, Size size) {
    final live = controller.liveStroke;
    if (live == null) return;
    if (frameFilter != null && live.frame != frameFilter) return;
    final c = Color(live.color);
    final color = live.penType == PenType.highlighter
        ? c.withAlpha((255 * kAnnoHighlighterAlpha).round())
        : c;
    if (live.pointCount == 1) {
      final p = live.pointAt(0);
      canvas.drawCircle(
        Offset(p.dx * size.width, p.dy * size.height),
        (live.width / 2).clamp(1.0, 24.0),
        Paint()
          ..style = PaintingStyle.fill
          ..color = color,
      );
      return;
    }
    if (live.isEmpty) return;
    if (live.widths != null && live.widths!.length == live.pointCount) {
      final ws = live.widths!;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color;
      var prev = Offset(live.pts[0] * size.width, live.pts[1] * size.height);
      for (var i = 1; i < live.pointCount; i++) {
        final cur = Offset(
            live.pts[i * 2] * size.width, live.pts[i * 2 + 1] * size.height);
        paint.strokeWidth = ((ws[i - 1] + ws[i]) / 2).clamp(0.6, 64.0);
        canvas.drawLine(prev, cur, paint);
        prev = cur;
      }
      return;
    }
    final path = Path()
      ..moveTo(live.pts[0] * size.width, live.pts[1] * size.height);
    var prev = live.pointAt(0);
    for (var i = 1; i < live.pointCount; i++) {
      final cur = live.pointAt(i);
      final mid = Offset((prev.dx + cur.dx) / 2, (prev.dy + cur.dy) / 2);
      path.quadraticBezierTo(prev.dx * size.width, prev.dy * size.height,
          mid.dx * size.width, mid.dy * size.height);
      prev = cur;
    }
    path.lineTo(prev.dx * size.width, prev.dy * size.height);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = live.width
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_LiveInkPainter oldDelegate) =>
      oldDelegate.controller != controller ||
      oldDelegate.frameFilter != frameFilter;
}
