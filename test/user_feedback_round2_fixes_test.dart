import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_error.dart';
import 'package:flashcard_app/services/sync/sync_pair_payload.dart';
import 'package:flashcard_app/utils/math_answer_matcher.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/widgets/quiz/math_formula_keyboard.dart';
import 'package:flashcard_app/widgets/quiz/subjective_grading_panel.dart';

Question _q({
  required String type,
  required String answer,
  String title = '测试题干',
  List<String> options = const [],
}) {
  return Question(
    bankId: 1,
    title: title,
    options: options,
    correctAnswer: answer,
    questionType: type,
    createdAt: '2026-12-22T00:00:00Z',
  );
}

void main() {
  group('1. 填空题括号别名判分', () {
    test('答括号外主体、括号内别名或完整答案均判对', () {
      final q1 = _q(type: 'fill_blank', answer: '杜勒小体（Döhle 小体）');
      expect(QuizService.judgeAnswer(q1, '杜勒小体'), isTrue);
      expect(QuizService.judgeAnswer(q1, 'Döhle 小体'), isTrue);
      expect(QuizService.judgeAnswer(q1, 'döhle小体'), isTrue);
      expect(QuizService.judgeAnswer(q1, '杜勒小体（Döhle 小体）'), isTrue);
      expect(QuizService.judgeAnswer(q1, '中毒颗粒'), isFalse);

      final q2 = _q(type: 'fill_blank', answer: '供者（献血者）');
      expect(QuizService.judgeAnswer(q2, '供者'), isTrue);
      expect(QuizService.judgeAnswer(q2, '献血者'), isTrue);
      expect(QuizService.judgeAnswer(q2, '受者'), isFalse);
    });

    test('括号内含逗号/顿号并列别名不被误拆成多空', () {
      final q = _q(type: 'fill_blank', answer: '供者（献血者、给血者）；受者（受血者）');
      expect(QuizService.judgeAnswer(q, '供者；受者'), isTrue);
      expect(QuizService.judgeAnswer(q, '给血者；受血者'), isTrue);
      expect(QuizService.judgeAnswer(q, '献血者，受者'), isTrue);
      expect(QuizService.judgeAnswer(q, '供者'), isFalse);
    });
  });

  group('2. 刷题自动跳题与本地解析设置开关', () {
    test('AppSettings 默认值与序列化往返正确', () {
      final def = AppSettings();
      expect(def.autoAdvanceOnCorrect, isTrue);
      expect(def.autoShowLocalAnalysis, isFalse);

      final custom = def.copyWith(
        autoAdvanceOnCorrect: false,
        autoShowLocalAnalysis: true,
      );
      final restored = AppSettings.fromMap(custom.toMap());
      expect(restored.autoAdvanceOnCorrect, isFalse);
      expect(restored.autoShowLocalAnalysis, isTrue);
    });
  });

  group('3. B 型配伍选择题（共用选项）切块与本地兜底回填', () {
    const sampleBType = '''
13. 下列关于乳剂说法错误的是
A. 乳剂适宜于油类药物
B. 药物必须为液体
答案：B

[1~4 题共用选项]
A. 分散相小于 1nm
B. 分散相为 1~100nm
C. 分散相为 0.1~100μm
D. 分散相为 0.5~10μm
E. 分散相为 1~100μm
1. 真溶液（A）。
2. 高分子溶液（B）。
3. 乳浊液（C）。
4. 混悬液（D）。
''';

    test('splitTextIntoQuestionChunks 保持共用选项与小题在同一分块内', () {
      final chunks = AIService.splitTextIntoQuestionChunks(
        sampleBType,
        maxChars: 240,
      );
      final bChunk = chunks.firstWhere((c) => c.contains('[1~4 题共用选项]'));
      expect(bChunk, contains('A. 分散相小于 1nm'));
      expect(bChunk, contains('1. 真溶液'));
      expect(bChunk, contains('4. 混悬液'));
    });

    test('repairSharedOptionsFromChunk 为丢选项的配伍小题自动回填 A~E 并修正题型', () {
      final broken = [
        _q(type: 'fill_blank', title: '真溶液（）。', answer: 'A'),
        _q(type: 'single_choice', title: '高分子溶液（）。', answer: 'B'),
        _q(type: 'fill_blank', title: '乳浊液（）。', answer: 'C'),
        _q(type: 'fill_blank', title: '混悬液（D）。', answer: ''),
      ];
      final fixed =
          AIService.repairSharedOptionsFromChunk(sampleBType, broken);
      expect(fixed.length, 4);
      for (final q in fixed) {
        expect(q.options.length, 5);
        expect(q.options.first, '分散相小于 1nm');
        expect(q.options.last, '分散相为 1~100μm');
        expect(q.questionType, 'single_choice');
      }
      expect(fixed[3].correctAnswer, 'D');
      expect(fixed[3].title, isNot(contains('D')));
    });
  });

  group('4. 局域网同步网卡筛选、多 IP 载荷与标准错误码', () {
    test('SyncNetworkSelector 过滤虚拟/VPN/APIPA 网卡，优先真 Wi-Fi/以太网', () {
      final ranked = SyncNetworkSelector.rankCandidates([
        (name: 'vEthernet (WSL)', ip: '172.24.160.1'),
        (name: 'Meta', ip: '198.18.0.1'),
        (name: 'VMware Network Adapter VMnet8', ip: '192.168.184.1'),
        (name: 'WLAN', ip: '192.168.1.23'),
        (name: '以太网', ip: '10.12.3.45'),
        (name: 'LinkLocal', ip: '169.254.12.34'),
      ]);
      expect(ranked.first, '192.168.1.23');
      expect(ranked, contains('10.12.3.45'));
      expect(ranked, isNot(contains('198.18.0.1')));
      expect(ranked, isNot(contains('172.24.160.1')));
      expect(ranked, isNot(contains('169.254.12.34')));
    });

    test('SyncPairPayload 支持多候选 IP 编解码且拒绝公网 IP', () {
      const payload = SyncPairPayload(
        code: 'ABCD1234EFGH5678',
        deviceName: '猫卷-Windows',
        ip: '192.168.1.23',
        extraIps: ['10.12.3.45'],
        port: 51630,
      );
      final encoded = payload.encode();
      final decoded = SyncPairPayload.decode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.allIps, ['192.168.1.23', '10.12.3.45']);
      expect(decoded.port, 51630);

      final bad = SyncPairPayload.decode(
        'maojuan-sync:1?code=ABCD1234EFGH5678&ip=192.168.1.23&ips=8.8.8.8&port=51630',
      );
      expect(bad, isNull);
    });

    test('标准错误码 SYNC-E01..E13 分类清晰', () {
      expect(
        SyncEngine.describeSyncError(TimeoutException('timeout')),
        contains('[SYNC-E04]'),
      );
      expect(
        SyncEngine.describeSyncError(const SocketException('Connection refused')),
        contains('[SYNC-E05]'),
      );
      expect(
        SyncEngine.describeSyncError(
            const SocketException('Network is unreachable')),
        contains('[SYNC-E06]'),
      );
      expect(
        SyncEngine.describeSyncError(
            const SyncFailureException(SyncErrorCode.challengeFailed)),
        contains('[SYNC-E07]'),
      );
      expect(
        SyncEngine.describeSyncError(
            const SyncFailureException(SyncErrorCode.forbidden)),
        contains('[SYNC-E09]'),
      );
    });
  });

  group('5. 每题独立文字笔记落库持久化', () {
    test('DatabaseService.saveQuestionNote / getQuestionNote 读写与清空', () async {
      final tmpDir = await Directory.systemTemp.createTemp('mj_note_test_');
      final prevOverride = DatabaseService.overrideDbPath;
      DatabaseService.overrideDbPath = '${tmpDir.path}/notes_test.db';
      addTearDown(() async {
        await DatabaseService.instance.close();
        DatabaseService.overrideDbPath = prevOverride;
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '笔记测试库',
        createdAt: '2026-12-22T00:00:00Z',
      ));
      await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '米氏常数 Km 的意义',
          options: const [],
          correctAnswer: '反映酶与底物亲和力',
          questionType: 'jian_da',
          createdAt: '2026-12-22T00:00:00Z',
        ),
      ]);
      final qId = (await db.getQuestionsByBank(bankId)).first.id!;

      expect(await db.getQuestionNote(qId), '');
      await db.saveQuestionNote(qId, '口诀：Km 越小亲和力越大');
      expect(await db.getQuestionNote(qId), '口诀：Km 越小亲和力越大');

      await db.saveQuestionNote(qId, '   ');
      expect(await db.getQuestionNote(qId), '');
    });
  });

  group('6. 数学公式键盘槽位跳转与表达式/定积分等价判分', () {
    test('定积分模板插入与跳槽 ⇥ 依次选中上下限与被积函数槽位', () {
      final ctrl = TextEditingController();
      addTearDown(ctrl.dispose);

      MathFormulaKeyboard.insertTemplate(ctrl, r'\int_{□}^{□} □ \,dx');
      expect(ctrl.text, r'\int_{□}^{□} □ \,dx');
      // 首个槽位自动选中，直接填入下限 0
      MathFormulaKeyboard.insertTemplate(ctrl, '0');
      expect(ctrl.text, r'\int_{0}^{□} □ \,dx');

      // 跳到上限槽位填 1
      expect(MathFormulaKeyboard.jumpToNextSlot(ctrl), isTrue);
      MathFormulaKeyboard.insertTemplate(ctrl, '1');
      expect(ctrl.text, r'\int_{0}^{1} □ \,dx');

      // 跳到被积函数槽位填 x^{2}
      expect(MathFormulaKeyboard.jumpToNextSlot(ctrl), isTrue);
      MathFormulaKeyboard.insertTemplate(ctrl, 'x^{2}');
      expect(ctrl.text, r'\int_{0}^{1} x^{2} \,dx');
      expect(MathFormulaKeyboard.jumpToNextSlot(ctrl), isFalse);
    });

    test('代数表达式、分式、定积分与求和离线等价判分（LaTeX 与可读符号双向等价）', () {
      expect(MathAnswerMatcher.isEquivalent('(x+1)^2', 'x^2 + 2x + 1'), isTrue);
      expect(MathAnswerMatcher.isEquivalent(r'\frac{1}{2}x^2', '0.5*x^2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('(1)/(2)x^(2)', r'\frac{1}{2}x^2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent(r'2\sin(x)\cos(x)', r'\sin(2x)'), isTrue);
      expect(MathAnswerMatcher.isEquivalent(r'\int_{0}^{1} x^{2} \,dx', '1/3'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('∫_(0)^(1) x^(2) dx', '1/3'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('∫_(0)^(1) x^(2) dx', r'\int_{0}^{1} x^{2} \,dx'), isTrue);
      expect(MathAnswerMatcher.isEquivalent(r'\sum_{k=1}^{4} k', '10'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('∑_(k=1)^(4) k', '10'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('√(4)', '2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('log_(2)(8)', '3'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('3÷4', '0.75'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('α + π', r'\alpha + \pi'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('x^2 + C', 'x^2 + c'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('x^2 + 1', 'x^2 + 2'), isFalse);
      // 仍有未填占位槽位 □ 时判错
      expect(MathAnswerMatcher.isEquivalent(r'\int_{0}^{□} x \,dx', '1/2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('∫_(0)^(□) x dx', '1/2'), isFalse);
    });

    test('MathTextRenderer.buildFormulaSpans 不泄露 square / \\ / 多余空格 / \$', () {
      String flatten(List<InlineSpan> spans) {
        final buf = StringBuffer();
        for (final s in spans) {
          if (s is TextSpan && s.text != null) buf.write(s.text);
        }
        return buf.toString();
      }

      const style = TextStyle(fontSize: 16, color: Colors.white);
      final slotText = flatten(MathTextRenderer.buildFormulaSpans(r'\int_{□}^{□} □ \,dx', style));
      expect(slotText, isNot(contains('square')));
      expect(slotText, isNot(contains(r'\')));
      expect(slotText, isNot(contains(r'$')));

      final spacedText = flatten(MathTextRenderer.buildFormulaSpans(r'\int 15 \,dx', style));
      expect(spacedText, isNot(contains('  ')));
      expect(spacedText, contains('∫ 15 dx'));

      final cnUnitText = flatten(MathTextRenderer.buildFormulaSpans('15 焦耳', style));
      expect(cnUnitText, '15 焦耳');
      expect(cnUnitText, isNot(contains(r'$')));
    });

    testWidgets('MathFormulaKeyboard 插入可读符号无反斜杠且键帽无生僻豆腐字符', (tester) async {
      final ctrl = TextEditingController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MathFormulaKeyboard(controller: ctrl),
          ),
        ),
      );

      // 键帽不含生僻易豆腐块字符
      for (final badChar in ['ₐ', 'ᵇ', '⇥', '⌫']) {
        expect(find.textContaining(badChar), findsNothing);
      }

      // 切到微积分页并点击不定积分 ∫
      await tester.tap(find.text('微积分·符号'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('∫').first);
      await tester.pump();
      expect(ctrl.text, isNot(contains(r'\')));
      expect(ctrl.text, isNot(contains(r'\,')));
      expect(ctrl.text, contains('∫'));
      expect(ctrl.text, contains('dx'));
      expect(find.textContaining('square'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('7. 简答题口述核对采分点状态恢复', () {
    testWidgets('传入 initialChecked 恢复勾选计数，点击切换触发 onCheckedChanged',
        (tester) async {
      final eval = SubjectiveGrader.evaluate(
        referenceAnswer: '1. 要点一；2. 要点二；3. 要点三',
        userAnswer: '',
      );
      List<bool>? latest;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SubjectiveGradingPanel(
                questionId: 112,
                typeLabel: '简答',
                referenceAnswer: '1. 要点一；2. 要点二；3. 要点三',
                userAnswer: '',
                evalResult: eval,
                aiGrade: null,
                aiConfigured: false,
                submitting: false,
                isSettled: true,
                settledIsCorrect: false,
                settledRating: 2,
                initialChecked: const [true, true, true],
                onCheckedChanged: (v) => latest = v,
                onCommitRating: (_, __) {},
                onRequestAiGrade: ({required bool background}) {},
                onApplyAiScore: (_, __) {},
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining('命中 3 / 3 个采分点'), findsOneWidget);

      await tester.tap(find.text('全取消'));
      await tester.pump();
      expect(find.textContaining('命中 0 / 3 个采分点'), findsOneWidget);
      expect(latest, [false, false, false]);
    });
  });
}
