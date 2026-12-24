import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/widgets/home_workbench.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flashcard_app/widgets/kit/telemetry_kit.dart';
import 'package:flashcard_app/widgets/mao_top_bar.dart';
import 'package:flashcard_app/widgets/trend_chart.dart';
import 'package:flashcard_app/widgets/year_heatmap.dart';

Future<void> _loadRealFonts() async {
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

  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
      r'D:\app\android-env\flutter';
  final iconFont = File(
      '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (iconFont.existsSync()) {
    final loader = FontLoader('MaterialIcons');
    final bytes = await iconFont.readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
  }
}

Future<void> _captureToFile(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outPath,
) async {
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext!.findRenderObject()!
        as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final file = File(outPath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bd!.buffer.asUint8List());
  });
}

WorkbenchData _sampleHomeData() => const WorkbenchData(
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
            name: '补体系统激活途径', total: 36, answered: 32, correct: 25, due: 8),
        WorkbenchChapter(
            name: 'MHC 分子与抗原提呈', total: 52, answered: 40, correct: 34, due: 5),
        WorkbenchChapter(
            name: 'T 细胞介导的细胞免疫', total: 45, answered: 38, correct: 33, due: 5),
      ],
      hasUnfinished: true,
      unfinishedAnswered: 18,
      unfinishedTotal: 50,
      unfinishedMode: '刷题',
    );

Map<String, int> _sampleHeatmap(int year) {
  final rng = math.Random(42);
  final map = <String, int>{};
  final start = DateTime(year, 1, 1);
  for (var i = 0; i < 365; i++) {
    final d = DateTime(start.year, start.month, start.day + i);
    if (d.year != year) break;
    final roll = rng.nextDouble();
    final total = roll < 0.28
        ? 0
        : roll < 0.55
            ? 25
            : roll < 0.85
                ? 85
                : 230;
    if (total > 0) {
      map[YearHeatmap.dateKeyOf(d)] = total;
    }
  }
  return map;
}

List<Map<String, dynamic>> _sampleTrend() {
  final rng = math.Random(7);
  final now = DateTime.now();
  return [
    for (var i = 29; i >= 0; i--)
      {
        'date': DateTime(now.year, now.month, now.day - i),
        'total': 30 + rng.nextInt(130),
        'accuracy': 68.0 + rng.nextDouble() * 26.0,
      },
  ];
}

