import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';

/// 近一年趋势：学习量行情图（单图叠加正确率虚线）。
///
/// 用户需求（2026-10-08 原话）：「开盘价和收盘价用昨天最高刷题量替代，收盘价用
/// 今日刷题量替代，比昨天低就是红色，比昨天高就是绿色。影线就不要了；正确率用
/// 虚线折线表示，图层在柱状图之上，把刷题量和正确率做到一张图里。坐标轴不应
/// 跟随滑动，要固定在原处，上面的数值要根据显示的内容变化。」
///
/// 于是这里的约定是：
/// - 柱体：开盘 = 前一自然日的最终刷题量（日累计量单调不减，所以「昨天最高」就是
///   它当天的最终值），收盘 = 今日刷题量；涨绿、跌红、持平或缺前一天用中性细柱；
///   不画影线。缺前一天数据时不伪造开盘价。
/// - 正确率：虚线折线，绘制顺序在所有柱体之后（图层压在柱体之上），用右侧
///   0..100 的独立百分比刻度（窄屏可隐藏右侧刻度）。
/// - 坐标轴：画在固定位置，不参与平移/缩放；纵轴刻度随**当前可视范围**的数据重算，
///   所以拖动后刻度数值会跟着变。
/// - 视口渲染：只绘制可视范围内的那几天（另加相邻一天用于虚线接续），不是把整块
///   大画布缩小——这是为了保证 365 天数据下拖动依然跟手。
/// - 交互：横向连续拖动 + 双指/滚轮缩放（以焦点为中心，带边界）；默认窗口锚定在
///   **最新数据**那一端（见 _TrendChartState._anchorToLatest），否则打开看到的是
///   一年前那段空白。点击某天通过 [onDaySelected] 回调。
///
/// days 元素为 `{date: DateTime, total: int, accuracy: double}`，按时间升序。
class TrendChart extends StatefulWidget {
  const TrendChart({
    super.key,
    required this.days, // [{date: DateTime, total: int, accuracy: double}]
    this.checkInThreshold = 50,
    this.onDaySelected,
  });

  final List<Map<String, dynamic>> days;
  final int checkInThreshold;
  final ValueChanged<Map<String, dynamic>>? onDaySelected;

  @override
  State<TrendChart> createState() => _TrendChartState();
}

/// 把按时间升序的日数据按「7 天一周」从**尾部对齐**分页。
///
/// 语义由 test/trend_chart_test.dart 锁定（改动前先读那份测试）：
/// - 每页恒 7 天，最后一页的最后一天 = 数据最后一天；
/// - 不足 7 天时整段作为单页；
/// - 其余情况**头部不足一周的碎片会被丢弃**（30 天 → 4 页，前 2 天不要）。
///   注意 7 ≤ n < 14 时只会得到 1 页、丢掉 n-7 天：这是「每页必须整周、
///   才能与自然周列对齐」的代价，不是 off-by-one；
/// - 趋势图现在改成了连续视口（见 [_TrendChartState]：一屏内拖动 + 缩放），
///   生产代码已不再调用本函数，保留它是为了不破坏既有测试与外部调用方。
List<List<Map<String, dynamic>>> chunkDays(List<Map<String, dynamic>> days) {
  final pages = <List<Map<String, dynamic>>>[];
  if (days.isEmpty) return pages;
  final n = days.length;
  if (n < 7) {
    pages.add(List.of(days));
    return pages;
  }
  // 尾部对齐：起点 = n % 7（0 表示恰好整周，不丢任何数据）
  for (var i = n % 7; i < n; i += 7) {
    pages.add(days.sublist(i, math.min(i + 7, n)));
  }
  return pages;
}

/// 整数刻度步长：把原始步长规整到 1 / 2 / 5 × 10ⁿ 档。
///
/// 例：2.5 → 5、7 → 10、101 → 200；非正输入返回 1（调用方约定先取 max(raw, 1)）。
double niceStep(double raw) {
  if (raw <= 0) return 1;
  final exp = (math.log(raw) / math.ln10).floor();
  final base = math.pow(10, exp).toDouble();
  final frac = raw / base;
  if (frac <= 1) return 1 * base;
  if (frac <= 2) return 2 * base;
  if (frac <= 5) return 5 * base;
  return 10 * base;
}

