import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'services/app_state.dart';
import 'services/perf_probe.dart';
import 'services/database_service.dart';
import 'services/debug_log_service.dart';
import 'services/pen_channel.dart';
import 'services/pen_pressure_windows.dart';
import 'services/theme_service.dart';
import 'services/window_chrome_windows.dart';
import 'services/tamper_check.dart';
import 'services/reminder_service.dart';
import 'services/sync/sync_engine.dart';
import 'screens/splash_screen.dart';
import 'utils/design_tokens.dart';
import 'widgets/guide/guide_controller.dart';
import 'widgets/guide/guide_host.dart';

/// 启动兜底页（防篡改 / 单实例 / 数据库异常）专用配色。
///
/// 这些页面出现在主题服务就绪之前，无法走 `AppThemeColors`，
/// 因此集中定义一份中性的兜底色，避免散落 `Colors.red/grey` 等硬编码。
class _Fallback {
  const _Fallback._();
  static const Color bg = Color(0xFFF5F7FA);
  static const Color fg = Color(0xFF111827);
  static const Color fgSoft = Color(0xFF566072);
  static const Color neutral = Color(0xFF64748B);
  static const Color danger = Color(0xFFB91C1C);
  static const Color warn = Color(0xFFD97706);

  static ThemeData get theme => ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        scaffoldBackgroundColor: bg,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2563EB),
          brightness: Brightness.light,
        ).copyWith(surface: bg, onSurface: fg),
      );
}

/// 兜底页统一外壳（图标 + 标题 + 说明 + 操作区）
class _FallbackScaffold extends StatelessWidget {
  const _FallbackScaffold({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.message,
    required this.actions,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String message;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: _Fallback.theme,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(MaoSpace.xxl),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 68, color: iconColor),
              const SizedBox(height: MaoSpace.lg),
              Text(title, style: MaoType.h1Style.copyWith(color: _Fallback.fg)),
              const SizedBox(height: MaoSpace.sm),
              Text(message,
                  textAlign: TextAlign.center,
                  style: MaoType.bodyStyle
                      .copyWith(color: _Fallback.fgSoft, height: 1.6)),
              const SizedBox(height: MaoSpace.xl),
              Wrap(
                spacing: MaoSpace.sm,
                runSpacing: MaoSpace.sm,
                alignment: WrapAlignment.center,
                children: actions,
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// v1.0.3 单实例锁（桌面）：两个实例同时打开会争抢同一个 SQLite 库，
/// 导致后启动者查询永久阻塞（统计页卡加载、交互无反应）。
/// 进程存活期间持有句柄不释放；解锁失败则提示后退出。
// ignore: unused_element — 赋值即目的：持有锁句柄防 GC 提前释放
RandomAccessFile? _appLockRaf;

Future<bool> _acquireSingleInstanceLock() async {
  if (Platform.isAndroid) return true; // 移动端系统已保证单实例前台，无需锁
  RandomAccessFile? raf;
  try {
    final dir = p.join(
        Platform.environment['LOCALAPPDATA'] ??
            Platform.environment['HOME'] ??
            '.',
        'flashcard_app');
    await Directory(dir).create(recursive: true);
    raf = await File(p.join(dir, 'app.lock')).open(mode: FileMode.write);
    // 非阻塞语义：拿不到锁（另一实例持有）2 秒即放弃，避免启动卡死
    await raf.lock(FileLock.exclusive).timeout(const Duration(seconds: 2));
    _appLockRaf = raf; // 持有到进程退出，防 GC 提前释放锁
    return true;
  } catch (_) {
    try {
      await raf?.close();
    } catch (_) {}
    return false;
  }
}

/// 统一装配主应用依赖（SyncEngine、提醒补发、笔压通道），供正常启动与 DB 重置恢复共用。
Future<void> _launchMainApp(
  AppState appState,
  ThemeService themeService, {
  Future<void> Function()? initApp,
}) async {
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: appState),
        ChangeNotifierProvider.value(value: themeService),
        ChangeNotifierProvider.value(value: SyncEngine.instance),
      ],
      child: FlashcardApp(
        initApp: initApp,
        onInitError: (e) => runApp(_DbErrorApp(error: '$e')),
      ),
    ),
  );

  // 非首帧关键依赖放到首帧渲染后再异步启动，避免卡在系统冷启动黑屏/图标页
  WidgetsBinding.instance.addPostFrameCallback((_) {
    PenChannel.install();
    unawaited(() async {
      try {
        await ReminderService.instance.init();
        await ReminderService.instance.syncSchedule();
      } catch (e) {
        DebugLogService.instance.log('REMINDER', '提醒服务初始化失败: $e');
      }
      unawaited(
          ReminderService.instance.catchUpReminderIfMissed().catchError((_) {}));
    }());
  });
}

