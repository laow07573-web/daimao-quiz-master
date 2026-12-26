import 'dart:async';

import 'package:flutter/material.dart';
import '../services/guide_service.dart';
import '../services/hitokoto_service.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/mj_logo.dart';
import 'main_shell.dart';

/// 启动闪屏页（Mao Motion 3.0 · 活字入场编排）
///
/// 固定 1.4 秒自动进入下一步：前 920ms 完成猫耳折角印出、笔画落墨、标题落位、
/// 发丝线展开与今日一言揭露，随后稳停可读并平滑切入主界面。
/// 首次启动进主界面并在其上插播互动式引导（[MainShell.startTour]），其余直接进主界面。
/// 一言异步加载不阻塞（失败回退默认文案）。
class SplashScreen extends StatefulWidget {
  const SplashScreen({
    super.key,
    this.initApp,
    this.onInitError,
  });

  /// 可选的异步初始化任务：在启动闪屏播放期间并行执行，避免阻塞首帧冷启动。
  final Future<void> Function()? initApp;

  /// [initApp] 抛出异常时的回调（如数据库损坏切换至恢复页）。
  final void Function(Object error)? onInitError;

  /// 闪屏结束后的去向：首启进主界面并插播引导，其余直接进主界面。
  ///
  /// 抽成静态纯函数便于单测分支——校验「第二次启动不再插播引导」不需要真的
  /// 起数据库与 Provider 去构建 [MainShell]。
  @visibleForTesting
  static Widget nextScreen({required bool firstRun}) =>
      MainShell(startTour: firstRun);

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  Timer? _timer;
  late final AnimationController _introCtrl;
  bool _introStarted = false;

  // v1.27 PC 加载修复：首帧直接显示缓存/本地一言，网络结果到达后静默替换，
  // 不再显示「正在加载一言...」占位。
  String _hitokoto = HitokotoService.immediateText();

  /// 首启判定结果：true = 首启需插播引导；null = 存储还没读回来
  bool? _firstRun;
  bool _timerDone = false;
  bool _initDone = false;
  bool _entered = false;

  @override
  void initState() {
    super.initState();
    _introCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 920),
    );
    _loadHitokoto();
    _runStartupInit();
    // 固定 1.4 秒：920ms 编排 + 480ms 稳停，不增加启动等待
    _timer = Timer(const Duration(milliseconds: 1400), () {
      _timerDone = true;
      _tryEnterApp();
    });
  }

  Future<void> _runStartupInit() async {
    final initTask = widget.initApp;
    if (initTask != null) {
      try {
        await initTask();
      } catch (e) {
        if (!mounted) return;
        _timer?.cancel();
        widget.onInitError?.call(e);
        return;
      }
    }
    await _checkFirstRun();
    if (!mounted) return;
    _initDone = true;
    _tryEnterApp();
  }

  void _tryEnterApp() {
    if (_entered || !_timerDone || !_initDone) return;
    _entered = true;
    _enterApp();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_introStarted) return;
    _introStarted = true;
    if (MaoMotion.reduced(context)) {
      _introCtrl.value = 1;
    } else {
      _introCtrl.forward();
    }
  }

  /// 首启引导判定：与一言并行读取，不阻塞进入应用
  Future<void> _checkFirstRun() async {
    final seen = await GuideService.instance.hasSeen();
    if (!mounted) return;
    _firstRun = !seen;
  }

  Future<void> _loadHitokoto() async {
    final text = await HitokotoService.fetch();
    if (!mounted) return;
    // v1.27：成功才替换；失败保持首帧的缓存/本地一言。
    if (text != null) {
      setState(() => _hitokoto = text);
    }
  }

  Future<void> _enterApp() async {
    if (!mounted) return;
    // 存储极慢时（判定还没回来）现读一次：宁可多等一瞬，也不漏播首启引导
    final firstRun = _firstRun ?? !(await GuideService.instance.hasSeen());
    if (!mounted) return;
    final fadeDur = MaoMotion.effective(context, MaoMotion.overlay);
    Navigator.of(context).pushReplacement(
      PageRouteBuilder<void>(
        transitionDuration: fadeDur,
        reverseTransitionDuration: fadeDur,
        pageBuilder: (_, __, ___) => SplashScreen.nextScreen(firstRun: firstRun),
        transitionsBuilder: (_, animation, __, child) {
          if (fadeDur == Duration.zero) return child;
          return FadeTransition(
            opacity: animation.drive(CurveTween(curve: MaoMotion.standard)),
            child: child,
          );
        },
      ),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _introCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      backgroundColor: ac.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.lg,
              vertical: MaoSpace.md,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                AnimatedBuilder(
                  animation: _introCtrl,
                  builder: (context, _) {
                    final t = _introCtrl.value;
                    final logoT = (t / 0.65).clamp(0.0, 1.0);
                    // 首帧即可看到标题与今日一言（0.35 → 1.0），避免出现孤立图标黑屏
                    final titleT = 0.35 +
                        0.65 *
                            MaoMotion.inkCurve
                                .transform((t / 0.32).clamp(0.0, 1.0));
                    final lineT = MaoMotion.inkCurve
                        .transform(((t - 0.08) / 0.30).clamp(0.0, 1.0));
                    final quoteT = 0.35 +
                        0.65 *
                            MaoMotion.inkCurve
                                .transform(((t - 0.14) / 0.34).clamp(0.0, 1.0));

                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // 品牌位：折角猫耳纸张印出 + 笔画落墨 + 轻眨一眼
                        RepaintBoundary(
                          child: MJAnimatedLogo(progress: logoT, size: 104),
                        ),
                        const SizedBox(height: MaoSpace.lg),
                        // 软件名字：微上移 8px 落位
                        FadeTransition(
                          opacity: AlwaysStoppedAnimation(titleT),
                          child: Transform.translate(
                            offset: Offset(0, (1 - titleT) * 8),
                            child: Text(
                              '猫卷',
                              style: MaoType.h1Style.copyWith(
                                  fontSize: 28, color: ac.textPrimary),
                            ),
                          ),
                        ),
                        const SizedBox(height: MaoSpace.sm),
                        // 发丝分隔：从中心向两侧落墨展开
                        SizedBox(
                          width: 56,
                          height: MaoLine.width,
                          child: Align(
                            alignment: Alignment.center,
                            child: FractionallySizedBox(
                              widthFactor: lineT,
                              child: ColoredBox(color: ac.border),
                            ),
                          ),
                        ),
                        const SizedBox(height: MaoSpace.sm),
                        // 今日一言：预留 2 行高度防异步替换跳动 + 平滑交叉切换
                        ClipRect(
                          child: FadeTransition(
                            opacity: AlwaysStoppedAnimation(quoteT),
                            child: Transform.translate(
                              offset: Offset(0, (1 - quoteT) * 6),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '今日一言',
                                    style: MaoType.microStyle.copyWith(
                                      color: ac.textTertiary,
                                      letterSpacing: 1.2,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 460,
                                      minHeight: 40,
                                    ),
                                    child: AnimatedSwitcher(
                                      duration: MaoMotion.effective(
                                          context, MaoMotion.contentSwap),
                                      child: Text(
                                        _hitokoto,
                                        key: ValueKey(_hitokoto),
                                        textAlign: TextAlign.center,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: MaoType.captionStyle.copyWith(
                                          color: ac.textTertiary,
                                          height: 1.5,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: MaoSpace.xxl),
                // 精密游标扫描条（移出逐帧 AnimatedBuilder，独立合成层）
                const RepaintBoundary(
                  child: MaoLinearIndeterminate(width: 64, height: 2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
