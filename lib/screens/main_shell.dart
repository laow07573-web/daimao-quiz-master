import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../main.dart' show appRouteObserver;
import '../services/app_state.dart';
import '../services/theme_service.dart';
import '../services/update_service.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_controller.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/mao_top_bar.dart';
import '../widgets/update_dialog.dart';
import 'home_screen.dart';
import 'guide_hub_screen.dart';
import 'import_preview_screen.dart';
import 'profile_tab.dart';
import 'quick_start_screen.dart';
import 'settings_hub_screen.dart';
import 'stats_tab.dart';

/// 主壳：底部四 Tab（首页/开始/统计/我的）
///
/// 「开始」= 快速开始（原首页快速操作区独立成页）：首页只负责「看」，
/// 开始页只负责「做」——开始刷题 / 题库管理 / 错题本 / 导入。
/// IndexedStack 保活；切 Tab 回调刷新
/// （首页 refreshWeeklyStats、统计 StatsTabState.refresh）
/// v1.31 宽屏重设计：窗口宽 ≥ 840dp（PC/平板横屏）改用 64px 顶部导航，
/// 左侧整列让给首页书架；手机与平板竖屏保留底部导航。
/// 两种形态共用保活与刷新逻辑。
/// v1.28.2：首启互动式引导由根节点的 `GuideHost` 负责遮罩，
/// 这里只上报 Tab 状态、把切页能力交给引导，并按 [startTour] 启动。
class MainShell extends StatefulWidget {
  const MainShell({super.key, this.startTour = false});

  /// 首启插播互动式引导（启动页按 `GuideService` 的标记传入）。
  /// 默认 false：既有调用点与测试都按「不插播」走。
  final bool startTour;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell>
    with SingleTickerProviderStateMixin, RouteAware {
  /// 取证/诊断入口：--dart-define=MAOJUAN_GOTO=stats 启动直达统计页。
  /// 仅在显式构建参数下生效，正常包不受影响。
  static const String _goto = String.fromEnvironment('MAOJUAN_GOTO');

  int _index = _goto == 'stats' ? 2 : 0;

  /// 懒挂载已访问的 Tab，避免启动闪屏切换瞬间同时构建 4 个 Tab 并触发 30+ SQLite 查询。
  late final Set<int> _mountedTabs = {_index};

  /// 切页动画结束后待执行的延迟刷新（避免动画期 SQLite 查询 + setState 撞帧）。
  int? _pendingRefreshTab;

  /// 缓存平台判定，避免动画 tick 每帧查询 Theme.of(context)。
  bool _isDesktop = false;

  /// 切页方向：向右切（index 变大）从右侧进，向左切从左侧进。
  /// 只用于 1.2% 的位移，不参与布局。
  int _slideDir = 1;

  // 四个 Tab 各挂 GlobalKey：内容层淡入的 key 随 _index 换血重建时，
  // 页面状态随 GlobalKey 迁移（保活语义不丢，见 [_buildPages]）。
  final GlobalKey _homeKey = GlobalKey();
  final GlobalKey _quickStartKey = GlobalKey();
  final GlobalKey<StatsTabState> _statsKey = GlobalKey<StatsTabState>();
  final GlobalKey _profileKey = GlobalKey();

  /// 引导控制器（挂在根节点；首帧后拿到并接线）
  GuideController? _guide;

  /// 切 Tab 的内容层过渡进度（0→1）。
  ///
  /// 为什么用控制器而不是「TweenAnimationBuilder + ValueKey(_index)」：
  /// 换血式 key 会让 IndexedStack 整棵子树重建——四个 Tab 里含热力图（371 格）
  /// 与趋势图，等于每次切页都重建全部页面，实测就是切页卡顿的来源。
  /// 现在孩子（IndexedStack）作为 AnimatedBuilder 的 child 缓存，动画 tick
  /// 只改透明度/位移，不触发页面重建。
  late final AnimationController _pageAnim;
  late final CurvedAnimation _pageCurved;
  late final Animation<double> _pageFade;

  /// 后台更新检查（绝不在导入/刷题/引导期间打扰用户）。
  Timer? _updateDelayTimer;
  Timer? _updateRetryTimer;
  AppUpdateInfo? _pendingUpdate;
  String? _pendingUpdateCurrentVersion;
  bool _showingUpdateDialog = false;
  bool _updateCheckedThisSession = false;
  bool _updatePromptedThisSession = false;
  bool _prevImportActive = false;
  AppState? _boundAppState;
  ModalRoute<dynamic>? _subscribedRoute;

  void _onAppStateForUpdate() {
    final s = _boundAppState;
    if (s == null || !mounted) return;
    final active = s.importTaskActive;
    if (_prevImportActive && !active && s.pendingImportResult == null) {
      _updateRetryTimer?.cancel();
      _updateRetryTimer = Timer(const Duration(milliseconds: 400), () {
        if (mounted) _maybeShowUpdateDialog();
      });
    }
    _prevImportActive = active;
  }

  @override
  void initState() {
    super.initState();
    _pageAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      value: 1,
    );
    _pageAnim.addStatusListener(_onPageAnimStatus);
    _pageCurved = CurvedAnimation(parent: _pageAnim, curve: MaoMotion.fluidOut);
    _pageFade = Tween<double>(begin: 0.45, end: 1.0).animate(_pageCurved);
    // 帧后再接线：引导要等主壳首帧布局落定才能量锚点矩形，
    // 也顺带避开在 initState 里访问 InheritedWidget
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _bindGuide();
      _scheduleSilentUpdateCheck();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isDesktop = isDesktopPlatform(context);
    final route = ModalRoute.of(context);
    if (route != null && route != _subscribedRoute) {
      if (_subscribedRoute != null) {
        appRouteObserver.unsubscribe(this);
      }
      _subscribedRoute = route;
      appRouteObserver.subscribe(this, route);
    }
    final appState = context.read<AppState>();
    if (!identical(appState, _boundAppState)) {
      _boundAppState?.removeListener(_onAppStateForUpdate);
      _boundAppState = appState;
      _prevImportActive = appState.importTaskActive;
      appState.addListener(_onAppStateForUpdate);
    }
  }

