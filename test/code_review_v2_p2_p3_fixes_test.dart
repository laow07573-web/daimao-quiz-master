import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/doc_parser_service.dart';
import 'package:flashcard_app/services/obsidian_export_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/sync/sync_pair_payload.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';
import 'package:flashcard_app/services/template_import_service.dart';
import 'package:flashcard_app/utils/answer_normalizer.dart';
import 'package:flashcard_app/utils/image_safety.dart';
import 'package:flashcard_app/utils/math_answer_matcher.dart';
import 'package:flashcard_app/utils/math_symbol_normalizer.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/utils/text_direction_helper.dart';
import 'package:flashcard_app/widgets/annotation_canvas.dart';
import 'package:flashcard_app/widgets/annotation_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _buildAnimatedGif({required int frames}) {
  final anim = img.Image(width: 2, height: 2);
  img.fill(anim, color: img.ColorRgb8(255, 0, 0));
  for (var i = 1; i < frames; i++) {
    final f = img.Image(width: 2, height: 2);
    img.fill(f, color: img.ColorRgb8(i % 255, 0, 0));
    anim.addFrame(f);
  }
  return Uint8List.fromList(img.encodeGif(anim));
}

Uint8List _buildDocxXml(String documentXml) {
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
  add('word/document.xml', documentXml);
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

Uint8List _buildXlsxWithPhoneticSharedString() {
  const contentTypes =
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
      '<Default Extension="xml" ContentType="application/xml"/>'
      '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
      '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
      '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>'
      '</Types>';
  const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
      '</Relationships>';
  const workbook = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
      '<sheets><sheet name="题目" sheetId="1" r:id="rId1"/></sheets></workbook>';
  const wbRels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
      '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>'
      '</Relationships>';
  const sharedStrings =
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      '<si><t>题干</t></si>'
      '<si><t>答案</t></si>'
      '<si><r><t>心脏</t></r><rPh sb="0" eb="2"><t>シンゾウ</t></rPh></si>'
      '<si><t>对</t></si>'
      '</sst>';
  const sheet1 = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
      '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>'
      '<row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2" t="s"><v>3</v></c></row>'
      '</sheetData></worksheet>';

  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('[Content_Types].xml', contentTypes);
  add('_rels/.rels', rels);
  add('xl/workbook.xml', workbook);
  add('xl/_rels/workbook.xml.rels', wbRels);
  add('xl/sharedStrings.xml', sharedStrings);
  add('xl/worksheets/sheet1.xml', sheet1);
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.close();
    tempDir = Directory.systemTemp.createTempSync('maojuan_p2_p3_');
    DatabaseService.overrideDbPath = '${tempDir.path}/test.db';
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    if (tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('Batch A · 安全 / 数据库 / LAN 同步 / Obsidian', () {
    test('ImageSafety 拒绝超过 maxFrames 的多帧动图，接受正常单/少帧图片', () {
      final ok = _buildAnimatedGif(frames: 2);
      expect(ImageSafety.inspect(ok), isNotNull);

      final tooMany = _buildAnimatedGif(frames: ImageSafety.maxFrames + 2);
      expect(ImageSafety.inspect(tooMany), isNull);
    });

    test('DatabaseService.rejudgeAnswerRecord 递增同日 answered_at 以便同步传播', () async {
      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '改判同步库',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final qIds = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: 'Q1',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: DateTime.now().toIso8601String(),
        ),
      ]);
      final origAt = DateTime(2026, 12, 25, 10, 0, 0);
      final recId = await db.insertAnswerRecord(AnswerRecord(
        questionId: qIds.single,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: origAt.toIso8601String(),
      ));
      await db.rejudgeAnswerRecord(recId, true, skipFsrs: true);
      final raw = await db.database;
      final rows =
          await raw.query('answer_records', where: 'id = ?', whereArgs: [recId]);
      final updatedAt = DateTime.parse(rows.single['answered_at'] as String);
      expect(rows.single['is_correct'], 1);
      expect(updatedAt.isAfter(origAt), isTrue);
      expect(updatedAt.day, origAt.day);
    });

    test('SyncAuthGate nonce 过期窗覆盖 180s (signatureTtl + clockSkew)', () {
      final t0 = DateTime(2026, 12, 25, 12, 0, 0);
      final gate = SyncAuthGate();
      expect(gate.acceptNonce('n-replay', now: t0), isTrue);
      // 150s 后仍在 180s 窗口内，应被识别为重放
      expect(
        gate.acceptNonce('n-replay', now: t0.add(const Duration(seconds: 150))),
        isFalse,
      );
      // 181s 后过期，可重新接受
      expect(
        gate.acceptNonce('n-replay', now: t0.add(const Duration(seconds: 181))),
        isTrue,
      );
    });

    test('SyncPairPayload 限制 extraIps <= 6，SyncBeacon 拒绝 port > 65535', () {
      final ips = [for (var i = 1; i <= 15; i++) '192.168.1.$i'].join(',');
      final payload = SyncPairPayload.decode(
        'maojuan-sync:1?code=ABCDEFGH&ip=192.168.1.100&ips=$ips&port=51630',
      );
      expect(payload, isNotNull);
      expect(payload!.extraIps.length, 6);

      final badBeacon = SyncBeacon.decode(jsonEncode({
        'app': SyncBeacon.appTag,
        'port': 70000,
        'device_name': 'x',
        SyncBeacon.tokenField: 'tok-1',
      }));
      expect(badBeacon, isNull);
    });

    test('ObsidianExportService.sanitizeFileName 截断后清理尾点并转义 Windows 保留名', () {
      expect(
        ObsidianExportService.sanitizeFileName('abc...   def', maxLength: 6),
        'abc',
      );
      expect(ObsidianExportService.sanitizeFileName('CON'), '_CON');
      expect(ObsidianExportService.sanitizeFileName('nul.txt'), '_nul.txt');
      expect(ObsidianExportService.sanitizeFileName('LPT1'), '_LPT1');
    });

    test('validateBackupFile 正则拦截含多空格的 VIRTUAL TABLE', () async {
      final f = '${tempDir.path}/vt.db';
      final raw = await databaseFactory.openDatabase(f);
      await raw.execute(
          'CREATE   VIRTUAL   TABLE  evil_ft USING fts5(content)');
      await raw.close();
      final err = await DatabaseService.instance.validateBackupFile(f);
      expect(err, isNotNull);
      expect(err, contains('虚拟表'));
    });
  });

  group('Batch B · AI / PDF / DOCX / Template / 离线判分', () {
    test('detectChapterPerChunk 首行探测跨 \\n\\n 拼接仍能准确匹配章节', () {
      const rawText = '第一章 总论\n1. 短题\n第二章 进阶\n2. 另一道题';
      final chunks = ['1. 短题\n\n附注', '第二章 进阶\n\n2. 另一道题'];
      final detected = AIService.detectChapterPerChunk(rawText, chunks);
      expect(detected[0], '第一章 总论');
      expect(detected[1], '第二章 进阶');
    });

    test('cleanParsedOption 保留 E. coli 且剥离 A.肽聚糖（按 expectedIndex）', () {
      expect(
        AIService.cleanParsedOption('A.肽聚糖', expectedIndex: 0),
        '肽聚糖',
      );
      expect(
        AIService.cleanParsedOption('E. coli', expectedIndex: 0),
        'E. coli',
      );
      expect(AIService.cleanParsedOption('E. coli'), 'E. coli');
    });

    test('getEstimatedRemainingQuestions 单位正确且不依赖累计 token', () {
      final ai = AIService(AppSettings());
      expect(ai.getEstimatedRemainingQuestions(), -1);
    });

    test('proofreadQuestions 标记缺失选项的选择题并兼容围栏 JSON', () async {
      final mockClient = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': '```json\n{"issues":[{"index":1,"issue":"缺少选项","suggestion":"补全选项"}]}\n```',
                }
              }
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final ai = AIService(
        AppSettings(apiKey: 'sk-test', model: 'gpt-4o-mini'),
        client: mockClient,
      );
      final issues = await ai.proofreadQuestions([
        Question(
          bankId: 1,
          title: '这是一道缺失选项的单选题',
          options: const [],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: DateTime.now().toIso8601String(),
        ),
      ]);
      expect(issues, hasLength(1));
      expect(issues.single['issue'], '缺少选项');
    });

    test('AIService 安全处理 choices: [] 空数组响应不抛 RangeError', () async {
      final mockClient = MockClient((req) async {
        return http.Response(
          jsonEncode({'choices': []}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final ai = AIService(
        AppSettings(apiKey: 'sk-test', model: 'gpt-4o-mini'),
        client: mockClient,
      );
      final res = await ai.generateKpAdvice('知识点：免疫学 错 5 题');
      expect(res, contains('失败'));
    });

    test('DocParserService 提取 default namespace XML、OMML <m:t> 与 <w:br/>', () async {
      const xml = '<?xml version="1.0" encoding="UTF-8"?>'
          '<document xmlns="http://schemas.openxmlformats.org/wordprocessingml/2006/main" '
          'xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">'
          '<body><p><r><t>1. 求 </t></r><m:oMath><m:r><m:t>x+1</m:t></m:r></m:oMath>'
          '<r><br/><t>答案：x+1</t></r></p></body></document>';
      final f = File('${tempDir.path}/omml.docx')
        ..writeAsBytesSync(_buildDocxXml(xml));
      final text = await DocParserService.extractRawText(f.path);
      expect(text, contains('x+1'));
      expect(text, contains('答案：x+1'));
    });

    test('TemplateImportService.parseOcclusionSpec 拦截 NaN/Infinity 并限制越界；XLSX 忽略 <rPh>', () async {
      expect(
        TemplateImportService.parseOcclusionSpec('NaN,0.1,0.2,0.2:坏'),
        isNull,
      );
      expect(
        TemplateImportService.parseOcclusionSpec('Infinity,0.1,0.2,0.2:坏'),
        isNull,
      );
      final clamped =
          TemplateImportService.parseOcclusionSpec('0.995,0.995,0.5,0.5:边角');
      expect(clamped, isNotNull);
      final decoded = jsonDecode(clamped!) as List;
      final box = decoded.single as Map;
      expect((box['x'] as num) + (box['w'] as num), lessThanOrEqualTo(1.00001));
      expect((box['y'] as num) + (box['h'] as num), lessThanOrEqualTo(1.00001));

      final xlsx = File('${tempDir.path}/rph.xlsx')
        ..writeAsBytesSync(_buildXlsxWithPhoneticSharedString());
      final res = await TemplateImportService.parseFile(xlsx.path);
      expect(res.questions, hasLength(1));
      expect(res.questions.single.title, '心脏');
    });

    test('MathAnswerMatcher 支持无括号 \\sin x 与嵌套上下限 \\int_0^{\\frac{\\pi}{2}}', () {
      expect(MathAnswerMatcher.isEquivalent(r'\sin x', 'sin(x)'), isTrue);
      expect(
        MathAnswerMatcher.isEquivalent(r'\int_0^{\frac{\pi}{2}} \sin x dx', '1'),
        isTrue,
      );
    });

    test('MathSymbolNormalizer 还原 Symbol 数字 0-9 且保留 0xF0F1 尖括号', () {
      final raw = String.fromCharCodes([
        0xF031,
        0xF032,
        0xF033,
        0xF0F1,
      ]);
      final normalized = MathSymbolNormalizer.normalize(raw);
      expect(normalized, contains('123'));
      expect(normalized, contains('⟩'));
    });

    test('SubjectiveGrader 过滤 LaTeX 结构命令并识别加粗 **SCORE:...**', () {
      final kws = SubjectiveGrader.extractKeywords(
        r'\begin{vmatrix} \lambda - 2 & -1 \end{vmatrix} 特征值',
      );
      expect(kws, isNot(contains('begin')));
      expect(kws, isNot(contains('vmatrix')));
      expect(kws, isNot(contains('end')));
      expect(kws, contains('特征值'));

      final header =
          SubjectiveGrader.parseAiGradeHeader('**SCORE: 8/10 | PASS**\n答对要点');
      expect(header, isNotNull);
      expect(header!.score, 8);
      expect(header.passed, isTrue);
    });
  });

  group('Batch C & D · RTL BOM 与 QuizService 归一化', () {
    test('TextDirectionHelper 不再把 U+FEFF BOM 误判为 RTL', () {
      expect(detectTextDirection('\uFEFF42'), TextDirection.ltr);
      expect(containsRtlText('\uFEFFhello'), isFalse);
      expect(detectTextDirection('ستقلع الرحلة 21:00'), TextDirection.rtl);
    });

    test('QuizService.normalizeTrueFalse 与多题库循序渐进进度隔离', () async {
      expect(QuizService.normalizeTrueFalse('正确'), '对');
      expect(QuizService.normalizeTrueFalse('错误'), '错');
      expect(QuizService.normalizeTrueFalse('T'), '对');
      expect(QuizService.normalizeTrueFalse('F'), '错');

      final db = DatabaseService.instance;
      final b1 = await db.insertBank(QuestionBank(
        name: '库1',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final b2 = await db.insertBank(QuestionBank(
        name: '库2',
        createdAt: DateTime.now().toIso8601String(),
      ));
      await db.setSetting(
        'sequential_progress',
        jsonEncode({
          'banks': {
            '$b1': {'ordinal': 5, 'at': DateTime.now().toIso8601String()},
            '$b2': {'ordinal': 9, 'at': DateTime.now().toIso8601String()},
          }
        }),
      );
      final appState = AppState();
      await appState.init();
      expect(await appState.getSequentialResumePoint(b1), 5);
      expect(await appState.getSequentialResumePoint(b2), 9);

      // 暂停会话写入等待测试（不抛异常、会话持久化）
      final sId = await db.insertSession(QuizSession(
        bankIds: '$b1',
        mode: 'single',
        totalQuestions: 1,
        startTime: DateTime.now().toIso8601String(),
      ));
      expect(sId, greaterThan(0));
    });
  });

  group('2nd-Pass Audit Regression Fixes', () {
    test('MathAnswerMatcher 拒绝 2x^2 / 2e^x / 2\\cdot x / 2e^2 等伪单位假阳性', () {
      expect(MathAnswerMatcher.isEquivalent('2', '2x^2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('2', '2e^x'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('2', r'2\cdot x'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('2', '2e^2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('9.8', '9.8 m/s^2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('10', '10 lx'), isTrue);
    });

    test('DocParserService 拆分第二行 C./D. 合并选项且不误拆 A. E. coli B. S. aureus', () async {
      const xml = '<?xml version="1.0" encoding="UTF-8"?>'
          '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
          '<w:body>'
          '<w:p><w:r><w:t>1. 常见致病菌是</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>A. E. coli  B. S. aureus</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>C. 丙  D. 丁</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>答案：D</w:t></w:r></w:p>'
          '</w:body></w:document>';
      final f = File('${tempDir.path}/merged_opts.docx')
        ..writeAsBytesSync(_buildDocxXml(xml));
      final qs = await DocParserService.parseFileInIsolate(f.path, 1);
      expect(qs, hasLength(1));
      expect(qs.single.options, ['E. coli', 'S. aureus', '丙', '丁']);
    });

    test('AIService 章节定位、无区间配伍块不污染 header、组间可切半及保留 E. coli', () {
      const raw = '第一章 呼吸\n'
          '【题型】单选题\n'
          '1. 肺泡表面活性物质由何细胞分泌？\n'
          '答案：A\n'
          '第二章 循环\n'
          '【题型】单选题\n'
          '2. 窦房结位于何处？\n'
          '答案：B\n';
      final chunks = [
        '【题型】单选题\n1. 肺泡表面活性物质由何细胞分泌？\n答案：A',
        '【题型】单选题\n2. 窦房结位于何处？\n答案：B',
      ];
      final chapters = AIService.detectChapterPerChunk(raw, chunks);
      expect(chapters, ['第一章 呼吸', '第二章 循环']);

      const unRanged = '1. 第一题\nA. 甲\n答案：A\n'
          '共用选项：\nA. 选项甲\nB. 选项乙\n'
          '2. 第二题\n答案：A\n'
          '第二章 新章节\n'
          '3. 第三题\nA. 丙\n答案：A\n';
      final splitBlocks =
          AIService.splitTextIntoQuestionChunks(unRanged, maxChars: 50);
      expect(splitBlocks.length, greaterThanOrEqualTo(2));
      expect(splitBlocks.first, isNot(contains('第二章 新章节')));
      expect(
        splitBlocks.any((b) => b.contains('第二章 新章节') && b.contains('3. 第三题')),
        isTrue,
      );

      const twoGroups = '[1~2题共用选项]\nA. 甲\nB. 乙\n1. 小题一\n2. 小题二\n'
          '[3~4题共用选项]\nA. 丙\nB. 丁\n3. 小题三\n4. 小题四\n';
      final halved = AIService.splitChunkInHalf(twoGroups);
      expect(halved, isNotNull);
      expect(halved!.$1, contains('2. 小题二'));
      expect(halved.$2, startsWith('[3~4题共用选项]'));

      expect(AIService.cleanParsedOption('E. coli', expectedIndex: 4), 'E. coli');
    });

    test('SyncDiscovery 拒绝外部 100.64/10、169.254/16、198.18/15 与公网 IP', () {
      final discovery = SyncDiscovery();
      final beaconBytes = Uint8List.fromList(utf8.encode(
        SyncBeacon(token: SyncBeacon.newToken(), deviceName: '测试', port: 51630)
            .encode(),
      ));
      for (final ip in ['100.64.1.2', '169.254.1.2', '198.18.0.99', '8.8.8.8']) {
        discovery.handleDatagram(beaconBytes, InternetAddress(ip));
      }
      expect(discovery.peers, isEmpty);
    });

    test('SyncPairPayload.decode 校验 ips 中第 7 项及之后的非法/公网地址', () {
      const uri = 'maojuan://pair?code=TESTCODE123456&ip=192.168.1.2'
          '&ips=192.168.1.3,192.168.1.4,192.168.1.5,192.168.1.6,192.168.1.7,192.168.1.8,8.8.8.8';
      expect(SyncPairPayload.decode(uri), isNull);
    });

    test('QuizService.submitAnswer 保留 source=simulation', () async {
      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '模拟隔离测试',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final qIds = await db.insertQuestions([
        Question(
          bankId: bankId,
          questionType: 'single_choice',
          title: '测试题',
          options: ['甲', '乙'],
          correctAnswer: 'A',
          createdAt: DateTime.now().toIso8601String(),
        ),
      ]);
      final q = Question(
        id: qIds.single,
        bankId: bankId,
        questionType: 'single_choice',
        title: '测试题',
        options: ['甲', '乙'],
        correctAnswer: 'A',
        createdAt: DateTime.now().toIso8601String(),
      );
      final sId = await db.insertSession(QuizSession(
        bankIds: '$bankId',
        mode: 'single',
        totalQuestions: 1,
        startTime: DateTime.now().toIso8601String(),
        source: 'simulation',
      ));
      final svc = QuizService();
      svc.loadQuiz(
        questions: [q],
        session: QuizSession(
          id: sId,
          bankIds: '$bankId',
          mode: 'single',
          totalQuestions: 1,
          startTime: DateTime.now().toIso8601String(),
          source: 'simulation',
        ),
      );
      await svc.submitAnswer('A');
      expect(svc.currentSession?.source, 'simulation');
    });

    test('AnnotationController editVersion 仅随用户真实编辑递增', () {
      final ctrl = AnnotationController();
      expect(ctrl.editVersion, 0);
      ctrl.loadFrom(const []);
      expect(ctrl.editVersion, 0);
      ctrl.clearAll();
      expect(ctrl.editVersion, 0);
      ctrl.clearAll(userAction: true);
      expect(ctrl.editVersion, 1);
      ctrl.beginStroke(const Offset(0.1, 0.1), 0.5);
      ctrl.extendStroke(const Offset(0.2, 0.2), 0.5);
      ctrl.endStroke();
      expect(ctrl.editVersion, 2);
      // moveSelected 也必须递增 editVersion 以触发持久批注保存
      ctrl.tool = AnnoTool.select;
      ctrl.selectedIndex = 0;
      ctrl.moveSelected(const Offset(10, 10), const Size(100, 100));
      expect(ctrl.editVersion, 3);
      ctrl.dispose();
    });
  });

  group('3rd-Pass Audit Polish Regression Fixes', () {
    test('QuizService 在 adjustSessionCounts / pauseSession / endSession 均保留 source=simulation', () async {
      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '模拟会话生命周期',
        createdAt: DateTime.now().toIso8601String(),
      ));
      final qIds = await db.insertQuestions([
        Question(
          bankId: bankId,
          questionType: 'single_choice',
          title: '测试题',
          options: ['甲', '乙'],
          correctAnswer: 'A',
          createdAt: DateTime.now().toIso8601String(),
        ),
      ]);
      final q = Question(
        id: qIds.single,
        bankId: bankId,
        questionType: 'single_choice',
        title: '测试题',
        options: ['甲', '乙'],
        correctAnswer: 'A',
        createdAt: DateTime.now().toIso8601String(),
      );
      final sId = await db.insertSession(QuizSession(
        bankIds: '$bankId',
        mode: 'single',
        totalQuestions: 1,
        startTime: DateTime.now().toIso8601String(),
        source: 'simulation',
      ));
      final svc = QuizService();
      svc.loadQuiz(
        questions: [q],
        session: QuizSession(
          id: sId,
          bankIds: '$bankId',
          mode: 'single',
          totalQuestions: 1,
          startTime: DateTime.now().toIso8601String(),
          source: 'simulation',
        ),
      );
      await svc.submitAnswer('A');
      expect(svc.currentSession?.source, 'simulation');
      svc.adjustSessionCounts(toCorrect: false);
      expect(svc.currentSession?.source, 'simulation');
      await svc.pauseSession();
      expect(svc.currentSession?.source, 'simulation');
      final ended = await svc.endSession();
      expect(ended.source, 'simulation');
      final rows = await (await db.database).query(
        'quiz_sessions',
        where: 'id = ?',
        whereArgs: [sId],
      );
      expect(rows.single['source'], 'simulation');
    });

    test('AIService 与 BankFileService 正常剥离英文选项前缀且保留 E. coli', () async {
      expect(AIService.cleanParsedOption('A. apple', expectedIndex: 0), 'apple');
      expect(AIService.cleanParsedOption('B. decrease', expectedIndex: 1), 'decrease');
      expect(AIService.cleanParsedOption('C. mitosis', expectedIndex: 2), 'mitosis');
      expect(
        AIService.cleanParsedOption('D. none of the above', expectedIndex: 3),
        'none of the above',
      );
      expect(AIService.cleanParsedOption('E. coli', expectedIndex: 4), 'E. coli');
      expect(AIService.cleanParsedOption('E. coli'), 'E. coli');

      final f1 = File('${tempDir.path}/eng_opts.json')
        ..writeAsStringSync(jsonEncode({
          'format': BankFileService.formatMarker,
          'bank_name': '英文选项测试',
          'questions': [
            {
              'title': 'Pick one',
              'type': 'single_choice',
              'options': [
                'A. apple',
                'B. decrease',
                'C. mitosis',
                'D. none of the above',
              ],
              'correct_answer': 'A',
            },
            {
              'title': '常见菌',
              'type': 'single_choice',
              'options': ['链球菌', '葡萄球菌', '克雷伯菌', '铜绿假单胞菌', 'E. coli'],
              'correct_answer': 'E',
            },
          ],
        }));
      final parsed = await BankFileService.parseJsonFile(f1.path);
      expect(parsed.$2, isNull);
      final qs = parsed.$1.values.expand((e) => e).toList();
      expect(qs, hasLength(2));
      expect(qs[0].options, ['apple', 'decrease', 'mitosis', 'none of the above']);
      expect(qs[1].options.last, 'E. coli');
    });

    test('MathAnswerMatcher 拒绝小数非整数指数伪单位', () {
      expect(MathAnswerMatcher.isEquivalent('2', '2 m^2.5'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('1', '1 s^0.5'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('9.8', '9.8 m/s^2'), isTrue);
    });

    test('DatabaseService 并发 get database 与 resetDatabase 不发生 5 秒死锁', () async {
      await DatabaseService.instance.close();
      final sw = Stopwatch()..start();
      final f1 = DatabaseService.instance.database;
      final f2 = DatabaseService.instance.resetDatabase();
      await Future.wait([f1, f2]).timeout(const Duration(seconds: 3));
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });
  });

  group('Remaining P3 Polish Regression Fixes', () {
    test('DocParserService 跳过嵌套 <w:p> 与 mc:AlternateContent/mc:Fallback 防重复输出', () async {
      const xml = '<?xml version="1.0" encoding="UTF-8"?>'
          '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" '
          'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">'
          '<w:body>'
          '<w:p><w:r><w:t>外层</w:t></w:r>'
          '<w:txbxContent><w:p><w:r><w:t>文本框内容</w:t></w:r></w:p></w:txbxContent>'
          '</w:p>'
          '<mc:AlternateContent>'
          '<mc:Choice Requires="wps"><w:p><w:r><w:t>唯一版本</w:t></w:r></w:p></mc:Choice>'
          '<mc:Fallback><w:p><w:r><w:t>唯一版本</w:t></w:r></w:p></mc:Fallback>'
          '</mc:AlternateContent>'
          '</w:body></w:document>';
      final f = File('${tempDir.path}/nested_p.docx')
        ..writeAsBytesSync(_buildDocxXml(xml));
      final text = await DocParserService.extractRawText(f.path);
      expect('文本框内容'.allMatches(text).length, 1);
      expect('唯一版本'.allMatches(text).length, 1);
    });

    test('answer_normalizer 不再把 Head:/Age:/Add:/Bad. 误判为多选', () {
      expect(extractChoiceLetters('Head: injury'), isNull);
      expect(extractChoiceLetters('Age: 20'), isNull);
      expect(extractChoiceLetters('Add: 5ml'), isNull);
      expect(extractChoiceLetters('Bad. reason'), isNull);
      expect(extractChoiceLetters('add: 5ml'), isNull);
      expect(normalizeChoiceAnswer('Head'), 'Head');
      expect(extractChoiceLetters('AC. 因为'), 'A,C');
      expect(normalizeChoiceAnswer('ba'), 'A,B');
    });

    test('AIService.detectChapterPerChunk 跳过纯标签与短选项行避免误命中上一章', () {
      const raw = '第一章\n'
          '【题型】单选题\n'
          'A. 是\n'
          '题目一：呼吸中枢位于何处？\n'
          '答案：A\n'
          '第二章\n'
          '【题型】单选题\n'
          'A. 是\n'
          '题目二：心肌细胞自律性最高者为？\n'
          '答案：A\n';
      final chunks = [
        '【题型】单选题\nA. 是\n题目一：呼吸中枢位于何处？\n答案：A',
        '【题型】单选题\nA. 是\n题目二：心肌细胞自律性最高者为？\n答案：A',
      ];
      expect(AIService.detectChapterPerChunk(raw, chunks), ['第一章', '第二章']);
    });

    testWidgets('AnnotationController.liveStroke 零拷贝不可变视图，且中途切橡皮擦不误删',
        (tester) async {
      final ctrl = AnnotationController();
      ctrl.beginStroke(const Offset(0.1, 0.1), 0.5);
      ctrl.extendStroke(const Offset(0.5, 0.5), 0.5);
      final live = ctrl.liveStroke;
      expect(live, isNotNull);
      expect(() => live!.pts.add(0.9), throwsUnsupportedError);
      ctrl.endStroke();
      expect(ctrl.strokes, hasLength(1));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 300,
              child: AnnotationCanvas(controller: ctrl, interactive: true),
            ),
          ),
        ),
      );
      final gesture = await tester.startGesture(const Offset(50, 50));
      await gesture.moveBy(const Offset(20, 20));
      // 落笔书写中途切换为橡皮擦，并沿已有笔迹拖动同一指针
      ctrl.setTool(AnnoTool.eraser);
      await gesture.moveTo(const Offset(90, 90));
      await gesture.up();
      await tester.pump();
      // 原本的 1 条 + 切工具落笔的 1 条 = 2 条，不应被同一指针误擦除
      expect(ctrl.strokes, hasLength(2));
      ctrl.dispose();
    });

    test('SyncRepository 覆盖同名题库时保留同指纹多题笔记并清理已删除旧题孤儿笔记', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(
        name: '冲突测试',
        createdAt: now,
      ));
      final qIds = await db.insertQuestions([
        Question(
          bankId: bankId,
          questionType: 'single_choice',
          title: '重复题',
          options: ['甲', '乙'],
          correctAnswer: 'A',
          createdAt: now,
        ),
        Question(
          bankId: bankId,
          questionType: 'single_choice',
          title: '重复题',
          options: ['甲', '乙'],
          correctAnswer: 'A',
          createdAt: now,
        ),
        Question(
          bankId: bankId,
          questionType: 'single_choice',
          title: '即将删除的旧题',
          options: ['甲', '乙'],
          correctAnswer: 'A',
          createdAt: now,
        ),
      ]);
      await db.setSetting('q_note_${qIds[0]}', '笔记一');
      await db.setSetting('q_note_${qIds[1]}', '笔记二');
      await db.setSetting('q_note_${qIds[2]}', '孤儿笔记');

      final repo = SyncRepository();
      final bankRow = (await (await db.database).query(
        'question_banks',
        where: 'id = ?',
        whereArgs: [bankId],
      ))
          .single;
      final conflict = SyncBankConflict(
        localBankId: bankId,
        name: '冲突测试',
        peerBankUid: 'remote-bank-uid-1',
        localCount: 3,
        peerCount: 1,
        additionCount: 0,
        peerDeviceName: '测试对端',
        peerBank: {
          'uid': 'remote-bank-uid-1',
          'name': '冲突测试',
          'created_at': now,
        },
        peerQuestions: [
          {
            'uid': 'remote-q-uid-1',
            'bank_uid': 'remote-bank-uid-1',
            'question_type': 'single_choice',
            'title': '重复题',
            'options': jsonEncode(['甲', '乙']),
            'correct_answer': 'A',
            'created_at': now,
          },
        ],
        peerImages: const [],
      );
      expect(bankRow['id'], bankId);
      await repo.resolveBankConflictDetailed(conflict, overwrite: true);

      final allSettings = await (await db.database).query(
        'settings',
        where: "key LIKE 'q_note_%'",
      );
      final noteMap = {
        for (final r in allSettings) r['key'] as String: r['value'] as String,
      };
      // 已删除旧题的孤儿笔记应被清理
      expect(noteMap.containsKey('q_note_${qIds[2]}'), isFalse);
      // 两道同指纹旧题合并到新题后，两条不同笔记内容都必须保留
      expect(noteMap.values.any((v) => v.contains('笔记一') && v.contains('笔记二')),
          isTrue);
    });
  });
}
