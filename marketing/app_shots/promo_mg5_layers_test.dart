// 宣传片「分层素材」导出器 · maojuan_mg5：真实页面各状态（3x）+ 组件/文字行的真实位置，供 MG 拆开做动画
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
import 'package:flutter/rendering.dart';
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

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _loadAppFonts();
  });

  setUp(() async {
    await DatabaseService.instance.close();
    const src = r'D:\dev\猫卷宣传\宣传片\maojuan_mg3\assets\maojuan_real_clean.db';
    final tmp = Directory.systemTemp.createTempSync('mj_mg5_');
    File(src).copySync('${tmp.path}/flashcard.db');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  testWidgets('quiz layers', (tester) async {
    tester.view.physicalSize = _qSize * 3;
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Directory(_layOut).createSync(recursive: true);

    final s = AppState();
    final t = ThemeService();
    await tester.runAsync(() async {
      await s.init();
      await s.updateSettings(s.settings.copyWith(soundEnabled: false));
      await t.switchTo(AppTheme.clear);
      await t.switchThemeMode(ThemeMode.light);
      final ord = await s.getQuestionOrdinal(5, 720);
      await s.startSequentialQuiz(bankId: 5, from: ord, to: ord + 49);
    });
    await tester.pumpWidget(_app(s, t, const QuizScreen()));
    await _settleL(tester, rounds: 12);

    final q = s.currentQuestion!;
    final W = _qSize.width;
    final info = <String, Object?>{'dpr': 3, 'size': [_qSize.width, _qSize.height]};
    Rect opt(String o) => _box(tester, find.text(o), (r) => r.width > W * .6 && r.width <= W - 20 && r.height < 80);

    // 状态 1：题面
    await _png(tester, '$_layOut/q1.png');
    info['title'] = _r(tester.getRect(find.textContaining('第 ').first));
    info['card'] = _r(_box(tester, find.text(q.title), (r) => r.width > W * .8 && r.width <= W - 20 && r.height > 60 && r.height < 260));
    info['opts1'] = q.options.map((o) => _r(opt(o))).toList();
    info['hint'] = find.textContaining('点击选项').evaluate().isEmpty ? null : _r(tester.getRect(find.textContaining('点击选项').first));

    // 状态 2：点错 A
    final wrong = q.options[q.correctAnswer.startsWith('A') ? 1 : 0];
    await tester.tap(find.text(wrong).first, warnIfMissed: false);
    await _settleL(tester, rounds: 12);
    await _png(tester, '$_layOut/q2.png');
    info['card2'] = _r(_box(tester, find.text(q.title), (r) => r.width > W * .8 && r.width <= W - 20 && r.height > 60 && r.height < 260));
    info['opts2'] = q.options.map((o) => _r(opt(o))).toList();
    final ans = tester.getRect(find.textContaining('正确答案').first).expandToInclude(tester.getRect(find.textContaining('你的答案').first));
    info['answer'] = _r(ans);
    info['aiBtn'] = _r(_box(tester, find.text('查看 AI 解析'), (r) => r.width > W * .6 && r.width <= W - 20 && r.height < 80));
    info['bottom'] = _r(_box(tester, find.text('下一题'), (r) => r.width > W * .8));
    info['correct'] = q.correctAnswer;
    info['wrongIndex'] = q.options.indexOf(wrong);

    // 状态 3：展开 AI 解析（本机缓存的真实解析，不联网）
    await tester.tap(find.text('查看 AI 解析').first, warnIfMissed: false);
    await _settleL(tester, rounds: 16);
    await _png(tester, '$_layOut/q3.png');
    final panel = _box(tester, find.text('AI解析'), (r) => r.width > W * .8 && r.width <= W - 20 && r.height > 200 && r.height < 900);
    info['panel'] = _r(panel);
    info['panelLines'] = _lines(tester, panel);
    final follow = find.text('向 AI 追问');
    if (follow.evaluate().isNotEmpty) info['follow'] = _r(_box(tester, follow, (r) => r.width > W * .7 && r.height < 90));
    info['analysisLen'] = s.currentAnalysis?.length ?? 0;

    File('$_layOut/quiz.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(info));
    debugPrint('LAYERS ok analysis=${info['analysisLen']} lines=${(info['panelLines'] as List).length}');
  });

  // ── 桌面端整页状态（2.5x），交给 tools/xycut.py 自动拆块 ──
  Future<(AppState, ThemeService)> bootD(WidgetTester tester, {bool dark = false}) async {
    tester.view.physicalSize = const Size(1280, 800) * 2.5;
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Directory(_layOut).createSync(recursive: true);
    final s = AppState();
    final t = ThemeService();
    await tester.runAsync(() async {
      await s.init();
      await s.updateSettings(s.settings.copyWith(soundEnabled: false));
      await t.switchTo(AppTheme.clear);
      await t.switchThemeMode(dark ? ThemeMode.dark : ThemeMode.light);
    });
    return (s, t);
  }

  testWidgets('desk home', (tester) async {
    final (s, t) = await bootD(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    await _settleL(tester, rounds: 14);
    await _png(tester, '$_layOut/home.png');
  });

  testWidgets('desk dark', (tester) async {
    final (s, t) = await bootD(tester, dark: true);
    await tester.pumpWidget(_app(s, t, const MainShell(), mode: ThemeMode.dark));
    await _preload(tester);
    await _settleL(tester, rounds: 14);
    await _png(tester, '$_layOut/dark.png');
  });

  testWidgets('desk errorbook', (tester) async {
    final (s, t) = await bootD(tester);
    await tester.pumpWidget(_app(s, t, const ErrorBookScreen()));
    await _settleL(tester, rounds: 14);
    await _png(tester, '$_layOut/errorbook.png');
  });

  testWidgets('desk import', (tester) async {
    final (s, t) = await bootD(tester);
    await tester.pumpWidget(_app(s, t, const MainShell()));
    await _preload(tester);
    tester.state<NavigatorState>(find.byType(Navigator).first)
        .push(MaterialPageRoute<void>(builder: (_) => const ImportScreen()));
    await _settleL(tester, rounds: 10);
    await _png(tester, '$_layOut/import1.png');
    final btn = find.text('一键导入示例题库');
    File('$_layOut/import.json').writeAsStringSync(jsonEncode({'tap': _r(tester.getRect(btn.first))}));
    await tester.tap(btn.first, warnIfMissed: false);
    for (var i = 0; i < 3; i++) { await tester.pump(const Duration(milliseconds: 120)); }
    await _png(tester, '$_layOut/import2.png');
    await _settleL(tester, rounds: 14);
    final ok = find.text('知道了');
    if (ok.evaluate().isNotEmpty) {
      await tester.tap(ok.first, warnIfMissed: false);
      await _settleL(tester, rounds: 8);
    }
    await _png(tester, '$_layOut/home_after.png');
  });

}
