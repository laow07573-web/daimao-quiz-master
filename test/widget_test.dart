import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flashcard_app/main.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/guide_service.dart';
import 'package:flashcard_app/services/theme_service.dart';

void main() {
  Widget app() => MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: AppState()),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
        ],
        child: const FlashcardApp(),
      );

  testWidgets('App smoke test（启动闪屏 → 主界面）', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({GuideService.keyGuideSeenV3: true});
    GuideService.instance.resetCacheForTest();

    await tester.pumpWidget(app());
    await tester.pump();

    expect(find.text('猫卷'), findsOneWidget);
    expect(find.text('今日一言'), findsOneWidget);
    await tester.pump();
    expect(find.text('正在加载一言...'), findsNothing);

    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('猫卷'), findsWidgets);
    expect(find.text('欢迎使用猫卷 · 功能导览'), findsNothing);
    expect(find.text('正在加载一言...'), findsNothing);
  });

  testWidgets('首启路径：进主界面后打开新版全功能导览中心，关闭即记住', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    GuideService.instance.resetCacheForTest();

    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.text('今日一言'), findsOneWidget);

    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('欢迎使用猫卷 · 功能导览'), findsOneWidget,
        reason: '首启应进入新版全功能导览中心（不再使用旧打洞遮罩）');
    expect(find.text('开始使用猫卷'), findsOneWidget);

    await tester.tap(find.text('开始使用猫卷'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('欢迎使用猫卷 · 功能导览'), findsNothing);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(GuideService.keyGuideSeenV3), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('新版导览中心可直接一键跳转导入页（宽 $width）', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});
      GuideService.instance.resetCacheForTest();
      await tester.pumpWidget(app());
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      await tester.scrollUntilVisible(
        find.text('导入题库：三种入库方式'),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('导入题库：三种入库方式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导入题库：三种入库方式'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('去导入题库'),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('去导入题库'));
      await tester.pump();
      await tester.tap(find.text('去导入题库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('一键导入示例题库'), findsOneWidget);
      expect(await GuideService.instance.hasSeen(), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
