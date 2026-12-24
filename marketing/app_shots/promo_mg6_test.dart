// 宣传片 mg6 素材导出：统计 / 外观 / 同步配对 / 手机首页 / 手写批注录制（真实 App 渲染，数据为去掉模拟记录的本机库副本）
// 用法：flutter test marketing/app_shots/promo_mg5_layers_test.dart --tags promo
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
// 宣传截图脚本不在 test/ 下，分析器不把它当测试文件；这里显式允许使用测试专用 API。
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Tags(['promo'])
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flashcard_app/screens/main_shell.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

Future<void> _preload(WidgetTester tester) async {
  for (var i = 0; i < 60; i++) {
    if (i >= 4 && find.text('先建一本题库').evaluate().isEmpty) break;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump(Duration.zero);
  }
}


// ════════════════════ 分层素材：真实页面各状态 + 组件位置 ════════════════════
const _layOut = r'D:\dev\猫卷宣传\宣传片\maojuan_mg5\layers';

Future<void> _settleL(WidgetTester tester, {int rounds = 10}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  }
}

Future<void> _png(WidgetTester tester, String path) async {
  final el = find.byType(MaterialApp).evaluate().first;
  await tester.runAsync(() async {
    final img = await captureImage(el);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    File(path).writeAsBytesSync(bd!.buffer.asUint8List());
    img.dispose();
  });
}

List<double> _r(Rect r) => [r.left, r.top, r.width, r.height].map((v) => (v * 100).roundToDouble() / 100).toList();

/// 从某个文字向上找第一个满足条件的祖先盒子（用来拿到「整张卡片 / 整个选项」的外框）
Rect _box(WidgetTester tester, Finder f, bool Function(Rect) ok) {
  Rect? best;
  final e0 = f.evaluate().first;
  e0.visitAncestorElements((e) {
    final ro = e.renderObject;
    if (ro is RenderBox && ro.hasSize && ro.attached) {
      final r = ro.localToGlobal(Offset.zero) & ro.size;
      if (ok(r)) {
        best = r; // 继续往外找：取仍满足条件的最外层容器
      } else if (best != null) {
        return false;
      }
    }
    return true;
  });
  return best ?? tester.getRect(f.first);
}

/// 区域内所有文字的「逐行」外框（真实排版结果）
List<Map<String, Object>> _lines(WidgetTester tester, Rect area) {
  final out = <Map<String, Object>>[];
  for (final e in find.byType(RichText).evaluate()) {
    final ro = e.renderObject;
    if (ro is! RenderParagraph || !ro.hasSize || !ro.attached) continue;
    final origin = ro.localToGlobal(Offset.zero);
    final whole = origin & ro.size;
    if (!area.contains(whole.center)) continue;
    final text = ro.text.toPlainText();
    final boxes = ro.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: text.length));
    final rows = <double, Rect>{};
    for (final b in boxes) {
      final r = b.toRect().shift(origin);
      final key = (r.top / 4).roundToDouble();
      rows[key] = rows[key] == null ? r : rows[key]!.expandToInclude(r);
    }
    for (final r in rows.values) {
      out.add({'r': _r(r), 'text': text.length > 40 ? text.substring(0, 40) : text});
    }
  }
  out.sort((a, b) => ((a['r'] as List)[1] as double).compareTo((b['r'] as List)[1] as double));
  return out;
}

const _qSize = Size(412, 1500);


// ════════════════════ mg6 新增素材：统计 / 外观 / 同步配对 / 手机首页 / 手写批注录制 ════════════════════
const _out6 = r'D:\dev\猫卷宣传\宣传片\maojuan_mg6\layers';

