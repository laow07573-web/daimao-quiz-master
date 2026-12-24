import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../kit/mj_kit.dart';
import 'guide_controller.dart';
import 'guide_step.dart';

/// 互动式引导遮罩层（由 [GuideHost] 挂在 Navigator 之上）
///
/// 每一步都打在**真实控件**上：四块遮罩夹出一个洞，洞里的控件照常可点。
/// 用户点高亮处跳进二级页面时，[GuideController] 会把引导带到新页面，
/// 这里只负责跟着重新找目标、落定高亮。
class GuideTour extends StatefulWidget {
  const GuideTour({super.key, required this.controller});

  final GuideController controller;

  @override
  State<GuideTour> createState() => _GuideTourState();
}

class _GuideTourState extends State<GuideTour>
    with SingleTickerProviderStateMixin {
  /// 锚点就绪前的重试间隔
  static const Duration _retryEvery = Duration(milliseconds: 100);

  /// 多久之内找不到锚点算「还在加载 / 用户还没进那一页」，
  /// 这段时间气泡提示「点高亮处继续」
  static const int _waitingTries = 40; // ≈ 4s

  /// 重试上限（≈ 90s）：跨页面引导要等用户自己动手点进二级页，
  /// 不能几秒找不到目标就放弃
  static const int _maxTries = 900;

  /// 落定后跟随滚动/窗口缩放的巡检间隔（用户滚一下，洞要跟着走）
  static const Duration _followEvery = Duration(milliseconds: 300);

  /// 气泡高度估算值：只用来挑「放洞上面还是下面」；
  /// 真实定位用 top/bottom 锚定，与气泡实际高度无关。
  static const double _bubbleEstHeight = 208;

  Rect? _hole;
  Timer? _retry;
  Timer? _follow;
  int _tries = 0;

  /// 本步最终落在哪个锚点上（可能是备选锚点之一），跟随巡检复用它
  String? _anchorId;

  /// 上一次量到的矩形：连续两次一致才落定（躲开异步数据引起的位移）
  Rect? _lastMeasured;
  String? _lastMeasuredId;

  /// 本步是否已经做过「滚进视区」
  bool _revealed = false;

  /// 首帧前不能 setState，也读不到 MediaQuery：先用字段接住，build 后再校准
  bool _built = false;
  Size? _screen;
  EdgeInsets _safe = EdgeInsets.zero;

  /// 上一次见到的步号 / 路由世代：控制器是同一个实例，
  /// 只能自己记住旧值才能判断「变了」
  late int _lastIndex;
  late int _lastRouteEpoch;

  GuideController get _guide => widget.controller;
  GuideStep get _step => _guide.step;

  @override
  void initState() {
    super.initState();
    // 控制器必须在 initState 建好：late final 的惰性初始化若被 dispose 触发，
    // createTicker 会去问已失效的祖先（TickerMode），测试里直接断言失败。
    _holeCtrl = AnimationController(
      vsync: this,
      duration: MaoMotion.slow,
      value: 1,
    );
    _lastIndex = _guide.index;
    _lastRouteEpoch = _guide.routeEpoch;
    _prepare();
  }

  @override
  void didUpdateWidget(GuideTour oldWidget) {
    super.didUpdateWidget(oldWidget);
    final index = _guide.index;
    final epoch = _guide.routeEpoch;
    if (index != _lastIndex) {
      _lastIndex = index;
      _lastRouteEpoch = epoch;
      _prepare();
      return;
    }
    if (epoch != _lastRouteEpoch) {
      _lastRouteEpoch = epoch;
      // 路由变了（用户跳进了二级页 / 返回）：重测，当前锚点可能已经不可见
      _tries = 0;
      _revealed = false;
      _lastMeasured = null;
      _lastMeasuredId = null;
      _anchorId = null;
      _measureSoon();
    }
  }

  @override
  void dispose() {
    _retry?.cancel();
    _follow?.cancel();
    _holeCtrl.dispose();
    super.dispose();
  }

  // ── 遮罩洞的位置过渡 ──
  //
  // 2026-10-10 动效评审：原来用 5 个 `AnimatedPositioned` 动 left/top/width/height，
  // 等于每帧重新布局（评审记为必修项）。现在改为**一个 CustomPaint 画遮罩与描边**，
  // 布局完全静止，只有洞的矩形在动——动画期间的每一帧都只是重绘。
  late final AnimationController _holeCtrl;
  Rect? _holeFrom;
  Rect? _holeTo;

  /// 当前正在显示的洞（过渡中为插值结果）
  Rect? get _animatedHole {
    final to = _holeTo;
    if (to == null) return null;
    final from = _holeFrom;
    if (from == null) return to;
    final t = MaoMotion.emphasized.transform(_holeCtrl.value);
    return Rect.lerp(from, to, t) ?? to;
  }

  void _setHole(Rect? r) {
    if (!mounted) return;
    if (!_built) {
      _hole = r;
      _holeFrom = r;
      _holeTo = r;
      return;
    }
    setState(() {
      _hole = r;
      // 从「当前显示位置」开始，而不是从上一个目标位置——连点下一步时不会跳回
      _holeFrom = _animatedHole ?? r?.deflate(6);
      _holeTo = r;
      _holeCtrl.duration = MaoMotion.effective(context, MaoMotion.slow);
      if (_holeCtrl.duration == Duration.zero) {
        _holeCtrl.value = 1;
      } else {
        _holeCtrl.forward(from: 0);
      }
    });
  }

  /// 进入当前步：清状态、必要时切 Tab，然后等一帧再测量
  void _prepare() {
    _retry?.cancel();
    _follow?.cancel();
    _tries = 0;
    _lastMeasured = null;
    _lastMeasuredId = null;
    _anchorId = null;
    _revealed = false;
    // 保留上一处高亮作过渡起点，量到新控件前暂时关闭点透。

    final tab = _step.tab;
    if (tab != null && tab != _guide.currentTab) {
      // 帧后再请求切页：initState 里同步 setState 到祖先会炸
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _guide.requestTab(tab);
      });
    }
    _measureSoon();
  }

  void _measureSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _measure();
    });
  }

  /// 读锚点矩形并落定高亮洞；一切「还没有」都按节奏重试
  void _measure() {
    final ids = _step.anchorIds;
    if (ids.isEmpty) {
      _setHole(null); // 本步没有可指的控件
      return;
    }
    // IndexedStack 的未选中页每帧照常布局 → 锚点矩形一直存在，只是用户看不见。
    // 必须等「本步该在的 Tab 已经选中」再量，否则会把洞打到别的页面上。
    if (_step.tab != null && _guide.currentTab != _step.tab) {
      _retryLater();
      return;
    }
    // 备选锚点：主锚点此刻不在（例如错题本还是空态）就退到下一个
    String? found;
    Rect? r;
    for (final id in ids) {
      final candidate = _guide.registry.rectOf(id);
      if (candidate != null) {
        found = id;
        r = candidate;
        break;
      }
    }
    if (found == null || r == null) {
      _retryLater();
      return;
    }
    // 目标在列表下方时先滚进视区（零时长立即定位，避免量到滚动中途的矩形）
    if (!_revealed && !_fullyVisible(r)) {
      _revealed = true;
      final ctx = _guide.registry.contextOf(found);
      if (ctx != null) {
        unawaited(Scrollable.ensureVisible(ctx,
            alignment: 0.5, duration: Duration.zero));
      }
      _retryLater();
      return;
    }
    _anchorId = found;
    // 异步数据 / 路由转场会让控件位移：连续两次量到同一矩形才算稳定
    if (_lastMeasured != r || _lastMeasuredId != found) {
      _lastMeasured = r;
      _lastMeasuredId = found;
      _retryLater();
      return;
    }
    final visible = _visiblePart(r);
    if (visible == null) {
      _retryLater();
      return;
    }
    // 稍微放大一圈：留出可点边距，也避免描边切着控件边缘
    _setHole(visible.inflate(MaoSpace.xxs));
    _startFollow();
  }

  void _retryLater() {
    _tries++;
    if (_tries == _waitingTries && _hole != null) _setHole(null);
    // 路由变化当时没判成功的那次前进：新页面异步加载完（锚点出现）就补上
    _guide.tickPendingFollow();
    if (_tries > _maxTries) {
      // 兜底：目标始终不出现就保持居中气泡——说明照讲，绝不卡住用户。
      //（也不拿屏幕外的矩形打洞：洞必须落在看得见的地方。）
      _setHole(null);
      return;
    }
    _retry?.cancel();
    _retry = Timer(_retryEvery, () {
      if (mounted) _measure();
    });
  }

  /// 落定后继续盯着锚点：用户滚动列表 / 缩放窗口时洞要跟着走
  void _startFollow() {
    _follow?.cancel();
    _follow = Timer.periodic(_followEvery, (_) {
      if (!mounted) return;
      final id = _anchorId;
      if (id == null) return;
      if (_step.tab != null && _guide.currentTab != _step.tab) return;
      final r = _guide.registry.rectOf(id);
      final visible = r == null ? null : _visiblePart(r);
      if (visible == null) {
        // 落定的锚点没了（例如错题本由空态变成了有数据）：重新挑锚点
        if (_step.anchorIds.length > 1) {
          _measure();
        } else {
          _setHole(null);
        }
        return;
      }
      final next = visible.inflate(MaoSpace.xxs);
      if (next != _hole) _setHole(next);
    });
  }

  /// 目标是否完整落在可视区内（不完整就先滚一下）
  bool _fullyVisible(Rect r) {
    final size = _screen;
    if (size == null) return false;
    final area =
        Rect.fromLTRB(0, _safe.top, size.width, size.height - _safe.bottom);
    return area.contains(r.topLeft) && area.contains(r.bottomRight);
  }

  /// 锚点在可视区内的部分；只露一角就返回 null（这种高亮没有意义）
  Rect? _visiblePart(Rect r) {
    final size = _screen;
    if (size == null) return null;
    final area =
        Rect.fromLTRB(0, _safe.top, size.width, size.height - _safe.bottom);
    final inter = r.intersect(area);
    if (inter.width < 40 || inter.height < 24) return null;
    return inter;
  }

  /// 气泡左下角的状态提示：让用户始终知道「现在该做什么」
  String _hint() {
    if (_hole != null) {
      return _step.awaitAction ? '点高亮处继续，我们跟着你走' : '高亮处可直接点';
    }
    if (_step.anchorIds.isEmpty) return '读完点右边继续';
    if (_tries <= _waitingTries) return '点高亮处继续';
    // 导航步没有「下一步」按钮，兜底提示就不能再让人去找它
    return _step.awaitAction ? '入口暂未出现，可结束引导' : '入口暂未出现，可继续下一步';
  }

  void _next() => _guide.next();

  void _skip() => unawaited(_guide.skip());

  @override
  Widget build(BuildContext context) {
    _built = true;
    final ac = AppThemeColors.of(context);
    final media = MediaQuery.of(context);
    return LayoutBuilder(
      builder: (context, constraints) =>
          _overlay(context, ac, media.copyWith(size: constraints.biggest)),
    );
  }

  Widget _overlay(
      BuildContext context, AppThemeColors ac, MediaQueryData media) {
    _screen = media.size;
    _safe = media.padding;

    final hole = _hole;
    // 中性黑遮罩（不用画布色：浅色主题下画布色等于白色蒙版，压不暗）
    const scrim = MaoScrim.guide;

    return Stack(
      children: [
        if (hole == null)
          const Positioned.fill(child: _ScrimBlock(color: scrim))
        else
          // 一个自定义绘制层扛下遮罩 + 洞 + 描边：
          // · 布局静止（Positioned.fill），只有洞的矩形在动 → 动画期间纯重绘；
          // · _HolePunch 让**洞内不参与命中**，高亮处的真实控件照常可点，
          //   洞外仍然吃掉点击（与原来 4 块遮罩的行为一致）。
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _holeCtrl,
              builder: (context, _) {
                final animated = _animatedHole;
                if (animated == null) {
                  return const _ScrimBlock(color: scrim);
                }
                return _HolePunch(
                  hole: _anchorId == null ? Rect.zero : animated.intersect(hole),
                  child: CustomPaint(
                    painter: _SpotlightPainter(
                      hole: animated,
                      scrim: scrim,
                      ringColor: ac.accent,
                      ringWidth: MaoLine.width + 0.5,
                      radius: MaoRadius.large,
                    ),
                  ),
                );
              },
            ),
          ),
        _bubble(context, ac, media),
      ],
    );
  }

  Widget _bubble(
      BuildContext context, AppThemeColors ac, MediaQueryData media) {
    final step = _step;
    final total = _guide.steps.length;
    final index = _guide.index;
    final hole = _hole;
    final available = media.size.height - media.padding.vertical;
    final roomBelow = media.size.height - media.padding.bottom -
        (hole?.bottom ?? 0) - MaoSpace.md * 2;
    final roomAbove = (hole?.top ?? 0) - media.padding.top - MaoSpace.md * 2;
    final dockAbove = hole != null &&
        roomBelow < _bubbleEstHeight && roomAbove > roomBelow;
    final maxHeight = available - MaoSpace.md * 2;
    final card = MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              MJTag('第 ${index + 1} 步 / 共 $total 步', tone: MJTagTone.accent),
              const Spacer(),
              // 跳过永远可用：引导不能把人困住
              MJButton(
                label: '结束引导',
                kind: MJButtonKind.ghost,
                dense: true,
                onPressed: _skip,
              ),
            ],
          ),
          const SizedBox(height: MaoSpace.sm),
          TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0, end: (index + 1) / total),
            duration: MaoMotion.effective(context, MaoMotion.overlay),
            curve: Curves.easeOutCubic,
            builder: (_, progress, __) => LinearProgressIndicator(
              value: progress,
              minHeight: 3,
              color: ac.accent,
              backgroundColor: ac.surfaceAlt,
            ),
          ),
          const SizedBox(height: MaoSpace.sm),
          Text(step.title,
              style: MaoType.h2Style.copyWith(
                  fontWeight: FontWeight.w600, color: ac.textPrimary)),
          const SizedBox(height: MaoSpace.xxs + 2),
          Text(step.body,
              style: MaoType.bodyStyle
                  .copyWith(height: 1.7, color: ac.textSecondary)),
          const SizedBox(height: MaoSpace.md),
          Row(
            children: [
              Expanded(
                child: Text(
                  _hint(),
                  style: MaoType.microStyle.copyWith(color: ac.textTertiary),
                ),
              ),
              // 导航步（awaitAction）不给「下一步」：这一步的进展是用户真的点进去，
              // 一键跳过只会把他带到「页面还没打开」的下一步去。跳过仍在右上角。
              if (!step.awaitAction) ...[
                const SizedBox(width: MaoSpace.xs),
                MJButton(
                  label: step.nextLabel ?? (index == total - 1 ? '完成' : '下一步'),
                  icon: index == total - 1
                      ? Icons.check_rounded
                      : Icons.arrow_forward,
                  dense: true,
                  onPressed: _next,
                ),
              ],
            ],
          ),
        ],
      ),
    );

    return Positioned.fill(
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(MaoSpace.md),
          child: AnimatedAlign(
            alignment: dockAbove ? Alignment.topCenter : Alignment.bottomCenter,
            duration: MaoMotion.effective(context, MaoMotion.overlay),
            curve: Curves.easeOutCubic,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 380,
                maxHeight: math.max(1.0, maxHeight),
              ),
              child: Material(
                type: MaterialType.transparency,
                child: SingleChildScrollView(
                  child: TweenAnimationBuilder<double>(
                    key: ValueKey(_guide.chapter.id),
                    tween: Tween(begin: 0, end: 1),
                    duration: MaoMotion.effective(context, MaoMotion.overlay),
                    curve: Curves.easeOutCubic,
                    builder: (_, t, child) => Opacity(
                      opacity: t,
                      child: Transform.translate(
                        offset: Offset(0, (dockAbove ? -16 : 16) * (1 - t)),
                        child: child,
                      ),
                    ),
                    child: card,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 遮罩块：吞掉点击（洞以外的误触不该穿透到界面）；
/// 洞内不铺遮罩，所以高亮处的真实控件照常可点。
class _ScrimBlock extends StatelessWidget {
  const _ScrimBlock({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: ColoredBox(color: color),
    );
  }
}

/// 命中层：**洞内放行、洞外吃掉点击**。
///
/// 这是把「四块遮罩夹出洞」换成「一个绘制层」时必须补回的一环——原来洞内不含任何
/// 遮罩 widget，点击自然落到下层真实控件；现在遮罩是一整块，就得靠命中测试把洞挖掉。
class _HolePunch extends SingleChildRenderObjectWidget {
  const _HolePunch({required this.hole, required super.child});

  final Rect hole;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHolePunch(hole);

  @override
  void updateRenderObject(BuildContext context, _RenderHolePunch renderObject) {
    renderObject.hole = hole;
  }
}

class _RenderHolePunch extends RenderProxyBox {
  _RenderHolePunch(this._hole);

  Rect _hole;

  set hole(Rect value) {
    if (value == _hole) return;
    _hole = value;
    markNeedsPaint();
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (_hole.contains(position)) return false; // 洞内放行给下层真实控件
    return super.hitTest(result, position: position);
  }

  @override
  bool hitTestSelf(Offset position) => true; // 洞外由遮罩自己吃掉
}

/// 遮罩 + 洞 + 描边，一次画完。
///
/// 用 even-odd 填充规则挖洞：一个铺满的大矩形 + 一个洞的圆角矩形，
/// 奇偶规则下重叠区被挖空——比 saveLayer + BlendMode.clear 便宜，也不用裁剪。
class _SpotlightPainter extends CustomPainter {
  _SpotlightPainter({
    required this.hole,
    required this.scrim,
    required this.ringColor,
    required this.ringWidth,
    required this.radius,
  });

  final Rect hole;
  final Color scrim;
  final Color ringColor;
  final double ringWidth;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final full = Path()..addRect(Offset.zero & size);
    final cut = Path()
      ..addRRect(RRect.fromRectAndRadius(hole, Radius.circular(radius)));
    final mask = Path.combine(PathOperation.difference, full, cut);
    canvas.drawPath(mask, Paint()..color = scrim);
    // 洞的强调描边
    canvas.drawRRect(
      RRect.fromRectAndRadius(hole, Radius.circular(radius)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ringWidth
        ..color = ringColor,
    );
  }

  @override
  bool shouldRepaint(covariant _SpotlightPainter old) =>
      old.hole != hole || old.scrim != scrim || old.ringColor != ringColor;
}
