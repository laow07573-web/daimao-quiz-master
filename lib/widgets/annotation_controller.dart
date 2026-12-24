import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../models/ink_annotation.dart';

/// 批注工具（REQ-009/010/014）
enum AnnoTool { pen, eraser, select }

/// 手写批注交互状态机（v1.0.3 手写批注）
///
/// 纯 Dart ChangeNotifier：画布与工具栏只是视图，全部编辑逻辑在此，可单测。
class AnnotationController extends ChangeNotifier {
  List<InkStroke> _strokes = const [];
  List<InkStroke> get strokes => _strokes;

  AnnoTool tool = AnnoTool.pen;
  int color = kAnnoColors.first;
  PenType penType = PenType.normal;

  /// 新绘制笔迹的坐标基准（v1.0.3 画布扩区）：
  /// 窄屏/题区画布 = 'question'；宽屏页面层画布 = 'page'。
  /// 擦除/选择也只作用于该 frame 的笔迹（存量旧笔迹在宽屏只读）。
  String activeFrame = kFrameQuestion;

  /// 选择工具当前选中笔迹下标（null = 未选中）
  int? selectedIndex;

  /// 正在绘制的笔迹（画布实时渲染，up 时并入 _strokes）
  final List<double> _livePts = [];

  /// 逐点压力（0~1，已把 0 回退成 1.0）与逐点时间戳（ms），推导粗细用
  final List<double> _livePressures = [];
  final List<int> _liveTimes = [];
  double _livePressureSum = 0;
  double _liveMinP = 1;
  double _liveMaxP = 0;
  bool _liveUsingPressure = false;

  /// 增量推导逐点宽度（避免每次 extendStroke 全量 O(N²) 重算）
  final List<double> _liveRawWidths = [];
  final List<double> _livePass1Widths = [];
  final List<double> _liveWidths = [];
  double _liveRawMinW = double.infinity;
  double _liveRawMaxW = 0;
  double _liveSmoothMinW = double.infinity;
  double _liveSmoothMaxW = 0;
  bool _liveWidthVaried = false;

  InkStroke? get liveStroke => _livePts.isEmpty
      ? null
      : InkStroke(
          pts: List.of(_livePts),
          color: color,
          width: _liveWidth(),
          widths: _liveWidthVaried ? List.of(_liveWidths) : null,
          penType: penType,
          frame: activeFrame,
        );

  double _liveWidth() {
    if (_livePressures.isEmpty) return kAnnoPenWidths[penType]!;
    final avg = _livePressureSum / _livePressures.length;
    return kAnnoPenWidths[penType]! * avg.clamp(0.5, 1.5).toDouble();
  }

  /// 全量重算当前 live 笔迹的逐点宽度（仅在压感模式切换或落笔收尾时调用，O(N)）
  void _rebuildLiveWidths() {
    final n = _livePts.length ~/ 2;
    _liveRawWidths.clear();
    _livePass1Widths.clear();
    _liveWidths.clear();
    _liveRawMinW = double.infinity;
    _liveRawMaxW = 0;
    _liveSmoothMinW = double.infinity;
    _liveSmoothMaxW = 0;
    _liveWidthVaried = false;

    if (penType == PenType.highlighter || n < 2) return;
    final baseWidth = kAnnoPenWidths[penType]!;
    _liveUsingPressure = (_liveMaxP - _liveMinP) >= kAnnoPressureVariedThreshold;

    if (_liveUsingPressure) {
      for (int i = 0; i < n; i++) {
        final w = baseWidth * (0.40 + 0.60 * _livePressures[i]);
        _liveRawWidths.add(w);
        if (w < _liveRawMinW) _liveRawMinW = w;
        if (w > _liveRawMaxW) _liveRawMaxW = w;
      }
    } else if (kAnnoSimulateWidthBySpeed && _liveTimes.length == n) {
      for (int i = 0; i < n; i++) {
        final spd = i == 0 ? _speed(_livePts, _liveTimes, 1) : _speed(_livePts, _liveTimes, i);
        final f = (kAnnoSpeedWidthMax - 0.10 * spd)
            .clamp(kAnnoSpeedWidthMin, kAnnoSpeedWidthMax);
        final w = baseWidth * f;
        _liveRawWidths.add(w);
        if (w < _liveRawMinW) _liveRawMinW = w;
        if (w > _liveRawMaxW) _liveRawMaxW = w;
      }
    } else {
      return;
    }

    _livePass1Widths.addAll(_liveRawWidths);
    if (n >= 3) {
      for (int i = 1; i < n - 1; i++) {
        _livePass1Widths[i] =
            (_liveRawWidths[i - 1] + 2 * _liveRawWidths[i] + _liveRawWidths[i + 1]) / 4;
      }
    }
    _liveWidths.addAll(_livePass1Widths);
    if (n >= 3) {
      for (int i = 1; i < n - 1; i++) {
        _liveWidths[i] =
            (_livePass1Widths[i - 1] + 2 * _livePass1Widths[i] + _livePass1Widths[i + 1]) / 4;
      }
    }
    for (final w in _liveWidths) {
      if (w < _liveSmoothMinW) _liveSmoothMinW = w;
      if (w > _liveSmoothMaxW) _liveSmoothMaxW = w;
    }
    _liveWidthVaried = (_liveSmoothMaxW - _liveSmoothMinW) >= 0.05;
  }

