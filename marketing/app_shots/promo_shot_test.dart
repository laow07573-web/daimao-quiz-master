// 宣传片素材渲染器（promo shot harness）
//
// 目的：在**测试进程内**用真实 Flutter 渲染管线把猫卷真实页面画成 1920×1080
// PNG，供宣传片当"窗口内容"素材使用。不启动窗口、不碰系统鼠标、不动用户数据库
// （只读副本）。用法：
//
//   cd D:\dev\flashcard_app
//   flutter test marketing/app_shots/promo_shot_test.dart --update-goldens
//
// 输出：marketing/app_shots/goldens/*.png
@Tags(['promo'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/import_screen.dart';
import 'package:flashcard_app/screens/main_shell.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _loadAppFonts() async {
  final loader = FontLoader('MiSans');
  loader.addFont(rootBundle.load('fonts/MiSans-Regular.ttf'));
  loader.addFont(rootBundle.load('fonts/MiSans-Semibold.ttf'));
  await loader.load();

  // 测试环境的兜底字体是 Ahem（全是方块）。部分组件样式没继承到 MiSans，
  // 会落到默认 family（Roboto）——把它也指向 MiSans，否则按钮文字变方块。
  final fallback = FontLoader('Roboto')
    ..addFont(rootBundle.load('fonts/MiSans-Regular.ttf'))
    ..addFont(rootBundle.load('fonts/MiSans-Semibold.ttf'));
  await fallback.load();

  // 按钮文字来自 ButtonStyle.textStyle（MaoType.h3Style 没有 family），
  // 解析后 family 为空 —— 测试环境落到 Ahem（实心方块）。把 Ahem 也换成
  // MiSans，等于还原真机上「系统默认中文字体」的效果。
  final ahem = FontLoader('Ahem')
    ..addFont(rootBundle.load('fonts/MiSans-Regular.ttf'))
    ..addFont(rootBundle.load('fonts/MiSans-Semibold.ttf'));
  await ahem.load();

  // 测试环境不带 MaterialIcons，图标会渲染成空方块；从 SDK 缓存里补上。
  const iconPath =
      r'D:\app\android-env\flutter\bin\cache\artifacts\material_fonts\materialicons-regular.otf';
  final iconFile = File(iconPath);
  if (iconFile.existsSync()) {
    final icons = FontLoader('MaterialIcons')
      ..addFont(Future.value(ByteData.view(iconFile.readAsBytesSync().buffer)));
    await icons.load();
  }
}

/// 交替推进假时钟与真实时间：页面里 post-frame 的取数走真实 IO，
/// 而动画/布局走假时钟，两者都要给时间。
Future<void> _settle(WidgetTester tester, {int rounds = 8}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)));
  }
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _shot(WidgetTester tester, String name) async {
  await expectLater(
    find.byType(MaterialApp),
    matchesGoldenFile('goldens/$name.png'),
  );
}

/// 按钮文字来自 ButtonStyle.textStyle（MaoType.h3Style 无 family），
/// 解析后 family 为空：真机上落系统默认字体，测试环境落 Ahem（实心方块）。
/// 渲染素材时把四类按钮的 textStyle 补上 MiSans，保持与全片字体一致。
ThemeData _patchButtonFont(ThemeData d) {
  ButtonStyle? withFont(ButtonStyle? s) {
    if (s == null) return null;
    return s.copyWith(
      textStyle: MaterialStateProperty.resolveWith((states) {
        final base = s.textStyle?.resolve(states) ?? const TextStyle();
        return base.copyWith(fontFamily: 'MiSans');
      }),
    );
  }

  d = d.copyWith(
    textTheme: d.textTheme.apply(fontFamily: 'MiSans'),
    primaryTextTheme: d.primaryTextTheme.apply(fontFamily: 'MiSans'),
  );

  d = d.copyWith(
    chipTheme: d.chipTheme.copyWith(
      labelStyle: d.chipTheme.labelStyle?.copyWith(fontFamily: 'MiSans'),
      secondaryLabelStyle:
          d.chipTheme.secondaryLabelStyle?.copyWith(fontFamily: 'MiSans'),
    ),
  );

  d = d.copyWith(
    listTileTheme: d.listTileTheme.copyWith(
      titleTextStyle:
          d.listTileTheme.titleTextStyle?.copyWith(fontFamily: 'MiSans'),
      subtitleTextStyle:
          d.listTileTheme.subtitleTextStyle?.copyWith(fontFamily: 'MiSans'),
      leadingAndTrailingTextStyle:
          d.listTileTheme.leadingAndTrailingTextStyle
              ?.copyWith(fontFamily: 'MiSans'),
    ),
  );

  return d.copyWith(
    filledButtonTheme:
        FilledButtonThemeData(style: withFont(d.filledButtonTheme.style)),
    elevatedButtonTheme:
        ElevatedButtonThemeData(style: withFont(d.elevatedButtonTheme.style)),
    outlinedButtonTheme:
        OutlinedButtonThemeData(style: withFont(d.outlinedButtonTheme.style)),
    textButtonTheme:
        TextButtonThemeData(style: withFont(d.textButtonTheme.style)),
  );
}

