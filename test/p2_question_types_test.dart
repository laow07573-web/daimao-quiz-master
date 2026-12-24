import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/cloze_parser.dart';
import 'package:flashcard_app/widgets/quiz/cloze_card_panel.dart';
import 'package:flashcard_app/widgets/quiz/compound_material_panel.dart';

void main() {
  group('ClozeParser 挖空遮罩语法解析（兼容 Anki & 简写，不误伤图片占位）', () {
    test('解析 {{c1::答案}}、{{c2::答案::提示}} 与简写 {{答案}}', () {
      const text = '初次免疫应答最早产生 {{c1::IgM::五聚体}}，再次应答主力是 {{IgG}}。';
      expect(ClozeParser.hasClozeSyntax(text), isTrue);

      final segs = ClozeParser.parse(text);
      final blanks = segs.where((s) => s.isBlank).toList();
      expect(blanks.length, 2);
      expect(blanks[0].text, 'IgM');
      expect(blanks[0].hint, '五聚体');
      expect(blanks[1].text, 'IgG');
      expect(blanks[1].hint, isNull);

      expect(ClozeParser.extractAnswers(text), ['IgM', 'IgG']);
      expect(ClozeParser.stripSyntax(text), '初次免疫应答最早产生 IgM，再次应答主力是 IgG。');
    });

    test('配图占位符 {{img:0}} 绝不被误判为挖空语法', () {
      const text = '观察下图 {{img:0}}，指出箭头所指结构。';
      expect(ClozeParser.hasClozeSyntax(text), isFalse);
      expect(ClozeParser.extractAnswers(text), isEmpty);
    });
  });

  group('JSON 导入与成簇保序：复合材料题 + Cloze 闪卡', () {
    test('导入带共用材料与小题数组的病例串题 + B1 共用选项 + Cloze 自动识别', () async {
      final tmp = Directory.systemTemp.createTempSync('mj_p2_import_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final file = File('${tmp.path}/p2_sample.json');
      await file.writeAsString(jsonEncode([
        {
          'material': '患者，男，62岁，突发胸骨后压榨性疼痛2小时。',
          'knowledge_point': '急性心梗',
          'questions': [
            {
              'title': '首选检查是？',
              'options': ['心电图', '胸片', '胃镜', 'B超'],
              'answer': 'A',
            },
            {
              'title': '最具特异性的心肌坏死标志物是？',
              'options': ['肌钙蛋白', 'AST', 'LDH', 'ALP'],
              'answer': 'A',
            },
          ],
        },
        {
          'title': '记忆曲线算法 {{c1::FSRS-5}} 用于按遗忘规律安排 {{c2::间隔复习}}。',
        },
      ]));

      final (groups, err) = await BankFileService.parseJsonFile(file.path);
      expect(err, isNull);
      final qs = groups.values.first;
      expect(qs.length, 3);

      // 前两题共享同一材料与 groupKey，顺序 1、2
      expect(qs[0].hasMaterial, isTrue);
      expect(qs[0].material, contains('62岁'));
      expect(qs[0].groupKey, isNotNull);
      expect(qs[1].groupKey, qs[0].groupKey);
      expect(qs[0].groupOrder, 1);
      expect(qs[1].groupOrder, 2);

      // 第三题自动识别为 cloze 并抽取出标准答案
      expect(qs[2].questionType, 'cloze');
      expect(qs[2].typeLabel, '挖空');
      expect(qs[2].correctAnswer, 'FSRS-5；间隔复习');
    });

    test('clusterCompoundQuestions 把被打散的同组小题重新聚拢并按 groupOrder 排序', () {
      final now = DateTime.now().toIso8601String();
      Question mk(int id, {String? gk, int? order}) => Question(
            id: id,
            bankId: 1,
            title: 'Q$id',
            correctAnswer: 'A',
            groupKey: gk,
            groupOrder: order,
            createdAt: now,
          );

      // 模拟随机抽题后病例组 G1 的 3 道题散落在索引 0, 2, 4 且乱序
      final shuffled = [
        mk(103, gk: 'G1', order: 3),
        mk(200),
        mk(101, gk: 'G1', order: 1),
        mk(201),
        mk(102, gk: 'G1', order: 2),
      ];
      final clustered = QuizService.clusterCompoundQuestions(shuffled);
      expect(clustered.map((q) => q.id).toList(), [101, 102, 103, 200, 201]);
    });
  });

  group('P2 组件交互：ClozeCardPanel & CompoundMaterialPanel', () {
    Widget wrap(Widget child) => ChangeNotifierProvider<ThemeService>(
          create: (_) => ThemeService(),
          child: MaterialApp(
            theme: ThemeService().themeData,
            home: Scaffold(body: SingleChildScrollView(child: child)),
          ),
        );

    testWidgets('ClozeCardPanel 点击遮罩揭露后展示四档评分并正确回调 FSRS', (tester) async {
      final q = Question(
        id: 1,
        bankId: 1,
        title: '抗体 {{c1::IgM::五聚体}} 最先出现。',
        correctAnswer: 'IgM',
        questionType: 'cloze',
        createdAt: DateTime.now().toIso8601String(),
      );

      int? pickedRating;
      bool? pickedCorrect;

      await tester.pumpWidget(wrap(ClozeCardPanel(
        question: q,
        memorizeMode: false,
        isSettled: false,
        settledIsCorrect: false,
        submitting: false,
        onCommitRating: (r, c) {
          pickedRating = r;
          pickedCorrect = c;
        },
      )));
      await tester.pumpAndSettle();

      // 初始未揭露：显示提示语而非答案，显示「揭露全部遮罩并评分」按钮
      expect(find.textContaining('已揭露 0/1'), findsOneWidget);
      expect(find.text('IgM'), findsNothing);
      expect(find.text('揭露全部遮罩并评分'), findsOneWidget);

      // 点击遮罩块直接揭露答案并展开四档自评按钮
      await tester.tap(find.textContaining('五聚体'));
      await tester.pumpAndSettle();

      expect(find.textContaining('已揭露 1/1'), findsOneWidget);
      expect(find.text('IgM'), findsOneWidget);
      expect(find.text('秒答'), findsOneWidget);

      await tester.tap(find.text('秒答'));
      await tester.pump();
      expect(pickedRating, 4);
      expect(pickedCorrect, isTrue);
    });

    testWidgets('CompoundMaterialPanel 窄屏支持折叠/展开并显示同组小题进度', (tester) async {
      var collapsed = false;
      late StateSetter setOuter;
      await tester.pumpWidget(wrap(StatefulBuilder(
        builder: (context, setState) {
          setOuter = setState;
          return CompoundMaterialPanel(
            material: '患者，女，35岁，持续低热伴关节痛两周。',
            images: const [],
            sideBySide: false,
            collapsed: collapsed,
            onToggleCollapse: () => setOuter(() => collapsed = !collapsed),
            groupOrder: 2,
            groupTotal: 4,
          );
        },
      )));
      await tester.pumpAndSettle();

      expect(find.text('共用材料 · 第 2/4 小题'), findsOneWidget);
      expect(find.text('收起'), findsOneWidget);

      await tester.tap(find.text('收起'));
      await tester.pumpAndSettle();
      expect(find.text('展开材料'), findsOneWidget);
    });
  });
}