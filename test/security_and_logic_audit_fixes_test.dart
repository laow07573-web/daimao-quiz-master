import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/api_endpoint.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/backup_crypto.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/debug_log_service.dart';
import 'package:flashcard_app/services/deepseek_file_service.dart';
import 'package:flashcard_app/services/device_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/secure_key_storage.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';
import 'package:flashcard_app/services/sync/sync_server.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/answer_normalizer.dart';
import 'package:flashcard_app/utils/bounded_zip_reader.dart';
import 'package:flashcard_app/utils/image_occlusion.dart';
import 'package:flashcard_app/utils/image_safety.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/widgets/ai_response_widget.dart';
import 'package:flashcard_app/widgets/quiz/subjective_grading_panel.dart';

class _MemoryKeyStore implements SecureKeyStore {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    if (value.isEmpty) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  late bool Function() origIsAndroid;
  late bool Function() origIsWindowsRuntime;
  late SecureKeyStore origStorage;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    origIsAndroid = SecureKeyStorage.isAndroid;
    origIsWindowsRuntime = SecureKeyStorage.isWindowsRuntime;
    origStorage = SecureKeyStorage.storage;
    await DatabaseService.instance.close();
    tmpDir = Directory.systemTemp.createTempSync('mj_audit_fixes_');
    DatabaseService.overrideDbPath = '${tmpDir.path}/audit.db';
  });

  tearDown(() async {
    SecureKeyStorage.isAndroid = origIsAndroid;
    SecureKeyStorage.isWindowsRuntime = origIsWindowsRuntime;
    SecureKeyStorage.storage = origStorage;
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('Batch 1 逻辑与渲染回归', () {
    testWidgets('SubjectiveGradingPanel 关键词高亮遇到 Unicode 大小写扩展字符不抛 RangeError',
        (tester) async {
      const eval = SubjectiveEvalResult(
        points: [
          SubjectivePoint(
            index: 0,
            text: 'straße ﬁnancial key',
            keywords: ['SS', 'FI'],
            hitKeywords: ['SS'],
            autoHit: true,
            score: 1.0,
          ),
        ],
        coverage: 1.0,
        recommendedRating: 3,
        isOralRecall: false,
      );

      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => ThemeService(),
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: SubjectiveGradingPanel(
                  questionId: 1,
                  typeLabel: '简答',
                  referenceAnswer: 'straße ﬁnancial key',
                  userAnswer: 'straße ﬁ',
                  evalResult: eval,
                  aiGrade: null,
                  aiConfigured: false,
                  submitting: false,
                  isSettled: false,
                  settledIsCorrect: false,
                  onCommitRating: (_, __) {},
                  onRequestAiGrade: ({required bool background}) {},
                  onApplyAiScore: (_, __) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('MathTextRenderer 深层 \\frac 与大量未配对 \$ 不崩溃、无卡死，且保留 emoji',
        (tester) async {
      var nested = 'x';
      for (var i = 0; i < 40; i++) {
        nested = '\\frac{$nested}{2}';
      }
      final manyDollars = '${List.filled(400, r'$').join(' a ')} 🧮';
      final sw = Stopwatch()..start();
      final w1 = MathTextRenderer.buildText(
          '\$$nested\$ $manyDollars', style: const TextStyle());
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  w1,
                  MathTextRenderer.buildText(r'浓度 $0.5\text{ mol}$ 🐱', style: const TextStyle()),
                ],
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    });

    test('QuizService.stripPunct 保留含数字的普通答案，同时剥离序号前缀', () {
      expect(QuizService.stripPunct('10 mg'), '10MG');
      expect(QuizService.stripPunct('37℃'), '37℃');
      expect(QuizService.stripPunct('1. 青霉素'), '青霉素');
      expect(QuizService.stripPunct('(2) 37℃'), '37℃');
      expect(QuizService.stripPunct('（3）10 mg'), '10MG');
    });

    test('AppState 重交客观题不重复叠加 FSRS reviewCount，连击/删题同步准确', () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(QuestionBank(
        name: 'FSRS审计题库',
        createdAt: now,
        questionCount: 2,
      ));
      final qIds = await db.insertQuestions([
        Question(
          bankId: bankId,
          title: 'Q1',
          options: const ['A1', 'B1'],
          correctAnswer: 'A',
          createdAt: now,
        ),
        Question(
          bankId: bankId,
          title: 'Q2',
          options: const ['A2', 'B2'],
          correctAnswer: 'A',
          createdAt: now,
        ),
      ]);

      for (final qid in qIds) {
        await db.upsertFSRSCard(FSRSCardState(
          questionId: qid,
          stability: 3.0,
          difficulty: 5.0,
          reviewCount: 2,
          lastReviewAt: DateTime.now().subtract(const Duration(days: 2)),
          nextReviewAt: DateTime.now(),
        ));
      }

      final state = AppState();
      await state.init();
      state.selectOnlyBank(bankId);
      await state.startQuiz();
      expect(state.quizQuestions.length, 2);
      final firstQid = state.currentQuestion!.id!;
      final secondQid = state.quizQuestions[1].id!;

      // 首次作答第一题：正确 → 2 + 1 = 3
      await state.submitAnswer('A');
      final afterFirst = await db.getFSRSCard(firstQid);
      expect(afterFirst, isNotNull);
      expect(afterFirst!.reviewCount, 3);
      expect(state.currentTrailingCorrectStreak, 1);

      // 重复改判同一题（错误 → 再改回正确）：reviewCount 不可雪球递增（仍为 3）
      await state.submitAnswer('B');
      expect(state.currentTrailingCorrectStreak, 0);
      await state.submitAnswer('A');
      expect(state.currentTrailingCorrectStreak, 1);
      final afterResubmit = await db.getFSRSCard(firstQid);
      expect(afterResubmit!.reviewCount, 3);

      // 切到第二题作答正确，连击变为 2；删除第二题时活动会话同步移除之
      state.nextQuestion();
      await state.submitAnswer('A');
      expect(state.currentTrailingCorrectStreak, 2);
      await state.deleteQuestionById(secondQid);
      expect(state.quizQuestions.length, 1);
      expect(state.quizQuestions.first.id, firstQid);
    });
  });

  group('Batch 2 安全存储、端点与日志脱敏', () {
    test('AppState.updateSettings 在安全存储可用时迁移并删除 SQLite 中的明文/XOR Key',
        () async {
      final store = _MemoryKeyStore();
      SecureKeyStorage.isAndroid = () => true;
      SecureKeyStorage.storage = store;

      final state = AppState();
      await state.init();
      await state.updateSettings(AppSettings(
        apiKey: 'sk-primary-secret-123456',
        deepseekOfficialKey: 'sk-ds-secret-654321',
      ));

      final db = DatabaseService.instance;
      expect(await db.getSetting('api_key'), isNull);
      expect(await db.getSetting('deepseek_official_key'), isNull);
      expect(await SecureKeyStorage.readApiKey(), 'sk-primary-secret-123456');
      expect(
          await SecureKeyStorage.readDeepseekOfficialKey(), 'sk-ds-secret-654321');

      // 加密导出 includeApiKey: true 时从 SecureKeyStorage 注入，再导入仍还原并清除 DB
      final encOut = '${tmpDir.path}/with_keys.mjbak';
      expect(
        await db.exportBackup(encOut, includeApiKey: true, password: 'pw-123456'),
        isNull,
      );
      await state.updateSettings(AppSettings(apiKey: '', deepseekOfficialKey: ''));
      expect(await SecureKeyStorage.readApiKey(), isNull);

      expect(await db.importBackup(encOut, password: 'pw-123456'), isNull);
      expect(await SecureKeyStorage.readApiKey(), 'sk-primary-secret-123456');
      expect(
          await SecureKeyStorage.readDeepseekOfficialKey(), 'sk-ds-secret-654321');
      expect(await db.getSetting('api_key'), isNull);
    });

    test('ApiEndpoint 拦截非本地 HTTP / 内网元数据地址并剥离凭据与参数', () {
      expect(ApiEndpoint.isSafeEndpoint('https://api.deepseek.com/v1'), isTrue);
      expect(ApiEndpoint.isSafeEndpoint('http://localhost:11434/v1'), isTrue);
      expect(ApiEndpoint.isSafeEndpoint('http://127.0.0.1:8080/v1'), isTrue);
      expect(ApiEndpoint.isSafeEndpoint('http://[::1]:11434/v1'), isTrue);

      expect(ApiEndpoint.isSafeEndpoint('http://evil.example.com/v1'), isFalse);
      expect(
          ApiEndpoint.isSafeEndpoint('http://169.254.169.254/latest'), isFalse);
      expect(
          ApiEndpoint.isSafeEndpoint('https://169.254.169.254/v1'), isFalse);
      expect(ApiEndpoint.isSafeEndpoint('https://[fe80::1]/v1'), isFalse);
      expect(ApiEndpoint.isSafeEndpoint('https://0.0.0.0/v1'), isFalse);
      expect(ApiEndpoint.isSafeEndpoint('file:///etc/passwd'), isFalse);
      expect(
          ApiEndpoint.isSafeEndpoint('https://user:pass@api.deepseek.com/v1'),
          isFalse);

      final resolvedBad = ApiEndpoint.resolve('http://remote.attacker.com/v1');
      expect(resolvedBad.toString(), ApiEndpoint.fallback);

      final stripped = ApiEndpoint.resolve(
          'https://user:secret@example.com/v1/chat/completions?api_key=abc#frag');
      expect(stripped.userInfo, isEmpty);
      expect(stripped.query, isEmpty);
      expect(stripped.fragment, isEmpty);
      expect(stripped.toString(), 'https://example.com/v1/chat/completions');

      expect(
          ApiEndpoint.isDeepSeek(
              Uri.parse('http://api.deepseek.com/v1/chat/completions')),
          isFalse);
      expect(
          ApiEndpoint.isOpenRouter(
              Uri.parse('http://openrouter.ai/api/v1/chat/completions')),
          isFalse);
      expect(
          ApiEndpoint.isOpenCode(
              Uri.parse('http://opencode.ai/zen/go/v1/chat/completions')),
          isFalse);
    });

    test('DebugLogService 脱敏多行作答、URL 凭据、多供应商 Key 与用户目录', () {
      const raw =
          'userAnswer="line1\nline2" correctAnswer="ans" https://u:p@x.com/a?token=secret123 sk-or-v1-abcdefghij123456 C:\\Users\\Alice\\docs\\test.db X-Sync-Code: 123456';
      final redacted = DebugLogService.redactForTest(raw);
      expect(redacted, isNot(contains('line1')));
      expect(redacted, isNot(contains('line2')));
      expect(redacted, isNot(contains('u:p@')));
      expect(redacted, isNot(contains('secret123')));
      expect(redacted, isNot(contains('sk-or-v1-abcdefghij123456')));
      expect(redacted, isNot(contains('Alice')));
      expect(redacted, isNot(contains('123456')));
      expect(
        DebugLogService.sanitizeEndpoint(
            'https://user:pw@api.deepseek.com:8443/v1?k=secret#f'),
        'https://api.deepseek.com:8443/v1',
      );
      expect(
        DebugLogService.sanitizePath(r'C:\Users\Alice\Private\bank.db'),
        'bank.db',
      );
    });
  });

  group('Batch 2 SQLite 备份与反 OOM 防护', () {
    Future<String> createBaseBackupCopy(String name) async {
      final db = DatabaseService.instance;
      await db.setSetting('nickname', 'ok');
      final p = '${tmpDir.path}/$name';
      expect(await db.exportBackup(p), isNull);
      return p;
    }

    test('validateBackupFile 拒绝含 Trigger / View / 未知表的备份，且 importBackup 重置不安全端点',
        () async {
      final trigPath = await createBaseBackupCopy('trig.db');
      final trigDb = await databaseFactory.openDatabase(trigPath);
      await trigDb.execute(
          'CREATE TRIGGER evil_trig AFTER INSERT ON settings BEGIN SELECT 1; END');
      await trigDb.close();
      expect(await DatabaseService.instance.validateBackupFile(trigPath),
          contains('触发器或视图'));

      final viewPath = await createBaseBackupCopy('view.db');
      final viewDb = await databaseFactory.openDatabase(viewPath);
      await viewDb.execute('CREATE VIEW evil_view AS SELECT * FROM settings');
      await viewDb.close();
      expect(await DatabaseService.instance.validateBackupFile(viewPath),
          contains('触发器或视图'));

      final unknownPath = await createBaseBackupCopy('unknown.db');
      final unknownDb = await databaseFactory.openDatabase(unknownPath);
      await unknownDb.execute('CREATE TABLE rogue_table (id INTEGER)');
      await unknownDb.close();
      expect(await DatabaseService.instance.validateBackupFile(unknownPath),
          contains('未知数据表'));

      final badEpPath = await createBaseBackupCopy('bad_ep.db');
      final badEpDb = await databaseFactory.openDatabase(badEpPath);
      await badEpDb.insert(
        'settings',
        {'key': 'api_endpoint', 'value': 'http://169.254.169.254/latest'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await badEpDb.close();
      expect(await DatabaseService.instance.importBackup(badEpPath), isNull);
      expect(await DatabaseService.instance.getSetting('api_endpoint'),
          ApiEndpoint.fallback);
    });

    test('readArchiveFileBounded 在伪造压缩包头声明体积时实时流式熔断压缩炸弹', () {
      final bigData = Uint8List.fromList(List<int>.filled(65536, 0x41));
      final archive = Archive()
        ..addFile(ArchiveFile('word/document.xml', bigData.length, bigData));
      final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive)!);

      // 篡改 ZIP 本地头与中央目录里的小端 uint32 解压后大小 65536 -> 10
      final patched = Uint8List.fromList(zipBytes);
      var replacedCount = 0;
      for (var i = 0; i <= patched.length - 4; i++) {
        if (patched[i] == 0x00 &&
            patched[i + 1] == 0x00 &&
            patched[i + 2] == 0x01 &&
            patched[i + 3] == 0x00) {
          patched[i] = 10;
          patched[i + 1] = 0;
          patched[i + 2] = 0;
          patched[i + 3] = 0;
          replacedCount++;
        }
      }
      expect(replacedCount, greaterThanOrEqualTo(2));

      final decoded = ZipDecoder().decodeBytes(patched, verify: false);
      final entry = decoded.files.first;
      expect(entry.size, 10);
      expect(
        () => readArchiveFileBounded(entry, 4096),
        throwsA(isA<FormatException>()),
      );

      // 合法条目在限额内正常读出
      final smallArchive = Archive()
        ..addFile(ArchiveFile('ok.txt', 100, Uint8List.fromList(List.filled(100, 65))));
      final smallDecoded = ZipDecoder().decodeBytes(
        ZipEncoder().encode(smallArchive)!,
        verify: false,
      );
      expect(readArchiveFileBounded(smallDecoded.files.first, 4096).length, 100);
    });

    test('ImageSafety.inspect 拦截伪造魔数与超大像素尺寸炸弹，放行合法图片', () {
      final png = img.Image(width: 2, height: 3);
      final validPng = Uint8List.fromList(img.encodePng(png));
      final ok = ImageSafety.inspect(validPng);
      expect(ok, isNotNull);
      expect(ok!.mime, 'image/png');
      expect(ok.width, 2);
      expect(ok.height, 3);

      // 修改 PNG IHDR 宽高为 20000 x 20000（无需真正分配 1.6GB 像素）
      final bombPng = Uint8List.fromList(validPng);
      final bd = ByteData.sublistView(bombPng);
      bd.setUint32(16, 20000, Endian.big);
      bd.setUint32(20, 20000, Endian.big);
      expect(ImageSafety.inspect(bombPng), isNull);

      expect(ImageSafety.inspect(Uint8List.fromList(utf8.encode('<svg></svg>'))),
          isNull);
    });

    test('BankFileService 导入 JSON 跳过畸形图片或非图片魔数内容', () async {
      final jsonPath = '${tmpDir.path}/bad_img.json';
      final validPng = img.encodePng(img.Image(width: 4, height: 4));
      await File(jsonPath).writeAsString(jsonEncode([
        {
          'title': '测试题',
          'options': ['A', 'B'],
          'correct_answer': 'A',
          'images': [
            {
              'position': 0,
              'mime': 'image/png',
              'width': 99999,
              'height': 99999,
              'data_b64': base64Encode(utf8.encode('not-a-real-image')),
            },
            {
              'position': 1,
              'mime': 'image/wrong',
              'width': 999,
              'height': 999,
              'data_b64': base64Encode(validPng),
            },
          ],
        }
      ]));

      final (groups, err) = await BankFileService.parseJsonFile(jsonPath);
      expect(err, isNull);
      final q = groups.values.first.first;
      expect(q.images.length, 1);
      expect(q.images.first.mime, 'image/png');
      expect(q.images.first.width, 4);
      expect(q.images.first.height, 4);
    });
  });

  group('Batch 2 局域网同步防越权与防崩防护', () {
    test('SyncRepository.importSnapshot 支持 inbound banksOnly、防伪造本机批注并跳过畸形条目',
        () async {
      final db = DatabaseService.instance;
      final localDeviceId = await DeviceService.instance.deviceId;
      final bankId = await db.insertBank(QuestionBank(
        name: '原有题库',
        createdAt: DateTime.now().toIso8601String(),
      ));
      expect(bankId, greaterThan(0));

      final repo = SyncRepository();
      final mergedBanksOnly = await repo.importSnapshot(
        {
          'device_id': 'peer-device-001',
          'banks': [
            'not-a-map',
            {
              'uid': 'bank-uid-1',
              'name': '对端题库',
              'question_count': 1,
              'created_at': DateTime.now().toIso8601String(),
            },
          ],
          'questions': [
            123,
            {
              'uid': 'q-uid-1',
              'bank_uid': 'bank-uid-1',
              'title': '同步测试题',
              'options': '["A","B"]',
              'correct_answer': 'A',
              'created_at': DateTime.now().toIso8601String(),
            },
          ],
          'question_images': [
            {
              'question_uid': 'q-uid-1',
              'position': 0,
              'content': base64Encode(utf8.encode('corrupt')),
            },
          ],
          'sessions': [
            {
              'uid': 'sess-uid-1',
              'bank_ids': 'bank-uid-1',
              'mode': 'single',
              'total_questions': 1,
              'correct_count': 1,
              'wrong_count': 0,
            },
          ],
          'answer_records': [
            {
              'uid': 'rec-uid-1',
              'question_uid': 'q-uid-1',
              'session_uid': 'sess-uid-1',
              'user_answer': 'A',
              'is_correct': 1,
            },
          ],
          'error_book': [
            {'question_uid': 'q-uid-1', 'uid': 'eb-1'},
          ],
          'annotations': [
            {
              'question_uid': 'q-uid-1',
              'device_id': localDeviceId,
              'data': 'forged',
            },
          ],
        },
        banksOnly: true,
      );
      // 仅合并题库 + 题目，不导入会话/作答记录/错题本/批注
      expect(mergedBanksOnly, 2);
      final rawDb = await db.database;
      expect(await rawDb.query('quiz_sessions'), isEmpty);
      expect(await rawDb.query('answer_records'), isEmpty);
      expect(await rawDb.query('error_book'), isEmpty);
      expect(await rawDb.query('question_annotations'), isEmpty);

      // 非 banksOnly 模式下仍绝不接受对端伪造本机 deviceId 的批注，仅接收对端自己的批注
      await repo.importSnapshot({
        'device_id': 'peer-device-001',
        'banks': [],
        'questions': [],
        'annotations': [
          {
            'question_uid': 'q-uid-1',
            'device_id': localDeviceId,
            'data': 'forged-local',
          },
          {
            'question_uid': 'q-uid-1',
            'device_id': 'peer-device-001',
            'data': 'peer-note',
          },
        ],
      });
      final annRows = await rawDb.query('question_annotations');
      expect(annRows.length, 1);
      expect(annRows.first['device_id'], 'peer-device-001');
    });

    test('SyncServer 预检 Content-Length > maxBodyBytes 时直接返回 413', () async {
      final server = SyncServer();
      server.verifyCode = (presented, {String sourceIp = ''}) =>
          presented == 'test-code';
      await server.start(
        onReceived: (_) async {},
        snapshot: ({required bool banksOnly}) async => {'device_id': 'self'},
        bindAddress: InternetAddress.loopbackIPv4,
      );
      addTearDown(server.stop);

      final socket =
          await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      addTearDown(socket.destroy);
      socket.write(
        'POST /sync/exchange HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.port}\r\n'
        '${SyncServer.codeHeader}: test-code\r\n'
        'Content-Length: ${SyncServer.maxBodyBytes + 1}\r\n'
        'Connection: close\r\n\r\n',
      );
      await socket.flush();
      final responseText = await utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 5));
      expect(responseText, startsWith('HTTP/1.1 413 '));
      expect(responseText, contains('body too large'));
    });
  });

  group('Batch 3 P1/P2 判分、AI 熔断、渲染与容器完整度', () {
    test('clusterCompoundQuestions 隔离不同题库的相同 groupKey 且随机抽题自动补全同组小题',
        () async {
      final db = DatabaseService.instance;
      final now = DateTime.now().toIso8601String();
      final b1 = await db.insertBank(
          QuestionBank(name: '库A', createdAt: now, questionCount: 2));
      final b2 = await db.insertBank(
          QuestionBank(name: '库B', createdAt: now, questionCount: 2));
      await db.insertQuestions([
        Question(
          bankId: b1,
          title: 'A-1',
          correctAnswer: 'A',
          material: '材料A',
          groupKey: 'CASE-01',
          groupOrder: 1,
          createdAt: now,
        ),
        Question(
          bankId: b1,
          title: 'A-2',
          correctAnswer: 'B',
          material: '材料A',
          groupKey: 'CASE-01',
          groupOrder: 2,
          createdAt: now,
        ),
        Question(
          bankId: b2,
          title: 'B-1',
          correctAnswer: 'C',
          material: '材料B',
          groupKey: 'CASE-01',
          groupOrder: 1,
          createdAt: now,
        ),
        Question(
          bankId: b2,
          title: 'B-2',
          correctAnswer: 'D',
          material: '材料B',
          groupKey: 'CASE-01',
          groupOrder: 2,
          createdAt: now,
        ),
      ]);

      final qs = QuizService();
      await qs.startQuiz(
        bankIds: [b1, b2],
        mode: 'mixed',
        questionCount: 1,
        noShuffle: true,
        persistSession: false,
      );
      // 抽 b1 第1题后应只补全 b1 的第2题，绝不把 b2 同名 CASE-01 混入，且完整成对
      expect(qs.questions.length, 2);
      expect(qs.questions.every((q) => q.bankId == b1), isTrue);
      expect(qs.questions.map((q) => q.title).toList(), ['A-1', 'A-2']);
    });

    test('千分位填空、I-Z 选项与判断 ✓/✗/是/否 判分正确', () {
      final blankQ = Question(
        bankId: 1,
        title: '细胞数',
        correctAnswer: '1,000',
        questionType: 'fill_blank',
        createdAt: '2026-12-13',
      );
      expect(QuizService.judgeAnswer(blankQ, '1000'), isTrue);
      expect(QuizService.judgeAnswer(blankQ, '1,000'), isTrue);

      final multiBlankQ = Question(
        bankId: 1,
        title: '两空',
        correctAnswer: '1,000；2,500',
        questionType: 'fill_blank',
        createdAt: '2026-12-13',
      );
      expect(QuizService.judgeAnswer(multiBlankQ, '1000, 2500'), isTrue);

      expect(normalizeChoiceAnswer('i'), 'I');
      expect(normalizeChoiceAnswer('A, I, J'), 'A,I,J');
      expect(normalizeChoiceAnswer('答案：K'), 'K');
      expect(normalizeChoiceAnswer('TCBS'), 'TCBS');

      final multiChoiceQ = Question(
        bankId: 1,
        title: '多选10项',
        correctAnswer: 'A,I,J',
        questionType: 'multi_choice',
        createdAt: '2026-12-13',
      );
      expect(QuizService.judgeAnswer(multiChoiceQ, 'j, a, i'), isTrue);

      final tfTrue = Question(
        bankId: 1,
        title: '判断对',
        correctAnswer: '对',
        questionType: 'true_false',
        createdAt: '2026-12-13',
      );
      expect(QuizService.judgeAnswer(tfTrue, '✓'), isTrue);
      expect(QuizService.judgeAnswer(tfTrue, '是'), isTrue);
      expect(QuizService.judgeAnswer(tfTrue, '✗'), isFalse);
      expect(QuizService.judgeAnswer(tfTrue, '否'), isFalse);
    });

    test('FSRSService.isDue 按自然日到期 + rejudgeAnswerRecord 正确建卡档位', () async {
      final now = DateTime(2026, 12, 13, 20, 0);
      final laterToday = FSRSCardState(
        questionId: 1,
        stability: 1.0,
        difficulty: 5.0,
        reviewCount: 1,
        lastReviewAt: now.subtract(const Duration(days: 1)),
        nextReviewAt: DateTime(2026, 12, 13, 22, 30),
      );
      final tomorrow = FSRSCardState(
        questionId: 2,
        stability: 1.0,
        difficulty: 5.0,
        reviewCount: 1,
        lastReviewAt: now,
        nextReviewAt: DateTime(2026, 12, 14, 0, 1),
      );
      expect(FSRSService.isDue(laterToday, now), isTrue);
      expect(FSRSService.isDue(tomorrow, now), isFalse);

      final db = DatabaseService.instance;
      final t = DateTime.now().toIso8601String();
      final bankId = await db.insertBank(
          QuestionBank(name: 'FSRS建卡', createdAt: t, questionCount: 1));
      final qIds = await db.insertQuestions([
        Question(bankId: bankId, title: 'T', correctAnswer: 'A', createdAt: t),
      ]);
      final sid = await db.insertSession(QuizSession(
        bankIds: '$bankId',
        mode: 'single',
        totalQuestions: 1,
        wrongCount: 1,
        startTime: t,
      ));
      final rid = await db.insertAnswerRecord(AnswerRecord(
        questionId: qIds[0],
        sessionId: sid,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: t,
      ));
      await db.rejudgeAnswerRecord(rid, true);
      final card = await db.getFSRSCard(qIds[0]);
      expect(card, isNotNull);
      expect(card!.stability, greaterThan(1.0));
    });

    test('OcclusionBox.decodeList 过滤非有限数值并对碰撞 id 自动去重', () {
      final raw = jsonEncode([
        {'id': 'dup', 'x': 0.1, 'y': 0.1, 'w': 0.2, 'h': 0.2},
        {'id': 'dup', 'x': 0.5, 'y': 0.5, 'w': 0.2, 'h': 0.2},
        {'id': 'bad', 'x': double.nan.toString(), 'y': 0.1, 'w': 0.2, 'h': 0.2},
      ]);
      final boxes = OcclusionBox.decodeList(raw);
      expect(boxes.length, 2);
      expect(boxes[0].id, isNot(equals(boxes[1].id)));
      expect(
        OcclusionBox.fromMap(
          {'id': 'nan', 'x': double.nan, 'y': 0.1, 'w': 0.2, 'h': 0.2},
          0,
        ),
        isNull,
      );
      expect(
        OcclusionBox.fromMap(
          {'id': 'inf', 'x': 0.1, 'y': double.infinity, 'w': 0.2, 'h': 0.2},
          0,
        ),
        isNull,
      );
    });

    testWidgets('AiResponseWidget 含 \$|x|\$ 表格与公式内 ==/!! 不崩溃', (tester) async {
      const md = '''
| 表达式 | 含义 |
|---|---|
| \$|x| + |y|\$ | 绝对值和 |
| \$a == b!!c\$ | 测试公式 |
''';
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => ThemeService(),
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: AiResponseWidget(text: md),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    });

    test('AIService 流式 401/429 不回退、批量 401 熔断，DeepSeekFileService 401 快速失败',
        () async {
      var streamCalls = 0;
      var oneShotCalls = 0;
      final client = MockClient.streaming((request, bodyStream) async {
        final body = await bodyStream.bytesToString();
        if (body.contains('"stream":true')) {
          streamCalls++;
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"error":{"message":"invalid key"}}')),
            401,
          );
        }
        oneShotCalls++;
        return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
      });

      final ai = AIService(
        AppSettings(apiKey: 'sk-test-12345678', model: 'deepseek-chat'),
        client: client,
      );
      final q = Question(
        bankId: 1,
        title: 'Q',
        correctAnswer: 'A',
        createdAt: '2026-12-13',
      );
      final chunks = await ai.streamAnalysis(q).toList();
      expect(streamCalls, 1);
      expect(oneShotCalls, 0);
      expect(chunks.single, contains('401'));

      // 图片多页遇到 401 应在第 1 页立即熔断，不再请求第 2~5 页
      var pageCalls = 0;
      final pageAi = AIService(
        AppSettings(apiKey: 'sk-test-12345678', model: 'gpt-4o'),
        client: MockClient((_) async {
          pageCalls++;
          return http.Response('{"error":{"message":"unauthorized"}}', 401);
        }),
      );
      final pages = List<Uint8List>.generate(
          5, (_) => Uint8List.fromList([0xFF, 0xD8, 0xFF]));
      final res = await pageAi.parseQuestionsFromPageImages(pages, 1, null);
      expect(pageCalls, 1);
      expect(res.failedChunks, 1);

      // DeepSeekFileService 调用 /v1/tools/ocr 遇 401 立即失败
      final tmpPdf = File('${tmpDir.path}/dummy.pdf');
      await tmpPdf.writeAsBytes(utf8.encode('%PDF-1.4\n'));
      var dsCalls = 0;
      final ds = DeepSeekFileService(
        'sk-test-12345678',
        client: MockClient.streaming((req, bodyStream) async {
          await bodyStream.toBytes();
          dsCalls++;
          expect(req.url.path, '/v1/tools/ocr');
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"error":{"message":"unauthorized"}}')),
            401,
          );
        }),
      );
      await expectLater(
        () => ds.extractText(tmpPdf),
        throwsA(isA<DeepSeekFileException>()),
      );
      expect(dsCalls, 1);

      // 异步轮询通道（Kimi / Moonshot）遇到轮询 401 在首轮即抛出异常而不空转，并清理远端文件
      var pollCount = 0;
      var deleted = false;
      final moonshot = OnlineFileParseService(
        provider: OnlineOcrProvider.moonshot,
        apiKey: 'sk-test-12345678',
        pollInterval: const Duration(milliseconds: 1),
        client: MockClient.streaming((req, bodyStream) async {
          await bodyStream.toBytes();
          if (req.method == 'POST') {
            return http.StreamedResponse(
              Stream.value(utf8.encode('{"id":"file_1","status":"processing"}')),
              200,
            );
          }
          if (req.method == 'GET') {
            pollCount++;
            return http.StreamedResponse(
              Stream.value(utf8.encode('{"error":"unauthorized"}')),
              401,
            );
          }
          if (req.method == 'DELETE') {
            deleted = true;
            return http.StreamedResponse(
              Stream.value(utf8.encode('{"deleted":true}')),
              200,
            );
          }
          return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
        }),
      );
      await expectLater(
        () => moonshot.extractText(tmpPdf),
        throwsA(isA<OnlineFileParseException>()),
      );
      expect(pollCount, 1);
      expect(deleted, isTrue);
    });

    test('BackupCrypto 头字节受 GCM AAD 保护，篡改版本/迭代码拒绝解密', () {
      final plain = List<int>.generate(256, (i) => i % 256);
      final sealed = BackupCrypto.encrypt(plain, 'strong-pw-123');
      expect(BackupCrypto.decrypt(sealed, 'strong-pw-123'), equals(plain));

      // 篡改保留在 iterationsByCode 以外或 header 内字节 → AAD 校验拒绝
      final tampered = Uint8List.fromList(sealed);
      tampered[0] ^= 0x01; // 即使后续不认 magic，也验证任意头篡改均拒
      expect(BackupCrypto.decrypt(tampered, 'strong-pw-123'), isNull);

      // 改 nonce 之外的 salt 字段触发 AAD/KDF 双拒绝
      final tamperedSalt = Uint8List.fromList(sealed);
      tamperedSalt[7] ^= 0x01;
      expect(BackupCrypto.decrypt(tamperedSalt, 'strong-pw-123'), isNull);
    });
  });
}
