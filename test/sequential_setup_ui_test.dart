import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/screens/sequential_setup_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/image_occlusion.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';

Future<void> _loadFonts() async {
  final miSans = FontLoader('MiSans');
  for (final path in [
    'fonts/MiSans-Regular.ttf',
    'fonts/MiSans-Medium.ttf',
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _loadFonts();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.close();
    tempDir = await Directory.systemTemp.createTemp('mj_seq_ui_test_');
    DatabaseService.overrideDbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets(
      'SequentialSetupScreen 选中末题 277-277 不崩画布且底栏完整显示区间',
      (tester) async {
    late int bankId;
    late AppState appState;
    await tester.runAsync(() async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      bankId = await db.insertBank(QuestionBank(
        name: '277题真机复现测试库',
        fileSource: 'json',
        createdAt: now,
      ));
      final qs = <Question>[
        for (var i = 1; i <= 277; i++)
          Question(
            bankId: bankId,
            title: '第 $i 题测试题干',
            options: const ['甲', '乙', '丙', '丁'],
            correctAnswer: 'A',
            questionType: 'single_choice',
            createdAt: now,
          ),
      ];
      await db.insertQuestions(qs);
      await db.updateBankQuestionCount(bankId, qs.length);

      appState = AppState();
      await appState.init();
    });

    final themeService = ThemeService();
    final boundaryKey = GlobalKey();

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: themeService),
        ],
        child: RepaintBoundary(
          key: boundaryKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: themeService.themeData,
            home: SequentialSetupScreen(initialBankId: bankId),
          ),
        ),
      ),
    );
    // 等 4 个串行 SQLite 查询在真实事件循环中跑完（无不定态进度条且热力图已渲染）
    final indeterminateLoader = find.byWidgetPredicate(
      (w) => w is LinearProgressIndicator && w.value == null,
    );
    await tester.pump();
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      if (indeterminateLoader.evaluate().isEmpty &&
          find.text('题号全景热力图').evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(indeterminateLoader, findsNothing);

    // 1. 先滚到区间控制台输入 277 - 277（原崩溃复现条件：from == total 且 cellW < 2.0）
    final scrollable = find
        .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down)
        .first;
    await tester.scrollUntilVisible(
      find.text('刷题区间与策略（按入库顺序）'),
      300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();

    final textFields = find.byType(TextField);
    expect(textFields, findsNWidgets(2));
    await tester.enterText(textFields.at(0), '277');
    await tester.enterText(textFields.at(1), '277');
    await tester.pumpAndSettle();

    // 画布不得抛 ArgumentError / RangeError
    expect(tester.takeException(), isNull);

    // 校验底栏无截断、只保留简洁的「开始刷题」
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('开始刷题'), findsOneWidget);

    // 滚动回 MAP 与 STAGE 区域，校验图例仍在 MAP 卡片内、STAGE 与 MAP 左对齐
    await tester.scrollUntilVisible(
      find.text('题号全景热力图'),
      -300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final mapSurface = find.ancestor(
      of: find.text('题号全景热力图'),
      matching: find.byType(MJSurface),
    );
    final stageSurface = find.ancestor(
      of: find.text('智能分段闯关'),
      matching: find.byType(MJSurface),
    );
    final legendText = find.text('当前选中 277–277');
    expect(mapSurface, findsOneWidget);
    expect(stageSurface, findsOneWidget);
    expect(legendText, findsOneWidget);

    final mapRect = tester.getRect(mapSurface);
    final stageRect = tester.getRect(stageSurface);
    final legendRect = tester.getRect(legendText);

    // 图例必须严格落在 MAP 卡片之内（此前画布栈失衡把它冲出卡片外 >100px）
    expect(legendRect.top, greaterThanOrEqualTo(mapRect.top));
    expect(legendRect.bottom, lessThanOrEqualTo(mapRect.bottom));
    // STAGE 卡片左边距必须与 MAP 卡片严格对齐（此前被右推 ~48px）
    expect((stageRect.left - mapRect.left).abs(), lessThanOrEqualTo(1.0));

    final captureDir = Platform.environment['MJ_SEQ_CAPTURE_DIR'];
    if (captureDir != null && captureDir.isNotEmpty) {
      await _capture(tester, boundaryKey, p.join(captureDir, 'seq_277_map.png'));
    }

    // 2. 切回 164 - 183 滚动到区间控制台，验证 RangeSlider / TextField / 底栏
    await tester.scrollUntilVisible(
      find.text('刷题区间与策略（按入库顺序）'),
      300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    await tester.enterText(textFields.at(0), '164');
    await tester.enterText(textFields.at(1), '183');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('开始刷题'), findsOneWidget);

    if (captureDir != null && captureDir.isNotEmpty) {
      await _capture(
          tester, boundaryKey, p.join(captureDir, 'seq_164_183_console.png'));
    }
  });

  test('全题型测试 JSON 文件可无错解析、导入并完整回读所有 10 种题型与复合材料/配图/图遮',
      () async {
    final jsonFile =
        File(r'd:\dev\deliverables\maojuan_all_types_test_bank.json');
    if (!jsonFile.existsSync()) {
      return;
    }

    final (groups, parseErr) = await BankFileService.parseJsonFile(jsonFile.path);
    expect(parseErr, isNull);
    expect(groups.keys, contains('猫卷全题型测试题库'));
    final parsed = groups['猫卷全题型测试题库']!;
    expect(parsed.length, 17);

    // 校验 10 种题型一个不落
    final expectedTypes = <String>{
      'single_choice',
      'multi_choice',
      'true_false',
      'fill_blank',
      'cloze',
      'image_occlusion',
      'calc',
      'ming_jie',
      'jian_da',
      'jie_da',
    };
    final actualTypes = parsed.map((q) => q.questionType).toSet();
    expect(actualTypes, containsAll(expectedTypes));

    // 校验完整写入 SQLite 并回读
    final (bankCount, qCount, importErr, renamed) =
        await BankFileService.importJsonFile(jsonFile.path);
    expect(importErr, isNull);
    expect(bankCount, 1);
    expect(qCount, 17);
    expect(renamed, 0);

    final db = DatabaseService.instance;
    final banks = await db.getAllBanks();
    expect(banks.length, 1);
    final stored = await db.getQuestionsByBank(banks.first.id!);
    expect(stored.length, 17);

    // 验证章节分段可用（4 个章节）
    final chapters =
        stored.map((q) => q.chapter).whereType<String>().toSet();
    expect(chapters.length, 4);

    // 验证复合材料 / 病例串题（3 小题同 groupKey）
    final materialQs = stored.where((q) => q.hasMaterial).toList();
    expect(materialQs.length, 3);
    expect(materialQs.map((q) => q.groupKey).toSet(), {'case_ami_001'});
    expect(materialQs.map((q) => q.groupOrder).toList(), [1, 2, 3]);

    // 验证图遮题与内联配图均正确入库 question_images 并可回读
    final occQ = stored.firstWhere((q) => q.questionType == 'image_occlusion');
    final inlineImgQ =
        stored.firstWhere((q) => q.title.contains('{{img:0}}'));
    final imageMap =
        await db.getImagesForQuestions([occQ.id!, inlineImgQ.id!]);

    final occImages = imageMap[occQ.id!] ?? const [];
    expect(occImages.length, 1);
    expect(occImages.first.content.length, greaterThan(1000));
    final boxes = OcclusionBox.decodeList(occQ.occlusionJson);
    expect(boxes.length, 4);
    expect(boxes.map((b) => b.label).toList(),
        ['传入神经', '神经中枢', '传出神经', '效应器']);

    final inlineImages = imageMap[inlineImgQ.id!] ?? const [];
    expect(inlineImages.length, 1);
    expect(inlineImages.first.content.length, greaterThan(1000));
  });
}
