import 'dart:io';

import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/sample_bank.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/utils/text_direction_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() async {
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath =
        '${dir.path}/flashcard_app/test_sample_bank_${DateTime.now().millisecondsSinceEpoch}_${DateTime.now().microsecond}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  test('内置示例题库覆盖全部 10 种题型、4 章节、配图/图遮/RTL/矩阵/病例串题', () {
    final now = DateTime.now().toIso8601String();
    final qs = sampleQuestions(bankId: 1, createdAt: now);

    expect(qs.length, sampleQuestionCount);
    expect(qs.length, 19);

    const expectedTypes = <String>{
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
    expect(qs.map((q) => q.questionType).toSet(), expectedTypes);

    // 4 个章节齐全
    final chapters = qs.map((q) => q.chapter).whereType<String>().toSet();
    expect(chapters.length, 4);

    // 每题都带非空解析与知识点；单选/多选选项不含 A./B. 前缀；判断题固定 ['对', '错']
    final optPrefix = RegExp(r'^[A-Ea-e][.、．]\s*');
    for (final q in qs) {
      expect(q.analysis?.trim().isNotEmpty, isTrue,
          reason: '${q.title} 缺少解析');
      expect(q.knowledgePoint?.trim().isNotEmpty, isTrue,
          reason: '${q.title} 缺少知识点');
      if (q.questionType == 'single_choice' ||
          q.questionType == 'multi_choice') {
        expect(q.options, isNotEmpty);
        for (final opt in q.options) {
          expect(optPrefix.hasMatch(opt), isFalse,
              reason: '选项不应带前缀: $opt');
        }
      }
      if (q.questionType == 'true_false') {
        expect(q.options, ['对', '错']);
      }
    }

    // PNG 配图与图遮框校验
    final inlineImgQ = qs.firstWhere((q) => q.title.contains('{{img:0}}'));
    expect(inlineImgQ.images.length, 1);
    expect(inlineImgQ.images.first.content.take(4).toList(),
        [0x89, 0x50, 0x4E, 0x47]);

    final occQ = qs.firstWhere((q) => q.isImageOcclusion);
    expect(occQ.images.length, 1);
    expect(
        occQ.images.first.content.take(4).toList(), [0x89, 0x50, 0x4E, 0x47]);
    expect(occQ.occlusionBoxes.length, 4);

    // 复合材料病例串题：3 题共用 groupKey，groupOrder 为 [1, 2, 3]
    final caseQs = qs.where((q) => q.hasMaterial).toList();
    expect(caseQs.length, 3);
    expect(caseQs.map((q) => q.groupKey).toSet(), {'sample_case_ami_001'});
    expect(caseQs.map((q) => q.groupOrder).toList(), [1, 2, 3]);

    // 阿拉伯语 RTL 题干与全部选项
    final rtlQ = qs.firstWhere(
        (q) => q.knowledgePoint?.contains('RTL') == true);
    expect(detectTextDirection(rtlQ.title), TextDirection.rtl);
    for (final opt in rtlQ.options) {
      expect(detectTextDirection(opt), TextDirection.rtl);
    }

    // 高数矩阵 calc 题拆分后不截断 \begin{...}...\end{...}
    final matrixQ = qs.firstWhere(
        (q) => q.isCalc && q.correctAnswer.contains(r'\begin{pmatrix}'));
    final points = SubjectiveGrader.splitKeyPoints(matrixQ.correctAnswer);
    expect(points.length, 3);
    expect(points[0], contains(r'\begin{vmatrix}'));
    expect(points[0], contains(r'\end{vmatrix}'));
    expect(points[1], contains(r'\begin{pmatrix}'));
    expect(points[1], contains(r'\end{pmatrix}'));
    expect(points[2], contains(r'\begin{pmatrix}'));
    expect(points[2], contains(r'\end{pmatrix}'));
  });

  testWidgets('矩阵 calc 题参考解答通过 MathTextRenderer 渲染为二维 Table',
      (tester) async {
    final qs = sampleQuestions(
      bankId: 1,
      createdAt: DateTime.now().toIso8601String(),
    );
    final matrixQ = qs.firstWhere(
        (q) => q.isCalc && q.correctAnswer.contains(r'\begin{pmatrix}'));

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: MathTextRenderer.buildText(matrixQ.correctAnswer),
        ),
      ),
    ));
    await tester.pump();
    expect(find.byType(Table), findsNWidgets(3));
    expect(tester.takeException(), isNull);
  });

  test('appState.importSampleBank() 完整落库 19 题、配图与学科并自动勾选', () async {
    final appState = AppState();
    await appState.init();

    final count = await appState.importSampleBank();
    expect(count, sampleQuestionCount);
    expect(appState.banks.length, 1);

    final bank = appState.banks.first;
    expect(bank.name, sampleBankName);
    expect(bank.subject, sampleBankSubject);
    expect(bank.questionCount, 19);
    expect(appState.selectedBankIds, contains(bank.id));

    final db = DatabaseService.instance;
    final stored = await db.getQuestionsByBank(bank.id!);
    expect(stored.length, 19);

    final inlineImgQ = stored.firstWhere((q) => q.title.contains('{{img:0}}'));
    final occQ = stored.firstWhere((q) => q.isImageOcclusion);
    final imagesMap =
        await db.getImagesForQuestions([inlineImgQ.id!, occQ.id!]);
    expect(imagesMap[inlineImgQ.id!]?.length, 1);
    expect(imagesMap[occQ.id!]?.length, 1);
    expect(occQ.occlusionBoxes.length, 4);
  });
}