/// 把实色 [base] 按强度 [strength]（0..1）混到 [surface] 上，得到一档实色。
///
/// 为什么档位用实色而不是 `withOpacity`：墨黑主题的强调色接近中性，
/// 透明度叠底会退化成灰阶、三档分不出来（见测试里的「墨黑主题修复」）。
/// 另外当 base 的饱和度落在 (0, 0.16) 这段「接近灰」的区间时，会补一点饱和度
/// （0.18 + 0.22×t，沿用 base 的色相），避免档位之间只剩明度差、显得发灰。
Color levelShade(Color base, Color surface, double strength) {
  final t = strength.clamp(0.0, 1.0);
  final mixed = Color.lerp(surface, base, t)!;
  final baseHsl = HSLColor.fromColor(base);
  if (baseHsl.saturation == 0 || baseHsl.saturation >= 0.16) return mixed;
  return HSLColor.fromColor(mixed)
      .withHue(baseHsl.hue)
      .withSaturation((0.18 + 0.22 * t).clamp(0.0, 1.0))
      .toColor();
}

/// 正确率三档配色：≥80 强档 / ≥60 中档 / <60 危险档（都是实色档位）。
Color accuracyTierColor(double rate, AppThemeColors ac) {
  if (rate >= 80) return levelShade(ac.accent, ac.surface, 0.75);
  if (rate >= 60) return levelShade(ac.accent, ac.surface, 0.45);
  return levelShade(ac.danger, ac.surface, 0.75);
}

