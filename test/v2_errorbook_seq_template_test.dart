import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/screens/error_book_screen.dart';
import 'package:flashcard_app/screens/sequential_setup_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/template_import_service.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    await DatabaseService.instance.close();
    tmp = Directory.systemTemp.createTempSync('mj_v2_overhaul_');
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

  group('导入模板 v2.0 · P1/P2/P3 全题型往返与解析', () {
    test('XLSX 双工作表（题目 + 填写说明）且全 14 道示例题无错往返', () async {
      final bytes = TemplateImportService.buildXlsxBytes();
      final archive = ZipDecoder().decodeBytes(bytes, verify: false);
      final names = archive.files.map((f) => f.name).toSet();
      expect(names, contains('xl/worksheets/sheet1.xml'));
      expect(names, contains('xl/worksheets/sheet2.xml'));

      final f = File('${tmp.path}/v2.xlsx')..writeAsBytesSync(bytes);
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);

      final types = r.questions.map((q) => q.questionType).toSet();
      expect(
        types,
        containsAll([
          'single_choice',
          'multi_choice',
          'true_false',
          'fill_blank',
          'cloze',
          'calc',
          'ming_jie',
          'jian_da',
          'jie_da',
          'image_occlusion',
        ]),
      );

      // 新增 2.0 示例：LaTeX 二维矩阵多步计算 + 阿拉伯语 RTL 单选
      expect(
        r.questions.any((q) =>
            q.questionType == 'calc' &&
            q.title.contains(r'\begin{pmatrix}') &&
            q.correctAnswer.contains('\n')),
        isTrue,
      );
      expect(
        r.questions.any((q) =>
            q.questionType == 'single_choice' &&
            q.title.contains('21:00') &&
            q.title.contains('ستقلع')),
        isTrue,
      );

      // 病例串题：同组号自动继承背景材料 + 自动编号 1, 2
      final caseQs =
          r.questions.where((q) => q.groupKey == 'CASE-01').toList();
      expect(caseQs.length, 2);
      expect(caseQs[0].material, isNotEmpty);
      expect(caseQs[1].material, caseQs[0].material);
      expect(caseQs[0].groupOrder, 1);
      expect(caseQs[1].groupOrder, 2);

      // 图片遮挡题：简写坐标正确解码为 2 个归一化矩形
      final occ =
          r.questions.firstWhere((q) => q.questionType == 'image_occlusion');
      expect(occ.occlusionBoxes.length, 2);
      expect(occ.occlusionBoxes.first.label, '左心室');

      // 计算题：离线等价判分生效
      final calcQ = r.questions.firstWhere((q) => q.questionType == 'calc');
      expect(QuizService.judgeAnswer(calcQ, '3/4 mol/L'), isTrue);
      expect(QuizService.judgeAnswer(calcQ, '0.75'), isTrue);
    });

    test('DOCX 模板全题型往返：含【章节】【组号】【材料】【遮挡框】', () async {
      final f = File('${tmp.path}/v2.docx')
        ..writeAsBytesSync(TemplateImportService.buildDocxBytes());
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);

      final clozeQ = r.questions.firstWhere((q) => q.questionType == 'cloze');
      expect(clozeQ.chapter, '第三章 免疫学基础');
      expect(clozeQ.correctAnswer, 'IgM；IgG');

      final caseQs =
          r.questions.where((q) => q.groupKey == 'CASE-01').toList();
      expect(caseQs.length, 2);
      expect(caseQs[1].material, caseQs[0].material);

      // 问答题 + 多行 LaTeX 矩阵计算题 + 阿拉伯语 RTL 单选
      final jieDa = r.questions.firstWhere((q) => q.questionType == 'jie_da');
      expect(jieDa.correctAnswer, contains('1. 缺血期'));
      expect(jieDa.correctAnswer, contains('2. 淤血期'));
      expect(jieDa.correctAnswer, contains('3. 缺血期尚有代偿能力'));
      expect(jieDa.correctAnswer, contains('\n'));

      final matrixCalc = r.questions.firstWhere(
        (q) =>
            q.questionType == 'calc' && q.title.contains(r'\begin{pmatrix}'),
      );
      expect(matrixCalc.chapter, '第八章 高等数学与线性代数');
      expect(matrixCalc.correctAnswer, contains(r'\begin{vmatrix}'));
      expect(matrixCalc.correctAnswer, contains(r'\begin{pmatrix}'));
      expect(matrixCalc.correctAnswer, contains('\n'));
      expect(matrixCalc.analysis, contains('\n'));

      final rtlQ = r.questions.firstWhere(
        (q) => q.questionType == 'single_choice' && q.title.contains('21:00'),
      );
      expect(rtlQ.chapter, '第九章 多语言 RTL 示例');
      expect(rtlQ.options.length, 4);
      expect(rtlQ.correctAnswer, 'A');
    });

    test('DOCX 多行续写：【材料】【题干】【答案】【解析】跨段保留换行', () async {
      final paras = [
        '【题型】简答题',
        '【材料】第一段病史描述。',
        '第二段检查结果。',
        '【题干】第一行题干',
        '第二行补充要求',
        '【答案】1. 要点一',
        '2. 要点二',
        '【解析】解析第一行',
        '解析第二行',
      ];
      final doc = StringBuffer()
        ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
        ..write('<w:document xmlns:w="http://schemas.openxmlformats.org/'
            'wordprocessingml/2006/main"><w:body>');
      for (final line in paras) {
        doc.write('<w:p><w:r><w:t xml:space="preserve">$line</w:t></w:r></w:p>');
      }
      doc.write('</w:body></w:document>');
      final archive = Archive();
      final bytes = utf8.encode(doc.toString());
      archive.addFile(ArchiveFile('word/document.xml', bytes.length, bytes));
      final f = File('${tmp.path}/multiline.docx')
        ..writeAsBytesSync(ZipEncoder().encode(archive)!);

      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, 1);
      final q = r.questions.single;
      expect(q.material, '第一段病史描述。\n第二段检查结果。');
      expect(q.title, '第一行题干\n第二行补充要求');
      expect(q.correctAnswer, '1. 要点一\n2. 要点二');
      expect(q.analysis, '解析第一行\n解析第二行');
    });

    test('CSV 模板包含 14 题且覆盖全部 10 种题型 + LaTeX 矩阵 + RTL 示例', () async {
      final f = File('${tmp.path}/v2.csv')
        ..writeAsBytesSync(TemplateImportService.buildCsvBytes());
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);
      expect(TemplateImportService.sampleCount, 14);
      expect(r.questions.any((q) => q.questionType == 'jie_da'), isTrue);
      expect(
        r.questions.any((q) =>
            q.questionType == 'calc' && q.title.contains(r'\begin{pmatrix}')),
        isTrue,
      );
      expect(
        r.questions.any((q) =>
            q.questionType == 'single_choice' && q.title.contains('ستقلع')),
        isTrue,
      );
    });

    test('JSON 示例模板可直接由 BankFileService 解析往返', () async {
      final f = File('${tmp.path}/v2.json')
        ..writeAsBytesSync(TemplateImportService.buildJsonTemplateBytes());
      final (groups, err) = await BankFileService.parseJsonFile(f.path);
      expect(err, isNull);
      expect(groups.length, 1);
      final qs = groups.values.single;
      expect(qs.length, TemplateImportService.sampleCount);
      expect(qs.any((q) => q.questionType == 'cloze'), isTrue);
      expect(qs.any((q) => q.questionType == 'calc'), isTrue);
      expect(qs.any((q) => q.questionType == 'jie_da'), isTrue);
      expect(qs.any((q) => q.questionType == 'image_occlusion'), isTrue);
      expect(
        qs.any((q) =>
            q.questionType == 'calc' && q.title.contains(r'\begin{pmatrix}')),
        isTrue,
      );
      expect(
        qs.any((q) =>
            q.questionType == 'single_choice' && q.title.contains('ستقلع')),
        isTrue,
      );
      expect(qs.where((q) => q.groupKey == 'CASE-01').length, 2);
    });

    test('Cloze 留空题型和留空答案自动识别并提取答案；遮挡框简写自动推断图遮题型', () async {
      const csv = '题型,题干,知识点,答案,遮挡框\n'
          ',抗体中 {{c1::IgA}} 主司黏膜免疫,免疫,,\n'
          ',指出图中结构,解剖,,"0.1,0.2,0.3,0.15:主动脉"\n';
      final f = File('${tmp.path}/auto.csv')..writeAsBytesSync(utf8.encode(csv));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, 2);
      expect(r.questions[0].questionType, 'cloze');
      expect(r.questions[0].correctAnswer, 'IgA');
      expect(r.questions[1].questionType, 'image_occlusion');
      expect(r.questions[1].correctAnswer, '主动脉');
      expect(r.questions[1].occlusionBoxes.single.label, '主动脉');
    });
  });

  group('错题本 v2.0 · 逐题清单 / 斩题 / 自定义复习', () {
    test('masterErrorQuestion 将到期题移出到期队列，getRichErrorItems 返回完整统计',
        () async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final bankId = await db.insertBank(
          QuestionBank(name: '免疫学', createdAt: now.toIso8601String()));
      await db.insertQuestions([
        Question(
          bankId: bankId,
          title: 'IgM 的结构特点？',
          options: const ['单体', '五聚体'],
          correctAnswer: 'B',
          knowledgePoint: '免疫球蛋白',
          createdAt: now.toIso8601String(),
        ),
      ]);
      final qid = (await db.getQuestionsByBank(bankId)).first.id!;
      await db.upsertFSRSCard(FSRSCardState(
        questionId: qid,
        stability: 1.0,
        difficulty: 6.0,
        reviewCount: 2,
        lastReviewAt: now.subtract(const Duration(days: 5)),
        nextReviewAt: now.subtract(const Duration(days: 2)),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qid,
        userAnswer: 'A',
        isCorrect: false,
        answeredAt: now.toIso8601String(),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qid,
        userAnswer: 'A',
        isCorrect: false,
        answeredAt: now.toIso8601String(),
      ));

      final appState = AppState();
      await appState.init();

      final items = await appState.getRichErrorItems('wrong');
      expect(items.length, 1);
      expect(items.single.bankName, '免疫学');
      expect(items.single.wrong, 2);
      expect(items.single.isOverdueAt(now), isTrue);
      expect(items.single.isStubborn, isTrue);

      await appState.masterErrorQuestion(qid);
      final after = await appState.getRichErrorItems('wrong');
      expect(after, isEmpty);
    });

    testWidgets('错题本切换到「逐题清单」可搜索并展开查看答案与操作按钮', (tester) async {
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now();
        final bankId = await db.insertBank(
            QuestionBank(name: '病理学', createdAt: now.toIso8601String()));
        await db.insertQuestions([
          Question(
            bankId: bankId,
            title: '炎症最核心的病理变化是？',
            options: const ['变质', '渗出', '增生'],
            correctAnswer: 'B',
            analysis: '渗出是炎症最具特征性的变化。',
            knowledgePoint: '炎症',
            createdAt: now.toIso8601String(),
          ),
        ]);
        final qid = (await db.getQuestionsByBank(bankId)).first.id!;
        await db.addToErrorBook(qid);
        await db.upsertFSRSCard(FSRSCardState(
          questionId: qid,
          stability: 1.0,
          difficulty: 5.5,
          reviewCount: 1,
          lastReviewAt: now.subtract(const Duration(days: 3)),
          nextReviewAt: now.subtract(const Duration(days: 1)),
        ));
        appState = AppState();
        await appState.init();
      });

      await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: appState,
        child: const MaterialApp(home: ErrorBookScreen()),
      ));
      await settleUntil(tester, find.text('逐题清单 (1)'), what: '逐题清单标签');

      await tester.tap(find.text('逐题清单 (1)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(find.textContaining('炎症最核心的病理变化'), findsOneWidget);
      await tester.tap(find.textContaining('炎症最核心的病理变化'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.text('单题重做'), findsOneWidget);
      expect(find.text('已掌握'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('循序渐进 v2.0 · 全景进度 / 过滤开刷 / 双端渲染', () {
    test('getBankSequentialOverview 正确汇总每题状态，且仅未做过滤保持真实题库题号断点',
        () async {
      final db = DatabaseService.instance;
      final now = DateTime.now();
      final bankId = await db.insertBank(QuestionBank(
          name: '外科刷题', questionCount: 4, createdAt: now.toIso8601String()));
      await db.insertQuestions([
        Question(
            bankId: bankId,
            title: '题1',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            chapter: '第一章',
            createdAt: now.toIso8601String()),
        Question(
            bankId: bankId,
            title: '题2',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            chapter: '第一章',
            createdAt: now.toIso8601String()),
        Question(
            bankId: bankId,
            title: '题3',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            chapter: '第二章',
            createdAt: now.toIso8601String()),
        Question(
            bankId: bankId,
            title: '题4',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            chapter: '第二章',
            createdAt: now.toIso8601String()),
      ]);
      final qs = await db.getQuestionsByBankOrdered(bankId);
      // 题1答对，题2答错，题3/题4未做
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[0].id!,
        userAnswer: 'A',
        isCorrect: true,
        answeredAt: now.toIso8601String(),
      ));
      await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[1].id!,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now.toIso8601String(),
      ));

      final appState = AppState();
      await appState.init();

      final overview = await appState.getBankSequentialOverview(bankId);
      expect(overview.length, 4);
      expect(overview[0].isMasteredCorrect, isTrue);
      expect(overview[1].isNeedFix, isTrue);
      expect(overview[2].isAnswered, isFalse);
      expect(overview[3].chapter, '第二章');

      // 过滤「仅未做」：应只挑出题3、题4，且停在第2道（即题4）时断点记为 4
      await appState.startSequentialQuiz(
          bankId: bankId, from: 1, to: 4, filter: 'unanswered');
      expect(appState.quizQuestions.map((q) => q.title).toList(), ['题3', '题4']);
      appState.jumpToQuestion(1);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(await appState.getSequentialResumePoint(bankId), 4);
    });

    testWidgets('循序渐进页在宽屏与窄屏下渲染热力图与章节分段零溢出', (tester) async {
      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final bankId = await db.insertBank(
            QuestionBank(name: '解剖总库', questionCount: 25, createdAt: now));
        await db.insertQuestions([
          for (var i = 1; i <= 25; i++)
            Question(
              bankId: bankId,
              title: '解剖题$i',
              options: const ['甲', '乙'],
              correctAnswer: 'A',
              chapter: i <= 12 ? '第一章 运动系统' : '第二章 脉管系统',
              createdAt: now,
            ),
        ]);
        appState = AppState();
        await appState.init();
      });

      for (final size in const [Size(411, 891), Size(1280, 820)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
          value: appState,
          child: const MaterialApp(home: SequentialSetupScreen()),
        ));
        await settleUntil(tester, find.text('题号全景热力图'), what: '热力图面板');
        await settleUntil(tester, find.text('第一章 运动系统'), what: '章节分段卡');

        expect(find.text('智能分段闯关'), findsOneWidget);
        expect(find.text('第二章 脉管系统'), findsOneWidget);
        expect(tester.takeException(), isNull,
            reason: '尺寸 $size 下不能出现任何布局溢出');
      }
      addTearDown(tester.view.reset);
    });
  });
}
