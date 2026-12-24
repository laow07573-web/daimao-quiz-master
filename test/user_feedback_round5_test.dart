import 'dart:io';

import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/profile_tab.dart';
import 'package:flashcard_app/screens/quick_start_screen.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
import 'package:flashcard_app/screens/splash_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/guide_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/math_symbol_normalizer.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/text_direction_helper.dart';
import 'package:flashcard_app/widgets/annotation_canvas.dart';
import 'package:flashcard_app/widgets/quiz/quiz_question_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _host(
  Widget child, {
  AppState? appState,
  ThemeService? themeService,
}) {
  final ts = themeService ?? ThemeService();
  final app = appState ?? AppState();
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<ThemeService>.value(value: ts),
    ],
    child: MaterialApp(
      theme: ts.themeData,
      home: child,
    ),
  );
}

Future<void> settleFrames(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)));
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> teardownTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await settleFrames(tester);
  await tester.pump(const Duration(seconds: 12));
  await settleFrames(tester);
  await tester.runAsync(() => DatabaseService.instance.close());
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({GuideService.keyGuideSeenV3: true});
    GuideService.instance.resetCacheForTest();
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath =
        '${dir.path}/flashcard_app/test_round5_${DateTime.now().millisecondsSinceEpoch}_${DateTime.now().microsecond}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  group('1. MathSymbolNormalizer & 矩阵渲染', () {
    test('还原线代 PPT PDF 中全部常见私用区 PUA 符号且零残留', () {
      const garbled =
          '\uF06C1 = 1, \uF061 = (1, 0)\u1D40, \uF062 = 2, \uF067 = 3, '
          'a \uF0CE C, m \uF0B4 n, \uF06C1 \uF0B9 \uF06C2, '
          '\uF05C A = \uF04C, \uF051 A\u207B\u00B9, A \uF0DB B, A \uF0DE B, '
          '\uF0DC B, \uF0E6 \uF0E7 \uF0E8 \uF0F6 \uF0F7 \uF0F8';
      final cleaned = MathSymbolNormalizer.normalize(garbled);
      expect(cleaned, contains('λ'));
      expect(cleaned, contains('α'));
      expect(cleaned, contains('β'));
      expect(cleaned, contains('γ'));
      expect(cleaned, contains('∈'));
      expect(cleaned, contains('×'));
      expect(cleaned, contains('≠'));
      expect(cleaned, contains('∴'));
      expect(cleaned, contains('∵'));
      expect(cleaned, contains('⇔'));
      expect(cleaned, contains('⇒'));
      expect(cleaned, contains('⇐'));
      expect(MathSymbolNormalizer.containsPua(cleaned), isFalse);

      final report = MathSymbolNormalizer.analyzePua(garbled);
      expect(report.puaCount, greaterThanOrEqualTo(12));
      expect(report.hasHeavyMathLayout, isTrue);
    });

    testWidgets('MathTextRenderer 正常渲染 pmatrix/vmatrix/cases/overline 与乱码兜底',
        (tester) async {
      const expr =
          r'A = \begin{pmatrix} 2 & 2 & -2 \\ 2 & 5 & -4 \\ -2 & -4 & 5 \end{pmatrix}, '
          r'|A| = \begin{vmatrix} 1 & b \\ b & 3 \end{vmatrix}, '
          r'\begin{cases} x_1 = 0 \\ x_2 = 1 \end{cases}, '
          r'\overline{A} \quad '
          '\uF06C = 1';
      await tester.pumpWidget(_host(
        Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: MathTextRenderer.buildText(expr),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(Table), findsNWidgets(3));
      expect(tester.takeException(), isNull);
    });
  });

  group('2. 自动语言与 RTL/LTR 排版方向检测', () {
    test('阿拉伯语混数字、中文夹阿语、纯英文识别正确', () {
      expect(
        detectTextDirection('6. ستقلع الرحلة الأخيرة في (ساعة) 21:00'),
        TextDirection.rtl,
      );
      expect(
        detectTextDirection('أ- الساعة الحادية والعشرين'),
        TextDirection.rtl,
      );
      expect(
        detectTextDirection('ما هو API في البرمجة؟'),
        TextDirection.rtl,
      );
      expect(
        detectTextDirection('阿拉伯语「مرحبا」是什么意思？'),
        TextDirection.ltr,
      );
      expect(
        detectTextDirection('急性心肌梗死急诊处理'),
        TextDirection.ltr,
      );
    });

    testWidgets('QuizOptionRow 对阿拉伯语选项自动启用 TextDirection.rtl',
        (tester) async {
      await tester.pumpWidget(_host(
        Scaffold(
          body: QuizOptionRow(
            label: 'A',
            text: 'الساعة الحادية والعشرين',
            selected: false,
            onTap: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final rowDir = tester.widget<Directionality>(
        find.ancestor(
          of: find.text('الساعة الحادية والعشرين'),
          matching: find.byType(Directionality),
        ).first,
      );
      expect(rowDir.textDirection, TextDirection.rtl);
      expect(tester.takeException(), isNull);
    });
  });

  group('3. 文本右边缘齐平回归（我的页 / 快速开始页）', () {
    testWidgets('ProfileTab 所有入口右侧箭头 X 坐标完全齐平', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final ts = ThemeService()..switchUiStyle(AppUiStyle.telemetry);
      await tester.pumpWidget(_host(
        const Scaffold(body: ProfileTab()),
        themeService: ts,
      ));
      await tester.pumpAndSettle();

      final chevrons = find.byIcon(Icons.chevron_right_sharp);
      expect(chevrons, findsNWidgets(5));
      final rights = [
        for (var i = 0; i < 5; i++) tester.getTopRight(chevrons.at(i)).dx,
      ];
      for (final x in rights) {
        expect((x - rights.first).abs(), lessThanOrEqualTo(0.5),
            reason: '所有入口箭头右边缘必须齐平，实际: $rights');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('QuickStartScreen 所有快捷入口右侧箭头 X 坐标完全齐平', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final ts = ThemeService()..switchUiStyle(AppUiStyle.telemetry);
      await tester.pumpWidget(_host(
        const Scaffold(body: QuickStartScreen()),
        themeService: ts,
      ));
      await tester.pumpAndSettle();

      final arrows = find.byIcon(Icons.arrow_forward_sharp);
      expect(arrows, findsNWidgets(5));
      final rights = [
        for (var i = 0; i < 5; i++) tester.getTopRight(arrows.at(i)).dx,
      ];
      for (final x in rights) {
        expect((x - rights.first).abs(), lessThanOrEqualTo(0.5),
            reason: '所有入口箭头右边缘必须齐平，实际: $rights');
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('4. 启动闪屏、统一解析入口、移动端全屏批注、高数自评与错题本顺序', () {
    testWidgets('SplashScreen 首帧即可见标题与今日一言，并等待 initApp 完成',
        (tester) async {
      var initFinished = false;
      await tester.pumpWidget(_host(
        SplashScreen(
          initApp: () async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            initFinished = true;
          },
        ),
      ));
      await tester.pump();
      expect(find.text('猫卷'), findsOneWidget);
      expect(find.text('今日一言'), findsOneWidget);
      final fades = tester
          .widgetList<FadeTransition>(find.byType(FadeTransition))
          .map((w) => w.opacity.value)
          .toList();
      expect(fades.every((v) => v >= 0.35), isTrue,
          reason: '首帧标题与一言不应全透明，实际: $fades');
      await tester.pump(const Duration(milliseconds: 100));
      expect(initFinished, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('QuizScreen 统一「查看解析」按钮：有本地先开本地；移动端批注覆盖全视口',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final b = await db.insertBank(QuestionBank(name: '解析合并库', createdAt: now));
        await db.insertQuestions([
          Question(
            bankId: b,
            title: '1+1等于几？',
            options: const ['1', '2', '3', '4'],
            correctAnswer: 'B',
            analysis: '基础加法：1+1=2。',
            questionType: 'single_choice',
            createdAt: now,
          ),
        ]);
        appState = AppState();
        await appState.init();
        appState.selectOnlyBank(b);
        await appState.startQuiz();
      });

      await tester.pumpWidget(_host(const QuizScreen(), appState: appState));
      await settleFrames(tester);

      // 移动端进入批注：页面层画布应铺满可用区域（远高于仅题干卡片高度）
      await tester.tap(find.byTooltip('手写批注'));
      await settleFrames(tester);
      final canvasFinder = find.byType(AnnotationCanvas);
      expect(canvasFinder, findsOneWidget);
      expect(tester.getSize(canvasFinder).height, greaterThan(600));
      // 退出批注
      await tester.tap(find.byTooltip('手写批注'));
      await settleFrames(tester);

      // 作答后仅展示一个「查看解析」按钮（DB 写入走 runAsync 真实 zone）
      await tester.runAsync(() => appState.submitAnswer('B'));
      await settleFrames(tester);
      expect(find.text('查看解析'), findsOneWidget);
      expect(find.text('查看 AI 解析'), findsNothing);
      await tester.tap(find.text('查看解析'));
      await settleFrames(tester);
      expect(find.text('本地解析'), findsOneWidget);
      expect(find.textContaining('基础加法：1+1=2。', findRichText: true), findsOneWidget);
      expect(find.text('使用 AI 深度解析'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await teardownTree(tester);
    });

    testWidgets('QuizScreen 复杂矩阵 calc 题提供「草稿算完，直接核对解答」路径',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final b = await db.insertBank(QuestionBank(name: '高数库', createdAt: now));
        await db.insertQuestions([
          Question(
            bankId: b,
            title: r'求正交矩阵 C，使 C^T A C = \Lambda。',
            options: const [],
            correctAnswer:
                r'\begin{pmatrix} 1 & 0 \\ 0 & 10 \end{pmatrix}',
            questionType: 'calc',
            createdAt: now,
          ),
        ]);
        appState = AppState();
        await appState.init();
        appState.selectOnlyBank(b);
        await appState.startQuiz();
      });

      await tester.pumpWidget(_host(const QuizScreen(), appState: appState));
      await settleFrames(tester);
      expect(find.text('草稿算完，直接核对解答'), findsOneWidget);
      expect(find.textContaining('复杂矩阵/多步推导题建议先点'), findsOneWidget);
      await tester.tap(find.text('草稿算完，直接核对解答'));
      await settleFrames(tester);
      expect(find.text('忘了'), findsOneWidget);
      expect(find.text('秒答'), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(tester.takeException(), isNull);
      await teardownTree(tester);
    });

    testWidgets('ErrorBookScreen 分段把「近24h错题」置于最右侧且筛选无异常',
        (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now();
        final b = await db.insertBank(
            QuestionBank(name: '错题库A', createdAt: now.toIso8601String()));
        final qid = (await db.insertQuestions([
          Question(
            bankId: b,
            title: '测试错题 1',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            knowledgePoint: '免疫球蛋白',
            createdAt: now.toIso8601String(),
          ),
        ]))
            .first;
        final s = await db.insertSession(
          QuizSession(
            bankIds: '$b',
            mode: 'normal',
            totalQuestions: 1,
            wrongCount: 1,
            startTime: now.toIso8601String(),
          ),
        );
        await db.insertAnswerRecord(AnswerRecord(
          sessionId: s,
          questionId: qid,
          userAnswer: 'B',
          isCorrect: false,
          answeredAt: now.subtract(const Duration(hours: 1)).toIso8601String(),
        ));
        appState = AppState();
        await appState.init();
      });

      final ts = ThemeService()..switchUiStyle(AppUiStyle.telemetry);
      await tester.pumpWidget(_host(
        const ErrorBookScreen(),
        appState: appState,
        themeService: ts,
      ));
      await settleFrames(tester);
      for (var i = 0; i < 10 && find.text('按题库浏览').evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 100));
      }

      final overviewX = tester.getCenter(find.text('按题库浏览')).dx;
      final deckX = tester.getCenter(find.textContaining('逐题清单')).dx;
      final recentX = tester.getCenter(find.textContaining('近24h错题')).dx;
      expect(overviewX, lessThan(deckX));
      expect(deckX, lessThan(recentX), reason: '近24h错题应位于最右侧，不夹在中间');
      expect(tester.takeException(), isNull);
      await teardownTree(tester);
    });
  });
}