/// 刻度数字：整数不带小数位，否则保留 1 位。
String _formatNumber(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

/// 默认可视窗口（最近 [span] 天）在 `dayCount` 天数据里的起点。
///
/// 图表默认要停在**最新数据**这一端：days 按时间升序、末尾是今天，从 0 开始看
/// 等于打开就是一年前那段空白（真机反馈「趋势图不显示数据」）。抽成纯函数便于
/// 回归测试，见 test/trend_chart_test.dart。
double latestWindowStart(int dayCount, double span) {
  if (dayCount <= 0) return 0;
  final s = span.clamp(1.0, dayCount.toDouble());
  return math.max(0.0, dayCount - s);
}

/// 瑞士版行情图配色（2026-10-19 改）：柱体只用墨色——涨=实块、跌=同色 35%、
/// 持平=细标记，方向靠柱体的上下位置读出来；正确率虚线用唯一的强调红。
/// 不再保留任何独立色板常量，颜色一律从 [AppThemeColors] 取，深浅主题都自洽。

/// 柱体宽度：始终取「一天所占宽度」的固定比例，所以无论放大缩小，
/// 柱与柱的间距都是等比恒定的（用户反馈放大后柱子孤零零、间距忽大忽小）。
double candleWidthFor(double slotWidth) =>
    slotWidth <= 0 ? 1.0 : math.max(1.0, slotWidth * 0.62);

/// 最小可视窗口（天）：再放大就只剩几根巨大的柱子，没有信息量了。
const double minTrendSpan = 7;

class _TrendChartState extends State<TrendChart> {
  /// 可视窗口起点（数组下标，可为小数）。
  ///
  /// 由 [_anchorToLatest] 初始化到「最新数据」这一端：days 按时间升序排列
  /// （末尾是今天），默认从 0 看等于打开就是一年前那段空白，要一路往右拖
  /// 才能看到最近的数据——真机反馈「趋势图不显示数据」就是这个原因。
  double _start = 0;

  /// 可视窗口宽度（天）。默认最近一个月，可缩放 [minTrendSpan]..days.length。
  double _span = 30;

  /// 手势开始时的窗口快照 + 起点焦点位置。
  double? _gestureStart;
  double? _gestureSpan;
  double? _gestureFocalX;

  /// 派生数据缓存：只随 days 变化重算一次（绘制期一律 O(1) 查表）。
  TrendDerived _derived = TrendDerived.of(const []);
  List<Map<String, dynamic>>? _derivedFor;

  TrendDerived get derived {
    if (!identical(_derivedFor, widget.days)) {
      _derivedFor = widget.days;
      _derived = TrendDerived.of(widget.days);
    }
    return _derived;
  }

  /// 被点选的日期（画竖向指示线 + 高亮），null = 未选中。
  int? _selectedIndex;
  int? _prevSelectedIndex;

  double get _maxSpan => math.max(1, widget.days.length.toDouble());

  /// 把可视窗口贴到最新一端（数据末尾 = 今天）。
  ///
  /// 只在数据长度变化时调用：用户手动平移之后刷新（长度不变）不该把他弹回去。
  void _anchorToLatest() {
    final n = widget.days.length;
    if (n == 0) return;
    _span = _span.clamp(
        math.min(minTrendSpan, n).toDouble(), math.max(1, n).toDouble());
    _start = latestWindowStart(n, _span);
  }

  @override
  void initState() {
    super.initState();
    _anchorToLatest();
  }

  @override
  void didUpdateWidget(TrendChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 统计页首帧是空列表、取数完成后才变成 365 天，这里必须重新锚定。
    if (widget.days.length != oldWidget.days.length) {
      _anchorToLatest();
      _selectedIndex = null;
    }
  }

  void _clamp() {
    final lo = math.min(minTrendSpan, _maxSpan);
    _span = _span.clamp(lo, _maxSpan);
    _start = _start.clamp(0.0, math.max(0.0, widget.days.length - _span));
  }

  void _zoom(double factor, double focalX, double width) {
    if (widget.days.isEmpty) return;
    final old = _span;
    final next = (old / factor)
        .clamp(math.min(minTrendSpan, _maxSpan), _maxSpan)
        .toDouble();
    final at = _start + (focalX / math.max(1, width)) * old;
    setState(() {
      _span = next;
      _start = at - (focalX / math.max(1, width)) * next;
      _clamp();
    });
  }

  /// 单指拖动与双指缩放共用一个识别器。
  ///
  /// 之前同时挂了 onScale* 和 onHorizontalDrag*，两个识别器在手势竞技场里互抢：
  /// 捏合经常被判成横向拖动，用户反馈"缩放非常不灵敏、容易误触成左右滑动"。
  /// 现在只留 onScale*，用「焦点锚定的同一个数据点」同时表达缩放与平移。
  void _onScaleStart(ScaleStartDetails d) {
    _gestureStart = _start;
    _gestureSpan = _span;
    _gestureFocalX = d.localFocalPoint.dx;
  }

  void _onScaleUpdate(ScaleUpdateDetails d, double width) {
    if (_gestureStart == null || _gestureSpan == null) return;
    final w = math.max(1.0, width);
    final focal = d.localFocalPoint.dx / w;
    final anchorFocal = (_gestureFocalX ?? d.localFocalPoint.dx) / w;
    // 手势开始时焦点下的那个数据点，要一直待在手指下面：
    //   anchor = 起始窗口里焦点对应的数据下标
    //   缩放 + 平移一次算完，所以双指捏合与单指拖动都跟手
    final anchor = _gestureStart! + anchorFocal * _gestureSpan!;
    setState(() {
      _span = (_gestureSpan! / d.scale)
          .clamp(math.min(minTrendSpan, _maxSpan), _maxSpan);
      _start = anchor - focal * _span;
      _clamp();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.days.isEmpty) {
      return const SizedBox(height: 200, child: Center(child: Text('暂无数据')));
    }
    final ac = AppThemeColors.of(context);
    // 「全序列只有不到 2 天数据」时折线画不出来，展示空态。
    // 注意必须按全量 widget.days 判断而非仅按当前平移/缩放窗口，否则用户拖到
    // 空白时段时交互手势层会被空态替换掉，永久锁死、拖不回有数据的区间。
    var totalActiveDays = 0;
    for (final day in widget.days) {
      if (((day['total'] as num?)?.toInt() ?? 0) > 0) {
        totalActiveDays++;
        if (totalActiveDays >= 2) break;
      }
    }
    if (totalActiveDays < 2) {
      return SizedBox(
        height: 200,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.show_chart_rounded, size: 28, color: ac.border),
              const SizedBox(height: MaoSpace.xs),
              Text('这段时间还没有足够的记录',
                  style:
                      MaoType.captionStyle.copyWith(color: ac.textSecondary)),
              const SizedBox(height: 2),
              Text('刷几天题就能看到趋势了',
                  style: MaoType.microStyle.copyWith(color: ac.textTertiary)),
            ],
          ),
        ),
      );
    }
    final first = _clampedDate(_start.round());
    final last = _clampedDate((_start + _span - 1).round());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 顶部元信息行：日期窗口 + 清晰图例（刷题量柱 + 正确率曲线）
        Row(
          children: [
            Expanded(
              child: Text(
                '${first.month}/${first.day} – ${last.month}/${last.day} · 共 ${_span.round()} 天',
                style: MaoType.microStyle.copyWith(color: ac.textTertiary),
              ),
            ),
            Container(
              width: 8,
              height: 8,
              color: ac.textPrimary.withOpacity(0.24),
              margin: const EdgeInsets.only(right: 4),
            ),
            Text('题量',
                style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
            const SizedBox(width: MaoSpace.sm),
            Container(
              width: 12,
              height: 2,
              color: ac.accent,
              margin: const EdgeInsets.only(right: 4),
            ),
            Text('正确率',
                style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 200,
          child: LayoutBuilder(builder: (context, c) {
            return Listener(
              key: const ValueKey('trend_interactive_viewer'),
              onPointerSignal: (e) {
                if (e is PointerScrollEvent) {
                  // 必须走 pointerSignalResolver 并只由本图表消费：否则外层
                  // SingleChildScrollView 会同时拿到滚轮信号，表现为「在图上一
                  // 滚，整页跟着上下滑」。
                  GestureBinding.instance.pointerSignalResolver
                      .register(e, (event) {
                    final ev = event as PointerScrollEvent;
                    _zoom(ev.scrollDelta.dy > 0 ? 0.9 : 1.1,
                        ev.localPosition.dx, c.maxWidth);
                  });
                }
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onScaleStart: _onScaleStart,
                onScaleUpdate: (d) => _onScaleUpdate(d, c.maxWidth),
                onTapUp: (d) {
                  final p = TrendViewport(
                      size: Size(c.maxWidth, 200),
                      count: widget.days.length,
                      start: _start,
                      span: _span,
                      chartMax: derived.chartMax);
                  final i = p.indexAt(d.localPosition.dx);
                  if (i >= 0 && i < widget.days.length) {
                    final hasData =
                        ((widget.days[i]['total'] as num?)?.toDouble() ?? 0) >
                            0;
                    setState(() {
                      _prevSelectedIndex = _selectedIndex;
                      _selectedIndex = hasData ? i : null;
                    });
                    if (hasData) widget.onDaySelected?.call(widget.days[i]);
                  }
                },
                child: RepaintBoundary(
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(
                      end: _selectedIndex?.toDouble() ?? -1.0,
                    ),
                    duration: MaoMotion.effective(
                      context,
                      (_selectedIndex == null || _prevSelectedIndex == null)
                          ? Duration.zero
                          : MaoMotion.stateChange,
                    ),
                    curve: MaoMotion.vernierCurve,
                    builder: (context, animatedSel, _) => CustomPaint(
                      painter: _TrendPainter(
                        days: widget.days,
                        derived: derived,
                        start: _start,
                        span: _span,
                        selectedIndex: _selectedIndex,
                        crosshairPosition:
                            _selectedIndex != null && animatedSel >= 0
                                ? animatedSel
                                : null,
                        ac: ac,
                        checkInThreshold: widget.checkInThreshold,
                      ),
                      size: Size.infinite,
                    ),
                  ),
                ),
              ),
            );
          }),
        ),
      ],
    );
  }

  /// 把可视窗口内的下标安全映射回日期（越界时夹到数据两端）。
  DateTime _clampedDate(int index) {
    final i = index.clamp(0, widget.days.length - 1);
    return widget.days[i]['date'] as DateTime;
  }
}