  /// 增量追加一个点的宽度并仅平滑尾部 4 点（O(1)），避免长笔迹卡顿。
  void _appendLiveWidth() {
    final n = _livePts.length ~/ 2;
    if (penType == PenType.highlighter || n < 2) {
      _liveWidthVaried = false;
      return;
    }
    final nowUsingPressure =
        (_liveMaxP - _liveMinP) >= kAnnoPressureVariedThreshold;
    // 刚攒齐第 2 点，或从速度模拟切换为真实压感（每笔最多一次）→ 全量构建一次
    if (_liveRawWidths.length != n - 1 || nowUsingPressure != _liveUsingPressure) {
      _rebuildLiveWidths();
      return;
    }

    final baseWidth = kAnnoPenWidths[penType]!;
    final double rawW;
    if (_liveUsingPressure) {
      rawW = baseWidth * (0.40 + 0.60 * _livePressures[n - 1]);
    } else if (kAnnoSimulateWidthBySpeed && _liveTimes.length == n) {
      final spd = _speed(_livePts, _liveTimes, n - 1);
      final f = (kAnnoSpeedWidthMax - 0.10 * spd)
          .clamp(kAnnoSpeedWidthMin, kAnnoSpeedWidthMax);
      rawW = baseWidth * f;
    } else {
      _liveWidthVaried = false;
      return;
    }

    _liveRawWidths.add(rawW);
    if (rawW < _liveRawMinW) _liveRawMinW = rawW;
    if (rawW > _liveRawMaxW) _liveRawMaxW = rawW;

    _livePass1Widths.add(rawW);
    if (n >= 3) {
      final k = n - 2;
      _livePass1Widths[k] =
          (_liveRawWidths[k - 1] + 2 * _liveRawWidths[k] + _liveRawWidths[k + 1]) / 4;
    }

    _liveWidths.add(_livePass1Widths[n - 1]);
    if (n >= 3) {
      final start = math.max(1, n - 3);
      for (int i = start; i < n - 1; i++) {
        _liveWidths[i] =
            (_livePass1Widths[i - 1] + 2 * _livePass1Widths[i] + _livePass1Widths[i + 1]) / 4;
      }
    }

    // 凸组合平滑不会扩大极差：原始极差 < 0.05 时直接 O(1) 判定无变化
    if (_liveRawMaxW - _liveRawMinW < 0.05) {
      _liveWidthVaried = false;
      return;
    }
    final checkStart = math.max(0, n - 4);
    for (int i = checkStart; i < n; i++) {
      final w = _liveWidths[i];
      if (w < _liveSmoothMinW) _liveSmoothMinW = w;
      if (w > _liveSmoothMaxW) _liveSmoothMaxW = w;
    }
    _liveWidthVaried = (_liveSmoothMaxW - _liveSmoothMinW) >= 0.05;
  }