Future<void> _initAppServices(
  AppState appState,
  ThemeService themeService,
) async {
  await appState.init();
  final syncEngine = SyncEngine.instance;
  syncEngine.onSyncApplied = () {
    appState.refreshAfterSync();
  };
  unawaited(
    syncEngine.start(autoSync: appState.settings.autoSync).catchError((e) {
      DebugLogService.instance.log('SYNC', '同步服务启动失败: $e');
    }),
  );
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 帧时间探针：只在 debug/profile 启用（release 不注册回调，零开销）。
  // profile 构建下的数字才代表真实体验，用来区分卡在 build 还是 raster。
  if (!kReleaseMode) PerfProbe.instance.start();

  // 签名校验（v1.0.2 里程碑一致：原版含防篡改）
  final ok = await TamperCheck.verify();
  if (!ok) {
    runApp(const _TamperedApp());
    return;
  }

  // v1.0.3：单实例保护（必须在打开数据库前）
  if (!await _acquireSingleInstanceLock()) {
    runApp(const _AlreadyRunningApp());
    return;
  }

  final appState = AppState();
  final themeService = ThemeService();
  // 先快速恢复主题避免首帧主题闪烁；其余 DB/同步初始化放到 SplashScreen 播放期并行完成
  try {
    await themeService.init();
  } catch (_) {}

  await _launchMainApp(
    appState,
    themeService,
    initApp: () => _initAppServices(appState, themeService),
  );
}

/// 已有实例运行时的提示页（v1.0.3 单实例保护）
class _AlreadyRunningApp extends StatelessWidget {
  const _AlreadyRunningApp();

  @override
  Widget build(BuildContext context) => _FallbackScaffold(
        icon: Icons.launch_outlined,
        iconColor: _Fallback.neutral,
        title: '猫卷已在运行',
        message: '同一时间只能打开一个实例（避免数据冲突）。\n请切换到已打开的窗口继续使用。',
        actions: [
          FilledButton.icon(
            onPressed: () => SystemNavigator.pop(),
            icon: const Icon(Icons.exit_to_app, size: 18),
            label: const Text('退出'),
          ),
        ],
      );
}

/// 签名校验失败时显示的警告页
class _TamperedApp extends StatelessWidget {
  const _TamperedApp();

  @override
  Widget build(BuildContext context) => _FallbackScaffold(
        icon: Icons.gpp_maybe_outlined,
        iconColor: _Fallback.danger,
        title: '安全警告',
        // v1.0.2 设计审查修复：文案如实（本地存储为混淆级，不再宣称防泄露）
        message: '检测到应用签名异常，可能是盗版或已被篡改。\n\n请从官方渠道重新下载安装。',
        actions: [
          FilledButton.icon(
            onPressed: () => SystemNavigator.pop(),
            icon: const Icon(Icons.exit_to_app, size: 18),
            label: const Text('退出应用'),
          ),
        ],
      );
}

/// 数据库初始化失败时显示的恢复页（v1.0.2 修复：启动不再黑屏）
class _DbErrorApp extends StatefulWidget {
  const _DbErrorApp({required this.error});

  final String error;

  @override
  State<_DbErrorApp> createState() => _DbErrorAppState();
}

class _DbErrorAppState extends State<_DbErrorApp> {
  bool _resetting = false;
  String? _resetError;