/// 日期键：'YYYY-MM-DD'（与热力图/统计同口径）。
String trendDayKey(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// 行情绘制用的派生数据（**每帧只算一次**）。
///
/// 性能背景：此前 painter 每帧都对每天调用一次 [previousDayTotal]，而后者是
/// 线性遍历 days —— 365 天时等于每帧 13 万次比较（O(n²)），统计页上半部
/// （概览 + 趋势图）滚动明显掉帧，下半部分不卡就是这个原因。
/// 现在把「日期 → 当日总量」索引与纵轴上限预先算好，绘制期一律 O(1) 查表。
@immutable
class TrendDerived {
  const TrendDerived._(this.byDay, this.chartMax);

  /// 'YYYY-MM-DD' → 当日最终刷题量
  final Map<String, double> byDay;

  /// 纵轴上限（含前一天开盘值，向上取整留 15% 余量）
  final double chartMax;

  factory TrendDerived.of(List<Map<String, dynamic>> days) {
    final byDay = <String, double>{};
    for (final d in days) {
      final date = d['date'];
      if (date is! DateTime) continue;
      byDay[trendDayKey(date)] = (d['total'] as num?)?.toDouble() ?? 0;
    }
    var max = 1.0;
    for (final d in days) {
      final date = d['date'];
      if (date is! DateTime) continue;
      final close = byDay[trendDayKey(date)] ?? 0;
      final open = byDay[trendDayKey(DateTime(date.year, date.month, date.day)
          .subtract(const Duration(days: 1)))];
      if (close > max) max = close;
      if (open != null && open > max) max = open;
    }
    return TrendDerived._(byDay, math.max(20, (max * 1.15).ceilToDouble()));
  }

  /// 某天的开盘价（= 前一自然日最终刷题量）。缺前一天数据时返回 null，
  /// 不伪造开盘价——柱体改用中性标记。
  double? openFor(DateTime date) =>
      byDay[trendDayKey(DateTime(date.year, date.month, date.day)
          .subtract(const Duration(days: 1)))];
}

/// 返回某日期前一日的最终刷题量；缺少前一天数据时返回 null，不伪造开盘价。
///
/// 保留公开签名（测试与其他调用方在用）。绘制热路径请改用 [TrendDerived]，
/// 避免每次调用都线性扫描。
double? previousDayTotal(List<Map<String, dynamic>> days, DateTime date) {
  final target = trendDayKey(DateTime(date.year, date.month, date.day)
      .subtract(const Duration(days: 1)));
  for (final d in days) {
    final x = d['date'];
    if (x is DateTime && trendDayKey(x) == target) {
      return (d['total'] as num?)?.toDouble() ?? 0;
    }
  }
  return null;
}

@immutable
class TrendViewport {
  const TrendViewport(
      {required this.size,
      required this.count,
      required this.start,
      required this.span,
      required this.chartMax});
  final Size size;
  final int count;
  final double start;
  final double span;
  final double chartMax;
  static const leftPad = 38.0, rightPad = 38.0, topPad = 14.0, bottomPad = 30.0;
  Rect get rect => Rect.fromLTRB(
      leftPad,
      topPad,
      math.max(leftPad, size.width - rightPad),
      math.max(topPad, size.height - bottomPad));
  double x(double index) => rect.left + ((index - start) / span) * rect.width;
  double y(double value) =>
      rect.bottom - (value / chartMax).clamp(0.0, 1.0) * rect.height;
  int indexAt(double dx) => (start + ((dx - rect.left) / rect.width) * span)
      .round()
      .clamp(0, count - 1);
}

class _TrendPainter extends CustomPainter {
  _TrendPainter(
      {required this.days,
      required this.start,
      required this.span,
      required this.selectedIndex,
      this.crosshairPosition,
      required this.ac,
      required this.checkInThreshold,
      required this.derived});
  final List<Map<String, dynamic>> days;

  /// 预计算的日期索引与全局纵轴上限（每帧复用，绘制期 O(1)）。
  final TrendDerived derived;
  final double start, span;
  final int? selectedIndex;
  final double? crosshairPosition;
  final AppThemeColors ac;
  final int checkInThreshold;

  /// 当前可视窗口内动态纵轴上限：取可视日最大题量按 niceStep 规整，
  /// 避免窗口里只有几题却被一年前的 300 题峰值压扁。
  double _visibleMax(int lo, int hi) {
    var maxV = 0.0;
    for (var i = lo; i <= hi; i++) {
      final v = (days[i]['total'] as num?)?.toDouble() ?? 0;
      if (v > maxV) maxV = v;
    }
    if (maxV <= 0) return math.max(10.0, derived.chartMax);
    final rawStep = math.max(1.0, (maxV * 1.15) / 2);
    final step = niceStep(rawStep);
    return math.max(step * 2, 10.0);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (days.isEmpty) return;
    final lo = math.max(0, start.floor() - 1);
    final hi = math.min(days.length - 1, (start + span).ceil() + 1);
    final visLo = math.max(0, start.floor());
    final visHi = math.min(days.length - 1, (start + span - 1).ceil());
    final chartMax = _visibleMax(visLo, visHi);

    final vp = TrendViewport(
        size: size,
        count: days.length,
        start: start,
        span: span,
        chartMax: chartMax);

    // 1) 极轻水平网格：底部基线实线，50%/100% 极细虚线，减少视觉压迫
    final baseLine = Paint()
      ..color = ac.border
      ..strokeWidth = 1.0;
    final subtleGrid = Paint()
      ..color = ac.border.withOpacity(0.55)
      ..strokeWidth = 0.7;
    canvas.drawLine(
        Offset(vp.rect.left, vp.rect.bottom),
        Offset(vp.rect.right, vp.rect.bottom),
        baseLine);
    for (final ratio in const [0.5, 1.0]) {
      final y = vp.rect.bottom - ratio * vp.rect.height;
      _dash(canvas, Offset(vp.rect.left, y), Offset(vp.rect.right, y),
          subtleGrid, dash: 3, gap: 4);
    }

    canvas.save();
    canvas.clipRect(vp.rect.inflate(1));

    // 2) 每日刷题量柱状图（从 0 基线稳健生长）
    //    常规日用低存在感柔和墨灰，避免抢走正确率曲线主角地位；
    //    达到打卡阈值日顶缘落一条 2px 清晰墨冠；选中日抬深为实墨。
    final slotWidth = vp.rect.width / math.max(1e-6, span);
    final barWidth = candleWidthFor(slotWidth).clamp(2.5, 18.0);
    final activePts = <(int, Offset, double)>[];

    final barFillPaint = Paint()..style = PaintingStyle.fill;
    final barCapPaint = Paint()..style = PaintingStyle.fill;
    for (var i = lo; i <= hi; i++) {
      final d = days[i];
      final total = (d['total'] as num?)?.toDouble() ?? 0;
      if (total <= 0) continue;

      final x = vp.x(i.toDouble());
      final topY = vp.y(total).clamp(vp.rect.top, vp.rect.bottom - 2.0);
      final isSelected = selectedIndex == i;
      final hitGoal = total >= checkInThreshold;

      final barRect = Rect.fromLTRB(
        x - barWidth / 2,
        topY,
        x + barWidth / 2,
        vp.rect.bottom,
      );
      barFillPaint.color = isSelected
          ? ac.textPrimary.withOpacity(0.82)
          : hitGoal
              ? ac.textPrimary.withOpacity(0.32)
              : ac.textPrimary.withOpacity(0.18);
      canvas.drawRect(barRect, barFillPaint);

      // 柱顶 1.5px 精密平冠：让矮柱子也有清晰顶边读数
      barCapPaint.color = isSelected
          ? ac.textPrimary
          : ac.textPrimary.withOpacity(hitGoal ? 0.65 : 0.35);
      canvas.drawRect(
        Rect.fromLTRB(barRect.left, topY, barRect.right,
            math.min(topY + 1.5, vp.rect.bottom)),
        barCapPaint,
      );

      final acc =
          ((d['accuracy'] as num?)?.toDouble() ?? 0).clamp(0.0, 100.0);
      final ay = vp.rect.bottom - (acc / 100.0) * vp.rect.height;
      activePts.add((i, Offset(x, ay), acc));
    }

    // 3) 选中日的竖向游标指示线（画在柱体之上、正确率曲线之下）
    final crossPos = crosshairPosition ?? selectedIndex?.toDouble();
    if (crossPos != null && crossPos >= lo && crossPos <= hi) {
      final sx = vp.x(crossPos);
      canvas.drawLine(
        Offset(sx, vp.rect.top),
        Offset(sx, vp.rect.bottom),
        Paint()
          ..color = ac.accent.withOpacity(0.35)
          ..strokeWidth = 1.0,
      );
    }

    // 4) 正确率连续平滑曲线（跨有记录日连贯绘制，不再因隔天未刷题断成碎片）
    //    连续相邻日走实线，跨空窗日用柔和虚线桥接，真实区分「连续趋势」与「跨日桥接」。
    if (activePts.isNotEmpty) {
      // 4a. 曲线下方极淡面积光晕（仅在相邻/近距点间铺一层 8% 强调色，增强节奏层次）
      if (activePts.length >= 2) {
        final fullCurve = Path()..moveTo(activePts.first.$2.dx, activePts.first.$2.dy);
        for (var k = 0; k < activePts.length - 1; k++) {
          final p0 = activePts[math.max(0, k - 1)].$2;
          final p1 = activePts[k].$2;
          final p2 = activePts[k + 1].$2;
          final p3 = activePts[math.min(activePts.length - 1, k + 2)].$2;
          _appendSmoothCubic(fullCurve, p1, p2, p0, p3);
        }
        final areaPath = Path.from(fullCurve)
          ..lineTo(activePts.last.$2.dx, vp.rect.bottom)
          ..lineTo(activePts.first.$2.dx, vp.rect.bottom)
          ..close();
        final areaPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              ac.accent.withOpacity(0.11),
              ac.accent.withOpacity(0.0),
            ],
          ).createShader(vp.rect);
        canvas.drawPath(areaPath, areaPaint);

        // 4b. 分段画线：间隔 ≤ 2 天走实心平滑贝塞尔曲线；跨长空窗走轻虚线桥接
        final solidLine = Paint()
          ..color = ac.accent
          ..strokeWidth = 2.0
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.square;
        final bridgeLine = Paint()
          ..color = ac.accent.withOpacity(0.55)
          ..strokeWidth = 1.4
          ..style = PaintingStyle.stroke;

        for (var k = 0; k < activePts.length - 1; k++) {
          final idx1 = activePts[k].$1;
          final idx2 = activePts[k + 1].$1;
          final p0 = activePts[math.max(0, k - 1)].$2;
          final p1 = activePts[k].$2;
          final p2 = activePts[k + 1].$2;
          final p3 = activePts[math.min(activePts.length - 1, k + 2)].$2;
          final seg = smoothSegment(p1, p2, p0, p3);
          if (idx2 - idx1 <= 2) {
            canvas.drawPath(seg, solidLine);
          } else {
            _dashPath(canvas, seg, bridgeLine, dash: 4, gap: 4);
          }
        }
      }

      // 4c. 每个有记录日落一枚精致纸底描边数据方点（选中日放大为实心强调方点）
      final dotFill = Paint()..color = ac.surface;
      final dotStroke = Paint()
        ..color = ac.accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6;
      final selectedFill = Paint()..color = ac.accent;
      final showAllDots = activePts.length <= 36;

      for (final item in activePts) {
        final idx = item.$1;
        final pt = item.$2;
        final isSel = selectedIndex == idx;
        if (isSel) {
          canvas.drawRect(
            Rect.fromCenter(center: pt, width: 7, height: 7),
            selectedFill,
          );
          canvas.drawRect(
            Rect.fromCenter(center: pt, width: 11, height: 11),
            Paint()
              ..color = ac.accent.withOpacity(0.28)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.0,
          );
        } else if (showAllDots) {
          final r = Rect.fromCenter(center: pt, width: 5, height: 5);
          canvas.drawRect(r, dotFill);
          canvas.drawRect(r, dotStroke);
        }
      }
    }

    canvas.restore();

    // 5) 固定坐标轴刻度（左侧题量 0 / 50% / max；右侧正确率 0% / 50% / 100%）
    _text(canvas, '0', Offset(4, vp.rect.bottom - 7), ac.textTertiary);
    _text(canvas, _formatNumber(vp.chartMax / 2),
        Offset(2, vp.rect.top + vp.rect.height / 2 - 6), ac.textTertiary);
    _text(canvas, _formatNumber(vp.chartMax), Offset(2, vp.rect.top - 5),
        ac.textSecondary);
    _text(canvas, '100%', Offset(vp.rect.right + 4, vp.rect.top - 5),
        ac.accent.withOpacity(0.85));
    _text(canvas, '50%',
        Offset(vp.rect.right + 6, vp.rect.top + vp.rect.height / 2 - 6),
        ac.textTertiary);
    _text(canvas, '0%', Offset(vp.rect.right + 8, vp.rect.bottom - 7),
        ac.textTertiary);

    // 6) 横轴日期刻度（按实际绘图区像素宽度动态算最大刻度数，防窄屏标签碰撞重叠；单次 layout）
    final maxTicks = (vp.rect.width / 48).floor().clamp(3, 6);
    final step = math.max(1, (span / (maxTicks - 1)).ceil()).toInt();
    final first = start.ceil(), last = (start + span).floor();
    var lastRightEdge = -1e9;
    final tickStyle = TextStyle(
      fontFamily: 'MiSans',
      fontSize: MaoType.micro,
      fontFeatures: MaoType.tabular,
      color: ac.textSecondary,
    );
    for (var i = math.max(first, lo); i <= math.min(last, hi); i += step) {
      final d = days[i]['date'] as DateTime;
      final label = '${d.month}/${d.day}';
      final tp = TextPainter(
        text: TextSpan(text: label, style: tickStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      final w = tp.width;
      final cx = vp.x(i.toDouble())
          .clamp(vp.rect.left + w / 2, vp.rect.right - w / 2);
      final leftEdge = cx - w / 2;
      if (leftEdge >= lastRightEdge + 6) {
        lastRightEdge = cx + w / 2;
        tp.paint(canvas, Offset(cx - w / 2, vp.rect.bottom + 6));
      }
      tp.dispose();
    }
  }

  void _dash(Canvas c, Offset a, Offset b, Paint p,
      {double dash = 4, double gap = 4}) {
    final d = b - a, n = d.distance;
    if (n == 0) return;
    final u = d / n;
    final stride = dash + gap;
    for (var t = 0.0; t < n; t += stride) {
      c.drawLine(a + u * t, a + u * math.min(t + dash, n), p);
    }
  }

  void _dashPath(Canvas c, Path path, Paint p,
      {double dash = 4, double gap = 4}) {
    final stride = dash + gap;
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += stride) {
        c.drawPath(
            metric.extractPath(d, math.min(d + dash, metric.length)), p);
      }
    }
  }

  void _text(Canvas c, String s, Offset p, Color color, {bool center = false}) {
    final tp = TextPainter(
        text: TextSpan(
            text: s,
            style: TextStyle(
                fontFamily: 'MiSans',
                fontSize: MaoType.micro,
                fontFeatures: MaoType.tabular,
                color: color)),
        textDirection: TextDirection.ltr)
      ..layout();
    tp.paint(c, Offset(center ? p.dx - tp.width / 2 : p.dx, p.dy));
    tp.dispose();
  }

  @override
  bool shouldRepaint(covariant _TrendPainter old) =>
      old.days != days ||
      old.derived != derived ||
      old.start != start ||
      old.span != span ||
      old.selectedIndex != selectedIndex ||
      old.crosshairPosition != crosshairPosition ||
      old.checkInThreshold != checkInThreshold ||
      old.ac != ac;
}

/// 两点间的 Catmull-Rom → 三次贝塞尔平滑段；控制点钳在两点包围盒内，不过冲。
///
/// 行情图本身改用逐日直线段（离散的每日数据画成曲线会伪造中间趋势），
/// 本函数保留给其他调用方与测试复用，签名保持稳定。
Path smoothSegment(Offset p1, Offset p2, Offset p0, Offset p3) {
  final path = Path()..moveTo(p1.dx, p1.dy);
  _appendSmoothCubic(path, p1, p2, p0, p3);
  return path;
}

void _appendSmoothCubic(Path path, Offset p1, Offset p2, Offset p0, Offset p3) {
  var c1 = p1 + (p2 - p0) / 6;
  var c2 = p2 - (p3 - p1) / 6;
  final loY = math.min(p1.dy, p2.dy);
  final hiY = math.max(p1.dy, p2.dy);
  final loX = math.min(p1.dx, p2.dx);
  final hiX = math.max(p1.dx, p2.dx);
  c1 = Offset(c1.dx.clamp(loX, hiX), c1.dy.clamp(loY, hiY));
  c2 = Offset(c2.dx.clamp(loX, hiX), c2.dy.clamp(loY, hiY));
  path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, p2.dx, p2.dy);
}
