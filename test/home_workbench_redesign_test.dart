import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/widgets/home_workbench.dart';
import 'package:flashcard_app/widgets/kit/telemetry_kit.dart';
import 'package:flashcard_app/widgets/mao_top_bar.dart';

Future<void> _loadFonts() async {
  final miSans = FontLoader('MiSans');
  for (final path in [
    'fonts/MiSans-Regular.ttf',
    'fonts/MiSans-Semibold.ttf',
  ]) {
    final f = File(path);
    if (f.existsSync()) {
      final bytes = await f.readAsBytes();
      miSans.addFont(Future.value(ByteData.sublistView(bytes)));
    }
  }
  await miSans.load();

  final flutterRoot =
      Platform.environment['FLUTTER_ROOT'] ?? r'D:\app\android-env\flutter';
  final iconFont = File(
      '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (iconFont.existsSync()) {
    final loader = FontLoader('MaterialIcons');
    final bytes = await iconFont.readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey key,
  String outPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(outPath);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bd!.buffer.asUint8List());
  });
}

WorkbenchData _demoData() => const WorkbenchData(
      banks: [
        WorkbenchBank(id: 1, name: '医学免疫学', total: 353, accuracy: 86.4),
        WorkbenchBank(id: 2, name: '生理学核心题库', total: 420, accuracy: 91.2),
        WorkbenchBank(id: 3, name: '药理学重点', total: 284, accuracy: 78.5),
        WorkbenchBank(id: 4, name: '系统解剖学', total: 400, accuracy: 82.0),
      ],
      currentBankId: 1,
      quote: '做题有数，学习有度。',
      dueCount: 24,
      todayTotal: 68,
      weekTotal: 412,
      weekAccuracy: 86.4,
      weekDurationSeconds: 14700,
      streakDays: 14,
      weekDays: [
        WorkbenchDay(label: '一', total: 52),
        WorkbenchDay(label: '二', total: 74),
        WorkbenchDay(label: '三', total: 38),
        WorkbenchDay(label: '四', total: 96),
        WorkbenchDay(label: '五', total: 64),
        WorkbenchDay(label: '六', total: 20),
        WorkbenchDay(label: '日', total: 68),
      ],
      chapters: [
        WorkbenchChapter(
            name: '免疫球蛋白结构与功能', total: 48, answered: 44, correct: 41, due: 6),
        WorkbenchChapter(
            name: '补体系统激活途径', total: 36, answered: 32, correct: 18, due: 8),
        WorkbenchChapter(
            name: 'MHC 分子与抗原提呈', total: 52, answered: 40, correct: 34, due: 5),
        WorkbenchChapter(
            name: 'T 细胞介导的细胞免疫', total: 45, answered: 38, correct: 33, due: 5),
        WorkbenchChapter(
            name: '超敏反应与自身免疫', total: 40, answered: 30, correct: 21, due: 0),
      ],
      hasUnfinished: true,
      unfinishedAnswered: 18,
      unfinishedTotal: 50,
      unfinishedMode: '刷题',
    );

Widget _buildHomeHost({
  required ThemeData theme,
  required GlobalKey key,
  required bool mobile,
  required WorkbenchData data,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    home: RepaintBoundary(
      key: key,
      child: Builder(builder: (context) {
        final ac = AppThemeColors.of(context);
        return Scaffold(
          backgroundColor: ac.background,
          appBar: mobile
              ? AppBar(
                  title: ac.isTelemetry
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TelemetryBrandMark(size: 18),
                            SizedBox(width: 8),
                            Text('猫卷'),
                          ],
                        )
                      : const Text('猫卷'),
                  actions: [
                    IconButton(
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: () {}),
                    IconButton(
                        icon: const Icon(Icons.settings_outlined),
                        onPressed: () {}),
                  ],
                )
              : null,
          body: Column(
            children: [
              if (!mobile)
                MaoTopBar(
                  index: 0,
                  onSelect: (_) {},
                  onOpenSettings: () {},
                ),
              Expanded(
                child: HomeWorkbenchView(
                  data: data,
                  notices: const [],
                  onSelectBank: (_) {},
                  onContinue: () {},
                  onNewRound: () {},
                  onWrongBook: () {},
                  onOpenBankManage: () {},
                  onImport: () {},
                  onRefresh: () {},
                ),
              ),
            ],
          ),
        );
      }),
    ),
  );
}

void main() {
  testWidgets('首页工作台重构：桌面 1440×900 与手机 390×844 在瑞士/精密仪表风格下均无溢出',
      (tester) async {
    final shotDir = Platform.environment['HOME_REDESIGN_SHOT_DIR'];
    if (shotDir != null && shotDir.isNotEmpty) {
      await tester.runAsync(_loadFonts);
    }

    SharedPreferences.setMockInitialValues({});
    final data = _demoData();

    final swissSvc = ThemeService();
    final telSvc = ThemeService();
    await telSvc.switchUiStyle(AppUiStyle.telemetry);

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1.0;

    // 1. Desktop Swiss Light (1440x900)
    tester.view.physicalSize = const Size(1440, 900);
    final k1 = GlobalKey();
    await tester.pumpWidget(_buildHomeHost(
      theme: swissSvc.themeData,
      key: k1,
      mobile: false,
      data: data,
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('医学免疫学'), findsWidgets);
    expect(find.text('继续上次刷题'), findsOneWidget);
    expect(find.text('知识点目录'), findsOneWidget);
    expect(find.text('本周节奏'), findsOneWidget);
    // 确保无多余眉题与装饰文案
    expect(find.textContaining('CURRENT BOOK'), findsNothing);
    expect(find.text('本地已保存'), findsNothing);
    if (shotDir != null && shotDir.isNotEmpty) {
      await _capture(tester, k1, '$shotDir/home_redesign_desktop_swiss.png');
    }

    // 2. Desktop Telemetry Dark (1440x900)
    final k2 = GlobalKey();
    await tester.pumpWidget(_buildHomeHost(
      theme: telSvc.darkThemeData,
      key: k2,
      mobile: false,
      data: data,
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (shotDir != null && shotDir.isNotEmpty) {
      await _capture(tester, k2, '$shotDir/home_redesign_desktop_telemetry.png');
    }

    // 3. Mobile Swiss Light (390x844)
    tester.view.physicalSize = const Size(390, 844);
    final k3 = GlobalKey();
    await tester.pumpWidget(_buildHomeHost(
      theme: swissSvc.themeData,
      key: k3,
      mobile: true,
      data: data,
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (shotDir != null && shotDir.isNotEmpty) {
      await _capture(tester, k3, '$shotDir/home_redesign_mobile_swiss.png');
    }

    // 4. Mobile Telemetry Dark (390x844)
    final k4 = GlobalKey();
    await tester.pumpWidget(_buildHomeHost(
      theme: telSvc.darkThemeData,
      key: k4,
      mobile: true,
      data: data,
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (shotDir != null && shotDir.isNotEmpty) {
      await _capture(tester, k4, '$shotDir/home_redesign_mobile_telemetry.png');
    }
  });
}
