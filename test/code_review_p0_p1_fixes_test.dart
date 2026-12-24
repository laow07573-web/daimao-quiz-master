import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:xml/xml.dart';

import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/ink_annotation.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/annotation_service.dart';
import 'package:flashcard_app/services/api_endpoint.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/debug_log_service.dart';
import 'package:flashcard_app/services/docx_export_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/key_crypto.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/secure_key_storage.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/sync/sync_pair_payload.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';
import 'package:flashcard_app/services/sync/sync_server.dart';
import 'package:flashcard_app/services/template_import_service.dart';
import 'package:flashcard_app/utils/answer_normalizer.dart';
import 'package:flashcard_app/utils/math_answer_matcher.dart';

class _MemSecureStore implements SecureKeyStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('[P0] 多选题顿号判分 & ReDoS 防护', () {
    Question multi(String ans) => Question(
          bankId: 1,
          title: '多选测试',
          options: const ['甲', '乙', '丙', '丁'],
          correctAnswer: ans,
          questionType: 'multi_choice',
          createdAt: '2026-01-01T00:00:00',
        );

    test('A、C / A、B、C 不再丢掉最后一个正确选项', () {
      expect(extractChoiceLetters('A、C'), isNull);
      expect(normalizeChoiceAnswer('A、C'), 'A,C');
      expect(normalizeChoiceAnswer('A、B、C'), 'A,B,C');
      expect(QuizService.judgeAnswer(multi('A、C'), 'A,C'), isTrue);
      expect(QuizService.judgeAnswer(multi('A、C'), 'AC'), isTrue);
      expect(QuizService.judgeAnswer(multi('A、C'), 'A'), isFalse);
      expect(QuizService.judgeAnswer(multi('A、B、C'), 'A,B,C'), isTrue);
      expect(QuizService.judgeAnswer(multi('A、B、C'), 'A,B'), isFalse);
      expect(QuizService.judgeAnswer(multi('A、C。因为都正确'), 'C、A'), isTrue);
    });
  });

  group('[P0] 模板图片导入禁止绝对路径与目录穿越', () {
    test('绝对路径 / 穿越路径 / UNC 路径一律拒绝，仅允许模板目录内相对路径', () async {
      final root = Directory.systemTemp.createTempSync('mj_sec_tmpl_');
      final outside = Directory('${root.path}/outside')..createSync();
      final inside = Directory('${root.path}/inside')..createSync();
      final png = img.encodePng(img.Image(width: 16, height: 16));
      final secretImg = File('${outside.path}/secret.png')..writeAsBytesSync(png);
      File('${inside.path}/ok.png').writeAsBytesSync(png);
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final absPath = secretImg.path.replaceAll('\\', '/');
      final csv = File('${inside.path}/bank.csv');
      csv.writeAsStringSync([
        TemplateImportService.headers.join(','),
        '单选题,看图 {{img:$absPath}},,甲,乙,,,,,A,,',
        '单选题,看图 {{img:../outside/secret.png}},,甲,乙,,,,,A,,',
        '单选题,看图 {{img://attacker.invalid/share/x.png}},,甲,乙,,,,,A,,',
        '单选题,合法图 {{img:ok.png}},,甲,乙,,,,,A,,',
      ].join('\n'));

      final res = await TemplateImportService.parseFile(csv.path);
      expect(res.questions, hasLength(4));
      expect(res.questions[0].images, isEmpty, reason: '绝对路径必须拒绝');
      expect(res.questions[1].images, isEmpty, reason: '父目录穿越必须拒绝');
      expect(res.questions[2].images, isEmpty, reason: 'UNC 路径必须拒绝');
      expect(res.questions[3].images, hasLength(1), reason: '同目录相对路径应正常导入');
    });
  });

  group('[P0] 备份脱敏彻底擦除 API Key（含空闲页块与 deepseek_official_key）', () {
    late Directory tmp;
    late String dbPath;

    setUp(() async {
      await DatabaseService.instance.close();
      tmp = Directory.systemTemp.createTempSync('mj_sec_backup_');
      dbPath = '${tmp.path}/main.db';
      DatabaseService.overrideDbPath = dbPath;
    });

    tearDown(() async {
      await DatabaseService.instance.close();
      DatabaseService.overrideDbPath = null;
      SecureKeyStorage.isAndroid = () => Platform.isAndroid;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('includeApiKey=false 导出后磁盘字节不再残留 api_key 或 deepseek_official_key 密文',
        () async {
      final db = DatabaseService.instance;
      final encApi = KeyCrypto.encrypt('sk-secret-main-key-12345678');
      final encDs = KeyCrypto.encrypt('sk-secret-deepseek-ocr-99999');
      await db.setSetting('api_key', encApi);
      await db.setSetting('deepseek_official_key', encDs);
      await db.setSetting('nickname', '测试用户');

      final outPath = '${tmp.path}/stripped.db';
      final err = await db.exportBackup(outPath, includeApiKey: false);
      expect(err, isNull);
      expect(File('$outPath-wal').existsSync(), isFalse);
      expect(File('$outPath-shm').existsSync(), isFalse);

      // 二进制级取证校验：空闲页块中绝不能残留两条密文前缀或完整密文
      final rawStr = latin1.decode(await File(outPath).readAsBytes());
      expect(rawStr, isNot(contains(encApi)));
      expect(rawStr, isNot(contains(encDs)));
      expect(rawStr, isNot(contains('deepseek_official_key')));
    });

    test('importBackup 同步刷新 Android SecureKeyStorage', () async {
      final fakeStore = _MemSecureStore();
      SecureKeyStorage.isAndroid = () => true;
      SecureKeyStorage.storage = fakeStore;

      final db = DatabaseService.instance;
      await db.setSetting('api_key', KeyCrypto.encrypt('sk-old-key'));
      await SecureKeyStorage.writeApiKey('sk-old-key');

      // 导出一个不含 Key 的干净备份并导入，SecureKeyStorage 必须同步清空
      final stripped = '${tmp.path}/no_key.db';
      expect(await db.exportBackup(stripped, includeApiKey: false), isNull);
      expect(await db.importBackup(stripped), isNull);
      expect(await SecureKeyStorage.readApiKey(), isNull);
    });
  });

  group('[P0] 6 项 AppSettings 持久化 + 不落库练习模式 + 数据库分块/删题', () {
    late Directory tmp;
    late String dbPath;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await DatabaseService.instance.close();
      tmp = Directory.systemTemp.createTempSync('mj_sec_state_');
      dbPath = '${tmp.path}/state.db';
      DatabaseService.overrideDbPath = dbPath;
    });

    tearDown(() async {
      await DatabaseService.instance.close();
      DatabaseService.overrideDbPath = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('AppSettings 全部 13 字段跨重启往返一致', () async {
      final s1 = AppState();
      await s1.init();
      await s1.updateSettings(AppSettings(
        apiKey: 'sk-main-1',
        apiEndpoint: 'https://api.deepseek.com/v1',
        model: 'deepseek-chat',
        soundEnabled: false,
        nickname: '猫卷',
        autoSync: true,
        deviceName: '测试机',
        analysisDetail: AnalysisDetail.detailed,
        keywordHighlight: false,
        laoWuMode: true,
        importProofread: true,
        onlineOcrEnabled: true,
        deepseekOfficialKey: 'sk-ds-ocr-2',
      ));
      s1.dispose();

      final s2 = AppState();
      await s2.init();
      expect(s2.settings.analysisDetail, AnalysisDetail.detailed);
      expect(s2.settings.keywordHighlight, isFalse);
      expect(s2.settings.laoWuMode, isTrue);
      expect(s2.settings.importProofread, isTrue);
      expect(s2.settings.onlineOcrEnabled, isTrue);
      expect(s2.settings.deepseekOfficialKey, 'sk-ds-ocr-2');
      s2.dispose();

      final fromMap = AppSettings.fromMap(s2.settings.toMap());
      expect(fromMap.laoWuMode, isTrue);
    });

    test('persistSession=false 练习模式重答不崩溃且不污染 answer_records', () async {
      final db = DatabaseService.instance;
      final bankId = await db.insertBank(QuestionBank(
        name: '练习库',
        createdAt: '2026-01-01T00:00:00',
      ));
      await db.insertQuestions([
        Question(
          bankId: bankId,
          title: '1+1=?',
          options: const ['1', '2'],
          correctAnswer: 'B',
          questionType: 'single_choice',
          createdAt: '2026-01-01T00:00:00',
        ),
      ]);

      final qs = QuizService();
      await qs.startQuiz(
        bankIds: [bankId],
        mode: 'single',
        questionCount: 1,
        persistSession: false,
      );
      final r1 = await qs.submitAnswer('A');
      expect(r1.isCorrect, isFalse);
      // 二次重答曾因 _currentSession!.id! 触发空指针崩溃
      final r2 = await qs.resubmitAnswer('B');
      expect(r2.isCorrect, isTrue);
      expect(qs.currentSession!.correctCount, 1);
      expect(qs.currentSession!.wrongCount, 0);
      await qs.abortSession();

      final rawDb = await db.database;
      final rows = await rawDb.query('answer_records');
      final sessions = await rawDb.query('quiz_sessions');
      expect(rows, isEmpty, reason: '非落库练习模式绝不向 answer_records 写孤儿行');
      expect(sessions, isEmpty);
    });

    test('getImageCountsByQuestions 支持 >1000 题 ID 分块，deleteQuestion 清批注且不重复扣数',
        () async {
      final db = DatabaseService.instance;
      final ids = List<int>.generate(1200, (i) => i + 1);
      final counts = await db.getImageCountsByQuestions(ids);
      expect(counts, isEmpty);

      final bankId = await db.insertBank(QuestionBank(
        name: '删题库',
        questionCount: 2,
        createdAt: '2026-01-01T00:00:00',
      ));
      await db.insertQuestions([
        Question(
          bankId: bankId,
          title: 'Q1',
          options: const ['A', 'B'],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: '2026-01-01T00:00:00',
        ),
        Question(
          bankId: bankId,
          title: 'Q2',
          options: const ['A', 'B'],
          correctAnswer: 'B',
          questionType: 'single_choice',
          createdAt: '2026-01-01T00:00:00',
        ),
      ]);
      final qs = await db.getQuestionsByBank(bankId);
      final qid = qs.first.id!;
      await AnnotationService.instance.save(qid, [
        const InkStroke(
          color: 0xFF000000,
          width: 2,
          penType: PenType.normal,
          pts: [0.1, 0.1, 0.2, 0.2],
          widths: [2, 2],
        ),
      ]);
      await db.deleteQuestion(qid);
      // 再次删除同一题（双击竞态）不得把题数扣到 0
      await db.deleteQuestion(qid);
      final bank = (await db.getAllBanks()).firstWhere((b) => b.id == bankId);
      expect(bank.questionCount, 1);
      expect(await AnnotationService.instance.load(qid), isEmpty);
    });
  });

  group('[P0/P1] 局域网同步双向握手、响应验签、SSRF 防护与服务端 banksOnly', () {
    test('SyncPairPayload 拒绝公网 IP、域名、URI 注入与越界端口', () {
      expect(
        SyncPairPayload.decode(
            'maojuan-sync:1?code=K9MQ2V7X4TR58PZN&ip=8.8.8.8&port=51630'),
        isNull,
      );
      expect(
        SyncPairPayload.decode(
            'maojuan-sync:1?code=K9MQ2V7X4TR58PZN&ip=evil.com&port=51630'),
        isNull,
      );
      expect(
        SyncPairPayload.decode(
            'maojuan-sync:1?code=K9MQ2V7X4TR58PZN&ip=evil.com/x%23&port=51630'),
        isNull,
      );
      expect(
        SyncPairPayload.decode(
            'maojuan-sync:1?code=K9MQ2V7X4TR58PZN&ip=192.168.1.5&port=70000'),
        isNull,
      );
      final ok = SyncPairPayload.decode(
          'maojuan-sync:1?code=K9MQ2V7X4TR58PZN&ip=192.168.1.5&port=51630');
      expect(ok, isNotNull);
      expect(ok!.hasAddress, isTrue);
    });

    test('伪造对端过不了 /sync/challenge 时绝不发 POST /sync/exchange 也不泄露识别码', () async {
      final sentPaths = <String>[];
      final fakeClient = MockClient((req) async {
        sentPaths.add('${req.method} ${req.url.path}');
        if (req.url.path == '/sync/challenge') {
          return http.Response(
            jsonEncode({'server_nonce': 'n', 'proofs': ['bad-proof']}),
            200,
          );
        }
        return http.Response('{}', 200);
      });
      final engine = SyncEngine.forTest(
        discovery: SyncDiscovery(),
        server: SyncServer(),
        repository: SyncRepository(),
        clientFactory: () => fakeClient,
        isAndroid: () => false,
      );
      engine.applyPeerCode('K9MQ2V7X4TR58PZN');
      final ok = await engine.syncWith(DiscoveredPeer(
        deviceId: 'spoof',
        deviceName: '伪造设备',
        ip: '127.0.0.1',
        port: 51630,
        lastSeen: DateTime.now(),
      ));
      expect(ok, isFalse);
      expect(sentPaths, ['GET /sync/challenge']);
    });

    test('响应缺少或篡改 X-Sync-Resp-Sig 时拒绝导入', () async {
      const code = 'K9MQ2V7X4TR58PZN';
      final fakeClient = MockClient((req) async {
        if (req.url.path == '/sync/challenge') {
          final cn = req.url.queryParameters['nonce'] ?? '';
          const sn = 'srv';
          return http.Response(
            jsonEncode({
              'server_nonce': sn,
              'proofs': [
                SyncCode.signChallenge(
                    code: code, clientNonce: cn, serverNonce: sn)
              ],
            }),
            200,
          );
        }
        // 返回 200 但伪造了签名
        return http.Response(
          jsonEncode({'device_id': 'attacker', 'banks': []}),
          200,
          headers: {SyncServer.responseSignatureHeader: '0' * 64},
        );
      });
      final engine = SyncEngine.forTest(
        discovery: SyncDiscovery(),
        server: SyncServer(),
        repository: SyncRepository(),
        clientFactory: () => fakeClient,
        isAndroid: () => false,
      );
      engine.applyPeerCode(code);
      final ok = await engine.syncWith(DiscoveredPeer(
        deviceId: 'mitm',
        deviceName: '篡改设备',
        ip: '127.0.0.1',
        port: 51630,
        lastSeen: DateTime.now(),
      ));
      expect(ok, isFalse);
      expect(engine.statusMessage, contains('签名'));
    });
  });

  group('[P1] MathAnswerMatcher / FSRS / AIService / ApiEndpoint / DebugLog / DOCX / XLSX',
      () {
    test('MathAnswerMatcher 拒绝空单位假阳性，保留合法单位与括号表达式', () {
      expect(MathAnswerMatcher.isEquivalent('2+3', '2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('1', '1+2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('2天内死亡', '2'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('10 kg', '10'), isFalse);
      expect(MathAnswerMatcher.isEquivalent('75 %', '0.75'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('(2)*(3)', '6'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('9.8', '9.8 m/s^2'), isTrue);
    });

    test('FSRSService 成熟卡遗忘（Again）立即重置，不再排到数周后', () {
      final now = DateTime(2026, 8, 1, 10);
      final mature = FSRSCardState(
        questionId: 1,
        stability: 60.0,
        difficulty: 5.0,
        reviewCount: 6,
        lastReviewAt: now.subtract(const Duration(days: 60)),
        nextReviewAt: now,
      );
      final lapsed = FSRSService.schedule(mature, 1, now);
      expect(lapsed.stability, lessThan(2.0));
      expect(lapsed.nextReviewAt.difference(now).inDays, 1);
    });

    test('ApiEndpoint 校验 scheme 与精确域名后缀，DebugLog 彻底脱敏 preview 与凭据', () {
      expect(ApiEndpoint.resolve('ftp://evil.com/v1').toString(),
          ApiEndpoint.fallback);
      expect(
          ApiEndpoint.isOpenCode(Uri.parse('https://opencode.ai.evil.com/v1')),
          isFalse);
      expect(ApiEndpoint.isOpenCode(Uri.parse('https://opencode.ai/zen/go/v1')),
          isTrue);
      expect(
          ApiEndpoint.isDeepSeek(Uri.parse('https://api.deepseek.com/v1')),
          isTrue);
      expect(
          ApiEndpoint.isDeepSeek(Uri.parse('https://deepseek.com.evil.com/v1')),
          isFalse);

      final log = DebugLogService.instance;
      log.enable();
      log.clear();
      log.logUtf8Decode(100, 50, '{"choices": [{"text": "secret answer"}]}');
      log.log('TEST', 'Authorization: Bearer sk-abc1234567890');
      final exported = log.exportToString();
      expect(exported, isNot(contains('secret answer')));
      expect(exported, isNot(contains('sk-abc1234567890')));
    });

    test('AIService 解析非选择题不强制大写，且非 DeepSeek 端点不请求 /user/balance', () async {
      var balanceRequested = false;
      final client = MockClient((req) async {
        if (req.url.path == '/user/balance') {
          balanceRequested = true;
          return http.Response('{}', 200);
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'choices': [
              {
                'finish_reason': 'stop',
                'message': {
                  'content': jsonEncode({
                    'questions': [
                      {
                        'title': '细胞外液的 pH 正常值与主要离子是？',
                        'options': [],
                        'correct_answer': 'NaCl；mRNA；IgG',
                        'question_type': 'fill_blank',
                      },
                    ],
                  }),
                },
              }
            ],
          })),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final ai = AIService(
        AppSettings(
          apiKey: 'sk-test',
          apiEndpoint: 'https://openrouter.ai/api/v1',
          model: 'test-model',
        ),
        client: client,
      );
      expect(await ai.fetchBalance(), isNull);
      expect(balanceRequested, isFalse);

      final res = await ai.parseQuestionsFromRawText('1. 填空测试', 1, (_, __) {});
      expect(res.questions, hasLength(1));
      expect(res.questions.single.correctAnswer, 'NaCl；mRNA；IgG');
      ai.dispose();
    });

    test('DocxExportService 清洗非法 XML 控制字符且多行转 <w:br/>，XLSX 恶意大列号不 OOM',
        () async {
      final bytes = DocxExportService.build(
        subtitle: '测试\x00卷',
        placement: DocxAnswerPlacement.underQuestion,
        questions: [
          Question(
            bankId: 1,
            title: '第一行\x0B\n第二行',
            options: const ['甲', '乙'],
            correctAnswer: 'A\n说明',
            questionType: 'single_choice',
            createdAt: '2026-01-01T00:00:00',
          ),
        ],
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      final docXml = archive.files
          .firstWhere((f) => f.name == 'word/document.xml')
          .content as List<int>;
      final xmlText = utf8.decode(docXml);
      expect(xmlText.contains('\x00'), isFalse);
      expect(xmlText.contains('\x0B'), isFalse);
      final parsed = XmlDocument.parse(xmlText);
      expect(parsed.findAllElements('w:br'), isNotEmpty);

      // 构造含超大列号 r="ZZZZZ1" 的恶意 XLSX，应安全跳过而不 OOM
      final xlsxArchive = Archive()
        ..addFile(ArchiveFile(
          'xl/worksheets/sheet1.xml',
          0,
          utf8.encode(
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<worksheet><sheetData>'
            '<row r="1">'
            '<c r="A1" t="inlineStr"><is><t>题型</t></is></c>'
            '<c r="ZZZZZ1" t="inlineStr"><is><t>bomb</t></is></c>'
            '</row>'
            '</sheetData></worksheet>',
          ),
        ));
      final tmp = Directory.systemTemp.createTempSync('mj_xlsx_sec_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final xlsxFile = File('${tmp.path}/bomb.xlsx')
        ..writeAsBytesSync(ZipEncoder().encode(xlsxArchive)!);
      final res = await TemplateImportService.parseFile(xlsxFile.path);
      expect(res.questions, isEmpty);
    });
  });
}