/// 某段文字（子串）在屏幕上的外框
Rect _sub(WidgetTester tester, String whole, String part) {
  for (final e in find.byType(RichText).evaluate()) {
    final ro = e.renderObject;
    if (ro is! RenderParagraph || !ro.hasSize) continue;
    final text = ro.text.toPlainText();
    final i = text.indexOf(part);
    if (!text.contains(whole) || i < 0) continue;
    final o = ro.localToGlobal(Offset.zero);
    Rect? r;
    for (final b in ro.getBoxesForSelection(TextSelection(baseOffset: i, extentOffset: i + part.length))) {
      final x = b.toRect().shift(o);
      r = r == null ? x : r.expandToInclude(x);
    }
    if (r != null) return r;
  }
  throw StateError('找不到文字 $part');
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _loadAppFonts();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.close();
    const src = r'D:\dev\猫卷宣传\宣传片\maojuan_mg3\assets\maojuan_real_clean.db';
    final tmp = Directory.systemTemp.createTempSync('mj_mg6_');
    File(src).copySync('${tmp.path}/flashcard.db');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
    Directory(_out6).createSync(recursive: true);
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  Future<(AppState, ThemeService)> boot(WidgetTester tester, Size logical, double dpr, {bool dark = false, AppTheme theme = AppTheme.clear}) async {
    tester.view.physicalSize = logical * dpr;
    tester.view.devicePixelRatio = dpr;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final s = AppState();
    final t = ThemeService();
    await tester.runAsync(() async {
      await s.init();
      await s.updateSettings(s.settings.copyWith(soundEnabled: false));
      await t.switchTo(theme);
      await t.switchThemeMode(dark ? ThemeMode.dark : ThemeMode.light);
    });
    return (s, t);
  }

  const desk = Size(1280, 800), phone = Size(412, 892);

  testWidgets('stats all', (tester) async {
    final (s, t) = await boot(tester, desk, 2.5);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    await tester.tap(find.text('统计').first);
    await _settleL(tester, rounds: 12);
    final all = find.text('全部');
    if (all.evaluate().isNotEmpty) { await tester.tap(all.first); await _settleL(tester, rounds: 12); }
    await _png(tester, '$_out6/stats.png');
  });

  testWidgets('appearance', (tester) async {
    final (s, t) = await boot(tester, desk, 2.5);
    await tester.pumpWidget(_app(s, t, const SettingsScreen(group: SettingsGroup.appearance)));
    await _settleL(tester, rounds: 10);
    await _png(tester, '$_out6/appearance.png');
  });

  testWidgets('themes home', (tester) async {
    for (final (name, th, dark) in [('pine', AppTheme.values[1], false), ('ink_dark', AppTheme.values.last, true)]) {
      final (s, t) = await boot(tester, desk, 2.5, dark: dark, theme: th);
      await tester.pumpWidget(_app(s, t, const MainShell(), mode: dark ? ThemeMode.dark : ThemeMode.light));
      await _preload(tester);
      await _settleL(tester, rounds: 10);
      await _png(tester, '$_out6/home_$name.png');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('sync', (tester) async {
    final (s, t) = await boot(tester, phone, 3);
    await tester.pumpWidget(_app(s, t, const SettingsScreen(group: SettingsGroup.sync)));
    for (var i = 0; i < 40 && find.text('正在生成…').evaluate().isNotEmpty | find.textContaining('正在生成').evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await _settleL(tester, rounds: 8);
    await _png(tester, '$_out6/sync1.png');
    final tmp = find.textContaining('位临时码');
    if (tmp.evaluate().isNotEmpty) {
      File('$_out6/sync.json').writeAsStringSync(jsonEncode({'tap': _r(tester.getRect(tmp.first))}));
      await tester.tap(tmp.first, warnIfMissed: false);
      for (var i = 0; i < 10; i++) { await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150))); await tester.pump(const Duration(milliseconds: 100)); }
      await _settleL(tester, rounds: 6);
      await _png(tester, '$_out6/sync_temp.png');
    }
    final qr = find.byTooltip('显示配对二维码');
    debugPrint('MG6 qr button ${qr.evaluate().length}');
    if (qr.evaluate().isNotEmpty) {
      await tester.tap(qr.first, warnIfMissed: false);
      for (var i = 0; i < 20; i++) { await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200))); await tester.pump(const Duration(milliseconds: 100)); }
      await _settleL(tester, rounds: 6);
      await _png(tester, '$_out6/sync2.png');
    }
  });

  testWidgets('home phone', (tester) async {
    final (s, t) = await boot(tester, phone, 3);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    await _settleL(tester, rounds: 12);
    await _png(tester, '$_out6/home_phone.png');
  });

  // 手写批注：真实 App 里开批注模式、换荧光笔划重点、用笔圈选项、打勾，逐帧录制（2x）
  testWidgets('annotate', (tester) async {
    final (s, t) = await boot(tester, phone, 2);
    await tester.runAsync(() async {
      final ord = await s.getQuestionOrdinal(5, 720);
      await s.startSequentialQuiz(bankId: 5, from: ord, to: ord + 49);
    });
    await tester.pumpWidget(_app(s, t, const QuizScreen()));
    await _settleL(tester, rounds: 10);
    final dir = Directory('$_out6/anno');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    var f = 0;
    final taps = <Map<String, Object>>[];
    Future<void> grab() async {
      final el = find.byType(MaterialApp).evaluate().first;
      await tester.runAsync(() async {
        final img = await captureImage(el);
        final bd = await img.toByteData(format: ui.ImageByteFormat.png);
        File('${dir.path}/f_${f.toString().padLeft(5, '0')}.png').writeAsBytesSync(bd!.buffer.asUint8List());
        img.dispose();
      });
    }
    Future<void> frame() async { await tester.pump(const Duration(microseconds: 33333)); f++; await grab(); }
    Future<void> until(double sec) async { while (f < (sec * 30).round()) { await frame(); } }
    Future<void> tap(Finder fd, String label) async {
      if (fd.evaluate().isEmpty) { debugPrint('MG6 找不到 $label'); return; }
      final c = tester.getCenter(fd.first);
      taps.add({'f': f, 'x': c.dx, 'y': c.dy, 'label': label});
      await tester.tap(fd.first, warnIfMissed: false);
    }
    Future<void> stroke(List<Offset> pts, double sec) async {
      final g = await tester.startGesture(pts.first);
      final n = (sec * 30).round();
      for (var i = 1; i <= n; i++) {
        final u = i / n * (pts.length - 1);
        final k = u.floor().clamp(0, pts.length - 2);
        final p = Offset.lerp(pts[k], pts[k + 1], u - k)!;
        // 每帧内再细分几步，让笔迹平滑
        await g.moveTo(p);
        await frame();
      }
      await g.up();
    }

    await grab();
    await until(1.0);
    await tap(find.byTooltip('手写批注'), '手写批注');
    await until(2.0);
    await tap(find.byIcon(Icons.highlight), '荧光笔');
    await until(2.6);
    final q = s.currentQuestion!;
    final hl = _sub(tester, '病理检验', '主要任务');
    await stroke([Offset(hl.left - 2, hl.center.dy + 2), Offset(hl.center.dx, hl.center.dy), Offset(hl.right + 2, hl.center.dy + 1)], .7);
    final err = _sub(tester, '病理检验', '错误');
    await until(3.6);
    await stroke([Offset(err.left - 2, err.center.dy + 1), Offset(err.right + 2, err.center.dy)], .4);
    await until(4.4);
    await tap(find.byIcon(Icons.brush), '笔');
    await until(5.0);
    final c = _sub(tester, q.options[2], q.options[2]);
    final cx = c.center.dx, cy = c.center.dy, rx = c.width / 2 + 16, ry = c.height / 2 + 10;
    final ring = <Offset>[for (var a = -0.6; a <= 6.6; a += .25) Offset(cx + rx * (1 + .03 * (a > 6 ? 1 : 0)) * -_cos(a), cy + ry * _sin(-a))];
    await stroke(ring, 1.0);
    await until(6.4);
    final kx = c.right + 30, ky = c.center.dy;
    await stroke([Offset(kx, ky), Offset(kx + 9, ky + 11), Offset(kx + 30, ky - 16)], .45);
    await until(7.4);
    final wr = _sub(tester, q.options[0], q.options[0]);
    final wx = wr.right + 20, wy = wr.center.dy;
    await stroke([Offset(wx, wy - 9), Offset(wx + 18, wy + 9)], .25);
    await stroke([Offset(wx + 18, wy - 9), Offset(wx, wy + 9)], .25);
    await until(9.5);
    File('${dir.path}/taps.json').writeAsStringSync(jsonEncode({'frames': f + 1, 'taps': taps}));
    debugPrint('MG6 annotate ${f + 1} frames');
  });
}

double _cos(double a) => math.cos(a);
double _sin(double a) => math.sin(a);