void main() {
  group('AppUiStyle.telemetry（精密仪表）', () {
    test('ThemeService 切换、持久化与暗/浅硬件色板均生效且不破坏瑞士默认风格', () async {
      SharedPreferences.setMockInitialValues({});
      final svc = ThemeService();
      expect(svc.uiStyle, AppUiStyle.swiss);

      final swissDark = svc.darkThemeData.extension<AppThemeColors>()!;
      expect(swissDark.isTelemetry, isFalse);
      expect(swissDark.background, const Color(0xFF0E0E0D));

      await svc.switchUiStyle(AppUiStyle.telemetry);
      expect(svc.uiStyle, AppUiStyle.telemetry);
      expect(ThemeService.styleLabelOf(AppUiStyle.telemetry), '精密仪表');

      final telDark = svc.darkThemeData.extension<AppThemeColors>()!;
      expect(telDark.isTelemetry, isTrue);
      expect(telDark.background, const Color(0xFF000000));
      expect(telDark.surface, const Color(0xFF141414));
      expect(telDark.accent, const Color(0xFFDA291C));

      final telLight = svc.themeData.extension<AppThemeColors>()!;
      expect(telLight.isTelemetry, isTrue);
      expect(telLight.background, const Color(0xFFEFEFEF));
      expect(telLight.surface, const Color(0xFFFFFFFF));

      // 重启后恢复持久化风格
      final restored = ThemeService();
      await restored.init();
      expect(restored.uiStyle, AppUiStyle.telemetry);
    });

    testWidgets('DotMatrixText 支持纯数字、百分比与中英混排且无溢出', (tester) async {
      final svc = ThemeService();
      await svc.switchUiStyle(AppUiStyle.telemetry);
      await tester.pumpWidget(MaterialApp(
        theme: svc.darkThemeData,
        home: const Scaffold(
          body: Column(
            children: [
              DotMatrixText('86.4%'),
              DotMatrixText('14', suffix: '天'),
              DotMatrixText('4天23时'),
              TelemetryFocalDisc(label: '正确率', value: '86.4%', caption: '本周'),
              TelemetryArcGauge(ratio: 0.72),
              TelemetryDotMatrixGrid(ratio: 0.65),
              TelemetryOrbitGauge(ratio: 0.46),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('手机与桌面视口渲染精密仪表（深色 & 浅色）无异常并可选导出截图', (tester) async {
      final shotDir = Platform.environment['TELEMETRY_SHOT_DIR'];
      if (shotDir != null && shotDir.isNotEmpty) {
        await tester.runAsync(_loadRealFonts);
      }

      SharedPreferences.setMockInitialValues({});
      final svc = ThemeService();
      await svc.switchUiStyle(AppUiStyle.telemetry);

      final year = DateTime.now().year;
      final heat = _sampleHeatmap(year);
      final todayKey = YearHeatmap.dateKeyOf(DateTime.now());
      final trend = _sampleTrend();

      Widget buildTelemetryStatsSample(ThemeData theme, GlobalKey key) {
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          home: RepaintBoundary(
            key: key,
            child: Builder(builder: (context) {
              final ac = AppThemeColors.of(context);
              return Scaffold(
                backgroundColor: ac.background,
                appBar: AppBar(
                  title: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TelemetryBrandMark(size: 18),
                      SizedBox(width: 8),
                      Text('统计'),
                    ],
                  ),
                ),
                body: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: ac.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text('统计概览',
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w600,
                                  color: ac.textPrimary)),
                        ),
                        const MJChip(label: '本周', selected: true, dense: true),
                        const SizedBox(width: 4),
                        const MJChip(label: '本月', selected: false, dense: true),
                        const SizedBox(width: 4),
                        const MJChip(label: '全部', selected: false, dense: true),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const Expanded(
                          child: SizedBox(
                            height: 168,
                            child: TelemetryFocalDisc(
                              label: '正确率',
                              value: '86.4%',
                              caption: '本周',
                              diameter: 160,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: MJSurface(
                            radius: 22,
                            padding: const EdgeInsets.all(14),
                            child: SizedBox(
                              height: 140,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('刷题量',
                                      style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: ac.textPrimary)),
                                  const SizedBox(height: 8),
                                  const DotMatrixText('412',
                                      dotSize: 3.1, dotGap: 1.1, charGap: 3.6),
                                  const Spacer(),
                                  const TelemetryArcGauge(
                                      ratio: 0.82, height: 62),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: MJSurface(
                            radius: 22,
                            padding: const EdgeInsets.all(14),
                            child: SizedBox(
                              height: 140,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('学习时长',
                                      style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: ac.textPrimary)),
                                  const SizedBox(height: 8),
                                  const DotMatrixText('4h05m',
                                      dotSize: 2.9, dotGap: 1.0, charGap: 3.2),
                                  const Spacer(),
                                  const TelemetryDotMatrixGrid(
                                      ratio: 0.64, height: 62),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: MJSurface(
                            radius: 22,
                            padding: const EdgeInsets.all(14),
                            child: SizedBox(
                              height: 140,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('最长连击',
                                      style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: ac.textPrimary)),
                                  const SizedBox(height: 8),
                                  const DotMatrixText('14',
                                      suffix: '天',
                                      dotSize: 3.1,
                                      dotGap: 1.1,
                                      charGap: 3.6),
                                  const Spacer(),
                                  const TelemetryOrbitGauge(
                                      ratio: 0.47, height: 62),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    MJSurface(
                      radius: 22,
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const MJSectionHeader(title: '年度坚持'),
                          const SizedBox(height: 8),
                          YearHeatmap(
                            year: year,
                            dailyTotals: heat,
                            todayKey: todayKey,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    MJSurface(
                      radius: 22,
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const MJSectionHeader(title: '近一年趋势'),
                          const SizedBox(height: 8),
                          TrendChart(days: trend),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }),
          ),
        );
      }

      // 1) 手机深色统计仪表盘 (412×915)
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final statsDarkKey = GlobalKey();
      await tester.pumpWidget(
          buildTelemetryStatsSample(svc.darkThemeData, statsDarkKey));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (shotDir != null && shotDir.isNotEmpty) {
        await _captureToFile(
            tester, statsDarkKey, '$shotDir/telemetry_stats_mobile_dark.png');
      }

      // 2) 手机浅色统计仪表盘 (412×915)
      final statsLightKey = GlobalKey();
      await tester
          .pumpWidget(buildTelemetryStatsSample(svc.themeData, statsLightKey));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (shotDir != null && shotDir.isNotEmpty) {
        await _captureToFile(
            tester, statsLightKey, '$shotDir/telemetry_stats_mobile_light.png');
      }

      // 3) 桌面宽屏深色首页工作台 (1440×900)
      tester.view.physicalSize = const Size(1440, 900);
      final homeDesktopKey = GlobalKey();
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: svc.darkThemeData,
        home: RepaintBoundary(
          key: homeDesktopKey,
          child: Scaffold(
            body: Column(
              children: [
                MaoTopBar(
                  index: 0,
                  onSelect: (_) {},
                  onOpenSettings: () {},
                ),
                Expanded(
                  child: HomeWorkbenchView(
                    data: _sampleHomeData(),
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
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (shotDir != null && shotDir.isNotEmpty) {
        await _captureToFile(
            tester, homeDesktopKey, '$shotDir/telemetry_home_desktop_dark.png');
      }
    });
  });
}
