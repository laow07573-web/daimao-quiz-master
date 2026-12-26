import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/screens/guide_hub_screen.dart';
import 'package:flashcard_app/widgets/home_workbench.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flashcard_app/widgets/quiz/math_formula_keyboard.dart';
import 'package:flashcard_app/widgets/quiz/question_note_drawer.dart';
import 'package:flashcard_app/widgets/quiz/quiz_question_card.dart';
import 'package:flashcard_app/widgets/quiz/subjective_grading_panel.dart';
import 'package:flashcard_app/widgets/trend_chart.dart';
import 'package:flashcard_app/widgets/year_heatmap.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

Widget _wrapHost(
  Widget child, {
  ThemeService? themeService,
  MediaQueryData? mq,
}) {
  final ts = themeService ?? ThemeService();
  return ChangeNotifierProvider<ThemeService>.value(
    value: ts,
    child: MaterialApp(
      theme: ts.themeData,
      home: mq != null
          ? MediaQuery(data: mq, child: Scaffold(body: child))
          : Scaffold(body: child),
    ),
  );
}

WorkbenchData _sampleWorkbench() => const WorkbenchData(
      banks: [
        WorkbenchBank(id: 1, name: '临床检验基础综合题库', total: 366, accuracy: 82.4),
        WorkbenchBank(id: 2, name: '药剂学与生物药剂学', total: 400, accuracy: 68.0),
      ],
      currentBankId: 1,
      quote: '做题有数，学习有度。',
      dueCount: 24,
      todayTotal: 42,
      weekTotal: 215,
      weekAccuracy: 79.5,
      weekDurationSeconds: 5400,
      streakDays: 7,
      weekDays: [
        WorkbenchDay(label: '一', total: 30),
        WorkbenchDay(label: '二', total: 55),
        WorkbenchDay(label: '三', total: 12),
        WorkbenchDay(label: '四', total: 48),
        WorkbenchDay(label: '五', total: 28),
        WorkbenchDay(label: '六', total: 0),
        WorkbenchDay(label: '日', total: 42),
      ],
      chapters: [
        WorkbenchChapter(
            name: '第一章 血液学一般检验与临床应用', total: 120, answered: 90, correct: 75, due: 8),
        WorkbenchChapter(
            name: '第二章 尿液与体液理学化学检验', total: 80, answered: 40, correct: 32, due: 4),
      ],
      hasUnfinished: true,
      unfinishedAnswered: 5,
      unfinishedTotal: 20,
      unfinishedMode: 'normal',
      orderModeLabel: '智能排序',
    );

