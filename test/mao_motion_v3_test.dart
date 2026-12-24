import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/widgets/ai_response_widget.dart';
import 'package:flashcard_app/utils/design_tokens.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flashcard_app/widgets/kit/mj_logo.dart';
import 'package:flashcard_app/widgets/mao_top_bar.dart';
import 'package:flashcard_app/widgets/quiz/quiz_question_card.dart';

void main() {
  Widget wrap(Widget child, {bool disableAnimations = false}) {
    return ChangeNotifierProvider<ThemeService>(
      create: (_) => ThemeService(),
      child: MaterialApp(
        theme: ThemeService().themeData,
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: disableAnimations),
          child: Scaffold(body: Center(child: child)),
        ),
      ),
    );
  }

  group('MaoMotion 3.0 令牌与层级约束', () {
    test('二级页面时长仍在一级页面 1.5~2.5 倍区间内，出场快于进场', () {
      final ratio = MaoMotion.nestedPage.inMicroseconds /
          MaoMotion.primaryPage.inMicroseconds;
      expect(ratio, greaterThanOrEqualTo(1.5));
      expect(ratio, lessThanOrEqualTo(2.5));
      expect(MaoMotion.exit, lessThan(MaoMotion.overlay));
      expect(MaoMotion.toast, const Duration(milliseconds: 1500));
    });

    test('新曲线在 0..1 区间严格零过冲', () {
      for (final curve in [
        MaoMotion.mechanical,
        MaoMotion.vernierCurve,
        MaoMotion.inkCurve,
        MaoMotion.exitCurve,
      ]) {
        for (var i = 0; i <= 100; i++) {
          final v = curve.transform(i / 100);
          expect(v, inInclusiveRange(0.0, 1.0));
        }
      }
    });
  });

  group('Mao Motion 3.0 核心动效组件', () {
    testWidgets('MJSegmentedControl 游标随选中项平滑迁移，且不抛异常', (tester) async {
      var selected = 'week';
      late StateSetter setOuter;
      await tester.pumpWidget(wrap(StatefulBuilder(
        builder: (context, setState) {
          setOuter = setState;
          return MJSegmentedControl<String>(
            segments: const [
              ('week', '本周'),
              ('month', '本月'),
              ('all', '全部'),
            ],
            value: selected,
            onChanged: (v) => setState(() => selected = v),
          );
        },
      )));
      await tester.pumpAndSettle();

      final thumbBefore =
          tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned));
      setOuter(() => selected = 'all');
      await tester.pump();
      await tester.pumpAndSettle();

      final thumbAfter =
          tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned));
      expect(thumbAfter.left, greaterThan(thumbBefore.left!));
      expect(tester.takeException(), isNull);
    });

    testWidgets('MaoInkLine / MaoStampMark / MaoLinearIndeterminate / MJSkeleton 正常渲染且尊重减弱动态',
        (tester) async {
      await tester.pumpWidget(wrap(
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            MaoInkLine(thickness: 2),
            SizedBox(height: 8),
            MaoStampMark(isCheck: true, color: Colors.green),
            MaoStampMark(isCheck: false, color: Colors.red),
            SizedBox(height: 8),
            MaoLinearIndeterminate(width: 64, height: 2),
            SizedBox(height: 8),
            MJSkeleton(width: 120, height: 12),
            SizedBox(height: 8),
            MaoBlinkCursor(),
            SizedBox(height: 8),
            MJAnimatedLogo(progress: 0.5, size: 64),
          ],
        ),
      ));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);

      // 减弱动态模式：零动画循环也能干净收尾
      await tester.pumpWidget(wrap(
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            MaoInkLine(thickness: 2),
            MaoStampMark(isCheck: true, color: Colors.green),
            MaoLinearIndeterminate(width: 64, height: 2),
            MJSkeleton(width: 120, height: 12),
            MaoBlinkCursor(),
            MJAnimatedLogo(progress: 1.0, size: 64),
          ],
        ),
        disableAnimations: true,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('QuizOptionRow 答对画勾、答错触发微震且不越界', (tester) async {
      var state = QuizOptionState.neutral;
      late StateSetter setOuter;
      await tester.pumpWidget(wrap(StatefulBuilder(
        builder: (context, setState) {
          setOuter = setState;
          return QuizOptionRow(
            label: 'A',
            text: '选项内容',
            selected: false,
            state: state,
            onTap: () {},
          );
        },
      )));
      await tester.pumpAndSettle();
      expect(find.byType(MaoStampMark), findsNothing);

      setOuter(() => state = QuizOptionState.wrong);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(MaoStampMark), findsOneWidget);
      await tester.pumpAndSettle();

      setOuter(() => state = QuizOptionState.correct);
      await tester.pumpAndSettle();
      expect(find.byType(MaoStampMark), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MaoTopBar 共享游标随 index 切换滑移', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var index = 0;
      late StateSetter setOuter;
      await tester.pumpWidget(wrap(StatefulBuilder(
        builder: (context, setState) {
          setOuter = setState;
          return Align(
            alignment: Alignment.topCenter,
            child: MaoTopBar(
              index: index,
              onSelect: (i) => setState(() => index = i),
              onOpenSettings: () {},
            ),
          );
        },
      )));
      await tester.pumpAndSettle();

      final bar0 =
          tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned));
      setOuter(() => index = 2);
      await tester.pump();
      await tester.pumpAndSettle();

      final bar2 =
          tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned));
      expect(bar2.left, greaterThan(bar0.left!));
      expect(tester.takeException(), isNull);
    });
  });

  group('视觉语义与独立风格（温暖纸品 / 三套纸品主题 / AI 红蓝分色）', () {
    test('AI 知识点高亮 info 与避坑警示 danger 明确分色，三套主题性格区分', () {
      final ts = ThemeService();
      final clearLight = ts.themeData.extension<AppThemeColors>()!;
      expect(clearLight.info, isNot(clearLight.danger));
      expect(clearLight.infoSoft, isNot(clearLight.dangerSoft));

      // 松烟蓝墨与朱砂纸白强调色不同（有真实换主题感知）
      final clearPreview = ThemeService.previewColorsOf(AppTheme.clear);
      final sagePreview = ThemeService.previewColorsOf(AppTheme.sage);
      expect(sagePreview.last, isNot(clearPreview.last));
    });

    testWidgets('AI 解析 ==关键词== 走钴蓝 info，!!避坑!! 走警示红 danger', (tester) async {
      await tester.pumpWidget(wrap(
        const AiResponseWidget(text: '题眼：==关键机制== 与 !!常见陷阱!!'),
      ));
      await tester.pumpAndSettle();

      final ac = ThemeService().themeData.extension<AppThemeColors>()!;
      final rich = tester.widgetList<RichText>(find.byType(RichText));
      Color? blueKwColor;
      Color? redKwColor;
      for (final r in rich) {
        r.text.visitChildren((span) {
          if (span is TextSpan) {
            if (span.text == '关键机制') blueKwColor = span.style?.color;
            if (span.text == '常见陷阱') redKwColor = span.style?.color;
          }
          return true;
        });
      }
      expect(blueKwColor, ac.info);
      expect(redKwColor, ac.danger);
      expect(blueKwColor, isNot(redKwColor));
    });

    testWidgets('界面风格开关：瑞士精密 ↔ 温暖纸品独立切换（空态手绘猫 + 顶栏猫耳标志）',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ts = ThemeService();
      await tester.pumpWidget(ChangeNotifierProvider<ThemeService>.value(
        value: ts,
        child: Consumer<ThemeService>(
          builder: (context, service, _) => MaterialApp(
            theme: service.themeData,
            home: Scaffold(
              body: Column(
                children: [
                  MaoTopBar(index: 0, onSelect: (_) {}, onOpenSettings: () {}),
                  const Expanded(child: MJEmptyState(title: '空空如也')),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 默认瑞士精密：顶栏无 MJLogo、空态无 MaoPaperCatMark
      expect(ts.uiStyle, AppUiStyle.swiss);
      expect(find.byType(MJLogo), findsNothing);
      expect(find.byType(MaoPaperCatMark), findsNothing);

      // 切换为温暖纸品：顶栏出现猫耳 Logo，空态出现单色细线猫卷简笔画
      // switchUiStyle 内部异步写 SharedPreferences，测试里用 runAsync 避免假异步挂起
      await tester.runAsync(() => ts.switchUiStyle(AppUiStyle.warmPaper));
      await tester.pumpAndSettle();
      expect(find.byType(MJLogo), findsOneWidget);
      expect(find.byType(MaoPaperCatMark), findsOneWidget);
    });

    testWidgets('设置-外观页可独立切换「界面风格」（瑞士精密 / 温暖纸品）', (tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ts = ThemeService();
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: AppState()),
          ChangeNotifierProvider<SyncEngine>.value(value: SyncEngine.instance),
          ChangeNotifierProvider<ThemeService>.value(value: ts),
        ],
        child: MaterialApp(
          theme: ts.themeData,
          home: const SettingsScreen(group: SettingsGroup.appearance),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('界面风格'), findsOneWidget);
      expect(find.text('瑞士精密'), findsOneWidget);
      expect(find.text('温暖纸品'), findsOneWidget);
      expect(find.text('朱砂纸白'), findsOneWidget);
      expect(find.text('松烟蓝墨'), findsOneWidget);
      expect(find.text('宣纸纯白'), findsOneWidget);

      await tester.tap(find.text('温暖纸品'));
      await tester.pumpAndSettle();
      expect(ts.uiStyle, AppUiStyle.warmPaper);
    });
  });

  group('同版本旧库自愈回归（防止点击题库一直转圈）', () {
    test('user_version=13 但缺 chapter/subject 列的旧库打开时自动补齐并可查章节', () async {
      await DatabaseService.instance.close();
      final tmpDir = Directory.systemTemp.createTempSync('mj_v13_heal_');
      final dbPath = '${tmpDir.path}/legacy_v13.db';
      DatabaseService.overrideDbPath = dbPath;
      addTearDown(() async {
        await DatabaseService.instance.close();
        DatabaseService.overrideDbPath = null;
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      // 先正常建库，再模拟旧 v13 库：questions 表不含 chapter 列、question_banks 不含 subject 列，
      // 但 user_version 已经是 13（覆盖安装时 sqflite 不会调用 onUpgrade）。
      final initDb = await DatabaseService.instance.database;
      final bankId = await initDb.insert('question_banks', {
        'name': '旧版题库',
        'created_at': DateTime.now().toIso8601String(),
      });
      await initDb.insert('questions', {
        'bank_id': bankId,
        'title': '测试题',
        'options': '[]',
        'correct_answer': 'A',
        'question_type': 'single_choice',
        'created_at': DateTime.now().toIso8601String(),
      });
      await DatabaseService.instance.close();

      sqfliteFfiInit();
      final raw = await databaseFactoryFfi.openDatabase(dbPath);
      await raw.execute('PRAGMA foreign_keys = OFF');
      await raw.execute('''
        CREATE TABLE questions_old (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          bank_id INTEGER NOT NULL,
          title TEXT NOT NULL,
          options TEXT NOT NULL,
          correct_answer TEXT NOT NULL,
          analysis TEXT,
          question_type TEXT NOT NULL DEFAULT 'single_choice',
          source TEXT,
          knowledge_point TEXT,
          created_at TEXT NOT NULL,
          uid TEXT,
          updated_at TEXT
        )
      ''');
      await raw.execute('''
        INSERT INTO questions_old (id, bank_id, title, options, correct_answer, analysis, question_type, source, knowledge_point, created_at, uid, updated_at)
        SELECT id, bank_id, title, options, correct_answer, analysis, question_type, source, knowledge_point, created_at, uid, updated_at FROM questions
      ''');
      await raw.execute('DROP TABLE questions');
      await raw.execute('ALTER TABLE questions_old RENAME TO questions');
      await raw.execute('PRAGMA user_version = ${DatabaseService.schemaVersion}');
      await raw.close();

      // 重新通过 DatabaseService 打开：onOpen 必须自动补回 chapter 列
      final chapters = await DatabaseService.instance.getBankChapters(bankId);
      expect(chapters, isEmpty);
      final qs = await DatabaseService.instance.getQuestionsByBankOrdered(bankId);
      expect(qs.length, 1);
      expect(qs.first.title, '测试题');
    });
  });
}
