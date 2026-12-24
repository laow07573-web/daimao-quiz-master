import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/widgets/quiz/subjective_grading_panel.dart';

void main() {
  group('SubjectiveGrader 0ms 本地采分点拆解与预评', () {
    test('带序号参考答案自动拆分为多条采分点并去除序号前缀', () {
      const ref = '1. IgM 为五聚体，分子量最大；\n2. 初次免疫应答最早产生；\n3. 不能通过胎盘。';
      final pts = SubjectiveGrader.splitKeyPoints(ref);
      expect(pts.length, 3);
      expect(pts[0], contains('IgM'));
      expect(pts[0], isNot(startsWith('1.')));
      expect(pts[1], contains('初次免疫应答'));
      expect(pts[2], contains('胎盘'));
    });

    test('分号与句号分隔的长段也能拆出独立要点', () {
      const ref = '细胞壁维持细菌固有形态；保护细菌抵抗低渗环境；参与物质交换。';
      final pts = SubjectiveGrader.splitKeyPoints(ref);
      expect(pts.length, 3);
    });

    test('本地秒评准确识别命中与漏答要点并给出合理 FSRS 推荐档', () {
      const ref = '1. IgM 为五聚体，分子量最大；2. 初次免疫应答最早出现；3. 不能通过胎盘。';

      // 全答中 → 推荐 4（秒答）或 3（记得）
      final full = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: 'IgM 是五聚体，分子量最大，初次免疫应答中最早出现，且不能通过胎盘',
      );
      expect(full.isOralRecall, isFalse);
      expect(full.hitCount, 3);
      expect(full.recommendedRating, greaterThanOrEqualTo(3));

      // 只答中 1 条 → 命中 1/3，推荐 1 或 2
      final partial = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: 'IgM 是五聚体',
      );
      expect(partial.hitCount, 1);
      expect(partial.points[0].autoHit, isTrue);
      expect(partial.points[1].autoHit, isFalse);
      expect(partial.recommendedRating, lessThanOrEqualTo(2));

      // 完全答非所问 → 命中 0，推荐 1（忘了）
      final wrong = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: '这是一段毫不相干的文字',
      );
      expect(wrong.hitCount, 0);
      expect(wrong.recommendedRating, 1);
    });

    test('空作答进入「口述核对」模式，所有采分点默认未勾待用户自选', () {
      const ref = '1. 要点甲；2. 要点乙';
      final oral = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: '',
      );
      expect(oral.isOralRecall, isTrue);
      expect(oral.points.length, 2);
      expect(oral.hitCount, 0);
    });

    test('AI 流式首行定分协议解析：收到首行立刻提分并剥离协议头', () {
      final h1 = SubjectiveGrader.parseAiGradeHeader(
        'SCORE: 8/10 | PASS\n**答对要点**：答出了 IgM 五聚体特点。',
      );
      expect(h1, isNotNull);
      expect(h1!.score, 8);
      expect(h1.maxScore, 10);
      expect(h1.passed, isTrue);
      expect(h1.suggestedRating, 3);
      expect(h1.body, startsWith('**答对要点**'));

      final h2 = SubjectiveGrader.parseAiGradeHeader(
        'SCORE：3.5/10｜FAIL\n**遗漏/偏差**：未提初次应答',
      );
      expect(h2, isNotNull);
      expect(h2!.score, 3.5);
      expect(h2.passed, isFalse);
      expect(h2.suggestedRating, 2);

      expect(SubjectiveGrader.parseAiGradeHeader('正在思考中...'), isNull);
    });
  });

  group('SubjectiveGradingPanel 交互测试', () {
    Widget wrap(Widget child) => ChangeNotifierProvider<ThemeService>(
          create: (_) => ThemeService(),
          child: MaterialApp(
            theme: ThemeService().themeData,
            home: Scaffold(body: SingleChildScrollView(child: child)),
          ),
        );

    testWidgets('点击勾选采分点动态更新命中数，点四档按钮回调正确 rating/isCorrect',
        (tester) async {
      const ref = '1. IgM 为五聚体；2. 初次应答最早产生';
      final eval = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: 'IgM 五聚体',
      );

      int? pickedRating;
      bool? pickedCorrect;
      bool? requestedBg;

      await tester.pumpWidget(wrap(SubjectiveGradingPanel(
        questionId: 1,
        typeLabel: '简答',
        referenceAnswer: ref,
        userAnswer: 'IgM 五聚体',
        evalResult: eval,
        aiGrade: null,
        aiConfigured: true,
        submitting: false,
        isSettled: false,
        settledIsCorrect: false,
        onCommitRating: (r, c) {
          pickedRating = r;
          pickedCorrect = c;
        },
        onRequestAiGrade: ({required bool background}) {
          requestedBg = background;
        },
        onApplyAiScore: (_, __) {},
      )));
      await tester.pumpAndSettle();

      expect(find.textContaining('命中 1 / 2 个采分点'), findsOneWidget);

      // 点第二条补勾（同义表述自评）→ 变为 2 / 2
      await tester.tap(find.textContaining('初次应答最早产生'));
      await tester.pumpAndSettle();
      expect(find.textContaining('命中 2 / 2 个采分点'), findsOneWidget);

      // 点击「记得」写入 FSRS rating=3, isCorrect=true
      await tester.tap(find.text('记得'));
      await tester.pump();
      expect(pickedRating, 3);
      expect(pickedCorrect, isTrue);

      // 点击「后台批并下一题」触发 background=true
      await tester.tap(find.text('后台批并下一题'));
      await tester.pump();
      expect(requestedBg, isTrue);
    });

    testWidgets('流式 AI 首行定分到达后立即展示得分徽标与「按此定分」按钮', (tester) async {
      const ref = '1. IgM 为五聚体';
      final eval = SubjectiveGrader.evaluate(
        referenceAnswer: ref,
        userAnswer: 'IgM',
      );
      const grade = SubjectiveAiGradeState(
        userAnswer: 'IgM',
        loading: false,
        rawText: 'SCORE: 9/10 | PASS\n**答对要点**：准确命中核心概念',
        header: AiGradeHeader(
          score: 9,
          maxScore: 10,
          passed: true,
          body: '**答对要点**：准确命中核心概念',
        ),
      );

      int? appliedRating;
      bool? appliedPassed;

      await tester.pumpWidget(wrap(SubjectiveGradingPanel(
        questionId: 2,
        typeLabel: '名解',
        referenceAnswer: ref,
        userAnswer: 'IgM',
        evalResult: eval,
        aiGrade: grade,
        aiConfigured: true,
        submitting: false,
        isSettled: false,
        settledIsCorrect: false,
        onCommitRating: (_, __) {},
        onRequestAiGrade: ({required bool background}) {},
        onApplyAiScore: (r, p) {
          appliedRating = r;
          appliedPassed = p;
        },
      )));
      await tester.pumpAndSettle();

      expect(find.text('9/10 · 通过'), findsOneWidget);
      await tester.tap(find.text('按此定分'));
      await tester.pump();
      expect(appliedRating, 3);
      expect(appliedPassed, isTrue);
    });
  });
}