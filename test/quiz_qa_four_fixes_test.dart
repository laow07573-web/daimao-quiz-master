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
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/session_summary_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/widgets/kit/mj_rich_question_text.dart';
import 'package:flashcard_app/widgets/quiz/image_occlusion_panel.dart';
import 'package:flashcard_app/widgets/quiz/subjective_grading_panel.dart';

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
    tempDir = await Directory.systemTemp.createTemp('mj_quiz_qa_');
    DatabaseService.overrideDbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('1. LaTeX 数学公式行内渲染', () {
    test('希腊字母、运算符、\\text{}、上下标与 \\frac 均不泄露源码，且金额不被误判', () {
      const style = TextStyle(fontSize: 16, color: Colors.white);

      String flatten(List<InlineSpan> spans) {
        final buf = StringBuffer();
        for (final s in spans) {
          if (s is TextSpan && s.text != null) buf.write(s.text);
        }
        return buf.toString();
      }

      final normalStr = flatten(MathTextRenderer.buildInlineSpans(
        r'图中已标出 $\pm 1\sigma$ 与 $\pm 2\sigma$，求 $P(\mu - 3\sigma < X < \mu + 3\sigma)$',
        style,
      ));
      expect(normalStr, contains('± 1σ'));
      expect(normalStr, contains('± 2σ'));
      expect(normalStr, contains('P(μ - 3σ < X < μ + 3σ)'));
      expect(normalStr, isNot(contains(r'\sigma')));
      expect(normalStr, isNot(contains(r'$')));

      final calcStr = flatten(MathTextRenderer.buildInlineSpans(
        r'将 $0.5\text{ mol}$ 溶于水至 $200\text{ mL}$，求 $c$（单位：$\text{mol/L}$）',
        style,
      ));
      expect(calcStr, contains('0.5 mol'));
      expect(calcStr, contains('200 mL'));
      expect(calcStr, contains('mol/L'));
      expect(calcStr, isNot(contains(r'\text')));

      // 分式产生 WidgetSpan
      final fracSpans = MathTextRenderer.buildInlineSpans(
        r'公式 $c = \frac{n}{V}$ 与 $H_{2}O$ 和 $\sigma^2$',
        style,
      );
      expect(fracSpans.any((s) => s is WidgetSpan), isTrue);
      expect(flatten(fracSpans), contains('H₂O'));
      expect(flatten(fracSpans), contains('σ²'));

      // 金额不误判
      const priceText = r'价格 $100 到 $200 之间';
      expect(flatten(MathTextRenderer.buildInlineSpans(priceText, style)),
          priceText);
    });
  });

  group('2. 图片遮挡题暗黑模式遮罩严格遮盖答案不透字', () {
    testWidgets('未揭开遮罩只显示序号 1..4，绝不泄露 box.label 答案且深色下实底不融白图',
        (tester) async {
      final jsonFile =
          File(r'd:\dev\deliverables\maojuan_all_types_test_bank.json');
      late Question occQ;
      late Question mathImgQ;
      if (jsonFile.existsSync()) {
        await tester.runAsync(() async {
          final (groups, _) =
              await BankFileService.parseJsonFile(jsonFile.path);
          final list = groups['猫卷全题型测试题库']!;
          occQ = list.firstWhere((q) => q.questionType == 'image_occlusion');
          mathImgQ = list.firstWhere((q) => q.title.contains('{{img:0}}'));
        });
      } else {
        return;
      }

      final themeSvc = ThemeService();
      await tester.runAsync(() => themeSvc.switchUiStyle(AppUiStyle.telemetry));

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: themeSvc.darkThemeData,
            home: Scaffold(
              body: SafeArea(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ImageOcclusionPanel(
                        question: occQ,
                        memorizeMode: false,
                        isSettled: false,
                        settledIsCorrect: false,
                        submitting: false,
                        onCommitRating: (_, __) {},
                        onSaveBoxes: (_) async {},
                      ),
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFF141416),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: MjRichQuestionText(
                          text: mathImgQ.title,
                          images: mathImgQ.images,
                          style: const TextStyle(
                            fontFamily: 'MiSans',
                            fontSize: 16,
                            height: 1.6,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 4 个未揭开遮罩必须只显示编号 1/2/3/4，绝不可直接把答案印在遮罩上
      expect(find.text('1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('4'), findsOneWidget);
      expect(find.text('传入神经'), findsNothing);
      expect(find.text('神经中枢'), findsNothing);
      expect(find.text('传出神经'), findsNothing);
      expect(find.text('效应器'), findsNothing);

      // LaTeX 源码不得出现
      expect(find.textContaining(r'\sigma'), findsNothing);
      expect(find.textContaining(r'\pm'), findsNothing);

      final captureDir = Platform.environment['MJ_QA_CAPTURE_DIR'];
      if (captureDir != null && captureDir.isNotEmpty) {
        await _capture(
            tester, boundaryKey, p.join(captureDir, 'occlusion_and_math.png'));
      }
    });
  });

  group('3. FSRS 档位改判幂等（绝不重复累加 reps/stability 或刷连击）', () {
    test('同题反复点同一档位或来回切换档位，FSRS 卡与作答记录始终等价于单次提交', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(
        name: '主观题幂等测试库',
        fileSource: 'json',
        createdAt: now,
      ));
      await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '名词解释：内环境稳态',
          options: const [],
          correctAnswer: '1. 细胞外液；2. 动态平衡；3. 必要条件',
          questionType: 'ming_jie',
          createdAt: now,
        ),
      ]);
      await db.updateBankQuestionCount(bankId, 1);

      final appState = AppState();
      await appState.init();
      appState.selectOnlyBank(bankId);
      await appState.startQuiz();

      final qid = appState.currentQuestion!.id!;

      // 第 1 次点击「秒答」(rating=4)
      await appState.submitAnswer('内环境稳态回答',
          isCorrectOverride: true, fsrsRatingOverride: 4);
      final cardAfterFirst = await db.getFSRSCard(qid);
      expect(cardAfterFirst, isNotNull);
      expect(appState.committedRatingFor(qid), 4);
      final repsFirst = cardAfterFirst!.reviewCount;
      final stabFirst = cardAfterFirst.stability;

      // 连续重复点击 5 次「秒答」(rating=4) → 必须完全幂等
      for (var i = 0; i < 5; i++) {
        await appState.submitAnswer('内环境稳态回答',
            isCorrectOverride: true, fsrsRatingOverride: 4);
      }
      final cardAfterSpam = await db.getFSRSCard(qid);
      expect(cardAfterSpam!.reviewCount, repsFirst);
      expect(cardAfterSpam.stability, closeTo(stabFirst, 1e-6));

      // 来回改判：忘了(1) → 模糊(2) → 记得(3) → 秒答(4) → 仍应基于首答前基线，reviewCount 不叠加！
      await appState.submitAnswer('内环境稳态回答',
          isCorrectOverride: false, fsrsRatingOverride: 1);
      expect(appState.committedRatingFor(qid), 1);
      await appState.submitAnswer('内环境稳态回答',
          isCorrectOverride: false, fsrsRatingOverride: 2);
      await appState.submitAnswer('内环境稳态回答',
          isCorrectOverride: true, fsrsRatingOverride: 3);
      await appState.submitAnswer('内环境稳态回答',
          isCorrectOverride: true, fsrsRatingOverride: 4);

      final cardAfterToggle = await db.getFSRSCard(qid);
      expect(cardAfterToggle!.reviewCount, repsFirst);
      expect(cardAfterToggle.stability, closeTo(stabFirst, 1e-6));

      // answer_records 只应有 1 条记录，不重复插行
      final stats = await db.getQuestionStats(qid);
      expect(stats['total'], 1);
      appState.dispose();
    });

    testWidgets('SubjectiveGradingPanel 已定档位按钮锁定防连点且明确标 ✓',
        (tester) async {
      var commits = <int>[];
      final eval = SubjectiveGrader.evaluate(
        referenceAnswer: '1. 细胞外液；2. 动态平衡',
        userAnswer: '细胞外液动态平衡',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeService().darkThemeData,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SubjectiveGradingPanel(
                questionId: 1,
                typeLabel: '名解',
                referenceAnswer: '1. 细胞外液；2. 动态平衡',
                userAnswer: '细胞外液动态平衡',
                evalResult: eval,
                aiGrade: null,
                aiConfigured: false,
                submitting: false,
                isSettled: true,
                settledIsCorrect: true,
                settledRating: 4,
                onCommitRating: (r, _) => commits.add(r),
                onRequestAiGrade: ({required background}) {},
                onApplyAiScore: (_, __) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 已选档位显示 ✓ 秒答，且点击无效
      expect(find.text('✓ 秒答'), findsOneWidget);
      await tester.tap(find.text('✓ 秒答'));
      await tester.pump();
      expect(commits, isEmpty);

      // 点击其他档位「记得」允许单次改判
      await tester.tap(find.text('记得'));
      await tester.pump();
      expect(commits, [3]);
    });
  });

  group('4. 结算页（SessionSummaryScreen）零异常与圆角裁切渲染', () {
    testWidgets('未配置 Key 时首帧即落定无骨架循环动画，精密仪表深色下红条圆角贴合',
        (tester) async {
      late AppState appState;
      await tester.runAsync(() async {
        appState = AppState();
        await appState.init();
      });
      final themeSvc = ThemeService();
      await tester.runAsync(() => themeSvc.switchUiStyle(AppUiStyle.telemetry));

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final session = QuizSession(
        id: 1,
        bankIds: '1',
        mode: 'normal',
        totalQuestions: 17,
        correctCount: 15,
        wrongCount: 2,
        durationSeconds: 270,
        startTime: DateTime.now().toIso8601String(),
        endTime: DateTime.now().toIso8601String(),
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: appState),
            ChangeNotifierProvider<ThemeService>.value(value: themeSvc),
          ],
          child: RepaintBoundary(
            key: boundaryKey,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: themeSvc.darkThemeData,
              home: SessionSummaryScreen(session: session),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('刷题小结'), findsOneWidget);
      expect(find.textContaining('请先在设置中配置 API Key'), findsOneWidget);

      final captureDir = Platform.environment['MJ_QA_CAPTURE_DIR'];
      if (captureDir != null && captureDir.isNotEmpty) {
        await _capture(
            tester, boundaryKey, p.join(captureDir, 'summary_telemetry_dark.png'));
      }
      appState.dispose();
    });
  });

  group('5. 错题本重构：说人话且无空白挤压分段条', () {
    testWidgets('精密仪表深色 390×844 下筛选文字完整可见、无多余黑话且零溢出',
        (tester) async {
      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now();
        final b1 = await db.insertBank(QuestionBank(
          name: '免疫学技术与检验',
          createdAt: now.toIso8601String(),
        ));
        final b2 = await db.insertBank(QuestionBank(
          name: '病理学重点题库',
          createdAt: now.toIso8601String(),
        ));
        await db.insertQuestions([
          for (var i = 1; i <= 5; i++)
            Question(
              bankId: b1,
              title: '免疫学错题 $i',
              options: const ['A', 'B', 'C', 'D'],
              correctAnswer: 'A',
              knowledgePoint: i <= 3 ? '免疫球蛋白' : '补体系统',
              createdAt: now.toIso8601String(),
            ),
          for (var i = 1; i <= 3; i++)
            Question(
              bankId: b2,
              title: '病理学错题 $i',
              options: const ['A', 'B', 'C', 'D'],
              correctAnswer: 'B',
              knowledgePoint: '炎症反应',
              createdAt: now.toIso8601String(),
            ),
        ]);
        final allQs = [
          ...await db.getQuestionsByBank(b1),
          ...await db.getQuestionsByBank(b2),
        ];
        for (final q in allQs) {
          await db.addToErrorBook(q.id!);
          await db.upsertFSRSCard(FSRSCardState(
            questionId: q.id!,
            stability: 1.0,
            difficulty: 6.0,
            reviewCount: 2,
            lastReviewAt: now.subtract(const Duration(days: 5)),
            nextReviewAt: now.subtract(const Duration(days: 2)),
          ));
        }
        appState = AppState();
        await appState.init();
      });

      final themeSvc = ThemeService();
      await tester.runAsync(() => themeSvc.switchUiStyle(AppUiStyle.telemetry));

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: appState),
            ChangeNotifierProvider<ThemeService>.value(value: themeSvc),
          ],
          child: RepaintBoundary(
            key: boundaryKey,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: themeSvc.darkThemeData,
              home: const ErrorBookScreen(),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('按题库筛选').evaluate().isNotEmpty &&
            find.text('逐题清单 (8)').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);

      // 验证清晰直白文案全部可见，黑话已移除
      expect(find.text('当前待复习错题'), findsOneWidget);
      expect(find.text('按题库浏览'), findsOneWidget);
      expect(find.text('逐题清单 (8)'), findsOneWidget);
      expect(find.text('只看错题'), findsOneWidget);
      expect(find.text('只看收藏'), findsOneWidget);
      expect(find.text('全选题库'), findsOneWidget);
      expect(find.text('优先复习'), findsOneWidget);
      expect(find.text('今日急救'), findsNothing);
      expect(find.text('顽固爆破'), findsNothing);
      expect(find.text('按紧迫度'), findsNothing);

      final captureDir = Platform.environment['MJ_QA_CAPTURE_DIR'];
      if (captureDir != null && captureDir.isNotEmpty) {
        await _capture(
            tester, boundaryKey, p.join(captureDir, 'error_book_redesign.png'));
      }
      appState.dispose();
    });
  });
}