  void _resetLive() {
    _livePts.clear();
    _livePressures.clear();
    _liveTimes.clear();
    _livePressureSum = 0;
    _liveMinP = 1;
    _liveMaxP = 0;
    _liveUsingPressure = false;
    _liveRawWidths.clear();
    _livePass1Widths.clear();
    _liveWidths.clear();
    _liveRawMinW = double.infinity;
    _liveRawMaxW = 0;
    _liveSmoothMinW = double.infinity;
    _liveSmoothMaxW = 0;
    _liveWidthVaried = false;
  }

  // ======================== 模式与批量操作 ========================

  /// 载入持久批注（切题/进入持久批注模式时）
  void loadFrom(List<InkStroke> strokes) {
    _strokes = List.of(strokes);
    _resetLive();
    selectedIndex = null;
    notifyListeners();
  }

  /// 清空全部（内存态，不落库；落库由调用方决定）
  void clearAll() {
    _strokes = const [];
    selectedIndex = null;
    notifyListeners();
  }

  void setTool(AnnoTool t) {
    tool = t;
    if (t != AnnoTool.select) selectedIndex = null;
    notifyListeners();
  }

  void setColor(int c) {
    color = c;
    notifyListeners();
  }

  void setPenType(PenType p) {
    penType = p;
    notifyListeners();
  }

  // ======================== 绘制（画布回调） ========================

  /// 笔落下（归一化坐标 p、压感 [pressure]、事件时间戳 [timeMs]）
  void beginStroke(Offset p, double pressure, {int? timeMs}) {
    if (tool != AnnoTool.pen) return;
    _resetLive();
    final clampedP = pressure.clamp(0.0, 1.0).toDouble();
    _livePts.addAll([p.dx, p.dy]);
    _livePressures.add(clampedP);
    _liveTimes.add(timeMs ?? DateTime.now().millisecondsSinceEpoch);
    _livePressureSum = clampedP;
    _liveMinP = clampedP;
    _liveMaxP = clampedP;
    notifyListeners();
  }

  /// 笔移动（归一化坐标）；点距过近抽稀（REQ-013 性能）
  void extendStroke(Offset p, double pressure, {int? timeMs}) {
    if (_livePts.isEmpty) return;
    final dx = p.dx - _livePts[_livePts.length - 2];
    final dy = p.dy - _livePts[_livePts.length - 1];
    // 归一化距离 < 0.002（约 640 宽画布上 1.3px）丢弃
    if (dx * dx + dy * dy < 0.000004) return;
    final clampedP = pressure.clamp(0.0, 1.0).toDouble();
    _livePts.addAll([p.dx, p.dy]);
    _livePressures.add(clampedP);
    _liveTimes.add(timeMs ?? DateTime.now().millisecondsSinceEpoch);
    _livePressureSum += clampedP;
    if (clampedP < _liveMinP) _liveMinP = clampedP;
    if (clampedP > _liveMaxP) _liveMaxP = clampedP;
    _appendLiveWidth();
    notifyListeners();
  }

  /// 笔抬起：并入笔迹列表（单点也保留，画成圆点）
  void endStroke() {
    if (_livePts.isEmpty) return;
    final finalWidths = penType == PenType.highlighter
        ? null
        : strokeWidths(
            pts: _livePts,
            pressures: _livePressures,
            timesMs: _liveTimes,
            baseWidth: kAnnoPenWidths[penType]!,
            simulateVelocity: kAnnoSimulateWidthBySpeed,
          );
    _strokes = [
      ..._strokes,
      InkStroke(
        pts: List.of(_livePts),
        color: color,
        width: _liveWidth(),
        widths: finalWidths,
        penType: penType,
        frame: activeFrame,
      ),
    ];
    _resetLive();
    notifyListeners();
  }

  /// 取消当前笔迹（如指针被系统取消、横向滑动意图切题）
  void cancelStroke() {
    if (_livePts.isEmpty) return;
    _resetLive();
    notifyListeners();
  }

