import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/utils/responsive.dart';

/// 虚拟导航键（三键导航栏）适配。
///
/// targetSdk 35 起 Android 强制 edge-to-edge，Scaffold 的 body 只避让键盘、
/// 不避让系统导航栏，页面底部会被导航键遮挡（真机反馈：答题页「错题本/
/// 上一题/下一题」栏被盖住）。底部安全区统一由 ResponsivePage 吃掉。
void main() {
  const screenH = 800.0;
  const navInset = 48.0;

  /// 模拟三键导航栏：底部安全区 48dp。
  void useThreeButtonNav(WidgetTester tester) {
    tester.view.physicalSize = const Size(400, screenH);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(bottom: navInset);
    tester.view.padding = const FakeViewPadding(bottom: navInset);
    addTearDown(tester.view.reset);
  }

  /// 复刻答题页结构：内容区 Expanded + 贴在底部的操作栏。
  Widget page() => ResponsivePage(
        child: Column(
          children: [
            const Expanded(child: SizedBox.expand(key: Key('fill'))),
            Container(key: const Key('bar'), height: 56),
          ],
        ),
      );

  testWidgets('无 bottomNavigationBar：底栏让出导航栏高度，不被遮挡', (tester) async {
    useThreeButtonNav(tester);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: page())));
    await tester.pumpAndSettle();

    final bar = tester.getRect(find.byKey(const Key('bar')));
    expect(bar.bottom, screenH - navInset, reason: '底栏底边应停在系统导航栏之上');
  });

  testWidgets('有 bottomNavigationBar：不重复留白', (tester) async {
    useThreeButtonNav(tester);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: const SizedBox(height: 80),
        body: page(),
      ),
    ));
    await tester.pumpAndSettle();

    final bar = tester.getRect(find.byKey(const Key('bar')));
    expect(bar.bottom, screenH - 80,
        reason: 'Scaffold 已避让底部导航，不应再叠加底部安全区');
  });

  testWidgets('无系统导航栏（手势导航/桌面）：不产生多余留白', (tester) async {
    tester.view.physicalSize = const Size(400, screenH);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: page())));
    await tester.pumpAndSettle();

    final bar = tester.getRect(find.byKey(const Key('bar')));
    expect(bar.bottom, screenH, reason: '无底部安全区时应贴到屏幕底边');
  });
}