Widget _app(AppState s, ThemeService t, Widget home, {ThemeMode? mode}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: s),
      ChangeNotifierProvider.value(value: t),
      ChangeNotifierProvider.value(value: SyncEngine.instance),
    ],
    child: MaterialApp(
      title: '猫卷',
      debugShowCheckedModeBanner: false,
      theme: _patchButtonFont(t.themeData),
      darkTheme: _patchButtonFont(t.darkThemeData),
      themeMode: mode ?? t.themeMode,
      home: home,
    ),
  );
}

void _size(WidgetTester tester, [Size size = const Size(1920, 1080)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _loadAppFonts();
  });

  setUp(() async {
    await DatabaseService.instance.close();
    const src = r'D:\dev\猫卷宣传\宣传片\maojuan_promo2\assets\maojuan_demo.db';
    final tmp = Directory.systemTemp.createTempSync('mj_promo_');
    File(src).copySync('${tmp.path}/flashcard.db');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  Future<(AppState, ThemeService)> boot(WidgetTester tester,
      {AppTheme theme = AppTheme.clear}) async {
    final appState = AppState();
    final themeService = ThemeService();
    await tester.runAsync(() async {
      await appState.init();
      await themeService.switchTo(theme);
      await themeService.switchThemeMode(ThemeMode.light);
    });
    return (appState, themeService);
  }

  testWidgets('01 home', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _settle(tester);
    await _shot(tester, '01_home');
  });

  testWidgets('02 start tab', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _settle(tester);
    await tester.tap(find.text('开始').first);
    await _settle(tester, rounds: 10);
    await _shot(tester, '02_start');
  });

  testWidgets('03 quiz question', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.runAsync(() async {
      // 关掉提示音：audioplayers 在测试环境没有平台实现，会抛 MissingPluginException
      await s.updateSettings(s.settings.copyWith(soundEnabled: false));
      s.toggleBankSelection(27);
      await s.startQuiz();
    });
    await tester.pumpWidget(_app(s, t, const QuizScreen()));
    await _settle(tester, rounds: 12);
    await _shot(tester, '03_quiz');

    // 同一题的答错态：保证题目、选项位置与 03 完全连续
    final q = s.currentQuestion!;
    final wrong = q.options.firstWhere((o) => o != q.correctAnswer);
    final idx = q.options.indexOf(wrong);
    debugPrint('PROMO_ANSWER idx=$idx wrong=$wrong correct=${q.correctAnswer}');
    await tester.tap(find.text(wrong).first);
    await _settle(tester, rounds: 12);
    await _shot(tester, '10_quiz_answered');
  });

  testWidgets('04 stats tab', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _settle(tester);
    await tester.tap(find.text('统计').first);
    await _settle(tester, rounds: 12);
    // 切到「全部」时间口径：避免周数据出现 0 小时 / 0 天，与片中「94 天」叙事一致
    final all = find.text('全部');
    if (all.evaluate().isNotEmpty) {
      await tester.tap(all.first);
      await _settle(tester, rounds: 12);
    }
    await _shot(tester, '04_stats');
  });

  testWidgets('05 error book', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const ErrorBookScreen()));
    await _settle(tester, rounds: 12);
    await _shot(tester, '05_errorbook');
  });

  testWidgets('06 import', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const ImportScreen()));
    await _settle(tester, rounds: 10);
    await _shot(tester, '06_import');
  });

  testWidgets('07 profile tab', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _settle(tester);
    await tester.tap(find.text('我的').first);
    await _settle(tester, rounds: 12);
    await _shot(tester, '07_profile');
  });

  testWidgets('08 settings appearance', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(
        _app(s, t, const SettingsScreen(group: SettingsGroup.appearance)));
    await _settle(tester, rounds: 10);
    await _shot(tester, '08_appearance');
  });

  testWidgets('09 settings ai', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(
        _app(s, t, const SettingsScreen(group: SettingsGroup.ai)));
    await _settle(tester, rounds: 10);
    await _shot(tester, '09_ai_settings');
  });

  testWidgets('11 home dark', (tester) async {
    _size(tester);
    final (s, t) = await boot(tester);
    await tester.runAsync(() => t.switchThemeMode(ThemeMode.dark));
    await tester.pumpWidget(_app(s, t, const MainShell(),
        mode: ThemeMode.dark));
    await _settle(tester);
    await _shot(tester, '11_home_dark');
  });
}
