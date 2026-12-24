// 宣传片「动态界面」录制器 · maojuan_mg4 版：真实 App 逐帧渲染（2x），模拟点击/滚动
// 用法：flutter test marketing/app_shots/promo_mg4_record_test.dart
// 输出：D:\dev\猫卷宣传\宣传片\maojuan_mg4\clips\<片段>_00000.png + taps.json
// 原注释：宣传片素材渲染器 · maojuan_mg3 版（数据：本机真实库去掉开发者模拟数据后的副本）
// 用法：flutter test marketing/app_shots/promo_mg3_test.dart --update-goldens
// 原 harness：promo_shot_test.dart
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
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/import_screen.dart';
import 'package:flashcard_app/screens/main_shell.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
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

  // 新版 flutter_test 的默认字体叫 FlutterTest（对话框 / SnackBar 文字落到它上面会变方块），同样指向 MiSans
  final ft = FontLoader('FlutterTest')
    ..addFont(rootBundle.load('fonts/MiSans-Regular.ttf'))
    ..addFont(rootBundle.load('fonts/MiSans-Semibold.ttf'));
  await ft.load();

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
    matchesGoldenFile('goldens_mg3/$name.png'),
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

  d = d.copyWith(
    dialogTheme: d.dialogTheme.copyWith(
      contentTextStyle: (d.dialogTheme.contentTextStyle ?? d.textTheme.bodyMedium ?? const TextStyle())
          .copyWith(fontFamily: 'MiSans'),
    ),
    snackBarTheme: d.snackBarTheme.copyWith(
      contentTextStyle: (d.snackBarTheme.contentTextStyle ?? const TextStyle())
          .copyWith(fontFamily: 'MiSans'),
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

const _out = r'D:\dev\猫卷宣传\宣传片\maojuan_mg4\clips';
const _fps = 30;

/// 逐帧录制：每帧推进 1/30 秒假时钟，再在真实时间里截图（截图期间页面的真实 IO 也在推进）
class Rec {
  Rec(this.t, this.name) {
    final d = Directory('$_out/$name');
    if (d.existsSync()) d.deleteSync(recursive: true);
    d.createSync(recursive: true);
  }
  final WidgetTester t;
  final String name;
  int f = 0;
  final taps = <Map<String, Object>>[];

  Future<void> grab() async {
    final el = find.byType(MaterialApp).evaluate().first;
    await t.runAsync(() async {
      final img = await captureImage(el);
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      File('$_out/$name/f_${f.toString().padLeft(5, '0')}.png')
          .writeAsBytesSync(bd!.buffer.asUint8List());
      img.dispose();
    });
  }

  Future<void> frame() async {
    await t.pump(const Duration(microseconds: 1000000 ~/ _fps));
    f++;
    await grab();
  }

  Future<void> until(double sec) async {
    while (f < (sec * _fps).round()) {
      await frame();
    }
  }

  Future<bool> tap(Finder finder, String label) async {
    if (finder.evaluate().isEmpty) {
      debugPrint('REC $name: 找不到 $label');
      return false;
    }
    final c = t.getCenter(finder.first);
    taps.add({'f': f, 'x': c.dx, 'y': c.dy, 'label': label});
    await t.tap(finder.first, warnIfMissed: false);
    return true;
  }

  /// 平滑拖动滚动（手指从 from 出发，dy 为负表示内容上移）
  Future<void> drag(Offset from, double dy, double sec) async {
    final g = await t.startGesture(from);
    final n = (sec * _fps).round();
    for (var i = 0; i < n; i++) {
      final p0 = _ease(i / n), p1 = _ease((i + 1) / n);
      await g.moveBy(Offset(0, dy * (p1 - p0)));
      await frame();
    }
    await g.up();
  }

  static double _ease(double x) => x < .5 ? 4 * x * x * x : 1 - ((-2 * x + 2) * (-2 * x + 2) * (-2 * x + 2)) / 2;

  void save() {
    File('$_out/$name/taps.json').writeAsStringSync(jsonEncode({
      'frames': f + 1,
      'physical': [t.view.physicalSize.width, t.view.physicalSize.height],
      'dpr': t.view.devicePixelRatio,
      'taps': taps,
    }));
    debugPrint('REC $name: ${f + 1} 帧');
  }
}

/// 录制前先让页面把真实数据读完（不推进动画时钟），避免开头闪空态
Future<void> _preload(WidgetTester tester) async {
  for (var i = 0; i < 60; i++) {
    if (i >= 4 && find.text('先建一本题库').evaluate().isEmpty) break;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump(Duration.zero);
  }
}

void _view(WidgetTester tester, Size logical) {
  tester.view.physicalSize = logical * 2;
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

const _desk = Size(1280, 800);
const _phone = Size(412, 892);

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _loadAppFonts();
  });

  setUp(() async {
    await DatabaseService.instance.close();
    const src = r'D:\dev\猫卷宣传\宣传片\maojuan_mg3\assets\maojuan_real_clean.db';
    final tmp = Directory.systemTemp.createTempSync('mj_mg4_');
    File(src).copySync('${tmp.path}/flashcard.db');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  Future<(AppState, ThemeService)> boot(WidgetTester tester, {bool dark = false}) async {
    final appState = AppState();
    final themeService = ThemeService();
    await tester.runAsync(() async {
      await appState.init();
      await appState.updateSettings(appState.settings.copyWith(soundEnabled: false));
      await themeService.switchTo(AppTheme.clear);
      await themeService.switchThemeMode(dark ? ThemeMode.dark : ThemeMode.light);
    });
    return (appState, themeService);
  }

  testWidgets('home', (tester) async {
    _view(tester, _desk);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    final r = Rec(tester, 'home');
    await r.grab();
    await r.until(3.6);
    // 在书架里点另一本书：主区切换到那本书（真实交互）
    final cur = s.banks.isEmpty ? null : s.banks.first.name;
    for (final b in s.banks.skip(1)) {
      final fnd = find.text(b.name);
      if (b.name != cur && fnd.evaluate().isNotEmpty) {
        await r.tap(fnd, b.name);
        break;
      }
    }
    await r.until(8.0);
    r.save();
  });

  testWidgets('import', (tester) async {
    _view(tester, _desk);
    final (s, t) = await boot(tester);
    // 从首页推入导入页：导入完成后 App 会自己返回首页（真实流程），新题库出现在书架上
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    tester.state<NavigatorState>(find.byType(Navigator).first)
        .push(MaterialPageRoute<void>(builder: (_) => const ImportScreen()));
    await tester.pump();
    await _preload(tester);
    final r = Rec(tester, 'import');
    await r.grab();
    await r.until(3.8);
    await r.tap(find.text('一键导入示例题库'), '一键导入示例题库');
    await r.until(8.0);
    r.save();
  });

  // 同一道题：题面 → 点错 A → 判分 → 滚到「查看 AI 解析」→ 展开真实缓存解析 → 往下读
  testWidgets('quiz', (tester) async {
    _view(tester, _phone);
    final (s, t) = await boot(tester);
    await tester.runAsync(() async {
      final ord = await s.getQuestionOrdinal(5, 720);
      await s.startSequentialQuiz(bankId: 5, from: ord, to: ord + 49);
    });
    await tester.pumpWidget(_app(s, t, const QuizScreen()));
    final r = Rec(tester, 'quiz');
    await r.grab();
    await r.until(3.0);
    final q = s.currentQuestion!;
    final wrong = q.options[q.correctAnswer.startsWith('A') ? 1 : 0];
    await r.tap(find.text(wrong), '选 A');
    await r.until(5.4);
    // 把「查看 AI 解析」滚进视区
    final btn = find.text('查看 AI 解析');
    if (btn.evaluate().isNotEmpty) {
      final rect = tester.getRect(btn.first);
      final need = rect.bottom - (_phone.height - 200);
      if (need > 0) await r.drag(const Offset(206, 560), -need, 0.9);
    }
    await r.until(8.8);
    await r.tap(find.text('查看 AI 解析'), '查看 AI 解析');
    await r.until(10.6);
    await r.drag(const Offset(206, 640), -360, 1.2);
    await r.until(12.6);
    await r.drag(const Offset(206, 640), -260, 1.0);
    await r.until(15.6);
    debugPrint('REC quiz analysis len=${s.currentAnalysis?.length}');
    r.save();
  });

  testWidgets('errorbook', (tester) async {
    _view(tester, _desk);
    final (s, t) = await boot(tester);
    await tester.pumpWidget(_app(s, t, const ErrorBookScreen()));
    await _preload(tester);
    final r = Rec(tester, 'errorbook');
    await r.grab();
    await r.until(2.8);
    await r.drag(const Offset(640, 560), -320, 1.6);
    await r.until(6.6);
    r.save();
  });

  testWidgets('dark', (tester) async {
    _view(tester, _desk);
    final (s, t) = await boot(tester, dark: true);
    await tester.pumpWidget(_app(s, t, const MainShell(), mode: ThemeMode.dark));
    await _preload(tester);
    final r = Rec(tester, 'dark');
    await r.grab();
    await r.until(5.0);
    r.save();
  });
}