  Future<void> _resetAndRetry() async {
    setState(() {
      _resetting = true;
      _resetError = null;
    });
    try {
      await DatabaseService.instance.resetDatabase();
      final appState = AppState();
      await appState.init();
      final themeService = ThemeService();
      await themeService.init();
      if (!mounted) return;
      await _launchMainApp(appState, themeService);
    } catch (e) {
      if (!mounted) return;
      // _FallbackScaffold 的 MaterialApp 在本 State 下方，不能越级调 ScaffoldMessenger.of(context)；
      // 直接在页面正文展示重置失败详情。
      setState(() {
        _resetting = false;
        _resetError = '重置失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) => _FallbackScaffold(
        icon: Icons.data_object_outlined,
        iconColor: _Fallback.warn,
        title: '数据初始化失败',
        message: '本地数据文件可能已损坏。可以重置数据后重新开始（将清空全部题库与记录），'
            '\n或退出应用。\n\n错误详情：${widget.error}'
            '${_resetError == null ? '' : '\n\n$_resetError'}',
        actions: [
          FilledButton.icon(
            onPressed: _resetting ? null : _resetAndRetry,
            icon: _resetting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
            label: Text(_resetting ? '重置中...' : '重置数据并重试'),
          ),
          OutlinedButton.icon(
            onPressed: () => SystemNavigator.pop(),
            icon: const Icon(Icons.exit_to_app, size: 18),
            label: const Text('退出'),
          ),
        ],
      );
}

/// 全局路由观察者（供主壳感知何时返回栈顶以安全展示非打扰更新弹窗）。
final RouteObserver<ModalRoute<void>> appRouteObserver =
    RouteObserver<ModalRoute<void>>();

class FlashcardApp extends StatefulWidget {
  const FlashcardApp({
    super.key,
    this.initApp,
    this.onInitError,
  });

  final Future<void> Function()? initApp;
  final void Function(Object error)? onInitError;

  @override
  State<FlashcardApp> createState() => _FlashcardAppState();
}

class _FlashcardAppState extends State<FlashcardApp> {
  /// 互动式引导控制器：与 App 同生命周期
  /// （测试里每个 App 实例一份，互不串状态）
  final GuideController _guide = GuideController();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late final AppLifecycleListener _lifecycleListener = AppLifecycleListener(
    onDetach: () {
      if (Platform.isWindows) WintabPressure.disposeIfActive();
    },
  );

  /// 路由观察者：把 push/pop 转给引导，同时通知主壳栈顶变化
  late final List<NavigatorObserver> _guideObservers = [
    GuideRouteObserver(_guide),
    appRouteObserver,
  ];

  @override
  void initState() {
    super.initState();
    WindowChromeWindows.installBackHandler(() {
      _navigatorKey.currentState?.maybePop();
    });
  }

  @override
  void dispose() {
    WindowChromeWindows.installBackHandler(null);
    _lifecycleListener.dispose();
    if (Platform.isWindows) WintabPressure.disposeIfActive();
    _guide.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final themeService = context.watch<ThemeService>();
    final theme = themeService.themeData;
    final darkTheme = themeService.darkThemeData;
    // 深色模式（跟随系统 / 浅色 / 深色）
    final effectiveDark = themeService.themeMode == ThemeMode.dark ||
        (themeService.themeMode == ThemeMode.system &&
            MediaQuery.platformBrightnessOf(context) == Brightness.dark);
    // 状态栏图标亮度跟随生效主题的导航栏色
    final activeColors = effectiveDark
        ? darkTheme.extension<AppThemeColors>()
        : theme.extension<AppThemeColors>();
    final navBar = activeColors?.navBackground;
    final statusBarIconBrightness =
        ThemeData.estimateBrightnessForColor(navBar ?? _Fallback.bg) ==
                Brightness.dark
            ? Brightness.light
            : Brightness.dark;
    if (activeColors != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WindowChromeWindows.syncTheme(
          isDark: effectiveDark,
          caption: activeColors.navBackground,
          text: activeColors.textPrimary,
          border: activeColors.border,
          background: activeColors.background,
        );
      });
    }
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: '猫卷',
      debugShowCheckedModeBanner: false,
      theme: theme,
      darkTheme: darkTheme,
      themeMode: themeService.themeMode,
      scrollBehavior: const MaoScrollBehavior(),
      // 主题切换禁用逐帧整树 lerp（避免 22 次全 Tab 重建卡顿），直接瞬切。
      themeAnimationDuration: Duration.zero,
      themeAnimationCurve: MaoMotion.standard,
      navigatorObservers: _guideObservers,
      // 引导遮罩挂在 Navigator **之上**：用户点高亮处跳进二级页面
      // （导入页 / 开始刷题弹窗）时，引导能跟过去继续指，而不是被新路由盖住
      builder: (context, child) => GuideHost(
        controller: _guide,
        child: child ?? const SizedBox.shrink(),
      ),
      // 启动闪屏页（Logo + 标题 + 今日一言）
      home: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: statusBarIconBrightness,
          systemNavigationBarColor: navBar ?? _Fallback.bg,
          systemNavigationBarDividerColor: Colors.transparent,
          systemNavigationBarIconBrightness: statusBarIconBrightness,
        ),
        child: SplashScreen(
          initApp: widget.initApp,
          onInitError: widget.onInitError,
        ),
      ),
    );
  }
}
