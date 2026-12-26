import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/guide_hub_screen.dart';
import 'package:flashcard_app/screens/profile_tab.dart';
import 'package:flashcard_app/screens/quick_start_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/app_constants.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';

class _ProfileNoDbAppState extends AppState {
  @override
  Future<int> getQuestionNoteCount() async => 0;
}

void main() {
  late Directory tmp;

  setUp(() async {
    await DatabaseService.instance.close();
    tmp = Directory.systemTemp.createTempSync('mj_round3_');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> settleUntil(WidgetTester tester, Finder target,
      {String? what}) async {
    for (var i = 0; i < 150; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 10));
      if (target.evaluate().isNotEmpty) return;
    }
    fail('等不到${what ?? '目标控件'}渲染');
  }

  Widget wrapHost(AppState appState, Widget home) => MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
        ],
        child: MaterialApp(
          theme: ThemeService().themeData,
          home: home,
        ),
      );

  group('近 24 小时错题数据层', () {
    test('准确过滤 24h 窗口、统计错次与最新订正状态（不依赖 FSRS 到期）', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final b1 = await db.insertBank(
          QuestionBank(name: '内科题库', createdAt: now.toIso8601String()));
      final b2 = await db.insertBank(
          QuestionBank(name: '外科题库', createdAt: now.toIso8601String()));

      await db.insertQuestions([
        Question(
          bankId: b1,
          title: 'q_24h_wrong_twice',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b1,
          title: 'q_old_wrong_30h',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b1,
          title: 'q_24h_only_correct',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b2,
          title: 'q_24h_wrong_then_fixed',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
      ]);
      final q1 = (await db.getQuestionsByBank(b1))
          .firstWhere((q) => q.title == 'q_24h_wrong_twice');
      final qOld = (await db.getQuestionsByBank(b1))
          .firstWhere((q) => q.title == 'q_old_wrong_30h');
      final qOk = (await db.getQuestionsByBank(b1))
          .firstWhere((q) => q.title == 'q_24h_only_correct');
      final qFixed = (await db.getQuestionsByBank(b2))
          .firstWhere((q) => q.title == 'q_24h_wrong_then_fixed');

      // q1：24h 内错 2 次，无 FSRS 卡
      await db.insertAnswerRecord(AnswerRecord(
        questionId: q1.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 5)).toIso8601String(),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: q1.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 2)).toIso8601String(),
      ));
      // qOld：30 小时前答错 -> 不应出现
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qOld.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 30)).toIso8601String(),
      ));
      // qOk：24h 内只答对 -> 不应出现
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qOk.id!,
        userAnswer: 'A',
        isCorrect: true,
        answeredAt: now.subtract(const Duration(hours: 1)).toIso8601String(),
      ));
      // qFixed：24h 内先错后对 -> 应出现，latestIsCorrect == true
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qFixed.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 3)).toIso8601String(),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qFixed.id!,
        userAnswer: 'A',
        isCorrect: true,
        answeredAt: now.subtract(const Duration(minutes: 30)).toIso8601String(),
      ));

      final appState = AppState();
      await appState.init();
      final items = await appState.getRecent24hWrongItems(now: now);

      expect(items.map((e) => e.question.title).toList(),
          ['q_24h_wrong_twice', 'q_24h_wrong_then_fixed']);
      expect(items[0].recentWrongCount, 2);
      expect(items[0].latestIsCorrect, isFalse);
      expect(items[0].bankName, '内科题库');
      expect(items[1].recentWrongCount, 1);
      expect(items[1].latestIsCorrect, isTrue);
      expect(items[1].bankName, '外科题库');
    });
  });

  group('出题排序模式（原题库顺序 / 智能排序）', () {
    test('original 严格按 id ASC；smart 优先到期与错题；偏好可持久化', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final b1 = await db.insertBank(
          QuestionBank(name: '排序测试库', createdAt: now.toIso8601String()));
      await db.insertQuestions([
        Question(
          bankId: b1,
          title: 't1_mastered',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b1,
          title: 't2_new',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b1,
          title: 't3_weak',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b1,
          title: 't4_due',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
      ]);
      final qs = await db.getQuestionsByBankOrdered(b1);
      final mastered = qs[0];
      final weak = qs[2];
      final due = qs[3];

      // t1 已掌握（多次答对 + FSRS 推迟到未来 20 天）
      await db.insertAnswerRecord(AnswerRecord(
        questionId: mastered.id!,
        userAnswer: 'A',
        isCorrect: true,
        answeredAt: now.subtract(const Duration(days: 1)).toIso8601String(),
      ));
      await db.upsertFSRSCard(FSRSCardState(
        questionId: mastered.id!,
        stability: 20,
        difficulty: 3,
        reviewCount: 3,
        lastReviewAt: now.subtract(const Duration(days: 1)),
        nextReviewAt: now.add(const Duration(days: 20)),
      ));
      // t3 薄弱错题（最近答错 + FSRS 未到期）
      await db.insertAnswerRecord(AnswerRecord(
        questionId: weak.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 2)).toIso8601String(),
      ));
      await db.upsertFSRSCard(FSRSCardState(
        questionId: weak.id!,
        stability: 5,
        difficulty: 6,
        reviewCount: 2,
        lastReviewAt: now.subtract(const Duration(hours: 2)),
        nextReviewAt: now.add(const Duration(days: 5)),
      ));
      // t4 FSRS 已到期
      await db.upsertFSRSCard(FSRSCardState(
        questionId: due.id!,
        stability: 1,
        difficulty: 5,
        reviewCount: 1,
        lastReviewAt: now.subtract(const Duration(days: 3)),
        nextReviewAt: now.subtract(const Duration(days: 1)),
      ));

      final appState = AppState();
      await appState.init();
      appState.selectOnlyBank(b1);
      appState.setQuestionCount(10);

      // original 模式：严格按导入顺序
      await appState.setQuizOrderMode(QuizOrderMode.original);
      await appState.startQuiz(persistSession: false);
      expect(
        appState.quizQuestions.map((q) => q.title).toList(),
        ['t1_mastered', 't2_new', 't3_weak', 't4_due'],
      );

      // 重新初始化应恢复 original 偏好
      final reloaded = AppState();
      await reloaded.init();
      expect(reloaded.quizOrderMode, QuizOrderMode.original);

      // smart 模式：FSRS 到期 > 薄弱错题 > 未做新题 > 已掌握熟题
      await appState.setQuizOrderMode(QuizOrderMode.smart);
      await appState.startQuiz(persistSession: false);
      expect(
        appState.quizQuestions.map((q) => q.title).toList(),
        ['t4_due', 't3_weak', 't2_new', 't1_mastered'],
      );
    });
  });

  group('错题本 · 近 24h 错题界面回归', () {
    Future<AppState> seedRecentOnly() async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final b1 = await db.insertBank(
          QuestionBank(name: '药理学重点', createdAt: now.toIso8601String()));
      final b2 = await db.insertBank(
          QuestionBank(name: '生理学冲刺', createdAt: now.toIso8601String()));
      await db.insertQuestions([
        Question(
          bankId: b1,
          title: '青霉素的作用机制是？',
          options: const ['抑制细胞壁', '抑制蛋白'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
        Question(
          bankId: b2,
          title: '静息电位主要由什么形成？',
          options: const ['K+外流', 'Na+内流'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
      ]);
      final q1 = (await db.getQuestionsByBank(b1)).first;
      final q2 = (await db.getQuestionsByBank(b2)).first;
      await db.insertAnswerRecord(AnswerRecord(
        questionId: q1.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(minutes: 20)).toIso8601String(),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: q2.id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.subtract(const Duration(hours: 2)).toIso8601String(),
      ));
      final appState = AppState();
      await appState.init();
      return appState;
    }

    testWidgets('无 FSRS 到期题但有近 24h 错题时直接展示分组视图（窄屏无溢出）',
        (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async => appState = await seedRecentOnly());

      await tester.pumpWidget(wrapHost(appState, const ErrorBookScreen()));
      await settleUntil(tester, find.text('近 24 小时错题速刷'),
          what: '近24h错题速刷卡片');

      expect(find.text('当前没有错题或收藏'), findsNothing);
      expect(find.text('药理学重点'), findsWidgets);
      expect(find.text('生理学冲刺'), findsWidgets);
      expect(find.text('一键重刷'), findsOneWidget);
      expect(find.text('重刷本库'), findsNWidgets(2));
      expect(find.textContaining('一键重刷近24h'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('宽屏（1280×800）：近 24h 错题视图无溢出', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async => appState = await seedRecentOnly());

      await tester.pumpWidget(wrapHost(appState, const ErrorBookScreen()));
      await settleUntil(tester, find.text('近 24 小时错题速刷'),
          what: '近24h错题速刷卡片');

      expect(find.text('重刷本库'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    });
  });

  group('发起刷题弹窗 · 出题顺序按钮回归', () {
    Future<AppState> seedOneBank() async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final b = await db.insertBank(
          QuestionBank(name: '测试库', createdAt: now.toIso8601String()));
      await db.insertQuestions([
        Question(
          bankId: b,
          title: '题目1',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          createdAt: now.toIso8601String(),
        ),
      ]);
      final appState = AppState();
      await appState.init();
      appState.selectOnlyBank(b);
      return appState;
    }

    for (final size in [const Size(411, 891), const Size(1280, 800)]) {
      testWidgets('视口 ${size.width.toInt()}×${size.height.toInt()}：展示并可切换两种排序按钮',
          (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late AppState appState;
        await tester.runAsync(() async => appState = await seedOneBank());

        await tester.pumpWidget(wrapHost(appState, const QuickStartScreen()));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('定向爆破'));
        await settleUntil(tester, find.text('单选 (1)'), what: '题型筛选芯片');
        await tester.pump(const Duration(milliseconds: 450));

        expect(find.text('按原题库顺序'), findsOneWidget);
        expect(find.text('智能排序'), findsOneWidget);

        await tester.tap(find.text('按原题库顺序'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 400));
      });
    }
  });

  group('我的页 · 移除关于并将版本号下沉到底部', () {
    testWidgets('无「关于」入口，可见「备份与恢复」与底部版本号', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrapHost(_ProfileNoDbAppState(), const ProfileTab()));
      await tester.pump();

      expect(find.text('关于'), findsNothing);
      expect(find.text('备份与恢复'), findsOneWidget);
      expect(find.text('猫卷 $kAppVersion'), findsOneWidget);
      expect(find.text('做题有数，学习有度。'), findsOneWidget);

      final guideSize = tester.getSize(find.text('新手引导'));
      expect(guideSize.width, greaterThan(guideSize.height));
      expect(guideSize.height, lessThan(30));
      expect(tester.takeException(), isNull);
    });
  });

  group('2.0 · 跨功能联动回归', () {
    testWidgets('GuideHubScreen 同步包含出题排序、近24h错题速刷与备份与恢复说明', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrapHost(AppState(), const GuideHubScreen()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('猫卷 2.0 已把全部 8 大模块讲清楚'), findsOneWidget);

      // 展开 04 三大刷题模式（ListView 懒加载，用 scrollUntilVisible 滚动到目标）
      final listScroll = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.text('三大刷题模式：怎么刷最顺手'),
        300,
        scrollable: listScroll.first,
      );
      await tester.ensureVisible(find.text('三大刷题模式：怎么刷最顺手'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('三大刷题模式：怎么刷最顺手'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('按原题库顺序'),
        200,
        scrollable: listScroll.first,
      );
      expect(find.textContaining('按原题库顺序'), findsWidgets);
      expect(find.textContaining('智能排序'), findsWidgets);

      // 展开 06 错题本
      await tester.scrollUntilVisible(
        find.text('FSRS 错题本、近 24h 速刷与双解析'),
        300,
        scrollable: listScroll.first,
      );
      await tester.ensureVisible(find.text('FSRS 错题本、近 24h 速刷与双解析'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('FSRS 错题本、近 24h 速刷与双解析'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('近 24 小时错题速刷'),
        200,
        scrollable: listScroll.first,
      );
      expect(find.textContaining('近 24 小时错题速刷'), findsOneWidget);

      // 展开 08 同步与备份
      await tester.scrollUntilVisible(
        find.text('局域网双端同步、加密备份与反馈'),
        300,
        scrollable: listScroll.first,
      );
      await tester.ensureVisible(find.text('局域网双端同步、加密备份与反馈'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('局域网双端同步、加密备份与反馈'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('备份与恢复'),
        200,
        scrollable: listScroll.first,
      );
      expect(find.textContaining('备份与恢复'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MJResumeCard 对 recent_24h_review 与 sequential 显示正确标签',
        (tester) async {
      final session24 = QuizSession(
        bankIds: '1',
        mode: 'recent_24h_review',
        totalQuestions: 10,
        startTime: DateTime.now().toIso8601String(),
      );
      await tester.pumpWidget(
        wrapHost(
          AppState(),
          Scaffold(body: MJResumeCard(session: session24, answered: 3)),
        ),
      );
      expect(find.textContaining('近 24h 错题速刷'), findsOneWidget);

      final sessionSeq = QuizSession(
        bankIds: '1',
        mode: 'sequential',
        totalQuestions: 20,
        startTime: DateTime.now().toIso8601String(),
      );
      await tester.pumpWidget(
        wrapHost(
          AppState(),
          Scaffold(body: MJResumeCard(session: sessionSeq, answered: 5)),
        ),
      );
      expect(find.textContaining('循序渐进'), findsOneWidget);
    });

    testWidgets('QuickStartScreen 副标题联动出题顺序偏好与近24h错题', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final b = await db.insertBank(
            QuestionBank(name: '联动库', createdAt: DateTime.now().toIso8601String()));
        await db.insertQuestions([
          Question(
            bankId: b,
            title: '题1',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            createdAt: DateTime.now().toIso8601String(),
          ),
        ]);
        appState = AppState();
        await appState.init();
        appState.selectOnlyBank(b);
      });

      await tester.pumpWidget(wrapHost(appState, const QuickStartScreen()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('已清空'), findsOneWidget);
      expect(find.textContaining('智能排序'), findsOneWidget);

      await tester.runAsync(() => appState.setQuizOrderMode(QuizOrderMode.original));
      await tester.pump();
      expect(find.textContaining('原题库顺序'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ErrorBookScreen 导出弹窗包含「近 24 小时错题」选项', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now();
        final b = await db.insertBank(
            QuestionBank(name: '导出联动库', createdAt: now.toIso8601String()));
        await db.insertQuestions([
          Question(
            bankId: b,
            title: '近期错题',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            createdAt: now.toIso8601String(),
          ),
        ]);
        final q = (await db.getQuestionsByBank(b)).first;
        await db.insertAnswerRecord(AnswerRecord(
          questionId: q.id!,
          userAnswer: 'B',
          isCorrect: false,
          answeredAt: now.subtract(const Duration(minutes: 10)).toIso8601String(),
        ));
        appState = AppState();
        await appState.init();
      });

      await tester.pumpWidget(wrapHost(appState, const ErrorBookScreen()));
      await settleUntil(tester, find.text('近 24 小时错题速刷'),
          what: '近24h错题卡片');

      await tester.tap(find.byTooltip('导出错题'));
      await settleUntil(tester, find.text('近 24 小时错题'),
          what: '导出弹窗中的近24h错题项');

      expect(find.text('近 24 小时错题'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