  // ======================== 橡皮擦（REQ-009） ========================

  /// 橡皮擦经过画布像素点 p：命中即删除整条笔迹（Notability 式整笔擦除）。
  /// 只擦除当前 [activeFrame] 的笔迹（宽屏存量旧笔迹只读，不被误删）。
  bool eraseAt(Offset p, Size canvasSize) {
    if (tool != AnnoTool.eraser || _strokes.isEmpty) return false;
    const tol = 12.0;
    final before = _strokes.length;
    _strokes = _strokes
        .where((s) =>
            s.frame != activeFrame || !s.hitTest(p, tol, canvasSize))
        .toList();
    if (selectedIndex != null && selectedIndex! >= _strokes.length) {
      selectedIndex = null;
    }
    final changed = _strokes.length != before;
    if (changed) notifyListeners();
    return changed;
  }

  // ======================== 选择 / 移动（REQ-010/012） ========================

  /// 选择工具 tap：命中笔迹则选中，否则取消选中。返回是否命中。
  /// 只选择当前 [activeFrame] 的笔迹（存量旧笔迹宽屏只读）。
  bool selectAt(Offset p, Size canvasSize) {
    if (tool != AnnoTool.select) return false;
    const tol = 16.0;
    for (int i = _strokes.length - 1; i >= 0; i--) {
      final s = _strokes[i];
      if (s.frame == activeFrame && s.hitTest(p, tol, canvasSize)) {
        selectedIndex = i;
        notifyListeners();
        return true;
      }
    }
    if (selectedIndex != null) {
      selectedIndex = null;
      notifyListeners();
    }
    return false;
  }

  /// 选择工具拖动：平移选中笔迹（dx/dy 像素增量）
  void moveSelected(Offset delta, Size canvasSize) {
    if (tool != AnnoTool.select || selectedIndex == null) return;
    final i = selectedIndex!;
    if (i < 0 || i >= _strokes.length) {
      selectedIndex = null;
      return;
    }
    final dx = canvasSize.width == 0 ? 0.0 : delta.dx / canvasSize.width;
    final dy = canvasSize.height == 0 ? 0.0 : delta.dy / canvasSize.height;
    _strokes = [..._strokes];
    _strokes[i] = _strokes[i].translate(dx, dy);
    notifyListeners();
  }

  /// 删除选中笔迹
  void deleteSelected() {
    final i = selectedIndex;
    if (i == null || i < 0 || i >= _strokes.length) {
      selectedIndex = null;
      return;
    }
    _strokes = [..._strokes]..removeAt(i);
    selectedIndex = null;
    notifyListeners();
  }

  /// 选中笔迹的包围盒（归一化），无选中返回 null
  Rect? get selectedBounds {
    final i = selectedIndex;
    if (i == null || i < 0 || i >= _strokes.length) return null;
    return _strokes[i].bounds();
  }
}

/// 批注固定四色（REQ-007）
const List<int> kAnnoColors = [
  0xFFE53935, // 红
  0xFF1E88E5, // 蓝
  0xFF43A047, // 绿
  0xFF212121, // 黑
];

/// 笔型基准宽度（逻辑像素，REQ-008）
const Map<PenType, double> kAnnoPenWidths = {
  PenType.fine: 1.5,
  PenType.normal: 3.0,
  PenType.highlighter: 10.0,
};

/// 荧光笔透明度（粗头半透明，划重点不遮挡内容）
const double kAnnoHighlighterAlpha = 0.35;

/// 无压感设备是否用「速度模拟」笔迹粗细。
///
/// 背景（v1.29 数位板压感修复）：Flutter 3.24 的 Windows 嵌入层
/// （flutter_window.cc）只处理 device_kind == mouse 的指针事件、且
/// flutter_windows_view.cc 从不填 FlutterPointerEvent.pressure，
/// 所以在 Windows 上 PointerEvent.pressure 恒为 0。真压感要另做原生
/// Wintab/WM_POINTER 桥；在没法拿到压力时用速度模拟，至少让慢写变粗、
/// 快写变细（与真实笔触的观感方向一致）。
const bool kAnnoSimulateWidthBySpeed = true;