  @override
  void didPopNext() {
    // 用户从刷题/导入/设置返回主壳时，如先前已检测到新版本且未弹过，延时 400ms 安全补弹
    if (_pendingUpdate != null && !_updatePromptedThisSession) {
      _updateRetryTimer?.cancel();
      _updateRetryTimer = Timer(const Duration(milliseconds: 400), () {
        if (mounted) _maybeShowUpdateDialog();
      });
    }
  }

  void _scheduleSilentUpdateCheck() {
    if (_updateCheckedThisSession || UpdateService.shouldSkipAutoCheck) return;
    _updateDelayTimer?.cancel();
    _updateDelayTimer = Timer(const Duration(milliseconds: 2500), () {
      if (mounted) unawaited(_checkUpdateSilently());
    });
  }

  Future<void> _checkUpdateSilently() async {
    if (_updateCheckedThisSession || !mounted) return;
    _updateCheckedThisSession = true;
    final res = await UpdateService.instance.checkForUpdate(manual: false);
    if (!mounted) return;
    if (res.status == UpdateCheckStatus.available && res.info != null) {
      _pendingUpdate = res.info;
      _pendingUpdateCurrentVersion = res.currentVersion;
      _maybeShowUpdateDialog();
    }
  }

  void _maybeShowUpdateDialog() {
    if (!mounted ||
        _pendingUpdate == null ||
        _showingUpdateDialog ||
        _updatePromptedThisSession ||
        _showingImportResult) {
      return;
    }
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return;
    if (_guide?.active ?? false) return;
    final appState = context.read<AppState>();
    if (appState.importTaskActive || appState.pendingImportResult != null) {
      return;
    }
    final info = _pendingUpdate!;
    final curVer = _pendingUpdateCurrentVersion ?? UpdateService.instance.currentVersion;
    _showingUpdateDialog = true;
    _updatePromptedThisSession = true;
    _pendingUpdate = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        _showingUpdateDialog = false;
        return;
      }
      final curRoute = ModalRoute.of(context);
      final state = context.read<AppState>();
      if (curRoute == null ||
          !curRoute.isCurrent ||
          (_guide?.active ?? false) ||
          state.importTaskActive ||
          state.pendingImportResult != null ||
          _showingImportResult) {
        // 竞态下回退为待弹状态，等下次返回主壳或导入结束再补弹
        _showingUpdateDialog = false;
        _updatePromptedThisSession = false;
        _pendingUpdate = info;
        return;
      }
      showAppUpdateDialog(
        context,
        info,
        currentVersion: curVer,
      ).whenComplete(() {
        _showingUpdateDialog = false;
      });
    });
  }

  void _onPageAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && _pendingRefreshTab != null) {
      final tab = _pendingRefreshTab;
      _pendingRefreshTab = null;
      if (tab == 2 && _index == 2 && mounted) {
        _statsKey.currentState?.refresh();
      }
    }
  }

  /// 把「切 Tab 的能力」交给引导，并上报当前 Tab / 按需启动首启新版导览中心
  void _bindGuide() {
    final guide = GuideScope.maybeOf(context);
    if (guide != null) {
      _guide = guide;
      guide.attachTabSwitcher(_select);
      guide.setCurrentTab(_index);
    }
    if (widget.startTour) {
      // 新版引导：直接打开交互式全功能导览中心，彻底弃用旧版打洞高亮遮罩
      Navigator.of(context)
          .push<int>(
        MaterialPageRoute(
          builder: (_) => const GuideHubScreen(isFirstRun: true),
        ),
      )
          .then((targetTab) {
        if (mounted && targetTab != null) {
          _select(targetTab);
        }
      });
    }
  }

  @override
  void dispose() {
    _updateDelayTimer?.cancel();
    _updateRetryTimer?.cancel();
    _boundAppState?.removeListener(_onAppStateForUpdate);
    _boundAppState = null;
    if (_subscribedRoute != null) {
      appRouteObserver.unsubscribe(this);
      _subscribedRoute = null;
    }
    _guide?.attachTabSwitcher(null);
    _pageAnim.removeStatusListener(_onPageAnimStatus);
    _pageCurved.dispose();
    _pageAnim.dispose();
    super.dispose();
  }

  /// v1.27 后台导入：完成提示弹窗防重复标志。
  bool _showingImportResult = false;

  /// v1.27 后台导入：导入结束时弹「导入完成」提示。
  /// 仅当主页处于栈顶时弹（刷题/导入等页面在上层时不打扰，
  /// 返回后自动补弹）；弹窗仅一次（消费后清除）。
  void _maybeShowImportResult(AppState appState) {
    if (_showingImportResult) return;
    if (appState.pendingImportResult == null) return;
    // 用户已取消的任务：静默丢弃完成提示与解析结果，不打扰
    //（clearPreview 会 notifyListeners，不能在 build 里同步调用，挪到帧后）
    if (MJImportTask.discarded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        appState.consumeImportResult();
        appState.clearPreview();
        MJImportTask.discarded = false;
      });
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 引导播放中不弹导入结果：弹窗会盖住引导，用户也没法边看引导边处理；
      // 结果留在待消费状态，引导结束后下一次 build 自然补弹。
      if (!mounted || _showingImportResult || (_guide?.active ?? false)) return;
      final route = ModalRoute.of(context);
      if (route == null || !route.isCurrent) return;
      final result = appState.consumeImportResult();
      if (result == null) return;
      _showingImportResult = true;
      final isPreviewKind =
          result.success && result.kind == ImportTaskKind.docxParse;
      showMaoDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(result.success ? '导入完成' : '导入未完成'),
          content: Text(result.message),
          actions: [
            if (isPreviewKind)
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const ImportPreviewScreen()),
                  );
                },
                child: const Text('去预览'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(isPreviewKind ? '稍后' : '知道了'),
            ),
          ],
        ),
      ).whenComplete(() {
        if (mounted) setState(() => _showingImportResult = false);
      });
    });
  }

  void _select(int i) {
    if (i == _index) return;
    MaoHaptics.selection();
    _slideDir = i > _index ? 1 : -1;
    // 2026-10-09 用户要求：「切入其他页面的时候就不要显示这个提示了」。
    // SnackBar 挂在 root ScaffoldMessenger 上，切 Tab 不会自己消失——而它讲的
    // 往往是上一个页面的上下文（例如开始页的「先勾选要刷的题库」），跟到别的
    // 页面只会让人莫名其妙。这里连同排队中的一起清掉。
    ScaffoldMessenger.of(context).clearSnackBars();
    setState(() {
      _index = i;
      _mountedTabs.add(i);
    });
    // 内容层过渡：桌面端更短促利落（140ms），移动端/平板 180ms 丝滑阻尼
    final switchDur = _isDesktop
        ? const Duration(milliseconds: 140)
        : const Duration(milliseconds: 180);
    _pageAnim.duration = MaoMotion.effective(context, switchDur);
    // 上报给引导：某一步正等着用户自己点到这个 Tab
    _guide?.setCurrentTab(i);
    _pendingRefreshTab = i == 2 ? 2 : null;
    if (_pageAnim.duration == Duration.zero) {
      _pageAnim.value = 1;
      if (_pendingRefreshTab == 2) {
        _pendingRefreshTab = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _index == 2) _statsKey.currentState?.refresh();
        });
      }
    } else {
      _pageAnim.forward(from: 0);
    }
  }

  /// 内容层：IndexedStack 保活 + 切 Tab 淡入并轻微横向落位。
  ///
  /// 关键：IndexedStack 作为 [AnimatedBuilder] 的 child 传入——动画 tick 只重建
  /// 外层 Opacity/FractionalTranslation，四个页面（含热力图与趋势图）不会被重建；
  /// 之前用 ValueKey 换血触发重建，切页会卡。
  /// 四个一级页面的**实例缓存**。
  ///
  /// 2026-10-09 真机反馈「一级页面切换明显卡顿」的真根因：切 Tab 会 setState，
  /// 而此前 children 是在 `_buildPages` 里**现场构造**的——每次 setState 都生成
  /// 四个新的页面 widget，Element 只能逐个 update，于是**四个页面（含统计页的
  /// 热力图 371 格与趋势图）全部 rebuild**。动画 tick 本身很轻，卡的是切换那一帧。
  ///
  /// 把列表缓存成同一个 List 实例后，children 的元素是 identical 的，
  /// Flutter 走「widget 未变」的快速路径，切页只换 IndexedStack 的 index。
  late final List<Widget> _pages = [
    HomeScreen(key: _homeKey, onOpenQuickStart: () => _select(1)),
    QuickStartScreen(key: _quickStartKey),
    StatsTab(key: _statsKey, isTransitioning: () => _pageAnim.isAnimating),
    ProfileTab(key: _profileKey),
  ];

  /// 切页：用 [FadeTransition] 而不是 AnimatedBuilder + Opacity。
  ///
  /// 后者每帧都要重建整棵树（builder 返回新 Opacity widget），前者只改
  /// RenderAnimatedOpacity 的层不重建 widget —— 150ms 内能省掉十几次全树 build。
  /// 半透明期仍会有 saveLayer，所以下面这层 RepaintBoundary 不能删。
  Widget _buildPages(BuildContext context) => ClipRect(
        child: FadeTransition(
          // FadeTransition 直接走 RenderAnimatedOpacity 合成层，不触发逐帧 widget rebuild
          opacity: _pageFade,
          child: AnimatedBuilder(
            animation: _pageCurved,
            child: IndexedStack(
              index: _index,
              children: [
                for (var i = 0; i < _pages.length; i++)
                  _mountedTabs.contains(i)
                      ? RepaintBoundary(
                          child: TickerMode(
                            enabled: _index == i,
                            child: _pages[i],
                          ),
                        )
                      : const SizedBox.shrink(),
              ],
            ),
            builder: (context, child) {
              if (!_pageAnim.isAnimating && _pageAnim.value >= 1.0) {
                return child!;
              }
              final t = _pageCurved.value;
              return Transform.translate(
                // 禁用整页缩放避免 Skia 逐帧重栅格化，仅做轻量位移
                offset: Offset(_slideDir * (_isDesktop ? 8 : 16) * (1 - t), 0),
                child: child,
              );
            },
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    // 后台导入：只订阅 pendingImportResult 与 importTaskActive，避免答题/流式解析/统计变化触发整个 MainShell 重建。
    final pendingImport = context.select<AppState, ImportTaskResult?>(
      (s) => s.pendingImportResult,
    );
    if (pendingImport != null) {
      _maybeShowImportResult(context.read<AppState>());
    }
    final ac = AppThemeColors.of(context);
    // 引导遮罩不在这里：它挂在根节点（`GuideHost`，MaterialApp.builder 里、
    // Navigator 之上），这样用户点高亮处跳进二级页面时引导能跟过去继续指。
    // 这里只负责把 Tab 状态与切页能力交给引导（见 [_bindGuide]）。
    final shell =
        isWideLayout(context) ? _buildWideShell() : _buildNarrowShell(ac);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): () {
          if (ModalRoute.of(context)?.isCurrent ?? false) _select(0);
        },
        const SingleActivator(LogicalKeyboardKey.digit2, control: true): () {
          if (ModalRoute.of(context)?.isCurrent ?? false) _select(1);
        },
        const SingleActivator(LogicalKeyboardKey.digit3, control: true): () {
          if (ModalRoute.of(context)?.isCurrent ?? false) _select(2);
        },
        const SingleActivator(LogicalKeyboardKey.digit4, control: true): () {
          if (ModalRoute.of(context)?.isCurrent ?? false) _select(3);
        },
        const SingleActivator(LogicalKeyboardKey.comma, control: true): () {
          if (ModalRoute.of(context)?.isCurrent ?? false) {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const SettingsHubScreen()),
            );
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: shell,
      ),
    );
  }

  /// 宽屏形态：顶部导航 + 内容区（PC / 平板横屏）。
  ///
  /// 顶部导航只负责一级切换；首页自己再排 288px 书架与主区，
  /// 不再让全局导航占用一列。
  Widget _buildWideShell() {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      body: Column(
        children: [
          ColoredBox(
            color: ac.background,
            child: SafeArea(
              bottom: false,
              child: GuideAnchor(
                // 锚点=顶部导航（宽屏形态）；引导里「自己点一下」那一步就点它
                id: GuideAnchorIds.shellNav,
                child: MaoTopBar(
                  index: _index,
                  onSelect: _select,
                  onOpenSettings: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const SettingsHubScreen()),
                  ),
                ),
              ),
            ),
          ),
          Expanded(child: _buildPages(context)),
        ],
      ),
    );
  }

  /// 窄屏形态：底部 Tab（瑞士版：平涂、无胶囊指示块、选中项只用强调红）
  Widget _buildNarrowShell(AppThemeColors ac) {
    Color tint(Set<WidgetState> states) =>
        states.contains(WidgetState.selected) ? ac.accent : ac.textSecondary;
    final barContent = RepaintBoundary(
      child: Stack(
      children: [
        NavigationBarTheme(
          data: NavigationBarThemeData(
            backgroundColor: ac.background,
            surfaceTintColor: Colors.transparent,
            indicatorColor: Colors.transparent,
            elevation: 0,
            labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
            iconTheme: WidgetStateProperty.resolveWith(
                (s) => IconThemeData(size: 20, color: tint(s))),
            labelTextStyle: WidgetStateProperty.resolveWith(
                (s) => MaoType.microStyle.copyWith(
                      color: tint(s),
                      fontWeight: FontWeight.w600,
                    )),
          ),
          child: NavigationBar(
            height: 60,
            selectedIndex: _index,
            onDestinationSelected: _select,
            destinations: [
              NavigationDestination(
                icon: const Icon(Icons.home_outlined),
                selectedIcon: _PopNavIcon(
                  key: ValueKey('nav-0-${_index == 0}'),
                  icon: Icons.home_sharp,
                ),
                label: '首页',
              ),
              NavigationDestination(
                icon: const Icon(Icons.bolt_outlined),
                selectedIcon: _PopNavIcon(
                  key: ValueKey('nav-1-${_index == 1}'),
                  icon: Icons.bolt_sharp,
                ),
                label: '开始',
              ),
              NavigationDestination(
                icon: const Icon(Icons.bar_chart_outlined),
                selectedIcon: _PopNavIcon(
                  key: ValueKey('nav-2-${_index == 2}'),
                  icon: Icons.bar_chart_sharp,
                ),
                label: '统计',
              ),
              NavigationDestination(
                icon: const Icon(Icons.person_outline),
                selectedIcon: _PopNavIcon(
                  key: ValueKey('nav-3-${_index == 3}'),
                  icon: Icons.person_sharp,
                ),
                label: '我的',
              ),
            ],
          ),
        ),
        // 底部导航顶部游标红线：4 槽等宽轨道上平滑滑停（包 SafeArea 对齐横屏刘海）
        Positioned(
          left: 0,
          right: 0,
          top: ac.isTelemetry ? 2 : 0,
          height: ac.isTelemetry ? 5 : 2,
          child: SafeArea(
            top: false,
            bottom: false,
            child: IgnorePointer(
              child: AnimatedAlign(
                duration: MaoMotion.effective(
                    context, const Duration(milliseconds: 240)),
                curve: MaoMotion.fluidOut,
                alignment: Alignment(-1.0 + (_index * 2.0 / 3.0), 0),
                child: FractionallySizedBox(
                  widthFactor: 0.25,
                  child: Center(
                    child: Container(
                      width: ac.isTelemetry ? 5 : 24,
                      height: ac.isTelemetry ? 5 : 2,
                      decoration: BoxDecoration(
                        color: ac.accent,
                        shape: ac.isTelemetry
                            ? BoxShape.circle
                            : BoxShape.rectangle,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
      ),
    );
    final isWideNarrow = MediaQuery.sizeOf(context).width >= 600;
    return Scaffold(
      body: _buildPages(context),
      bottomNavigationBar: GuideAnchor(
        // 锚点=整条底部导航：引导里「自己点一下开始」那一步就点它
        id: GuideAnchorIds.shellNav,
        child: DecoratedBox(
          // 顶部 hairline 通栏与内容区分层；平板竖屏/窄桌面将 4 个 Tab 居中限宽 560
          decoration: BoxDecoration(
            color: ac.background,
            border: Border(
              top: BorderSide(color: ac.border, width: MaoShadow.hairline),
            ),
          ),
          child: isWideNarrow
              ? Center(
                  heightFactor: 1.0,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: barContent,
                  ),
                )
              : barContent,
        ),
      ),
    );
  }
}

/// 底部导航选中图标轻盈弹入（0.86 → 1.0，220ms 丝滑减速）。
class _PopNavIcon extends StatelessWidget {
  const _PopNavIcon({super.key, required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final dur = MaoMotion.effective(context, const Duration(milliseconds: 220));
    if (dur == Duration.zero) return Icon(icon);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.86, end: 1.0),
      duration: dur,
      curve: MaoMotion.fluidOut,
      builder: (context, s, child) => Transform.scale(scale: s, child: child),
      child: Icon(icon),
    );
  }
}
