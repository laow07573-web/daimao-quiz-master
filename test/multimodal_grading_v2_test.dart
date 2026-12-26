import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/question_note.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/guide_service.dart';
import 'package:flashcard_app/services/obsidian_export_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/draft_image_exporter.dart';
import 'package:flashcard_app/widgets/markdown_note_view.dart';
import 'package:flashcard_app/widgets/quiz/question_note_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _host(Widget child, {AppState? appState, ThemeService? themeService}) {
  final ts = themeService ?? ThemeService();
  final app = appState ?? AppState();
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<ThemeService>.value(value: ts),
    ],
    child: MaterialApp(theme: ts.themeData, home: child),
  );
}

Future<void> _settleFrames(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)));
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _teardownTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await _settleFrames(tester);
  await tester.pump(const Duration(seconds: 12));
  await _settleFrames(tester);
  await tester.runAsync(() => DatabaseService.instance.close());
}

void main() {
  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({GuideService.keyGuideSeenV3: true});
    GuideService.instance.resetCacheForTest();
    await DatabaseService.instance.close();
    tempDir = Directory.systemTemp.createTempSync('maojuan_mm_v2_');
    DatabaseService.overrideDbPath = '${tempDir.path}/test.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('1. 设置模型：独立视觉模型与多模态判分时机', () {
    test('toMap / fromMap 往返与密钥加密、effectiveVision 回退正确', () {
      final base = AppSettings(
        apiKey: 'sk-main',
        apiEndpoint: 'https://api.deepseek.com/v1',
        model: 'deepseek-chat',
        multimodalGradeTiming: MultimodalGradeTiming.onSummary,
        useIndependentVisionModel: true,
        visionApiEndpoint: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
        visionApiKey: 'sk-vision-secret',
        visionModel: 'qwen-vl-plus',
      );
      final map = base.toMap();
      expect(map['vision_api_key'], isNot(contains('sk-vision-secret')));

      final restored = AppSettings.fromMap(map);
      expect(restored.multimodalGradeTiming, MultimodalGradeTiming.onSummary);
      expect(restored.useIndependentVisionModel, isTrue);
      expect(restored.visionApiEndpoint, base.visionApiEndpoint);
      expect(restored.visionApiKey, 'sk-vision-secret');
      expect(restored.visionModel, 'qwen-vl-plus');
      expect(restored.isVisionConfigured, isTrue);

      final fallback = AppSettings(
        apiKey: 'sk-main',
        apiEndpoint: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        useIndependentVisionModel: true,
      );
      expect(fallback.effectiveVisionEndpoint, 'https://api.openai.com/v1');
      expect(fallback.effectiveVisionApiKey, 'sk-main');
      expect(fallback.effectiveVisionModel, 'gpt-4o-mini');
      expect(fallback.isVisionConfigured, isTrue);
    });
  });

  group('2. 官方权威教辅解析提示词与双通道多模态判分引擎', () {
    test('官方默认解析提示词按题型切换且不含模板化顺口溜', () {
      final svc = AIService(AppSettings());
      final calcQ = Question(
        bankId: 1,
        title: r'求矩阵 $A$ 的特征值。',
        correctAnswer: r'\lambda_1 = 1, \lambda_2 = 3',
        questionType: 'calc',
        material: '已知 A 为 2 阶实对称矩阵。',
        createdAt: DateTime.now().toIso8601String(),
      );
      final calcPrompt = svc.buildAnalysisPrompt(calcQ, bankSubject: '线性代数');
      expect(calcPrompt, contains('解题思路'));
      expect(calcPrompt, contains('推导过程'));
      expect(calcPrompt, contains('已知 A 为 2 阶实对称矩阵'));
      expect(calcPrompt, isNot(contains('题眼破题法')));
      expect(calcPrompt, isNot(contains('顺口溜')));

      final choiceQ = Question(
        bankId: 1,
        title: '革兰阳性菌染色呈？',
        options: const ['红色', '紫色'],
        correctAnswer: 'B',
        questionType: 'single_choice',
        createdAt: DateTime.now().toIso8601String(),
      );
      final choicePrompt = svc.buildAnalysisPrompt(choiceQ, bankSubject: '微生物学');
      expect(choicePrompt, contains('核心解析'));
      expect(choicePrompt, contains('选项辨析'));
      expect(choicePrompt, isNot(contains('题眼破题法')));
      svc.dispose();
    });

    test('独立视觉模型双阶段：视觉模型纯转写 → 主模型纯文本判分', () async {
      final calls = <Map<String, dynamic>>[];
      final client = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        calls.add({
          'url': req.url.toString(),
          'model': body['model'],
          'body': body,
        });
        if (calls.length == 1) {
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': r'特征值 \lambda_1=1, \lambda_2=3，Q=\frac{1}{\sqrt{2}}\begin{pmatrix}1&1\\-1&1\end{pmatrix}',
                  }
                }
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': 'SCORE: 10/10 | PASS\n**答对要点**：特征值与正交矩阵完全正确\n**遗漏/偏差**：无明显偏差\n**参考补充**：==单位正交化==准确',
                }
              }
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final svc = AIService(
        AppSettings(
          apiKey: 'sk-main',
          apiEndpoint: 'https://api.deepseek.com/v1',
          model: 'deepseek-chat',
          useIndependentVisionModel: true,
          visionApiEndpoint: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
          visionApiKey: 'sk-vision',
          visionModel: 'qwen-vl-plus',
        ),
        client: client,
      );

      final stages = <String>[];
      final res = await svc.gradeMultimodalAnswer(
        question: Question(
          id: 1,
          bankId: 1,
          title: '求实对称矩阵特征值与正交矩阵',
          correctAnswer: r'\lambda_1=1, \lambda_2=3',
          questionType: 'calc',
          createdAt: DateTime.now().toIso8601String(),
        ),
        imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
        bankSubject: '线性代数',
        onStage: stages.add,
      );

      expect(calls.length, 2);
      expect(calls[0]['url'], contains('dashscope.aliyuncs.com'));
      expect(calls[0]['model'], 'qwen-vl-plus');
      expect(jsonEncode(calls[0]['body']), contains('image_url'));
      expect(calls[1]['url'], contains('api.deepseek.com'));
      expect(calls[1]['model'], 'deepseek-chat');
      expect(jsonEncode(calls[1]['body']), isNot(contains('image_url')));
      expect(stages, ['视觉模型识图中…', '主模型判分中…']);
      expect(res.usedIndependentVision, isTrue);
      expect(res.isOk, isTrue);
      expect(res.header?.score, 10);
      expect(res.header?.passed, isTrue);
      expect(res.transcription, contains(r'\begin{pmatrix}'));
      svc.dispose();
    });

    test('单通道主模型不支持看图时给出清晰指引', () async {
      final client = MockClient((_) async => http.Response(
            jsonEncode({
              'error': {'message': 'image_url is not supported by this model'}
            }),
            400,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));
      final svc = AIService(
        AppSettings(apiKey: 'sk-main', model: 'deepseek-chat'),
        client: client,
      );
      final res = await svc.gradeMultimodalAnswer(
        question: Question(
          id: 2,
          bankId: 1,
          title: '计算题',
          correctAnswer: '5',
          questionType: 'calc',
          createdAt: DateTime.now().toIso8601String(),
        ),
        imageBytes: Uint8List.fromList([1, 2, 3]),
      );
      expect(res.error, contains('独立视觉模型'));
      svc.dispose();
    });
  });

  group('3. 跳过本题与结算统一判分闭环', () {
    test('跳过本题不写 answer_records / error_book / fsrs_cards，且不拖累正确率',
        () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(name: '跳过测试库', createdAt: now));
      final ids = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '单选1',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: now,
        ),
        Question(
          bankId: bankId,
          title: '复杂计算2',
          correctAnswer: r'\begin{pmatrix} 1 & 0 \\ 0 & 2 \end{pmatrix}',
          questionType: 'calc',
          createdAt: now,
        ),
      ]);

      final appState = AppState();
      await appState.init();
      appState.selectOnlyBank(bankId);
      await appState.startQuiz(orderMode: QuizOrderMode.original);

      await appState.submitAnswer('A');
      appState.nextQuestion();
      appState.markCurrentQuestionSkipped();
      expect(appState.skippedQuestionCount, 1);

      final session = await appState.endSession();
      expect(session.totalQuestions, 1);
      expect(session.correctCount, 1);
      expect(session.wrongCount, 0);
      expect(session.accuracy, 100.0);

      expect(await db.getFSRSCard(ids[1]), isNull);
      expect(await db.isInErrorBook(ids[1]), isFalse);
    });

    test('结算统一判分队列：结束会话后批量判分落库并支持手动改判', () async {
      final imgFile = File('${tempDir.path}/draft.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      final client = MockClient((_) async => http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': 'SCORE: 4/10 | FAIL\n**作答识别**：特征值算成 1 和 -3\n**答对要点**：特征方程列式正确\n**遗漏/偏差**：!!符号出错!!\n**参考补充**：重新检查常数项',
                  }
                }
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(name: '结算队列库', createdAt: now));
      final qids = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '矩阵题',
          correctAnswer: r'\lambda_1=1, \lambda_2=3',
          questionType: 'calc',
          createdAt: now,
        ),
      ]);

      final appState = AppState(aiClient: client);
      await appState.init();
      await appState.updateSettings(AppSettings(
        apiKey: 'sk-test',
        model: 'gpt-4o-mini',
        multimodalGradeTiming: MultimodalGradeTiming.onSummary,
      ));
      appState.selectOnlyBank(bankId);
      await appState.startQuiz(orderMode: QuizOrderMode.original);

      final q = appState.currentQuestion!;
      appState.queueDeferredMultimodalSubmission(
        questionIndex: 0,
        question: q,
        imageBytes: imgFile.readAsBytesSync(),
        imagePath: imgFile.path,
      );
      expect(appState.pendingDeferredMultimodalCount, 1);

      final baseSession = await appState.endSession();
      expect(appState.pendingDeferredMultimodalCount, 1);

      final gradedSession =
          await appState.processDeferredMultimodalGrades(baseSession);
      expect(gradedSession.wrongCount, 1);
      expect(gradedSession.correctCount, 0);
      // error_book 表代表「手动收藏」，自动判分失败只走 FSRS + answer_records
      expect(await db.isInErrorBook(qids.first), isFalse);
      expect(await db.getFSRSCard(qids.first), isNotNull);

      final overridden = await appState.overrideDeferredMultimodalRating(
        gradedSession,
        q,
        4,
        true,
      );
      expect(overridden.correctCount, 1);
      expect(overridden.wrongCount, 0);
      final ctx = appState.multimodalContextFor(qids.first);
      expect(ctx?.committedRating, 4);
      expect(ctx?.committedIsCorrect, isTrue);
    });
  });

  group('4. 复杂 calc 提交路由、笔记图片附件与 Obsidian 导出', () {
    testWidgets('复杂矩阵 calc 题手动打字提交进入主观采分自评，不再刚性判红叉',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late AppState appState;
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        final b = await db.insertBank(QuestionBank(name: '矩阵防误判库', createdAt: now));
        await db.insertQuestions([
          Question(
            bankId: b,
            title: r'求正交矩阵 Q，使 Q^T A Q = \Lambda。',
            correctAnswer:
                r'1. 特征方程 $|\lambda E - A| = 0$，得 $\lambda_1=1, \lambda_2=3$；'
                '\n'
                r'2. $\Lambda = \begin{pmatrix} 1 & 0 \\ 0 & 3 \end{pmatrix}$。',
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
      await _settleFrames(tester);

      await tester.enterText(
        find.byType(TextField),
        r'1. |\lambda E - A| = 0，得 \lambda_1=1, \lambda_2=3；2. \Lambda=\begin{pmatrix}1&0\\0&3\end{pmatrix}',
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('提交验算'));
      await _settleFrames(tester);

      expect(find.text('回答错误'), findsNothing);
      expect(find.text('忘了'), findsOneWidget);
      expect(find.text('秒答'), findsOneWidget);
      expect(find.text('AI 精批'), findsOneWidget);
      await _teardownTree(tester);
    });

    testWidgets('MarkdownNoteView 渲染本地图片与缺失占位；抽屉默认附带作答图',
        (tester) async {
      DraftImageExporter.overrideAttachmentRootForTest = tempDir;
      addTearDown(() => DraftImageExporter.overrideAttachmentRootForTest = null);
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      final imgFile = File('${tempDir.path}/note_ans.png')
        ..writeAsBytesSync(pngBytes);

      await tester.pumpWidget(_host(
        Scaffold(
          body: SingleChildScrollView(
            child: MarkdownNoteView(
              text: '![作答草稿](${imgFile.path.replaceAll('\\', '/')})\n\n![缺失图](${tempDir.path.replaceAll('\\', '/')}/missing.png)',
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);
      expect(find.textContaining('图片已移除：缺失图'), findsOneWidget);

      String savedNote = '';
      final q = Question(
        id: 42,
        bankId: 1,
        title: '测试附作答图题目',
        correctAnswer: '42',
        questionType: 'calc',
        createdAt: DateTime.now().toIso8601String(),
      );
      await tester.pumpWidget(_host(
        Builder(
          builder: (ctx) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showQuestionNoteDrawer(
                context: ctx,
                question: q,
                initialNote: '',
                defaultAnswerImagePath: imgFile.path.replaceAll('\\', '/'),
                defaultUserAnswer: 'x = 42',
                defaultIsCorrect: false,
                onSave: (note, _) async => savedNote = note,
              ),
              child: const Text('打开笔记'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开笔记'));
      await tester.pumpAndSettle();
      expect(find.text('附本作答'), findsOneWidget);
      await tester.tap(find.text('保存笔记'));
      await tester.pumpAndSettle();
      expect(savedNote, contains('### 我的作答（待巩固）'));
      expect(savedNote, contains('![作答草稿]('));
      expect(savedNote, contains('x = 42'));
    });

    test('Obsidian 导出打包本地作答图并重写为 ../../attachments/ 相对路径', () async {
      final validJpg =
          img.encodeJpg(img.Image(width: 4, height: 4), quality: 80);
      final imgFile = File('${tempDir.path}/draft_42.jpg')
        ..writeAsBytesSync(validJpg);
      DraftImageExporter.overrideAttachmentRootForTest = tempDir;
      addTearDown(() => DraftImageExporter.overrideAttachmentRootForTest = null);
      final q = Question(
        id: 42,
        bankId: 1,
        title: '线代特征值',
        correctAnswer: '1, 3',
        questionType: 'calc',
        createdAt: DateTime.now().toIso8601String(),
      );
      final rec = QuestionNoteRecord(
        question: q,
        bankName: '线代库',
        bankSubject: '线性代数',
        content: '### 我的作答\n\n![作答草稿](${imgFile.path.replaceAll('\\', '/')})',
        effectiveSubject: '线性代数',
      );
      final zipPath = await ObsidianExportService.exportAsZip(
        [rec],
        targetDir: tempDir,
        allowedAttachmentRoot: tempDir,
      );
      final archive = ZipDecoder().decodeBytes(File(zipPath).readAsBytesSync());
      final names = archive.files.map((f) => f.name).toList();
      expect(names.any((n) => n.startsWith('猫卷笔记库/attachments/')), isTrue);
      final mdEntry = archive.files.firstWhere((f) => f.name.contains('_Q42.md'));
      final mdText = utf8.decode(mdEntry.content as List<int>);
      expect(mdText, contains('../../attachments/'));
    });

    testWidgets('SettingsScreen 窄屏 360px 展示独立视觉模型与多模态判分时机无溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppState();
      await tester.runAsync(() => appState.init());
      await tester.pumpWidget(
        _host(const SettingsScreen(group: SettingsGroup.ai), appState: appState),
      );
      await _settleFrames(tester);
      expect(find.text('独立视觉模型（多模态识图）'), findsOneWidget);
      await tester.ensureVisible(find.text('使用主模型多模态能力'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('使用主模型多模态能力'));
      await _settleFrames(tester);
      expect(find.text('已启用独立视觉模型'), findsOneWidget);
      await tester.ensureVisible(find.text('测试视觉连接'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('测试视觉连接'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _teardownTree(tester);
    });

    testWidgets('SettingsScreen 分组索引回归：ai / sync / appearance 均包含核心项',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 2200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppState();
      await tester.runAsync(() => appState.init());
      final ts = ThemeService();

      Future<void> pumpGroup(SettingsGroup group) async {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<AppState>.value(value: appState),
              ChangeNotifierProvider<SyncEngine>.value(
                  value: SyncEngine.instance),
              ChangeNotifierProvider<ThemeService>.value(value: ts),
            ],
            child: MaterialApp(
              theme: ts.themeData,
              home: SettingsScreen(key: ValueKey(group), group: group),
            ),
          ),
        );
        await _settleFrames(tester);
      }

      await pumpGroup(SettingsGroup.ai);
      expect(find.text('独立视觉模型（多模态识图）'), findsOneWidget);
      expect(find.text('保存设置'), findsOneWidget);

      await pumpGroup(SettingsGroup.sync);
      expect(find.byKey(const ValueKey('settings-reminder-switch')),
          findsOneWidget);

      await pumpGroup(SettingsGroup.appearance);
      expect(find.text('瑞士精密'), findsOneWidget);
      await _teardownTree(tester);
    });

    test('即时多模态提交后同步上下文，结算页改判幂等不重复建记录/不累加复习次数',
        () async {
      final imgFile = File('${tempDir.path}/instant_draft.jpg')
        ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
      final client = MockClient((_) async => http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': 'SCORE: 8/10 | PASS\n**作答识别**：特征值 1 和 3\n**答对要点**：结果正确\n**遗漏/偏差**：无明显偏差\n**参考补充**：规范书写',
                  }
                }
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(name: '即时多模态幂等库', createdAt: now));
      final qids = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '特征值计算',
          correctAnswer: '1, 3',
          questionType: 'calc',
          createdAt: now,
        ),
      ]);

      final appState = AppState(aiClient: client);
      await appState.init();
      await appState.updateSettings(AppSettings(
        apiKey: 'sk-test',
        model: 'gpt-4o-mini',
        multimodalGradeTiming: MultimodalGradeTiming.instant,
      ));
      appState.selectOnlyBank(bankId);
      await appState.startQuiz(orderMode: QuizOrderMode.original);

      final q = appState.currentQuestion!;
      await appState.runInstantMultimodalGrade(
        question: q,
        imageBytes: imgFile.readAsBytesSync(),
        imagePath: imgFile.path,
      );
      await appState.submitAnswer(
        appState.multimodalContextFor(qids.first)!.displayAnswer,
        isCorrectOverride: true,
        fsrsRatingOverride: 3,
      );

      final afterSubmit = appState.multimodalContextFor(qids.first);
      expect(afterSubmit?.answerRecordId, isNotNull);
      expect(afterSubmit?.committedRating, 3);
      expect(afterSubmit?.committedIsCorrect, isTrue);

      final fsrsBefore = await db.getFSRSCard(qids.first);
      expect(fsrsBefore?.reviewCount, 0);

      final ended = await appState.endSession();
      expect(ended.totalQuestions, 1);
      expect(ended.correctCount, 1);
      expect(ended.wrongCount, 0);

      final overridden = await appState.overrideDeferredMultimodalRating(
        ended,
        q,
        1,
        false,
      );
      expect(overridden.totalQuestions, 1);
      expect(overridden.correctCount, 0);
      expect(overridden.wrongCount, 1);

      final records = await db.getAnswerRecordsBySession(ended.id!);
      expect(records.length, 1);
      expect(records[qids.first]?.isCorrect, isFalse);

      final fsrsAfter = await db.getFSRSCard(qids.first);
      expect(fsrsAfter?.reviewCount, 0);
      expect(fsrsAfter!.stability, lessThan(fsrsBefore!.stability));
      // 改判失败只调整 FSRS 与 answer_records，不污染手动收藏 error_book
      expect(await db.isInErrorBook(qids.first), isFalse);
    });

    testWidgets('QuestionNoteDrawer 预览后直接关闭未改动时不静默建笔记，点保存才落库',
        (tester) async {
      var saveCalls = 0;
      String savedNote = '';
      final q = Question(
        id: 77,
        bankId: 1,
        title: '测试静默退出不误存',
        correctAnswer: '42',
        questionType: 'calc',
        createdAt: DateTime.now().toIso8601String(),
      );

      await tester.pumpWidget(_host(
        Builder(
          builder: (ctx) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showQuestionNoteDrawer(
                context: ctx,
                question: q,
                initialNote: '',
                defaultUserAnswer: 'x = 42',
                defaultIsCorrect: true,
                onSave: (note, _) async {
                  saveCalls++;
                  savedNote = note;
                },
              ),
              child: const Text('打开笔记'),
            ),
          ),
        ),
      ));

      // 打开后未修改直接点遮罩关闭 -> 不应调用 onSave
      await tester.tap(find.text('打开笔记'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(saveCalls, 0);

      // 重新打开并显式点击「保存笔记」-> 应保存预附作答块
      await tester.tap(find.text('打开笔记'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存笔记'));
      await tester.pumpAndSettle();
      expect(saveCalls, 1);
      expect(savedNote, contains('### 我的作答（正确）'));
      expect(savedNote, contains('x = 42'));
    });

    testWidgets('跳过本题仅在复杂计算题显示，单选与简单计算题不显示', (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late int b1;
      late int b2;
      late int b3;
      final appState = AppState();
      await tester.runAsync(() async {
        final db = DatabaseService.instance;
        final now = DateTime.now().toIso8601String();
        b1 = await db.insertBank(
          QuestionBank(name: '跳过本题-单选', createdAt: now),
        );
        await db.insertQuestions([
          Question(
            bankId: b1,
            title: '单选题测试：下列哪项正确？',
            options: const ['甲', '乙', '丙', '丁'],
            correctAnswer: 'A',
            questionType: 'single_choice',
            createdAt: now,
          ),
        ]);
        b2 = await db.insertBank(
          QuestionBank(name: '跳过本题-简单计算', createdAt: now),
        );
        await db.insertQuestions([
          Question(
            bankId: b2,
            title: '简单计算：0.3 mol 溶质溶于 0.4 L 溶液，求浓度。',
            correctAnswer: '0.75 mol/L',
            questionType: 'calc',
            createdAt: now,
          ),
        ]);
        b3 = await db.insertBank(
          QuestionBank(name: '跳过本题-复杂计算', createdAt: now),
        );
        await db.insertQuestions([
          Question(
            bankId: b3,
            title: r'复杂计算：求矩阵 $A = \begin{pmatrix} 2 & 1 \\ 1 & 2 \end{pmatrix}$ 的特征值。',
            correctAnswer:
                '1. 特征方程求解\n'
                r'$\Lambda = \begin{pmatrix} 1 & 0 \\ 0 & 3 \end{pmatrix}$',
            questionType: 'calc',
            createdAt: now,
          ),
        ]);
        await appState.init();
      });

      // 1. 单选题 -> 不显示「跳过本题」
      appState.selectOnlyBank(b1);
      await tester.runAsync(
        () => appState.startQuiz(orderMode: QuizOrderMode.original),
      );
      await tester.pumpWidget(_host(
        const QuizScreen(
          key: ValueKey('skip-single'),
          quizMode: QuizMode.normal,
        ),
        appState: appState,
      ));
      await _settleFrames(tester);
      expect(find.text('跳过本题'), findsNothing);

      // 2. 简单计算题 -> 不显示「跳过本题」
      appState.selectOnlyBank(b2);
      await tester.runAsync(
        () => appState.startQuiz(orderMode: QuizOrderMode.original),
      );
      await tester.pumpWidget(_host(
        const QuizScreen(
          key: ValueKey('skip-simple-calc'),
          quizMode: QuizMode.normal,
        ),
        appState: appState,
      ));
      await _settleFrames(tester);
      expect(find.text('跳过本题'), findsNothing);
      expect(find.text('多模态判分'), findsOneWidget);

      // 3. 复杂矩阵计算题 -> 显示「跳过本题」与「多模态判分」
      appState.selectOnlyBank(b3);
      await tester.runAsync(
        () => appState.startQuiz(orderMode: QuizOrderMode.original),
      );
      await tester.pumpWidget(_host(
        const QuizScreen(
          key: ValueKey('skip-complex-calc'),
          quizMode: QuizMode.normal,
        ),
        appState: appState,
      ));
      await _settleFrames(tester);
      expect(find.text('跳过本题'), findsOneWidget);
      expect(find.text('多模态判分'), findsOneWidget);

      await _teardownTree(tester);
    });
  });
}
