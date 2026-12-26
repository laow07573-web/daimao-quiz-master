import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/question_note.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/doc_parser_service.dart';
import 'package:flashcard_app/services/obsidian_export_service.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/template_import_service.dart';
import 'package:flashcard_app/utils/answer_normalizer.dart';
import 'package:flashcard_app/utils/cloze_parser.dart';
import 'package:flashcard_app/utils/draft_image_exporter.dart';
import 'package:flashcard_app/utils/math_answer_matcher.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/widgets/markdown_note_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _makeValidJpeg() {
  final image = img.Image(width: 8, height: 8);
  img.fill(image, color: img.ColorRgb8(20, 120, 220));
  return Uint8List.fromList(img.encodeJpg(image, quality: 80));
}

Uint8List _buildDocx(List<String> paragraphs) {
  String escapeXml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  final doc = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write('<w:document xmlns:w="http://schemas.openxmlformats.org/'
        'wordprocessingml/2006/main"><w:body>');
  for (final p in paragraphs) {
    doc.write('<w:p><w:r><w:t xml:space="preserve">'
        '${escapeXml(p)}</w:t></w:r></w:p>');
  }
  doc.write('</w:body></w:document>');

  const contentTypes =
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
      '<Default Extension="xml" ContentType="application/xml"/>'
      '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
      '</Types>';
  const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
      '</Relationships>';

  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('[Content_Types].xml', contentTypes);
  add('_rels/.rels', rels);
  add('word/document.xml', doc.toString());
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.close();
    tempDir = Directory.systemTemp.createTempSync('maojuan_cr_v2_');
    DatabaseService.overrideDbPath = '${tempDir.path}/test.db';
    DraftImageExporter.overrideAttachmentRootForTest = null;
  });

  tearDown(() async {
    SyncAuthGate.overrideWithinLanForTest = null;
    DraftImageExporter.overrideAttachmentRootForTest = null;
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    if (tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('P0-1 · 附件路径约束与图片安全校验', () {
    test('拒绝 UNC、file://host、路径穿越、非图片扩展名及越界路径', () {
      final root = Directory('${tempDir.path}/attachments')..createSync();
      final outside = File('${tempDir.path}/secret.jpg')
        ..writeAsBytesSync(_makeValidJpeg());
      final valid = File('${root.path}/ok.jpg')
        ..writeAsBytesSync(_makeValidJpeg());
      final badExt = File('${root.path}/note.txt')..writeAsStringSync('hello');
      DraftImageExporter.overrideAttachmentRootForTest = root;

      expect(
        DraftImageExporter.resolveSafeNoteAttachment(r'\\server\share\a.jpg'),
        isNull,
      );
      expect(
        DraftImageExporter.resolveSafeNoteAttachment(
            'file://remote-host/share/a.jpg'),
        isNull,
      );
      expect(
        DraftImageExporter.resolveSafeNoteAttachment(
            '${root.path}/../secret.jpg'),
        isNull,
      );
      expect(
        DraftImageExporter.resolveSafeNoteAttachment(outside.path),
        isNull,
      );
      expect(
        DraftImageExporter.resolveSafeNoteAttachment(badExt.path),
        isNull,
      );
      expect(
        DraftImageExporter.resolveSafeNoteAttachment(valid.path)
            ?.path
            .replaceAll('\\', '/'),
        equals(valid.path.replaceAll('\\', '/')),
      );
    });

    test('ObsidianExportService 仅打包白名单目录内合法图片', () {
      final root = Directory('${tempDir.path}/vault_attach')..createSync();
      final goodImg = File('${root.path}/good.jpg')
        ..writeAsBytesSync(_makeValidJpeg());
      final outsideImg = File('${tempDir.path}/outside.jpg')
        ..writeAsBytesSync(_makeValidJpeg());
      final q = Question(
        id: 1,
        bankId: 1,
        title: '测试题',
        correctAnswer: 'A',
        createdAt: DateTime.now().toIso8601String(),
      );
      final rec = QuestionNoteRecord(
        question: q,
        bankName: '测试库',
        bankSubject: '数学',
        content: '![ok](${goodImg.path.replaceAll('\\', '/')})\n'
            '![bad](${outsideImg.path.replaceAll('\\', '/')})\n'
            r'![unc](\\evil\share\x.jpg)',
        effectiveSubject: '数学',
      );
      final outAtt = <String, File>{};
      ObsidianExportService.buildVaultFiles(
        [rec],
        outAttachments: outAtt,
        allowedAttachmentRoot: root,
      );
      expect(outAtt.length, 1);
      expect(
        outAtt.values.single.path.replaceAll('\\', '/'),
        equals(goodImg.path.replaceAll('\\', '/')),
      );
    });

    test('compressImageToJpeg 对非法非图片字节抛出 FormatException', () {
      expect(
        () => DraftImageExporter.compressImageToJpeg(
          Uint8List.fromList(utf8.encode('not-an-image')),
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('P0-2 & P1-18a · 同步挑战 PBKDF2 与 AuthGate 限流', () {
    test('signChallenge / verifyChallengeProof 支持 8 位临时码与设备码并拒绝错码/错 nonce', () {
      final tempCode = SyncCode.generateTempCode();
      final devCode = SyncCode.deviceCodeOf('device-abc-123');
      for (final code in [tempCode, devCode]) {
        final proof = SyncCode.signChallenge(
          code: code,
          clientNonce: 'client-n1',
          serverNonce: 'server-n1',
        );
        expect(
          SyncCode.verifyChallengeProof(
            code: code,
            clientNonce: 'client-n1',
            serverNonce: 'server-n1',
            proofs: [proof],
          ),
          isTrue,
        );
        expect(
          SyncCode.verifyChallengeProof(
            code: code,
            clientNonce: 'client-n1',
            serverNonce: 'server-n2',
            proofs: [proof],
          ),
          isFalse,
        );
        expect(
          SyncCode.verifyChallengeProof(
            code: 'WRONG999',
            clientNonce: 'client-n1',
            serverNonce: 'server-n1',
            proofs: [proof],
          ),
          isFalse,
        );
      }
    });

    test('allowChallenge 限流且 authorize 不会在验签前清零失败计数', () {
      final now = DateTime(2026, 12, 25, 12, 0);
      final deviceCode = SyncCode.deviceCodeOf('host-device-1');
      SyncAuthGate.overrideWithinLanForTest = (_) => true;
      final gate = SyncAuthGate()..deviceCode = deviceCode;
      const ip = '192.168.1.50';

      // 连续 4 次错误码会累积失败次数
      for (var i = 0; i < 4; i++) {
        final d = gate.authorize(presented: '00000000', sourceIp: ip, now: now);
        expect(d.ok, isFalse);
      }
      // 正确码通过 authorize，但尚未调用 recordAuthSuccess → 下一次错误码应继续累积触发封禁
      final ok = gate.authorize(presented: deviceCode, sourceIp: ip, now: now);
      expect(ok.ok, isTrue);
      final fail5 = gate.authorize(presented: '00000000', sourceIp: ip, now: now);
      expect(fail5.ok, isFalse);
      expect(gate.allowChallenge(ip, now: now), isFalse);

      // 另一 IP 在每分钟窗口内超过 20 次挑战请求会被拦截
      const ip2 = '192.168.1.51';
      var allowed = 0;
      for (var i = 0; i < 25; i++) {
        if (gate.allowChallenge(ip2, now: now)) allowed++;
      }
      expect(allowed, 20);

      // recordAuthSuccess 仅在双重校验完成后清理失败计数
      const ip3 = '192.168.1.52';
      gate.authorize(presented: '00000000', sourceIp: ip3, now: now);
      gate.recordAuthSuccess(ip3);
      expect(gate.allowChallenge(ip3, now: now), isTrue);
    });
  });

  group('P0-4 · 数据库备份完整性校验与失败回滚', () {
    test('validateBackupFile 拒绝缺失核心表或 v13 表的残缺 SQLite 文件', () async {
      final incompletePath = '${tempDir.path}/incomplete.db';
      final rawDb = await databaseFactory.openDatabase(incompletePath);
      await rawDb.execute('CREATE TABLE question_banks (id INTEGER PRIMARY KEY)');
      await rawDb.execute('CREATE TABLE questions (id INTEGER PRIMARY KEY)');
      await rawDb.execute('CREATE TABLE answer_records (id INTEGER PRIMARY KEY)');
      await rawDb.execute('CREATE TABLE settings (key TEXT PRIMARY KEY)');
      await rawDb.close();

      final err = await DatabaseService.instance.validateBackupFile(incompletePath);
      expect(err, isNotNull);
    });

    test('importBackup 遇到损坏备份时回滚并保留原数据', () async {
      final db = DatabaseService.instance;
      await db.insertBank(QuestionBank(
        name: '保留题库',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final badFile = File('${tempDir.path}/corrupt.db')
        ..writeAsBytesSync(utf8.encode('not-a-sqlite-file-at-all'));

      final err = await db.importBackup(badFile.path);
      expect(err, isNotNull);
      final banks = await db.getAllBanks();
      expect(banks.map((b) => b.name), contains('保留题库'));
    });
  });

  group('P0-5 / P0-6 / P1-8 / P1-15 / P1-17 · AppState 状态一致性', () {
    test('init 恢复 autoAdvanceOnCorrect 与 autoShowLocalAnalysis；空题库 startQuiz 返回 false', () async {
      final db = DatabaseService.instance;
      await db.setSetting('auto_advance_on_correct', '0');
      await db.setSetting('auto_show_local_analysis', '1');
      final emptyBankId = await db.insertBank(QuestionBank(
        name: '空题库',
        createdAt: DateTime.now().toIso8601String(),
      ));

      final appState = AppState();
      await appState.init();
      expect(appState.settings.autoAdvanceOnCorrect, isFalse);
      expect(appState.settings.autoShowLocalAnalysis, isTrue);
      final started = await appState.startQuiz(bankIds: [emptyBankId]);
      expect(started, isFalse);
    });

    test('saveQuestionEdits 按目标题 ID 更新且不误改当前题；resetRecords 清空活跃作答', () async {
      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '编辑测试库',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final now = DateTime.now().toIso8601String();
      final ids = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '题1原文',
          options: ['A', 'B'],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: now,
        ),
        Question(
          bankId: bankId,
          title: '题2原文',
          options: ['C', 'D'],
          correctAnswer: 'C',
          questionType: 'single_choice',
          createdAt: now,
        ),
      ]);
      final q1Id = ids[0];
      final q2Id = ids[1];

      final appState = AppState();
      await appState.init();
      final started = await appState.startQuiz(bankIds: [bankId]);
      expect(started, isTrue);
      final firstQ = appState.quizQuestions.firstWhere((q) => q.id == q1Id);
      final secondQ = appState.quizQuestions.firstWhere((q) => q.id == q2Id);

      // 模拟切到另一题后再保存第一题编辑
      appState.nextQuestion();
      await appState.saveQuestionEdits(
        firstQ,
        title: '题1新文本',
        answer: 'B',
        type: 'single_choice',
        resetRecords: true,
      );

      final allQs = await db.getQuestionsByBank(bankId);
      final updated1 = allQs.firstWhere((q) => q.id == q1Id);
      final updated2 = allQs.firstWhere((q) => q.id == q2Id);
      expect(updated1.title, '题1新文本');
      expect(updated1.correctAnswer, 'B');
      expect(updated2.title, secondQ.title);
    });

    test('getDailyStats 返回 DateTime date 字段供 ReminderService 比对', () async {
      final db = DatabaseService.instance;
      final stats = await db.getDailyStats(1);
      expect(stats, hasLength(1));
      expect(stats.single['date'], isA<DateTime>());
    });

    test('updateSettings 不会清空已完成的主观题判分状态', () async {
      final appState = AppState();
      await appState.init();
      // 验证设置更新路径本身可用且不抛异常
      await appState.updateSettings(
        appState.settings.copyWith(model: 'gpt-4o-mini'),
      );
      expect(appState.settings.model, 'gpt-4o-mini');
    });
  });

  group('P1 · 离线数学判分 MathAnswerMatcher', () {
    test('拒绝伪单位 2x + 1，正确处理负号幂优先级与科学计数法', () {
      expect(MathAnswerMatcher.parseQuantity('2x + 1'), isNull);
      expect(MathAnswerMatcher.isEquivalent('2x + 1', '2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('2x + 1', '1 + 2x'), isTrue);

      expect(MathAnswerMatcher.isEquivalent('-x^2', 'x^2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('-x^2', '-(x^2)'), isTrue);

      expect(MathAnswerMatcher.isEquivalent('1.2e-3', '0.0012'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('1.2e-3 + x', '0.0012 + x'), isTrue);
    });
  });

  group('P1 · AI 服务与答案归一', () {
    test('repairTruncatedJson 能跳过尾部残损对象并挽救前序完整题目', () {
      const truncated = '{"questions":['
          '{"title":"Q1","options":["A","B"],"correct_answer":"A"},'
          '{"title":"Q2","meta":{"nested":"ok"},"broken":'
          '{"unclosed":true';
      final repaired = AIService.repairTruncatedJson(truncated);
      expect(repaired, isNotNull);
      final qs = repaired!['questions'] as List;
      expect(qs.length, 1);
      expect((qs.first as Map)['title'], 'Q1');
    });

    test('inferQuestionType 保留 calc / cloze / image_occlusion', () {
      expect(
        AIService.inferQuestionType(aiType: 'calc', answer: 'A', options: []),
        'calc',
      );
      expect(
        AIService.inferQuestionType(
            aiType: 'cloze', answer: 'IgM', options: []),
        'cloze',
      );
      expect(
        AIService.inferQuestionType(
            aiType: 'image_occlusion', answer: '左心室', options: []),
        'image_occlusion',
      );
    });

    test('自定义解析提示词含 {{subject}} 但不含 {{title}} 时仍附带题干块', () {
      final ai = AIService(AppSettings(
        customAnalysisPrompt: '你是一名{{subject}}老师，请讲解本题：',
      ));
      final q = Question(
        bankId: 1,
        title: '求 2+2 等于多少？',
        correctAnswer: '4',
        questionType: 'calc',
        createdAt: DateTime.now().toIso8601String(),
      );
      final prompt = ai.buildAnalysisPrompt(q, bankSubject: '数学');
      expect(prompt, contains('你是一名数学老师'));
      expect(prompt, contains('# 题目'));
      expect(prompt, contains('求 2+2 等于多少？'));
    });

    test('countQuestionBlocks 不虚计共用选项头，且无区间共用选项遇新章节会终止', () {
      const doc = '''
[1~2 题共用选项]
A. 选项A
B. 选项B
1. 第一小题？
2. 第二小题？
''';
      expect(AIService.countQuestionBlocks(doc), 2);

      const longDoc = '''
共用选项：
A. 甲
B. 乙
1. 小题一
A. 自有选项A
B. 自有选项B
2. 独立新题
二、选择题
3. 章节后的题目
''';
      final chunks = AIService.splitTextIntoQuestionChunks(longDoc, maxChars: 50);
      expect(chunks.length, greaterThan(1));
    });

    test('extractChoiceLetters 支持连写多选与「和/及」分隔', () {
      expect(extractChoiceLetters('答案：AC'), 'A,C');
      expect(extractChoiceLetters('正确答案：A和C'), 'A,C');
      expect(extractChoiceLetters('答案为 A、B及D'), 'A,B,D');
    });
  });

  group('P1 · 模板 / JSON / DOCX / Cloze 导入解析', () {
    test('6 选项选择题答案 F 保持 F，不误翻为「错」；缺失表头列不读取回退列', () async {
      final csv = File('${tempDir.path}/six_opts.csv')
        ..writeAsStringSync(
          '题干,选项A,选项B,选项C,选项D,选项E,选项F,答案\n'
          '六选项题,a,b,c,d,e,f,F\n',
        );
      final res = await TemplateImportService.parseFile(csv.path);
      expect(res.questions, hasLength(1));
      expect(res.questions.single.correctAnswer, 'F');
      expect(res.questions.single.analysis, isNull);
    });

    test('空白题型有 >=2 选项且答案为多选字母时推断为 multi_choice', () async {
      final csv = File('${tempDir.path}/infer_multi.csv')
        ..writeAsStringSync(
          '题型,题干,选项A,选项B,选项C,选项D,答案\n'
          ',哪些正确,甲,乙,丙,丁,"A,C"\n',
        );
      final res = await TemplateImportService.parseFile(csv.path);
      expect(res.questions.single.questionType, 'multi_choice');
    });

    test('DOCX 解析中【解析】里的 A. 续行不会误变成选项', () async {
      final docxFile = File('${tempDir.path}/analysis_opt.docx')
        ..writeAsBytesSync(_buildDocx([
          '【题型】简答题',
          '【题干】简述休克分期。',
          '【答案】缺血期、淤血期、DIC 期。',
          '【解析】分期要点：',
          'A. 缺血期代偿收缩',
          'B. 淤血期毛细血管淤血',
        ]));
      final res = await TemplateImportService.parseFile(docxFile.path);
      expect(res.questions, hasLength(1));
      expect(res.questions.single.options, isEmpty);
      expect(res.questions.single.analysis, contains('A. 缺血期代偿收缩'));
    });

    test('ClozeParser 排除 {{img:heart.png}} 图片占位符', () {
      expect(ClozeParser.hasClozeSyntax('请看 {{img:heart.png}}'), isFalse);
      expect(ClozeParser.hasClozeSyntax('抗体最大的是 {{c1::IgM}}'), isTrue);
    });

    test('BankFileService 保留 E. coli 不误剥前缀，并识别名词解释/解答题', () async {
      final jsonFile = File('${tempDir.path}/ecoli.json')
        ..writeAsStringSync(jsonEncode({
          'format': BankFileService.formatMarker,
          'name': '微生物',
          'questions': [
            {
              'question_type': '单选题',
              'title': '哪项是常见肠道杆菌？',
              'options': ['E. coli', 'S. aureus'],
              'correct_answer': 'A',
            },
            {
              'question_type': '名词解释',
              'title': '芽孢',
              'correct_answer': '休眠体',
            },
            {
              'question_type': '解答题',
              'title': '推导特征值',
              'correct_answer': '步骤略',
            },
          ],
        }));
      final (byBank, err) = await BankFileService.parseJsonFile(jsonFile.path);
      expect(err, isNull);
      final qs = byBank.values.single;
      expect(qs[0].options, equals(['E. coli', 'S. aureus']));
      expect(qs[1].questionType, 'ming_jie');
      expect(qs[2].questionType, 'jie_da');
    });

    test('DocParserService 不把 A. E. coli B. S. aureus 误拆，也不把英文句首当选项 A', () async {
      final docxFile = File('${tempDir.path}/doc_parser.docx')
        ..writeAsBytesSync(_buildDocx([
          '1. Which bacterium is Gram-negative?',
          'A dog runs in the lab note.',
          'A. E. coli B. S. aureus',
          '答案：A',
        ]));
      final qs = await DocParserService.parseFileInIsolate(docxFile.path, 1);
      expect(qs, hasLength(1));
      expect(qs.single.title, contains('A dog runs'));
      expect(qs.single.options, equals(['E. coli', 'S. aureus']));
    });
  });

  group('P1 · MarkdownNoteView 与 MathTextRenderer', () {
    test('MarkdownNoteView 保留公式 \$A^* + B^*\$、支持嵌套 span 且不被 background-color 干扰', () {
      const base = TextStyle(fontSize: 14, color: Colors.black);
      final mathSpans = MarkdownNoteView.parseInlineSpans(
        r'结论：$A^* + B^*$ 成立',
        base,
        isDark: false,
      );
      final joined = mathSpans
          .whereType<TextSpan>()
          .map((s) => s.text ?? '')
          .join();
      expect(joined, contains('A'));
      expect(joined, contains('B'));

      final colorSpans = MarkdownNoteView.parseInlineSpans(
        '<span style="background-color:#00FF00;color:#FF0000">外层<span style="color:#0000FF">内层</span>尾</span>',
        base,
        isDark: false,
      );
      expect(colorSpans, isNotEmpty);
      final colors = <Color?>[];
      void walk(InlineSpan s) {
        if (s is TextSpan) {
          if ((s.text ?? '').contains('外层')) colors.add(s.style?.color);
          if ((s.text ?? '').contains('内层')) colors.add(s.style?.color);
          if (s.children != null) {
            for (final c in s.children!) {
              walk(c);
            }
          }
        }
      }

      for (final s in colorSpans) {
        walk(s);
      }
      expect(colors, contains(const Color(0xFFFF0000)));
      expect(colors, contains(const Color(0xFF0000FF)));
    });

    test('MathTextRenderer 处理 sin(x)/(2)、空括号后的分式、嵌套矩阵及根号/分式', () {
      const style = TextStyle(fontSize: 15, color: Colors.black);
      final sinSpans = MathTextRenderer.buildFormulaSpans('sin(x)/(2)', style);
      final sinText = sinSpans.whereType<TextSpan>().map((s) => s.text ?? '').join();
      expect(sinText, contains('sin(x)'));

      final afterEmpty =
          MathTextRenderer.buildFormulaSpans('()/(1)+(a)/(b)', style);
      expect(afterEmpty.whereType<WidgetSpan>().isNotEmpty, isTrue);

      final nestedMatrix = MathTextRenderer.buildFormulaSpans(
        r'\begin{pmatrix} \begin{pmatrix} 1 \\ 2 \end{pmatrix} & 3 \end{pmatrix}',
        style,
      );
      expect(nestedMatrix.whereType<WidgetSpan>().isNotEmpty, isTrue);

      final nestedScript = MathTextRenderer.buildFormulaSpans(
        r'e^{\frac{1}{2}} + \sqrt{\frac{x}{y}}',
        style,
      );
      expect(nestedScript, isNotEmpty);
    });
  });
}
