import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/question_note.dart';
import 'package:flashcard_app/screens/notes_hub_screen.dart';
import 'package:flashcard_app/screens/profile_tab.dart';
import 'package:flashcard_app/screens/quick_start_screen.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/obsidian_export_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/widgets/markdown_note_view.dart';
import 'package:flashcard_app/widgets/quiz/question_note_drawer.dart';

class _ProfileNoDbAppState extends AppState {
  @override
  Future<int> getQuestionNoteCount() async => 0;
}

void main() {
  late Directory tmp;

  setUp(() async {
    await DatabaseService.instance.close();
    tmp = Directory.systemTemp.createTempSync('mj_round4_');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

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

  group('1. MarkdownNoteView 富文本解析（加粗/高亮/字体颜色）', () {
    test('解析 **加粗**、==高亮==、<span>/<font> 颜色与嵌套及中文标点容错', () {
      const base = TextStyle(fontSize: 14, color: Colors.black);
      final spans = MarkdownNoteView.parseInlineSpans(
        '普通 **加粗：** ==荧光重点== <span style="color:#E53935">**红字加粗**</span> <font color="blue">蓝字</font> **未闭合',
        base,
        isDark: false,
      );

      final textSpans = spans.whereType<TextSpan>().toList();
      expect(
        textSpans.any((s) =>
            s.text == '加粗：' && s.style?.fontWeight == FontWeight.w700),
        isTrue,
      );
      expect(
        textSpans.any(
            (s) => s.text == '荧光重点' && s.style?.backgroundColor != null),
        isTrue,
      );
      expect(
        textSpans.any((s) =>
            s.text == '红字加粗' &&
            s.style?.fontWeight == FontWeight.w700 &&
            s.style?.color == const Color(0xFFE53935)),
        isTrue,
      );
      expect(
        textSpans.any(
            (s) => s.text == '蓝字' && s.style?.color == const Color(0xFF1E88E5)),
        isTrue,
      );
      expect(
        textSpans.map((s) => s.text ?? '').join().contains('**未闭合'),
        isTrue,
      );
    });
  });

  group('2. 笔记数据层 + 完整题目快照 + 5 星排序 + 学科合并 + 删题/删库保留归档', () {
    test('保存自动记录完整快照，删题/删库后仍完整保留且 deleteQuestionNote 可彻底删除', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final b1 = await db.insertBank(
        QuestionBank(name: '内科-呼吸', subject: '内科学', createdAt: now),
      );
      final b2 = await db.insertBank(
        QuestionBank(name: '心内真题', subject: '心脏病学', createdAt: now),
      );
      await db.insertQuestions([
        Question(
          bankId: b1,
          title: '呼吸题完整题干',
          options: const ['选项甲', '选项乙'],
          correctAnswer: 'A',
          analysis: '呼吸题解析详情',
          material: '患者男，65岁，反复咳嗽咳痰10年。',
          chapter: '第一章 呼吸系统',
          knowledgePoint: '慢性阻塞性肺疾病',
          source: '2025真题',
          questionType: 'single_choice',
          createdAt: now,
        ),
        Question(
          bankId: b2,
          title: '心内题',
          options: const ['A', 'B'],
          correctAnswer: 'B',
          questionType: 'multi_choice',
          createdAt: now,
        ),
      ]);
      final q1 = (await db.getQuestionsByBank(b1)).first;
      final q2 = (await db.getQuestionsByBank(b2)).first;

      final appState = AppState();
      await appState.init();

      await appState.saveQuestionNoteWithMeta(
        q1.id!,
        '**呼吸** ==重点==',
        stars: 2,
      );
      await appState.saveQuestionNoteWithMeta(
        q2.id!,
        '<span style="color:#E53935">必背</span>',
        stars: 5,
      );

      // 快照已自动落盘
      final q1Meta = await db.getQuestionNoteMeta(q1.id!);
      expect(q1Meta.snapshot, isNotNull);
      expect(q1Meta.snapshot!.bankName, '内科-呼吸');
      expect(q1Meta.snapshot!.bankSubject, '内科学');
      expect(q1Meta.snapshot!.chapter, '第一章 呼吸系统');
      expect(q1Meta.snapshot!.knowledgePoint, '慢性阻塞性肺疾病');
      expect(q1Meta.snapshot!.material, contains('65岁'));
      expect(q1Meta.snapshot!.options, ['选项甲', '选项乙']);
      expect(q1Meta.snapshot!.analysis, '呼吸题解析详情');

      expect(await appState.getQuestionNoteCount(), 2);
      var notes = await appState.getAllQuestionNotes();
      expect(notes.first.question.id, q2.id, reason: '5 星必须排在 2 星前面');
      expect(notes.first.stars, 5);
      expect(notes.last.effectiveSubject, '内科学');

      // 合并相近学科
      await appState.mergeNoteSubjects(['内科学', '心脏病学'], '大内科');
      notes = await appState.getAllQuestionNotes();
      expect(notes.every((n) => n.effectiveSubject == '大内科'), isTrue);

      // 删除题目后笔记与完整原题快照仍完整保留（归档状态）
      await db.deleteQuestion(q1.id!);
      expect(await appState.getQuestionNoteCount(), 2);
      notes = await appState.getAllQuestionNotes();
      final archived = notes.firstWhere((n) => n.question.id == q1.id);
      expect(archived.isArchivedQuestion, isTrue);
      expect(archived.question.title, '呼吸题完整题干');
      expect(archived.question.material, contains('65岁'));
      expect(archived.question.options, ['选项甲', '选项乙']);
      expect(archived.question.analysis, '呼吸题解析详情');
      expect(archived.bankName, '内科-呼吸');

      // 删除整个题库后笔记依然通过快照保留
      await db.deleteBank(b2);
      expect(await appState.getQuestionNoteCount(), 2);
      final archived2 = (await appState.getAllQuestionNotes())
          .firstWhere((n) => n.question.id == q2.id);
      expect(archived2.isArchivedQuestion, isTrue);
      expect(archived2.question.title, '心内题');

      // 主动删除笔记后彻底清除
      await appState.deleteQuestionNote(q1.id!);
      expect(await appState.getQuestionNoteCount(), 1);
      expect(await db.getQuestionNote(q1.id!), '');
      expect((await db.getQuestionNoteMeta(q1.id!)).snapshot, isNull);
    });
  });

  group('3. Obsidian 仓库导出', () {
    test('buildVaultFiles / exportAsZip / exportToDirectory 结构完整且保留富文本',
        () async {
      final now = DateTime(2026, 12, 22, 2, 40);
      final q1 = Question(
        id: 11,
        bankId: 1,
        title: '下列哪项属于肺心病特点？',
        options: const ['右心肥大', '左心肥大'],
        correctAnswer: 'A',
        analysis: '长期肺动脉高压致右室负荷增加。',
        chapter: '第四章 肺源性心脏病',
        source: '2026执医',
        questionType: 'single_choice',
        createdAt: now.toIso8601String(),
      );
      final rec = QuestionNoteRecord(
        question: q1,
        bankName: '内科学真题',
        bankSubject: '内科学',
        content: '**核心：** ==肺动脉高压== <span style="color:#E53935">右心室</span>',
        stars: 5,
        updatedAt: now,
        effectiveSubject: '内科学',
        isArchivedQuestion: true,
      );

      final files = ObsidianExportService.buildVaultFiles(
        [rec],
        now: now,
        allowedAttachmentRoot: tmp,
      );
      expect(files.containsKey('猫卷笔记库/00-总览索引.md'), isTrue);
      expect(files.containsKey('猫卷笔记库/01-重点笔记（4-5星）.md'), isTrue);
      expect(files.containsKey('猫卷笔记库/内科学/_内科学索引.md'), isTrue);

      final noteEntry = files.entries.firstWhere(
        (e) => e.key.startsWith('猫卷笔记库/内科学/单选/'),
      );
      expect(noteEntry.value, contains('stars: 5'));
      expect(noteEntry.value, contains('chapter: "第四章 肺源性心脏病"'));
      expect(noteEntry.value, contains('archived: true'));
      expect(noteEntry.value, contains('> [!question]'));
      expect(noteEntry.value, contains('> [!success]- 参考答案与题库解析'));
      expect(noteEntry.value, contains('==肺动脉高压=='));
      expect(noteEntry.value, contains('<span style="color:#E53935">右心室</span>'));

      final zipPath = await ObsidianExportService.exportAsZip(
        [rec],
        targetDir: tmp,
        now: now,
        allowedAttachmentRoot: tmp,
      );
      expect(File(zipPath).existsSync(), isTrue);
      final decoded = ZipDecoder().decodeBytes(File(zipPath).readAsBytesSync());
      expect(
        decoded.files.any((f) => f.name == '猫卷笔记库/00-总览索引.md'),
        isTrue,
      );

      final outDir = Directory('${tmp.path}/vault_parent');
      final vaultRoot = await ObsidianExportService.exportToDirectory(
        [rec],
        outDir,
        now: now,
        allowedAttachmentRoot: tmp,
      );
      expect(File('$vaultRoot/00-总览索引.md').existsSync(), isTrue);
    });
  });

  group('4. 发起刷题弹窗 · 题型多选筛选', () {
    test('DB 与 AppState.startQuiz 严格按勾选题型过滤', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final b = await db.insertBank(
        QuestionBank(name: '全题型库', createdAt: now),
      );
      await db.insertQuestions([
        Question(
          bankId: b,
          title: '单选1',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: now,
        ),
        Question(
          bankId: b,
          title: '多选1',
          options: const ['A', 'B'],
          correctAnswer: 'A,B',
          questionType: 'multi_choice',
          createdAt: now,
        ),
        Question(
          bankId: b,
          title: '填空1',
          correctAnswer: '答案',
          questionType: 'fill_blank',
          createdAt: now,
        ),
      ]);

      final counts = await db.getQuestionTypeCountsByBanks([b]);
      expect(counts['single_choice'], 1);
      expect(counts['multi_choice'], 1);
      expect(counts['fill_blank'], 1);

      final appState = AppState();
      await appState.init();
      appState.selectOnlyBank(b);
      appState.setQuestionCount(20);
      await appState.startQuiz(
        persistSession: false,
        questionTypes: {'multi_choice', 'fill_blank'},
      );
      expect(
        appState.quizQuestions.map((q) => q.questionType).toSet(),
        {'multi_choice', 'fill_blank'},
      );
    });

    testWidgets('发起刷题弹窗展示题型多选芯片并支持勾选（窄屏无溢出）', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final b = await db.insertBank(
          QuestionBank(name: '筛选演示库', createdAt: now),
        );
        await db.insertQuestions([
          Question(
            bankId: b,
            title: '单选1',
            options: const ['A', 'B'],
            correctAnswer: 'A',
            questionType: 'single_choice',
            createdAt: now,
          ),
          Question(
            bankId: b,
            title: '计算1',
            correctAnswer: '2',
            questionType: 'calc',
            createdAt: now,
          ),
        ]);
        appState = AppState();
        await appState.init();
        appState.selectOnlyBank(b);
      });

      await tester.pumpWidget(wrapHost(appState, const QuickStartScreen()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      await tester.tap(find.text('定向爆破'));
      await settleUntil(tester, find.text('单选 (1)'), what: '题型筛选芯片');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('计算 (1)'), findsOneWidget);

      await tester.tap(find.text('计算 (1)'));
      await tester.pump();
      expect(find.text('刷题题型 · 已选 1 种'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });
  });

  group('5. 自定义 AI 解析提示词', () {
    test('留空走官方提示词；自定义支持占位符与无占位符自动附题', () {
      final q = Question(
        bankId: 1,
        title: '动脉血氧分压正常值？',
        options: const ['95~100mmHg', '60~70mmHg'],
        correctAnswer: 'A',
        createdAt: DateTime.now().toIso8601String(),
      );

      final defaultSvc = AIService(AppSettings());
      final defaultPrompt = defaultSvc.buildAnalysisPrompt(q);
      expect(defaultPrompt, contains('高等教育权威教辅'));
      expect(defaultPrompt, contains('核心解析'));
      expect(defaultPrompt, isNot(contains('顺口溜')));
      defaultSvc.dispose();

      final customAuto = AIService(
        AppSettings(customAnalysisPrompt: '请只用一句顺口溜总结这道题'),
      );
      final p1 = customAuto.buildAnalysisPrompt(q, bankSubject: '生理学');
      expect(p1, contains('请只用一句顺口溜总结这道题'));
      expect(p1, contains('动脉血氧分压正常值？'));
      expect(p1, contains('正确答案：A'));
      customAuto.dispose();

      final customTpl = AIService(
        AppSettings(
            customAnalysisPrompt: '学科={{subject}}｜题干={{title}}｜答案={{answer}}'),
      );
      final p2 = customTpl.buildAnalysisPrompt(q, bankSubject: '生理学');
      expect(p2, '学科=生理学｜题干=动脉血氧分压正常值？｜答案=A');
      customTpl.dispose();
    });

    testWidgets('SettingsScreen AI 分组展示自定义提示词输入框与状态标签', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppState();
      await tester.runAsync(() => appState.init());
      await tester.pumpWidget(
        wrapHost(appState, const SettingsScreen(group: SettingsGroup.ai)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final scroll = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('自定义 AI 解析提示词'),
        300,
        scrollable: scroll,
      );
      expect(find.text('自定义 AI 解析提示词'), findsOneWidget);
      expect(find.text('官方默认'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('6. 我的笔记页面 + 精简后的我的页/开始页（窄/宽屏零溢出）', () {
    for (final size in [const Size(411, 891), const Size(1280, 800)]) {
      testWidgets('NotesHubScreen ${size.width.toInt()}×${size.height.toInt()} 零溢出',
          (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late AppState appState;
        await tester.runAsync(() async {
          final db = DatabaseService.instance;
          final now = DateTime.now().toIso8601String();
          final b = await db.insertBank(
            QuestionBank(name: '病理真题', subject: '病理学', createdAt: now),
          );
          await db.insertQuestions([
            Question(
              bankId: b,
              title: '炎症核心变化是什么？',
              options: const ['变质', '渗出'],
              correctAnswer: 'B',
              createdAt: now,
            ),
          ]);
          final q = (await db.getQuestionsByBank(b)).first;
          appState = AppState();
          await appState.init();
          await appState.saveQuestionNoteWithMeta(
            q.id!,
            '**渗出** 是 ==最具特征性== 的改变 <span style="color:#E53935">必考</span>',
            stars: 4,
          );
        });

        await tester.pumpWidget(wrapHost(appState, const NotesHubScreen()));
        await settleUntil(tester, find.text('病理学 (1)'), what: '学科芯片');
        expect(find.text('重要度优先'), findsOneWidget);
        expect(find.byTooltip('合并学科'), findsOneWidget);
        expect(find.byTooltip('导出 Obsidian'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('ProfileTab 精简入口且含「我的笔记」', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrapHost(_ProfileNoDbAppState(), const ProfileTab()));
      await tester.pump();

      expect(find.text('我的笔记'), findsOneWidget);
      expect(find.text('备份与恢复'), findsOneWidget);
      expect(find.text('关于'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('showQuestionNoteDrawer 完整展开原题、防剧透与一键插入原题', (tester) async {
      tester.view.physicalSize = const Size(411, 891);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final q = Question(
        id: 7,
        bankId: 1,
        title: '下列哪项符合正常正态分布？',
        options: const ['均数等于中位数', '呈严重偏态'],
        correctAnswer: 'A',
        analysis: '正态分布呈左右对称钟形曲线。',
        material: '统计学基础材料段落',
        chapter: '第二章 概率统计',
        knowledgePoint: '正态分布',
        questionType: 'single_choice',
        createdAt: '2026-12-22T00:00:00Z',
      );
      String? savedText;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeService().themeData,
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showQuestionNoteDrawer(
                  context: ctx,
                  question: q,
                  initialNote: '',
                  bankName: '医统精讲',
                  revealAnswerByDefault: false,
                  onSave: (note, _) async => savedText = note,
                ),
                child: const Text('打开笔记'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开笔记'));
      await tester.pumpAndSettle();

      // 展开完整原题卡片：看到材料、选项与防剧透按钮
      await tester.tap(find.text('展开原题'));
      await tester.pumpAndSettle();
      expect(find.textContaining('统计学基础材料段落'), findsOneWidget);
      expect(find.textContaining('A. 均数等于中位数'), findsOneWidget);
      expect(find.text('点击查看参考答案与解析（防剧透）'), findsOneWidget);

      // 揭开答案与解析
      await tester.tap(find.text('点击查看参考答案与解析（防剧透）'));
      await tester.pump();
      expect(find.textContaining('正态分布呈左右对称钟形曲线'), findsOneWidget);

      // 一键插入原题并保存
      await tester.tap(find.text('插入原题'));
      await tester.pump();
      await tester.tap(find.text('保存笔记'));
      await tester.pumpAndSettle();

      expect(savedText, contains('统计学基础材料段落'));
      expect(savedText, contains('下列哪项符合正常正态分布？'));
      expect(savedText, contains('**A.** 均数等于中位数'));
      expect(savedText, contains('**参考答案：** A'));
      expect(savedText, contains('正态分布呈左右对称钟形曲线'));
      expect(tester.takeException(), isNull);
    });

    test('MarkdownNoteView 渲染行内 LaTeX 公式不泄露反斜杠', () {
      const base = TextStyle(fontSize: 14, color: Colors.black);
      final spans = MarkdownNoteView.parseInlineSpans(
        r'均值 $\mu \pm \sigma$ 是关键',
        base,
        isDark: false,
      );
      final joined = spans.whereType<TextSpan>().map((s) => s.text ?? '').join();
      expect(joined, contains('μ ± σ'));
      expect(joined, isNot(contains(r'\sigma')));
    });

    testWidgets('NotesHubScreen 归档题显示「原题已归档」并隐藏「重做」', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final b = await db.insertBank(
          QuestionBank(name: '归档演示库', subject: '药理学', createdAt: now),
        );
        await db.insertQuestions([
          Question(
            bankId: b,
            title: '阿托品典型作用是？',
            options: const ['扩瞳', '缩瞳'],
            correctAnswer: 'A',
            analysis: '阻断M胆碱受体。',
            questionType: 'single_choice',
            createdAt: now,
          ),
        ]);
        final q = (await db.getQuestionsByBank(b)).first;
        appState = AppState();
        await appState.init();
        await appState.saveQuestionNoteWithMeta(q.id!, '必背 M 受体阻断剂', stars: 5);
        await db.deleteQuestion(q.id!);
      });

      await tester.pumpWidget(wrapHost(appState, const NotesHubScreen()));
      await settleUntil(tester, find.text('原题已归档'), what: '归档标签');
      expect(find.text('重做'), findsNothing);
      await tester.tap(find.text('阿托品典型作用是？'));
      await tester.pump();
      expect(find.textContaining('阻断M胆碱受体'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