void main() {
  group('全局动效与基础组件回归', () {
    testWidgets('MaoPageTransitionsBuilder 退场动画在中途正常位移与淡出（无 .flipped 卡死）',
        (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      final ts = ThemeService();
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeService>.value(
          value: ts,
          child: MaterialApp(
            navigatorKey: navKey,
            theme: ts.themeData,
            home: const Scaffold(body: Text('首页')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      navKey.currentState!.push(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('详情页'))),
      );
      await tester.pumpAndSettle();
      expect(find.text('详情页'), findsOneWidget);

      // 触发 pop，推进到中段（约 90ms），断言透明度已明显下降而不是冻结在 1.0
      navKey.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final fades = tester
          .widgetList<FadeTransition>(find.byType(FadeTransition))
          .map((w) => w.opacity.value)
          .toList();
      expect(
        fades.any((v) => v < 0.95 && v > 0.0),
        isTrue,
        reason: '退场中段应当已经开始淡出，不能停留在 1.0，实际 opacity=$fades',
      );
      await tester.pumpAndSettle();
      expect(find.text('详情页'), findsNothing);
    });

    testWidgets('MJButton(expand: false) 按内容收缩不铺满父容器', (tester) async {
      await tester.pumpWidget(_wrapHost(
        SizedBox(
          width: 400,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MJButton(
                label: '编辑',
                expand: false,
                onPressed: () {},
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final size = tester.getSize(find.byType(MJButton));
      expect(size.width, lessThan(200));
    });

    testWidgets('MJSegmentedControl 文案动态变更时正常重测不抛异常且无溢出',
        (tester) async {
      late StateSetter setOuter;
      var count = 0;
      var index = 0;
      await tester.pumpWidget(_wrapHost(
        StatefulBuilder(builder: (context, setState) {
          setOuter = setState;
          return Padding(
            padding: const EdgeInsets.all(16),
            child: MJSegmentedControl<int>(
              segments: [
                (0, '题库总览'),
                (1, '近24h错题 ($count)'),
                (2, '逐题'),
              ],
              value: index,
              onChanged: (i) => setState(() => index = i),
            ),
          );
        }),
      ));
      await tester.pumpAndSettle();
      setOuter(() {
        count = 12;
        index = 1;
      });
      await tester.pumpAndSettle();
      expect(find.text('近24h错题 (12)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MaoPressScale 在按下中途被禁用时自动复位 scale=1.0', (tester) async {
      late StateSetter setOuter;
      var enabled = true;
      await tester.pumpWidget(_wrapHost(
        StatefulBuilder(builder: (context, setState) {
          setOuter = setState;
          return Center(
            child: MaoPressScale(
              enabled: enabled,
              scale: 0.9,
              child: const SizedBox(width: 80, height: 40, child: Text('按钮')),
            ),
          );
        }),
      ));
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(tester.getCenter(find.text('按钮')));
      await tester.pump(const Duration(milliseconds: 80));
      setOuter(() => enabled = false);
      await tester.pumpAndSettle();
      await gesture.up();
      final scales =
          tester.widgetList<AnimatedScale>(find.byType(AnimatedScale));
      if (scales.isNotEmpty) {
        expect(scales.single.scale, 1.0);
      } else {
        // 禁用态直接短路返回 child，无缩放动画包裹即视为已复位 1.0
        expect(find.text('按钮'), findsOneWidget);
      }
    });

    testWidgets('MJCollapse 支持平滑展开/收起且减弱动态效果下直接落位', (tester) async {
      late StateSetter setOuter;
      var expanded = false;
      await tester.pumpWidget(_wrapHost(
        StatefulBuilder(builder: (context, setState) {
          setOuter = setState;
          return Column(
            children: [
              MJCollapse(
                expanded: expanded,
                child: const SizedBox(height: 80, child: Text('折叠内容')),
              ),
            ],
          );
        }),
        mq: const MediaQueryData(
          size: Size(360, 780),
          disableAnimations: true,
        ),
      ));
      await tester.pump();
      expect(find.text('折叠内容'), findsNothing);

      setOuter(() => expanded = true);
      await tester.pump();
      expect(find.text('折叠内容'), findsOneWidget);
      expect(tester.getSize(find.byType(MJCollapse)).height, 80);
    });

    testWidgets('MJSheet 与软键盘 viewInsets(300px) 叠加无溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapHost(
        Builder(builder: (ctx) {
          hostCtx = ctx;
          return const SizedBox.shrink();
        }),
        mq: const MediaQueryData(
          size: Size(360, 780),
          viewInsets: EdgeInsets.only(bottom: 300),
        ),
      ));
      MJSheet.show<void>(
        hostCtx,
        title: '测试弹层',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(
            6,
            (i) => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: TextField(
                decoration: InputDecoration(labelText: '输入项 $i'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('测试弹层'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('showMaoDialog 在 360×780 正常弹出与关闭', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapHost(Builder(builder: (ctx) {
        hostCtx = ctx;
        return const SizedBox.shrink();
      })));
      final future = showMaoDialog<bool>(
        context: hostCtx,
        builder: (ctx) => MJDialog(
          title: '确认操作',
          content: const Text('这是一段用于验证 360dp 宽度的弹窗文案。'),
          actions: [
            MJButton(
              label: '取消',
              expand: false,
              kind: MJButtonKind.ghost,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            MJButton(
              label: '确定',
              expand: false,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('确认操作'), findsOneWidget);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(await future, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('QuizOptionRow 同 key 从 neutral 切 wrong 时驱动 MaoShake 无异常',
        (tester) async {
      late StateSetter setOuter;
      var state = QuizOptionState.neutral;
      await tester.pumpWidget(_wrapHost(
        StatefulBuilder(builder: (context, setState) {
          setOuter = setState;
          return Padding(
            padding: const EdgeInsets.all(16),
            child: QuizOptionRow(
              key: const ValueKey('opt-1-A'),
              label: 'A',
              text: '错误选项示例',
              selected: true,
              state: state,
              onTap: state == QuizOptionState.neutral ? () {} : null,
            ),
          );
        }),
      ));
      await tester.pumpAndSettle();
      setOuter(() => state = QuizOptionState.wrong);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(find.byType(MaoShake), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('窄屏(360×780, textScale 1.2) 与宽屏(1280×800) 零溢出回归', () {
    for (final style in [AppUiStyle.swiss, AppUiStyle.telemetry]) {
      testWidgets('HomeWorkbenchView(${style.name}) 360×780 textScale=1.2 零溢出',
          (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ts = ThemeService();
        ts.switchUiStyle(style);
        await tester.pumpWidget(_wrapHost(
          HomeWorkbenchView(
            data: _sampleWorkbench(),
            notices: const [],
            onSelectBank: (_) {},
            onContinue: () {},
            onNewRound: () {},
            onWrongBook: () {},
            onOpenBankManage: () {},
            onImport: () {},
            onRefresh: () {},
          ),
          themeService: ts,
          mq: const MediaQueryData(
            size: Size(360, 780),
            textScaler: TextScaler.linear(1.2),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });

      testWidgets('HomeWorkbenchView(${style.name}) 1280×800 零溢出',
          (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ts = ThemeService();
        ts.switchUiStyle(style);
        await tester.pumpWidget(_wrapHost(
          HomeWorkbenchView(
            data: _sampleWorkbench(),
            notices: const [],
            onSelectBank: (_) {},
            onContinue: () {},
            onNewRound: () {},
            onWrongBook: () {},
            onOpenBankManage: () {},
            onImport: () {},
            onRefresh: () {},
          ),
          themeService: ts,
          mq: const MediaQueryData(size: Size(1280, 800)),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('GuideHubScreen 360×780 textScale=1.2 零溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_wrapHost(
        const GuideHubScreen(),
        mq: const MediaQueryData(
          size: Size(360, 780),
          textScaler: TextScaler.linear(1.2),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('MathFormulaKeyboard 含公式与槽位在 360×780 textScale=1.2 零溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final ctrl = TextEditingController(text: '∫_(□)^(□) □ dx');
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(_wrapHost(
        Align(
          alignment: Alignment.bottomCenter,
          child: MathFormulaKeyboard(
            controller: ctrl,
            onSwitchSystemKeyboard: () {},
            onSubmit: () {},
          ),
        ),
        mq: const MediaQueryData(
          size: Size(360, 780),
          textScaler: TextScaler.linear(1.2),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('跳槽'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('showQuestionNoteDrawer 在 360×780 且软键盘 280px 弹起时零溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapHost(
        Builder(builder: (ctx) {
          hostCtx = ctx;
          return const SizedBox.shrink();
        }),
        mq: const MediaQueryData(
          size: Size(360, 780),
          viewInsets: EdgeInsets.only(bottom: 280),
        ),
      ));
      final q = Question(
        id: 1,
        bankId: 1,
        title: '这是一道用于验证笔记抽屉在软键盘弹起时零溢出的题目。',
        options: const ['选项 A', '选项 B'],
        correctAnswer: 'A',
        questionType: 'single_choice',
        createdAt: '2026-12-22T00:00:00',
      );
      showQuestionNoteDrawer(
        context: hostCtx,
        question: q,
        initialNote: '测试笔记 **加粗** ==高亮==',
        bankName: '测试题库',
        onSave: (_, __) async {},
      );
      await tester.pumpAndSettle();
      expect(find.text('本题笔记'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('SubjectiveGradingPanel 在 360×780 textScale=1.2 零溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final eval = SubjectiveGrader.evaluate(
        referenceAnswer: '1. 概念：米氏常数 Km；2. 亲和力：Km 越小亲和力越大',
        userAnswer: 'Km 越小亲和力越大',
      );
      await tester.pumpWidget(_wrapHost(
        SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: SubjectiveGradingPanel(
            questionId: 1,
            typeLabel: '简答',
            referenceAnswer: '1. 概念：米氏常数 Km；2. 亲和力：Km 越小亲和力越大',
            userAnswer: 'Km 越小亲和力越大',
            evalResult: eval,
            aiGrade: null,
            aiConfigured: true,
            submitting: false,
            isSettled: false,
            settledIsCorrect: false,
            onCommitRating: (_, __) {},
            onRequestAiGrade: ({required background}) {},
            onApplyAiScore: (_, __) {},
          ),
        ),
        mq: const MediaQueryData(
          size: Size(360, 780),
          textScaler: TextScaler.linear(1.2),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('YearHeatmap 365 天在 360dp 窄屏启用横向滚动且零溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_wrapHost(
        const Padding(
          padding: EdgeInsets.all(16),
          child: YearHeatmap(
            year: 2026,
            dailyTotals: {'2026-06-01': 50, '2026-12-22': 120},
            todayKey: '2026-12-22',
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TrendChart 360dp 首次点击数据点无异常且零溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final days = List.generate(
        30,
        (i) => {
          'date': DateTime(2026, 11, 20).add(Duration(days: i)),
          'total': 10 + i * 2,
          'accuracy': 60.0 + (i % 30),
        },
      );
      await tester.pumpWidget(_wrapHost(
        Padding(
          padding: const EdgeInsets.all(16),
          child: TrendChart(days: days),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tapAt(tester.getCenter(find.byType(TrendChart)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
