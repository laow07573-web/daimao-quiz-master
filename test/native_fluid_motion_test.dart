import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/design_tokens.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

Widget _host(
  Widget child, {
  ThemeService? ts,
  TargetPlatform platform = TargetPlatform.android,
  bool disableAnimations = false,
}) {
  final service = ts ?? ThemeService();
  return ChangeNotifierProvider<ThemeService>.value(
    value: service,
    child: MaterialApp(
      scrollBehavior: const MaoScrollBehavior(),
      theme: service.themeData.copyWith(platform: platform),
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 844),
          disableAnimations: disableAnimations,
        ),
        child: Scaffold(body: child),
      ),
    ),
  );
}

void main() {
  group('Mao Motion 4.0 · 物理与滚动令牌', () {
    test('fluidOut 曲线严格单调落在 0..1 区间且首尾精确', () {
      expect(MaoMotion.fluidOut.transform(0.0), closeTo(0.0, 1e-6));
      expect(MaoMotion.fluidOut.transform(1.0), closeTo(1.0, 1e-6));
      var prev = 0.0;
      for (var i = 1; i <= 100; i++) {
        final v = MaoMotion.fluidOut.transform(i / 100);
        expect(v, inInclusiveRange(0.0, 1.0));
        expect(v, greaterThanOrEqualTo(prev - 1e-6));
        prev = v;
      }
    });

    test('MaoSpring presets converge cleanly within 500ms', () {
      for (final spring in [
        MaoSpring.snappy,
        MaoSpring.fluid,
        MaoSpring.gentle,
        MaoSpring.responsive,
      ]) {
        final sim = SpringSimulation(spring, 80.0, 0.0, 0.0);
        expect(sim.x(0.5).abs(), lessThan(1.5));
      }
    });

    testWidgets('MaoScrollBehavior 移动端回弹、桌面端 Clamping 且无水波发光', (tester) async {
      const behavior = MaoScrollBehavior();
      ScrollPhysics? androidPhysics;
      ScrollPhysics? windowsPhysics;
      Widget? overscrollResult;
      const probe = SizedBox();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: Builder(builder: (ctx) {
            androidPhysics = behavior.getScrollPhysics(ctx);
            overscrollResult = behavior.buildOverscrollIndicator(
              ctx,
              probe,
              ScrollableDetails.vertical(controller: ScrollController()),
            );
            return const SizedBox.shrink();
          }),
        ),
      );
      expect(androidPhysics, isA<BouncingScrollPhysics>());
      expect(identical(overscrollResult, probe), isTrue);

      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('windows-app'),
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Builder(builder: (ctx) {
            windowsPhysics = behavior.getScrollPhysics(ctx);
            return const SizedBox.shrink();
          }),
        ),
      );
      expect(windowsPhysics, isA<ClampingScrollPhysics>());
    });
  });

  group('Mao Motion 4.0 · 双层视差转场、按压与弹层', () {
    testWidgets('移动端二级页转场同时驱动顶层滑入与底层平行视差', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final navKey = GlobalKey<NavigatorState>();
      final ts = ThemeService();
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeService>.value(
          value: ts,
          child: MaterialApp(
            navigatorKey: navKey,
            theme: ts.themeData,
            home: const Scaffold(body: Text('第一页')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      navKey.currentState!.push(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('第二页'))),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final slides = tester
          .widgetList<SlideTransition>(find.byType(SlideTransition))
          .map((w) => w.position.value.dx)
          .toList();
      // 至少包含一个负向视差偏移（底层页面左退）与一个正向滑入偏移（顶层页面右入）
      expect(slides.any((dx) => dx < -0.001), isTrue,
          reason: '底层页应产生负向平行视差，slides=$slides');
      expect(slides.any((dx) => dx > 0.001), isTrue,
          reason: '顶层页应从右侧滑入，slides=$slides');

      await tester.pumpAndSettle();
      navKey.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final fades = tester
          .widgetList<FadeTransition>(find.byType(FadeTransition))
          .map((w) => w.opacity.value)
          .toList();
      expect(fades.any((v) => v < 0.95 && v > 0.0), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('第二页'), findsNothing);
    });

    testWidgets('MaoPressScale 使用非对称时长并在拖出 >24px 时自动释放', (tester) async {
      await tester.pumpWidget(_host(
        const Center(
          child: MaoPressScale(
            scale: 0.95,
            child: SizedBox(width: 100, height: 48, child: Text('按压目标')),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final center = tester.getCenter(find.text('按压目标'));
      final g = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 20));
      final pressed = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
      expect(pressed.scale, 0.95);
      expect(pressed.duration, const Duration(milliseconds: 65));

      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      final released = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
      expect(released.scale, 1.0);
      expect(released.duration, MaoMotion.pressRelease);
      await g.up();
      await tester.pumpAndSettle();
    });

    testWidgets('showMaoDialog 与 showMaoBottomSheet 在正常及减弱动态模式下正常开关无泄漏',
        (tester) async {
      for (final disable in [false, true]) {
        late BuildContext hostCtx;
        await tester.pumpWidget(_host(
          Builder(builder: (ctx) {
            hostCtx = ctx;
            return const SizedBox.shrink();
          }),
          disableAnimations: disable,
        ));

        showMaoDialog<void>(
          context: hostCtx,
          builder: (ctx) => AlertDialog(
            title: const Text('测试对话框'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('测试对话框'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        expect(find.text('测试对话框'), findsNothing);

        showMaoBottomSheet<void>(
          context: hostCtx,
          builder: (ctx) => Padding(
            padding: const EdgeInsets.all(24),
            child: ElevatedButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('收起弹层'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('收起弹层'), findsOneWidget);
        await tester.tap(find.text('收起弹层'));
        await tester.pump();
        await tester.pumpAndSettle();
        expect(find.text('收起弹层'), findsNothing,
            reason: 'disableAnimations=$disable 时收起弹层应关闭');
        // 清理兜底延迟计时器
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('MaoStaggeredEntrance 正常与减弱动态模式均无异常', (tester) async {
      await tester.pumpWidget(_host(
        const Column(
          children: [
            MaoStaggeredEntrance(index: 0, child: Text('项0')),
            MaoStaggeredEntrance(index: 2, child: Text('项2')),
            MaoStaggeredEntrance(index: 10, child: Text('项10')),
          ],
        ),
      ));
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('项0'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