/// 判定「真实压感」的压力极差阈值：极差小于该值视为压力恒定（鼠标/无压感驱动）
const double kAnnoPressureVariedThreshold = 0.06;

/// 速度模拟的宽度系数区间（慢画最粗、快画最细）
const double kAnnoSpeedWidthMin = 0.82;
const double kAnnoSpeedWidthMax = 1.18;

/// 由逐点压力/时间推导逐点宽度（逻辑像素）。
///
/// 三种情况：
/// 1. 压力有起伏（极差 ≥ [kAnnoPressureVariedThreshold]）：按压力线性映射，
///    压力 1.0 = 基准宽度，压力越低越细（最低 0.4 倍）——真实压感笔走这条；
/// 2. 压力恒定且 [simulateVelocity]：按相邻点速度模拟，慢画变粗、快画变细
///    （[kAnnoSpeedWidthMin] ~ [kAnnoSpeedWidthMax] 倍）；
/// 3. 其余（点数 < 2、无时间戳、宽度差不足 0.05px）→ null，调用方用整条统一宽度。
///
/// 导出为顶层函数便于单测（不依赖 ChangeNotifier）。
List<double>? strokeWidths({
  required List<double> pts,
  required List<double> pressures,
  List<int> timesMs = const [],
  required double baseWidth,
  bool simulateVelocity = true,
}) {
  final n = pts.length ~/ 2;
  if (n < 2) return null;

  double minP = 1, maxP = 0;
  for (int i = 0; i < n; i++) {
    final p = (i < pressures.length ? pressures[i] : 1.0).clamp(0.0, 1.0);
    if (p < minP) minP = p;
    if (p > maxP) maxP = p;
  }

  final widths = List<double>.filled(n, baseWidth);
  if (maxP - minP >= kAnnoPressureVariedThreshold) {
    // 真实压感：压力 1.0 → 基准宽度，0 → 0.4 倍
    for (int i = 0; i < n; i++) {
      final p = (i < pressures.length ? pressures[i] : 1.0).clamp(0.0, 1.0);
      widths[i] = baseWidth * (0.40 + 0.60 * p);
    }
  } else if (simulateVelocity && timesMs.length == n) {
    // 速度模拟：归一化坐标下的「每秒移动量」，越大越细
    double speedAt(int i) {
      if (i == 0) return n > 1 ? _speed(pts, timesMs, 1) : 0;
      return _speed(pts, timesMs, i);
    }

    for (int i = 0; i < n; i++) {
      final f = (kAnnoSpeedWidthMax - 0.10 * speedAt(i))
          .clamp(kAnnoSpeedWidthMin, kAnnoSpeedWidthMax);
      widths[i] = baseWidth * f;
    }
  } else {
    return null;
  }

  _smoothWidths(widths);

  var wMin = double.infinity, wMax = 0.0;
  for (final w in widths) {
    if (w < wMin) wMin = w;
    if (w > wMax) wMax = w;
  }
  // 几乎没有变化（如匀速直线）→ 不值得存逐点宽度
  return (wMax - wMin) < 0.05 ? null : widths;
}

double _speed(List<double> pts, List<int> timesMs, int i) {
  final dx = pts[i * 2] - pts[i * 2 - 2];
  final dy = pts[i * 2 + 1] - pts[i * 2 - 1];
  final dist = math.sqrt(dx * dx + dy * dy);
  final dt = (timesMs[i] - timesMs[i - 1]).abs();
  return dt <= 0 ? 0 : dist * 1000 / dt;
}

/// 3 点滑动平均（跑两遍），避免宽度沿笔迹抖动
void _smoothWidths(List<double> widths) {
  if (widths.length < 3) return;
  for (int pass = 0; pass < 2; pass++) {
    final prev = List<double>.of(widths);
    for (int i = 1; i < widths.length - 1; i++) {
      widths[i] = (prev[i - 1] + 2 * prev[i] + prev[i + 1]) / 4;
    }
  }
}
