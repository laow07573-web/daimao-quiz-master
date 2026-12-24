import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/models/ink_annotation.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/services/annotation_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/device_service.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';
import 'package:flashcard_app/services/sync/sync_server.dart';

/// 局域网同步测试（v11）：
/// DB v10→v11 迁移、uid upsert 合并、批注/错题按设备隔离、
/// 信标编解码与设备去重、同步服务端交换接口
void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath = '${dir.path}/flashcard_app/test_lan_sync.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  group('DB v10→v11 迁移', () {
    /// 构造一个 v10 旧库（无 uid / 单列批注主键 / 错题单列唯一）
    Future<String> buildV10Db(String path) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final old = await databaseFactory.openDatabase(path);
      await old.execute('''
        CREATE TABLE question_banks (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          file_source TEXT,
          question_count INTEGER DEFAULT 0,
          created_at TEXT NOT NULL
        )
      ''');
      await old.execute('''
        CREATE TABLE questions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          bank_id INTEGER NOT NULL,
          title TEXT NOT NULL,
          options TEXT NOT NULL DEFAULT '[]',
          correct_answer TEXT NOT NULL,
          analysis TEXT,
          question_type TEXT DEFAULT 'single_choice',
          source TEXT,
          knowledge_point TEXT,
          created_at TEXT NOT NULL
        )
      ''');
      await old.execute('''
        CREATE TABLE quiz_sessions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          bank_ids TEXT NOT NULL,
          mode TEXT NOT NULL,
          total_questions INTEGER NOT NULL,
          correct_count INTEGER DEFAULT 0,
          wrong_count INTEGER DEFAULT 0,
          start_time TEXT NOT NULL,
          end_time TEXT,
          duration_seconds INTEGER DEFAULT 0,
          source TEXT NOT NULL DEFAULT 'real'
        )
      ''');
      await old.execute('''
        CREATE TABLE session_questions (
          session_id INTEGER NOT NULL,
          position INTEGER NOT NULL,
          question_id INTEGER NOT NULL,
          PRIMARY KEY (session_id, position)
        )
      ''');
      await old.execute('''
        CREATE TABLE answer_records (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          question_id INTEGER NOT NULL,
          session_id INTEGER,
          user_answer TEXT,
          is_correct INTEGER NOT NULL,
          ai_analysis TEXT,
          answered_at TEXT NOT NULL,
          hidden INTEGER NOT NULL DEFAULT 0,
          source TEXT NOT NULL DEFAULT 'real'
        )
      ''');
      await old.execute('''
        CREATE TABLE error_book (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          question_id INTEGER NOT NULL UNIQUE,
          added_at TEXT NOT NULL
        )
      ''');
      await old.execute('''
        CREATE TABLE question_annotations (
          question_id INTEGER PRIMARY KEY,
          data TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      // 旧数据：1 题库 + 1 题 + 1 会话 + 1 作答 + 1 错题 + 1 批注
      final bankId = await old.insert('question_banks', {
        'name': '旧库',
        'question_count': 1,
        'created_at': '2025-01-01T00:00:00'
      });
      final qid = await old.insert('questions', {
        'bank_id': bankId,
        'title': '旧题',
        'correct_answer': 'A',
        'created_at': '2025-01-01T00:00:00',
      });
      final sid = await old.insert('quiz_sessions', {
        'bank_ids': '$bankId',
        'mode': 'single',
        'total_questions': 1,
        'start_time': '2025-01-02T00:00:00',
        'end_time': '2025-01-02T00:10:00',
      });
      await old.insert('session_questions',
          {'session_id': sid, 'position': 0, 'question_id': qid});
      await old.insert('answer_records', {
        'question_id': qid,
        'session_id': sid,
        'user_answer': 'A',
        'is_correct': 1,
        'answered_at': '2025-01-02T00:05:00',
      });
      await old.insert('error_book',
          {'question_id': qid, 'added_at': '2025-01-02T00:06:00'});
      await old.insert('question_annotations', {
        'question_id': qid,
        'data': '[[]]',
        'updated_at': '2025-01-02T00:07:00'
      });
      await old.execute('PRAGMA user_version = 10');
      await old.close();
      return path;
    }

    test('迁移：回填 uid / 归属设备，批注复合主键，错题 (题,设备) 唯一', () async {
      // setUp 已删除库文件：直接在此路径上构造 v10 旧库，再交给
      // DatabaseService 以 version 11 打开，触发 onUpgrade(10→11)
      final dir = Directory(
          Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
      final path = '${dir.path}/flashcard_app/test_lan_sync.db';
      await buildV10Db(path);

      // 迁移时归属设备取本机标识（注入确定值）
      DeviceService.instance.overrideDeviceId('local-device');
      final migrated = await DatabaseService.instance.database;

      // 版本升到当前 schema（v12 题目配图）
      final version = await migrated.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, 13);

      // uid 全部回填且非空
      final banks =
          await migrated.rawQuery('SELECT uid, updated_at FROM question_banks');
      expect(banks.first['uid'], isNotNull);
      expect(banks.first['updated_at'], '2025-01-01T00:00:00'); // 回填 created_at
      final questions = await migrated.rawQuery('SELECT uid FROM questions');
      expect(questions.first['uid'], isNotNull);
      final sessions = await migrated.rawQuery('SELECT uid FROM quiz_sessions');
      expect(sessions.first['uid'], isNotNull);
      final records = await migrated
          .rawQuery('SELECT uid, origin_device FROM answer_records');
      expect(records.first['uid'], isNotNull);
      expect(records.first['origin_device'], 'local-device');

      // session_questions.question_uid 按题目关联回填
      final sq =
          await migrated.rawQuery('SELECT question_uid FROM session_questions');
      expect(sq.first['question_uid'], questions.first['uid']);

      // 错题：回填 uid + 归属本机
      final errors =
          await migrated.rawQuery('SELECT uid, origin_device FROM error_book');
      expect(errors.first['uid'], isNotNull);
      expect(errors.first['origin_device'], 'local-device');

      // 新唯一约束：同一题另一设备的错题可共存（旧表 UNIQUE 会冲突）
      final qid =
          (await migrated.rawQuery('SELECT id FROM questions')).first['id'];
      await migrated.insert('error_book', {
        'question_id': qid,
        'uid': 'remote-uid',
        'origin_device': 'other-device',
        'added_at': '2025-01-03T00:00:00',
      });
      final both = await migrated.rawQuery('SELECT * FROM error_book');
      expect(both.length, 2);

      // 批注：复合主键迁移，既有批注归属本机
      final annos = await migrated
          .rawQuery('SELECT device_id, data FROM question_annotations');
      expect(annos.first['device_id'], 'local-device');
      // 他端同一题批注可共存
      await migrated.insert('question_annotations', {
        'question_id': qid,
        'device_id': 'other-device',
        'data': '[[]]',
        'updated_at': '2025-01-03T00:00:00',
      });
      final annoBoth =
          await migrated.rawQuery('SELECT * FROM question_annotations');
      expect(annoBoth.length, 2);
    });
  });

  group('同步快照合并（SyncRepository）', () {
    const remoteDevice = 'device-b';

    test('uid upsert：新则插、已有按 updated_at 取新，重复导入幂等', () async {
      DeviceService.instance.overrideDeviceId('device-a');
      final db = DatabaseService.instance;
      final repo = SyncRepository();
      final bankId = await db.insertBank(
          QuestionBank(name: '共享库', createdAt: '2025-02-01T00:00:00'));
      await db.insertQuestions([
        Question(
            bankId: bankId,
            title: '原题',
            correctAnswer: 'A',
            createdAt: '2025-02-01T00:00:00'),
      ]);
      final bankUid = (await (await db.database).rawQuery(
              'SELECT uid FROM question_banks WHERE id = ?', [bankId]))
          .first['uid'] as String;
      final questionUid =
          (await (await db.database).rawQuery('SELECT uid FROM questions'))
              .first['uid'] as String;

      // 对端推送同一题库：名字更新（updated_at 更新）→ 采纳
      final snapshot = {
        'protocol': 1,
        'device_id': remoteDevice,
        'banks': [
          {
            'uid': bankUid,
            'name': '共享库(改名)',
            'file_source': null,
            'question_count': 1,
            'created_at': '2025-02-01T00:00:00',
            'updated_at': '2025-02-02T00:00:00',
          }
        ],
        'questions': [
          {
            'uid': questionUid,
            'bank_uid': bankUid,
            'title': '新题面',
            'options': '[]',
            'correct_answer': 'B',
            'analysis': null,
            'question_type': 'single_choice',
            'source': null,
            'knowledge_point': null,
            'created_at': '2025-02-01T00:00:00',
            'updated_at': '2025-02-02T00:00:00',
          }
        ],
        'sessions': <Map<String, dynamic>>[],
        'answer_records': <Map<String, dynamic>>[],
        'error_book': <Map<String, dynamic>>[],
        'annotations': <Map<String, dynamic>>[],
      };
      await repo.importSnapshot(snapshot);
      var rows = await db.getAllBanks();
      expect(rows.length, 1); // 按 uid 合并不产生重复题库
      expect(rows.first.name, '共享库(改名)');
      var qs = await db.getQuestionsByBank(bankId);
      expect(qs.length, 1);
      expect(qs.first.title, '新题面');

      // 对端推送更旧数据（updated_at 更早）→ 不覆盖本机新内容
      snapshot['banks'] = [
        {
          'uid': bankUid,
          'name': '旧名',
          'question_count': 1,
          'created_at': '2025-02-01T00:00:00',
          'updated_at': '2025-02-01T00:00:00',
        }
      ];
      snapshot['questions'] = [
        {
          'uid': questionUid,
          'bank_uid': bankUid,
          'title': '旧题面',
          'options': '[]',
          'correct_answer': 'A',
          'created_at': '2025-02-01T00:00:00',
          'updated_at': '2025-02-01T00:00:00',
        }
      ];
      await repo.importSnapshot(snapshot);
      rows = await db.getAllBanks();
      expect(rows.first.name, '共享库(改名)'); // 保持较新版本
      qs = await db.getQuestionsByBank(bankId);
      expect(qs.first.title, '新题面');

      // 重复导入幂等：实体数不变
      await repo.importSnapshot(snapshot);
      expect((await db.getAllBanks()).length, 1);
      expect((await db.getQuestionsByBank(bankId)).length, 1);

      // 自己的快照不合入（防自合并）
      final mySnap = await repo.exportSnapshot();
      expect(await repo.importSnapshot(mySnap), 0);
    });

    test('批注按设备隔离：两端同题批注互不覆盖，刷题页只见本机', () async {
      DeviceService.instance.overrideDeviceId('device-a');
      final db = DatabaseService.instance;
      final repo = SyncRepository();
      final bankId = await db.insertBank(
          QuestionBank(name: '批注库', createdAt: '2025-02-01T00:00:00'));
      await db.insertQuestions([
        Question(
            bankId: bankId,
            title: 'q',
            correctAnswer: 'A',
            createdAt: '2025-02-01T00:00:00'),
      ]);
      final qid = (await db.getQuestionsByBank(bankId)).first.id!;
      final questionUid = (await (await db.database)
              .rawQuery('SELECT uid FROM questions WHERE id = ?', [qid]))
          .first['uid'] as String;

      // 本机批注
      await AnnotationService.instance.save(qid, [
        InkStroke(pts: [0.1, 0.1, 0.2, 0.2], color: 0xFF212121, width: 2.0),
      ]);

      // 对端同一题推送自己的批注
      await repo.importSnapshot({
        'device_id': remoteDevice,
        'banks': <Map<String, dynamic>>[],
        'questions': <Map<String, dynamic>>[],
        'sessions': <Map<String, dynamic>>[],
        'answer_records': <Map<String, dynamic>>[],
        'error_book': <Map<String, dynamic>>[],
        'annotations': [
          {
            'question_uid': questionUid,
            'device_id': remoteDevice,
            'data': InkStroke.encodeList([
              InkStroke(pts: [0.9, 0.9], color: 0xFF0000FF, width: 5.0),
            ]),
            'updated_at': '2025-02-03T00:00:00',
          }
        ],
      });

      // 两设备批注共存
      final all = await (await db.database)
          .rawQuery('SELECT device_id FROM question_annotations');
      expect(all.length, 2);

      // 刷题页只显示本机批注（他端保留但不显示）
      final local = await AnnotationService.instance.load(qid);
      expect(local.length, 1);
      expect(local.first.color, 0xFF212121);

      // 本机保存不覆盖他端，他端重复推送也不覆盖本机
      await AnnotationService.instance.save(qid, [
        InkStroke(pts: [0.3, 0.3, 0.4, 0.4], color: 0xFF212121, width: 2.0),
      ]);
      await repo.importSnapshot({
        'device_id': remoteDevice,
        'banks': <Map<String, dynamic>>[],
        'questions': <Map<String, dynamic>>[],
        'sessions': <Map<String, dynamic>>[],
        'answer_records': <Map<String, dynamic>>[],
        'error_book': <Map<String, dynamic>>[],
        'annotations': [
          {
            'question_uid': questionUid,
            'device_id': remoteDevice,
            'data': InkStroke.encodeList([
              InkStroke(pts: [0.8, 0.8], color: 0xFF00FF00, width: 5.0),
            ]),
            'updated_at': '2025-02-04T00:00:00',
          }
        ],
      });
      final after = await (await db.database).rawQuery(
          'SELECT device_id, data FROM question_annotations ORDER BY device_id');
      expect(after.length, 2); // 仍各一行，互不覆盖
      final localAfter = await AnnotationService.instance.load(qid);
      expect(localAfter.first.pts.first, closeTo(0.3, 1e-9)); // 本机最新笔迹
    });

    test('错题按 (题,设备) 共存；作答记录按 uid 合并并映射本地外键', () async {
      DeviceService.instance.overrideDeviceId('device-a');
      final db = DatabaseService.instance;
      final repo = SyncRepository();
      final bankId = await db.insertBank(
          QuestionBank(name: '错题库', createdAt: '2025-02-01T00:00:00'));
      await db.insertQuestions([
        Question(
            bankId: bankId,
            title: 'q',
            correctAnswer: 'A',
            createdAt: '2025-02-01T00:00:00'),
      ]);
      final qid = (await db.getQuestionsByBank(bankId)).first.id!;
      final questionUid = (await (await db.database)
              .rawQuery('SELECT uid FROM questions WHERE id = ?', [qid]))
          .first['uid'] as String;

      await db.addToErrorBook(qid); // 本机收藏

      // 对端会话 + 作答 + 同一题错题
      final remoteSessionUid = 'sess-uid-1';
      await repo.importSnapshot({
        'device_id': remoteDevice,
        'banks': <Map<String, dynamic>>[],
        'questions': <Map<String, dynamic>>[],
        'sessions': [
          {
            'uid': remoteSessionUid,
            'bank_ids': '',
            'mode': 'single',
            'total_questions': 1,
            'correct_count': 0,
            'wrong_count': 1,
            'start_time': '2025-02-02T10:00:00',
            'end_time': '2025-02-02T10:05:00',
            'duration_seconds': 300,
            'source': 'real',
          }
        ],
        'answer_records': [
          {
            'uid': 'rec-uid-1',
            'question_uid': questionUid,
            'session_uid': remoteSessionUid,
            'user_answer': 'B',
            'is_correct': 0,
            'ai_analysis': null,
            'answered_at': '2025-02-02T10:03:00',
            'hidden': 0,
            'source': 'real',
            'origin_device': remoteDevice,
          }
        ],
        'error_book': [
          {
            'uid': 'err-uid-1',
            'question_uid': questionUid,
            'origin_device': remoteDevice,
            'added_at': '2025-02-02T10:04:00',
          }
        ],
        'annotations': <Map<String, dynamic>>[],
      });

      // 错题共存：本机 + 对端同一题各一行
      final errors = await (await db.database).rawQuery(
          'SELECT origin_device FROM error_book ORDER BY origin_device');
      expect(errors.length, 2);
      expect(errors.map((e) => e['origin_device']).toList(),
          ['device-a', remoteDevice]);

      // 本机移出错题本不误删他端记录
      await db.removeFromErrorBook(qid);
      final afterRemove = await (await db.database)
          .rawQuery('SELECT origin_device FROM error_book');
      expect(afterRemove.length, 1);
      expect(afterRemove.first['origin_device'], remoteDevice);
      expect(await db.isInErrorBook(qid), isFalse); // 本机状态已取消

      // 作答记录：uid 映射本地题目/会话，统计口径计入
      final raw = await (await db.database).rawQuery(
          'SELECT question_id, session_id, origin_device FROM answer_records');
      expect(raw.length, 1);
      expect(raw.first['question_id'], qid);
      expect(raw.first['session_id'], isNotNull); // 会话已按 uid 落地
      expect(raw.first['origin_device'], remoteDevice);
      final stats = await db.getQuestionStats(qid);
      expect(stats['total'], 1);

      // 重复导入幂等（错题不再新增、作答不新增）
      await repo.importSnapshot({
        'device_id': remoteDevice,
        'banks': <Map<String, dynamic>>[],
        'questions': <Map<String, dynamic>>[],
        'sessions': [
          {
            'uid': remoteSessionUid,
            'bank_ids': '',
            'mode': 'single',
            'total_questions': 1,
            'correct_count': 0,
            'wrong_count': 1,
            'start_time': '2025-02-02T10:00:00',
            'end_time': '2025-02-02T10:05:00',
            'duration_seconds': 300,
            'source': 'real',
          }
        ],
        'answer_records': [
          {
            'uid': 'rec-uid-1',
            'question_uid': questionUid,
            'session_uid': remoteSessionUid,
            'user_answer': 'B',
            'is_correct': 0,
            'answered_at': '2025-02-02T10:03:00',
            'hidden': 0,
            'source': 'real',
            'origin_device': remoteDevice,
          }
        ],
        'error_book': [
          {
            'uid': 'err-uid-1',
            'question_uid': questionUid,
            'origin_device': remoteDevice,
            'added_at': '2025-02-02T10:04:00',
          }
        ],
        'annotations': <Map<String, dynamic>>[],
      });
      expect(
          (await (await db.database)
                  .rawQuery('SELECT COUNT(*) AS c FROM answer_records'))
              .first['c'],
          1);
      expect(
          (await (await db.database)
                  .rawQuery('SELECT COUNT(*) AS c FROM error_book'))
              .first['c'],
          1);
      expect(
          (await (await db.database)
                  .rawQuery('SELECT COUNT(*) AS c FROM quiz_sessions'))
              .first['c'],
          1);
    });

    test('导出快照：uid/bank_uid 关联、bank_ids 按 uid 对应、模拟数据不同步', () async {
      DeviceService.instance.overrideDeviceId('device-a');
      final db = DatabaseService.instance;
      final repo = SyncRepository();
      final bankId = await db.insertBank(
          QuestionBank(name: '导出库', createdAt: '2025-02-01T00:00:00'));
      await db.insertQuestions([
        Question(
            bankId: bankId,
            title: 'q',
            correctAnswer: 'A',
            createdAt: '2025-02-01T00:00:00'),
      ]);
      final q = (await db.getQuestionsByBank(bankId)).first;
      final bankUid = (await (await db.database).rawQuery(
              'SELECT uid FROM question_banks WHERE id = ?', [bankId]))
          .first['uid'] as String;

      // 完成的真实会话（bank_ids 本地 id）+ 模拟会话（不应导出）
      await db.insertSession(QuizSession(
        bankIds: '$bankId',
        mode: 'single',
        totalQuestions: 1,
        startTime: '2025-02-02T10:00:00',
        endTime: '2025-02-02T10:05:00',
      ));
      final simId = await db.insertSession(QuizSession(
        bankIds: 'simulation',
        mode: 'single',
        totalQuestions: 1,
        startTime: '2025-02-03T10:00:00',
        endTime: '2025-02-03T10:05:00',
      ));
      await (await db.database).update(
          'quiz_sessions', {'source': 'simulation'},
          where: 'id = ?', whereArgs: [simId]);
      await db.insertAnswerRecord(AnswerRecord(
        questionId: q.id!,
        isCorrect: true,
        userAnswer: 'A',
        answeredAt: '2025-02-02T10:03:00',
      ));

      final snap = await repo.exportSnapshot();
      expect(snap['device_id'], 'device-a');
      final banks = snap['banks'] as List;
      expect(banks.length, 1);
      expect(banks.first['uid'], bankUid);
      final questions = snap['questions'] as List;
      expect(questions.first['bank_uid'], bankUid);
      // bank_ids 按 uid 对应（本地数字 id 已替换）
      final sessions = snap['sessions'] as List;
      expect(sessions.length, 1); // 模拟会话不导出
      expect(sessions.first['bank_ids'], bankUid);
      // 作答记录带 question_uid + origin_device
      final records = snap['answer_records'] as List;
      expect(
          records.first['question_uid'],
          (await (await db.database)
                  .rawQuery('SELECT uid FROM questions WHERE id = ?', [q.id]))
              .first['uid']);
      expect(records.first['origin_device'], 'device-a');
    });
  });

  group('设备发现（信标）', () {
    test('信标报文不再携带 device_id（P1-5：嗅到信标也推不出识别码）', () {
      const realId = 'dev-1-secret-device-id';
      final raw = SyncBeacon(
        deviceId: realId,
        token: SyncBeacon.newToken(),
        deviceName: '猫卷-Android',
        port: 51630,
      ).encode();

      // 报文里根本没有 device_id 字段，也没有那串真实值
      expect(raw.contains('device_id'), isFalse,
          reason: '明文广播 device_id 等于把识别码送出去');
      expect(raw.contains(realId), isFalse, reason: '不能把真实设备 id 写进广播');
      expect(jsonDecode(raw), isA<Map>());
      expect(
          (jsonDecode(raw) as Map).containsKey(SyncBeacon.tokenField), isTrue);
      // 真值只留在内存对象里，不进报文（发现层用它忽略自己的回环）
      expect(
          const SyncBeacon(deviceId: realId, deviceName: 'x', port: 1).deviceId,
          realId);
    });

    test('信标编解码往返 + 他应用/垃圾数据拒绝', () {
      final token = SyncBeacon.newToken();
      final raw =
          SyncBeacon(token: token, deviceName: '猫卷-Android', port: 51630)
              .encode();
      final decoded = SyncBeacon.decode(raw);
      expect(decoded, isNotNull);
      // 解码得到的是匿名对端标识（用于去重），不是真实 device_id
      expect(decoded!.deviceId, token);
      expect(decoded.token, token);
      expect(decoded.deviceName, '猫卷-Android');
      expect(decoded.port, 51630);

      expect(SyncBeacon.decode('{"app":"other_app"}'), isNull);
      expect(SyncBeacon.decode('garbage'), isNull);
      expect(SyncBeacon.decode(''), isNull);
      // 非法端口拒绝；没有任何标识的报文也拒绝
      expect(
          SyncBeacon.decode(
              '{"app":"flashcard_sync","peer_token":"x","port":0}'),
          isNull);
      expect(SyncBeacon.decode('{"app":"flashcard_sync","port":1}'), isNull);
    });

    test('兼容旧报文：能解出匿名标识，但不把旧 device_id 当身份', () {
      final decoded = SyncBeacon.decode(
          '{"app":"flashcard_sync","v":1,"device_id":"old-plain-id",'
          '"device_name":"老版本","port":51630}');
      expect(decoded, isNotNull);
      expect(decoded!.deviceName, '老版本');
      // 只当匿名标识用；本机校验已改成白名单 + 签名，旧 id 不再能换来数据
      expect(decoded.deviceId, 'old-plain-id');
    });

    test('设备去重：同设备重复信标不新增；自己信标忽略', () {
      final discovery = SyncDiscovery();
      final selfToken = SyncBeacon.newToken();
      discovery.selfDeviceIdForTest = selfToken;
      var discovered = 0;
      var changed = 0;
      discovery.onPeerDiscovered = (_) => discovered++;
      discovery.onPeersChanged = () => changed++;

      final peerToken = SyncBeacon.newToken();
      final peerBeacon =
          SyncBeacon(token: peerToken, deviceName: '平板', port: 51630);
      discovery.handleDatagram(
          Uint8List.fromList(utf8.encode(peerBeacon.encode())),
          InternetAddress('192.168.1.2'));
      expect(discovery.peers.length, 1);
      expect(discovered, 1);
      expect(changed, 1);
      expect(discovery.peers.first.deviceId, peerToken);

      // 重复信标：去重（仅刷新 lastSeen），不重复触发发现
      discovery.handleDatagram(
          Uint8List.fromList(utf8.encode(peerBeacon.encode())),
          InternetAddress('192.168.1.2'));
      expect(discovery.peers.length, 1);
      expect(discovered, 1);

      // 自己的信标回环忽略
      final selfBeacon =
          SyncBeacon(token: selfToken, deviceName: '本机', port: 51630);
      discovery.handleDatagram(
          Uint8List.fromList(utf8.encode(selfBeacon.encode())),
          InternetAddress('192.168.1.1'));
      expect(discovery.peers.length, 1);

      // 改名触发变更通知
      final renamed =
          SyncBeacon(token: peerToken, deviceName: '平板-新名', port: 51630);
      discovery.handleDatagram(
          Uint8List.fromList(utf8.encode(renamed.encode())),
          InternetAddress('192.168.1.2'));
      expect(discovery.peers.length, 1);
      expect(discovery.peers.first.deviceName, '平板-新名');
      expect(changed, 2);
    });
  });

  group('同步服务端（SyncServer）', () {
    /// 2026-10-08：接口新增识别码门禁（用户要求「以免将数据同步到不想同步
    /// 的设备里面」），测试统一注入校验器并携带请求头。
    /// 2026-10-14 P1-5：新增请求签名校验（body 完整性 + 防重放）；
    /// 这里模拟对端：用同一个码派生签名，缺签名/改 body 一律 403 且不合并。
    const code = 'TESTCODE1234';

    /// 按 P1-5 口径给请求签好名（模拟真实对端）
    Map<String, String> signedHeaders({
      required String method,
      required String path,
      required String body,
      String scope = 'full',
      String codeUsed = code,
      String? signature,
      String? timestamp,
      String? nonce,
    }) {
      final (ts, nonceValue) = SyncCode.newSignatureStamp();
      final tsUsed = timestamp ?? ts;
      final nonceUsed = nonce ?? nonceValue;
      return {
        SyncServer.codeHeader: codeUsed,
        SyncServer.scopeHeader: scope,
        SyncServer.timestampHeader: tsUsed,
        SyncServer.nonceHeader: nonceUsed,
        SyncServer.signatureHeader: signature ??
            SyncCode.signExchange(
              code: codeUsed,
              method: method,
              path: path,
              scope: scope,
              timestamp: tsUsed,
              nonce: nonceUsed,
              body: utf8.encode(body),
            ),
      };
    }

    /// 起一个绑在回环上的服务端：测试客户端连 127.0.0.1，绑定地址必须一致
    /// （P1-5 起服务端默认绑本机局域网 IPv4 + 回环，不再是无条件 anyIPv4）
    Future<SyncServer> startLoopbackServer({
      Future<void> Function(Map<String, dynamic>)? onReceived,
      Future<Map<String, dynamic>> Function({required bool banksOnly})?
          snapshot,
    }) async {
      final server = SyncServer();
      await server.start(
        onReceived: onReceived ?? (snap) async {},
        snapshot: snapshot ??
            ({required bool banksOnly}) async => {'device_id': 'self'},
        bindAddress: InternetAddress.loopbackIPv4,
      );
      return server;
    }

    /// 服务端侧的校验：出示的码等于 [code] 就接受，签名用同一个码验
    void installVerifier(SyncServer server) {
      server.verifyCode =
          (presented, {String sourceIp = ''}) => presented == code;
      server.signatureVerifier = ({
        required String method,
        required String path,
        required String scope,
        required String signature,
        required String timestamp,
        required String nonce,
        required List<int> body,
      }) =>
          SyncCode.verifyExchange(
            code: code,
            presentedSignature: signature,
            method: method,
            path: path,
            scope: scope,
            timestamp: timestamp,
            nonce: nonce,
            body: body,
          );
    }

    test('exchange 接口：收对端快照合并、响应返回本机快照', () async {
      Map<String, dynamic>? received;
      var lastBanksOnly = false;
      final server = await startLoopbackServer(
        onReceived: (snap) async => received = snap,
        snapshot: ({required bool banksOnly}) async {
          lastBanksOnly = banksOnly;
          return {'device_id': 'self', 'banks': <dynamic>[]};
        },
      );
      installVerifier(server);
      expect(server.port, greaterThan(0));

      final client = http.Client();
      try {
        final peerSnap = {
          'device_id': 'peer-x',
          'banks': [
            {'uid': 'b1', 'name': '对端库', 'question_count': 3}
          ],
        };
        final peerBody = jsonEncode(peerSnap);
        final resp = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST', path: '/sync/exchange', body: peerBody),
          },
          body: peerBody,
        );
        expect(resp.statusCode, 200);
        // 对端数据已交给合并回调
        expect(received, isNotNull);
        expect(received!['device_id'], 'peer-x');
        // 响应体是本机快照（对端据此合并，一次请求双向同步）
        final body =
            jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        expect(body['device_id'], 'self');
        expect(lastBanksOnly, isFalse, reason: '默认是整库同步');

        // info 接口返回设备信息（带签名的探测请求）
        const infoPath = '/sync/info';
        final info = await client.get(
            Uri.parse('http://127.0.0.1:${server.port}$infoPath'),
            headers: signedHeaders(
                method: 'GET', path: infoPath, body: '', scope: 'full'));
        expect(info.statusCode, 200);
        expect((jsonDecode(utf8.decode(info.bodyBytes)) as Map)['device_name'],
            isNotNull);

        // 非法 body（签名对得上、内容不是 JSON）拒绝
        const badBody = 'not json';
        final bad = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST', path: '/sync/exchange', body: badBody),
          },
          body: badBody,
        );
        expect(bad.statusCode, 400);
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('P1-5：body 不带签名 / 签名不符 / 被篡改 / 时间戳过期，一律 403 且不合并', () async {
      var mergeCalls = 0;
      final server = await startLoopbackServer(
        onReceived: (snap) async => mergeCalls++,
      );
      installVerifier(server);
      final uri = Uri.parse('http://127.0.0.1:${server.port}/sync/exchange');
      const body = '{"device_id":"peer","banks":[]}';

      final client = http.Client();
      try {
        // ① 码对但完全没有签名头
        final unsigned = await client.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            SyncServer.codeHeader: code,
          },
          body: body,
        );
        expect(unsigned.statusCode, 403);

        // ② 签名是乱写的
        final forged = await client.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST',
                path: '/sync/exchange',
                body: body,
                signature: 'deadbeef' * 8),
          },
          body: body,
        );
        expect(forged.statusCode, 403);

        // ③ 用别的码签的名
        final wrongKey = await client.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST',
                path: '/sync/exchange',
                body: body,
                codeUsed: 'OTHERCODE9999'),
          },
          body: body,
        );
        expect(wrongKey.statusCode, 403);

        // ④ 签名有效但 body 被改（签名只对原 body 有效 → 完整性校验生效）
        final tampered = await client.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST',
                path: '/sync/exchange',
                body: '{"device_id":"peer","banks":[1]}'),
          },
          body: body,
        );
        expect(tampered.statusCode, 403);

        // ⑤ 时间戳过期（旧的合法签名重放）
        final oldTs =
            '${DateTime.now().subtract(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000}';
        final expired = await client.post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST',
                path: '/sync/exchange',
                body: body,
                timestamp: oldTs),
          },
          body: body,
        );
        expect(expired.statusCode, 403);

        expect(mergeCalls, 0, reason: '签名不过的请求绝不允许触发合并');
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('识别码门禁：没带码 / 带错码一律 403，且不触发合并', () async {
      var mergeCalls = 0;
      final server = await startLoopbackServer(
        onReceived: (snap) async => mergeCalls++,
      );
      installVerifier(server);

      final client = http.Client();
      try {
        final uri = Uri.parse('http://127.0.0.1:${server.port}/sync/exchange');

        // ① 完全不带识别码
        final none = await client.post(uri, body: jsonEncode({'a': 1}));
        expect(none.statusCode, 403);

        // ② 带错的识别码（签名按错码算也对不上）
        const wrongBody = '{"a":1}';
        final wrong = await client.post(uri,
            headers: {
              'Content-Type': 'application/json',
              ...signedHeaders(
                  method: 'POST',
                  path: '/sync/exchange',
                  body: wrongBody,
                  codeUsed: 'WRONG-CODE'),
            },
            body: wrongBody);
        expect(wrong.statusCode, 403);

        // ③ 探测接口同样要码（不对陌生设备开口）
        final info = await client
            .get(Uri.parse('http://127.0.0.1:${server.port}/sync/info'));
        expect(info.statusCode, 403);

        // 被拒的请求不该落任何数据
        expect(mergeCalls, 0);
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('未注入校验器时默认拒绝（漏接线不能变成不设防）', () async {
      final server = await startLoopbackServer();
      final client = http.Client();
      try {
        final resp = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {SyncServer.codeHeader: code},
          body: jsonEncode({'a': 1}),
        );
        expect(resp.statusCode, 403);
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('P1-5：绑定指定地址（不再无条件 anyIPv4）且该地址真能提供服务', () async {
      final server = await startLoopbackServer();
      installVerifier(server);
      expect(server.bindAddress?.address, '127.0.0.1',
          reason: '按传入地址绑定，而不是通配 anyIPv4');
      expect(server.boundAddresses, contains('127.0.0.1'));

      final client = http.Client();
      try {
        const body = '{"device_id":"peer"}';
        final resp = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST', path: '/sync/exchange', body: body),
          },
          body: body,
        );
        expect(resp.statusCode, 200, reason: '绑定地址上应正常服务');
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('P1-5：来源不在已配对范围（非本网段）时 403，且不触发合并', () async {
      var mergeCalls = 0;
      final server = await startLoopbackServer(
        onReceived: (snap) async => mergeCalls++,
      );
      // 模拟 SyncAuthGate 的判定：只放行来自 192.168.1.x 的来源；
      // 回环客户端（本机）不在放行名单 → 必须 403。
      // 「非本机网段一律拒」的完整口径由 sync_code_test 的 SyncAuthGate 用例覆盖，
      // 这里验证服务端确实把 sourceIp 交给校验器并按结果拒绝。
      server.verifyCode = (presented, {String sourceIp = ''}) =>
          presented == code && sourceIp.startsWith('192.168.1.');
      server.signatureVerifier = ({
        required String method,
        required String path,
        required String scope,
        required String signature,
        required String timestamp,
        required String nonce,
        required List<int> body,
      }) =>
          SyncCode.verifyExchange(
            code: code,
            presentedSignature: signature,
            method: method,
            path: path,
            scope: scope,
            timestamp: timestamp,
            nonce: nonce,
            body: body,
          );

      final client = http.Client();
      try {
        const body = '{"device_id":"stranger"}';
        final resp = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST', path: '/sync/exchange', body: body),
          },
          body: body,
        );
        expect(resp.statusCode, 403, reason: '来源不在放行范围时必须拒绝');
        expect(mergeCalls, 0, reason: '来源被拒时绝不能合并');
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('仅题库范围：请求头声明 banks 时只回题库快照', () async {
      Map<String, dynamic>? received;
      var banksOnlySeen = false;
      final server = await startLoopbackServer(
        onReceived: (snap) async => received = snap,
        snapshot: ({required bool banksOnly}) async {
          banksOnlySeen = banksOnly;
          return {
            'device_id': 'self',
            'scope': banksOnly ? 'banks' : 'full',
            'banks': <dynamic>[],
            'sessions': banksOnly
                ? <dynamic>[]
                : [
                    {'uid': 's1'}
                  ],
          };
        },
      );
      installVerifier(server);

      final client = http.Client();
      try {
        const banksBody = '{"device_id":"peer-x"}';
        final resp = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            ...signedHeaders(
                method: 'POST',
                path: '/sync/exchange',
                body: banksBody,
                scope: 'banks'),
          },
          body: banksBody,
        );
        expect(resp.statusCode, 200);
        expect(banksOnlySeen, isTrue, reason: '请求方声明 banks 时不应回整库');
        final body =
            jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        expect(body['scope'], 'banks');
        expect(body['sessions'], isEmpty, reason: '仅题库时不能带刷题记录');
        expect(received, isNotNull);
      } finally {
        client.close();
        await server.stop();
      }
    });
  });

  // ══════════ t26 跨端一致性：两条配对路径的端到端交换 ══════════
  //
  // 真实分工：发起方 A 出示的是**对端 B 的码**，所以 B 收到的 `X-Sync-Code`
  // 就是 B 自己的设备码。t4 曾把这种请求一律拒掉 → 设备码配对必然 403。
  // 这组用例用「真服务端 + 真 SyncAuthGate + 真签名校验 + 真 loopback 客户端」
  // 钉住两条配对路径，避免以后单侧重构又打断另一条。
  group('t26 跨端一致性：设备码 / 临时码两条配对路径', () {
    const deviceA = 't26-device-a';
    const deviceB = 't26-device-b';
    final codeA = SyncCode.deviceCodeOf(deviceA);
    final codeB = SyncCode.deviceCodeOf(deviceB);

    /// B 这台设备起服务端：本机码 = codeB，白名单里有配对时录入的 codeA；
    /// 校验链全部走真实实现（闸门 + 签名），只有网段用测试前缀固定。
    Future<SyncServer> startReceiverB({
      required SyncAuthGate gate,
      Future<void> Function(Map<String, dynamic>)? onReceived,
    }) async {
      final server = SyncServer();
      await server.start(
        onReceived: onReceived ?? (snap) async {},
        snapshot: ({required bool banksOnly}) async => {'device_id': deviceB},
        bindAddress: InternetAddress.loopbackIPv4,
      );
      server.verifyCode = (presented, {String sourceIp = ''}) {
        final decision =
            gate.authorize(presented: presented, sourceIp: sourceIp);
        if (decision.invalidatedTempCode) server.tempCodeRevoked = true;
        return decision.ok;
      };
      server.signatureVerifier = ({
        required String method,
        required String path,
        required String scope,
        required String signature,
        required String timestamp,
        required String nonce,
        required List<int> body,
      }) {
        // 接收端用「落在闸门放行范围内的码」验签：先试本机码，再试临时码
        for (final candidate in [codeB, gate.tempCode]) {
          if (candidate.isEmpty) continue;
          final failure = SyncCode.verifyExchange(
            code: candidate,
            presentedSignature: signature,
            method: method,
            path: path,
            scope: scope,
            timestamp: timestamp,
            nonce: nonce,
            body: body,
          );
          if (failure == null) {
            return gate.acceptNonce(nonce) ? null : 'nonce replayed';
          }
        }
        return 'signature mismatch';
      };
      server.challengeResponder = (clientNonce, {String sourceIp = ''}) {
        if (!gate.isSourceAllowed(sourceIp)) return null;
        final (_, serverNonce) = SyncCode.newSignatureStamp();
        final proofs = <String>[
          for (final candidate in [codeB, gate.tempCode])
            if (candidate.isNotEmpty)
              SyncCode.signChallenge(
                code: candidate,
                clientNonce: clientNonce,
                serverNonce: serverNonce,
              ),
        ];
        final revoked = gate.lastRevokedTempCode;
        final revokedProofs = <String>[
          if (revoked != null && revoked.isNotEmpty)
            SyncCode.signChallenge(
              code: revoked,
              clientNonce: clientNonce,
              serverNonce: serverNonce,
            ),
        ];
        return {
          'server_nonce': serverNonce,
          'proofs': proofs,
          if (revokedProofs.isNotEmpty) 'revoked_proofs': revokedProofs,
        };
      };
      return server;
    }

    SyncAuthGate receiverGate({
      String tempCode = '',
      DateTime? expiry,
      Set<String> localPrefixes = const {'127.0.0'},
    }) {
      // 闸门在构造时缓存本机网段，所以「先设前缀、再建闸门」才有效；
      // 需要模拟异网段来源时传 localPrefixes 换掉它（不能建完再改）。
      SyncAuthGate.overrideLocalPrefixesForTest(localPrefixes);
      return SyncAuthGate()
        ..deviceCode = codeB
        ..trustPeerCode(codeA)
        ..setTempCode(tempCode, expiry);
    }

    tearDown(() => SyncAuthGate.overrideLocalPrefixesForTest(null));

    /// A 向 B 发起一次交换（出示 [presentedCode]，签名同用该码）
    Future<http.Response> postExchange(
      http.Client client,
      int port, {
      required String presentedCode,
      String body = '{"device_id":"t26-device-a","banks":[]}',
    }) {
      final (ts, nonce) = SyncCode.newSignatureStamp();
      return client.post(
        Uri.parse('http://127.0.0.1:$port/sync/exchange'),
        headers: {
          'Content-Type': 'application/json',
          SyncServer.codeHeader: presentedCode,
          SyncServer.scopeHeader: 'full',
          SyncServer.timestampHeader: ts,
          SyncServer.nonceHeader: nonce,
          SyncServer.signatureHeader: SyncCode.signExchange(
            code: presentedCode,
            method: 'POST',
            path: '/sync/exchange',
            scope: 'full',
            timestamp: ts,
            nonce: nonce,
            body: utf8.encode(body),
          ),
        },
        body: body,
      );
    }

    test('设备码配对：A 出示 B 的设备码 → 200 且真实合并（复现已修）', () async {
      var mergeCalls = 0;
      final server = await startReceiverB(
        gate: receiverGate(),
        onReceived: (snap) async => mergeCalls++,
      );
      final client = http.Client();
      try {
        // A 配对时录入的是 B 的码；发请求出示的也是 B 的码
        final resp =
            await postExchange(client, server.port, presentedCode: codeB);
        expect(resp.statusCode, 200, reason: '接收端收到的正是自己的设备码，必须放行（t26）');
        expect(mergeCalls, 1, reason: '放行后确实走合并回调');
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('临时码配对：A 出示 B 的临时码 → 200 且真实合并（未被回归破坏）', () async {
      // 有效期必须相对「现在」算：写死过去的时间等于测一条已过期的码
      final expiry = DateTime.now().add(const Duration(minutes: 5));
      var mergeCalls = 0;
      final server = await startReceiverB(
        gate: receiverGate(tempCode: '12345678', expiry: expiry),
        onReceived: (snap) async => mergeCalls++,
      );
      final client = http.Client();
      try {
        final resp =
            await postExchange(client, server.port, presentedCode: '12345678');
        expect(resp.statusCode, 200, reason: '临时码分享路径必须继续可用');
        expect(mergeCalls, 1);
      } finally {
        client.close();
        await server.stop();
      }
    });

    test('安全不倒退：签名对不上 / 非放行来源 / 陌生码，仍一律 403 且不合并', () async {
      var mergeCalls = 0;
      final server = await startReceiverB(
        gate: receiverGate(),
        onReceived: (snap) async => mergeCalls++,
      );
      final client = http.Client();
      try {
        // ① 码对，但签名用另一个码算（篡改者不知道门禁码）
        const body = '{"device_id":"t26-device-a","banks":[]}';
        final (ts, nonce) = SyncCode.newSignatureStamp();
        final forged = await client.post(
          Uri.parse('http://127.0.0.1:${server.port}/sync/exchange'),
          headers: {
            'Content-Type': 'application/json',
            SyncServer.codeHeader: codeB,
            SyncServer.scopeHeader: 'full',
            SyncServer.timestampHeader: ts,
            SyncServer.nonceHeader: nonce,
            SyncServer.signatureHeader: SyncCode.signExchange(
              code: codeA, // 错密钥
              method: 'POST',
              path: '/sync/exchange',
              scope: 'full',
              timestamp: ts,
              nonce: nonce,
              body: utf8.encode(body),
            ),
          },
          body: body,
        );
        expect(forged.statusCode, 403, reason: '签名必须用出示的码派生');

        // ② 陌生码（既非本机码、非白名单、非临时码）
        final stranger = await postExchange(client, server.port,
            presentedCode: 'STRANGER1234567');
        expect(stranger.statusCode, 403);

        // ③ 非放行来源：把「是否在本机局域网内」判定接管成「只认 10.99.99 段」，
        //    于是回环来源（同机测试无法真的换源地址）会被判为异网段而拒绝。
        //    不能靠 overrideLocalPrefixesForTest 做到这点：回环地址在 _withinLan
        //    里天然算本机，整段覆盖才是唯一可靠的模拟。
        SyncAuthGate.overrideWithinLanForTest =
            (ip) => ip.startsWith('10.99.99.');
        final outsideServer = await startReceiverB(gate: receiverGate());
        try {
          final outside = await postExchange(client, outsideServer.port,
              presentedCode: codeB);
          expect(outside.statusCode, 403, reason: '来源不在本机网段时即使码对也必须拒');
        } finally {
          SyncAuthGate.overrideWithinLanForTest = null;
          await outsideServer.stop();
        }

        expect(mergeCalls, 0, reason: '任何被拒的请求都不得触发合并');
      } finally {
        client.close();
        await server.stop();
      }
    });
  });

  // ══════════ F5：临时码作废时两端口径一致（t38）══════════
  //
  // 语义（选定的一种，理由写在每个断言旁）：
  // 作废永远只发生在**临时码的持有方**（也就是接收端 / 出码方）身上；发起方
  // 只是用它连过去，它自己的临时码不该因此被清掉。因此：
  // - 接收端：码被清空 + 提示「临时码因连续认证失败已作废，请重新生成」；
  // - 发送端：自己的码**保持不动**，提示「对端临时码已作废，请让其重新生成」；
  // - 两端说的是同一件事（谁的码失效了），不再各说各话。
  //
  // 这组用例走**真 HTTP + 真闸门 + 真引擎发送端**（SyncEngine.syncWith），
  // 而不是分别单测两侧，避免「单侧都对、合起来矛盾」再次发生。
  group('t38 F5：临时码作废的两端口径', () {
    const deviceB = 'f5-receiver';
    const deviceA = 'f5-sender';
    final codeB = SyncCode.deviceCodeOf(deviceB);
    final codeA = SyncCode.deviceCodeOf(deviceA);

    /// 接收端 B：把闸门接到真服务端上（与引擎里的接线口径一致）
    Future<SyncServer> startReceiverB(SyncAuthGate gate) async {
      final server = SyncServer();
      await server.start(
        onReceived: (snap) async {},
        snapshot: ({required bool banksOnly}) async => {'device_id': deviceB},
        bindAddress: InternetAddress.loopbackIPv4,
      );
      server.verifyCode = (presented, {String sourceIp = ''}) {
        final decision =
            gate.authorize(presented: presented, sourceIp: sourceIp);
        // 与 sync_engine 的接线一致：只有「本次出示的码就是本机当前临时码」
        // 那一次才置位（否则别人的垃圾请求会连累本机分享中的码）；此外，
        // 若这个码是本机刚作废的那个，也要如实回一个「已作废」信号（F5）。
        if (decision.invalidatedTempCode &&
            gate.tempCode.isNotEmpty &&
            SyncCode.normalize(presented) ==
                SyncCode.normalize(gate.tempCode)) {
          server.tempCodeRevoked = true;
        } else if (gate.wasTempCodeRevoked(presented)) {
          server.tempCodeRevoked = true;
        }
        return decision.ok;
      };
      server.signatureVerifier = ({
        required String method,
        required String path,
        required String scope,
        required String signature,
        required String timestamp,
        required String nonce,
        required List<int> body,
      }) {
        for (final candidate in [codeB, gate.tempCode]) {
          if (candidate.isEmpty) continue;
          final failure = SyncCode.verifyExchange(
            code: candidate,
            presentedSignature: signature,
            method: method,
            path: path,
            scope: scope,
            timestamp: timestamp,
            nonce: nonce,
            body: body,
          );
          if (failure == null) {
            return gate.acceptNonce(nonce) ? null : 'nonce replayed';
          }
        }
        return 'signature mismatch';
      };
      server.challengeResponder = (clientNonce, {String sourceIp = ''}) {
        if (!gate.isSourceAllowed(sourceIp)) return null;
        final (_, serverNonce) = SyncCode.newSignatureStamp();
        final proofs = <String>[
          for (final candidate in [codeB, gate.tempCode])
            if (candidate.isNotEmpty)
              SyncCode.signChallenge(
                code: candidate,
                clientNonce: clientNonce,
                serverNonce: serverNonce,
              ),
        ];
        final revoked = gate.lastRevokedTempCode;
        final revokedProofs = <String>[
          if (revoked != null && revoked.isNotEmpty)
            SyncCode.signChallenge(
              code: revoked,
              clientNonce: clientNonce,
              serverNonce: serverNonce,
            ),
        ];
        return {
          'server_nonce': serverNonce,
          'proofs': proofs,
          if (revokedProofs.isNotEmpty) 'revoked_proofs': revokedProofs,
        };
      };
      return server;
    }

    SyncAuthGate receiverGate({String tempCode = '', DateTime? expiry}) {
      SyncAuthGate.overrideLocalPrefixesForTest({'127.0.0'});
      return SyncAuthGate()
        ..deviceCode = codeB
        ..trustPeerCode(codeA)
        ..setTempCode(tempCode, expiry);
    }

    /// 显式作废本机临时码。
    ///
    /// 自动作废已在 2026-11 移除：全局失败计数触发作废会被同网段任何人用
    /// 垃圾请求利用（DoS）。这里直接调闸门的显式作废入口，保留对「对端
    /// 码被作废时发送端如何提示」的覆盖。
    Future<void> exhaustTempCode(SyncAuthGate gate) async {
      gate.invalidateTempCode();
    }

    tearDown(() => SyncAuthGate.overrideLocalPrefixesForTest(null));

    test('接收端作废自己的码后：发送端自己的码保持不动，且提示指向对端', () async {
      const temp = '12345678';
      final gate = receiverGate(
          tempCode: temp,
          expiry: DateTime.now().add(const Duration(minutes: 5)));
      final server = await startReceiverB(gate);

      // A 配对用的是 B 的临时码 → 出示并用于签名的都是这个码
      final engine = SyncEngine.forTest(
        discovery: SyncDiscovery(),
        server: SyncServer(),
        repository: SyncRepository(),
        isAndroid: () => false,
      );
      addTearDown(engine.stop);
      await engine.start(autoSync: false);
      engine.applyPeerCode(temp);
      // A 自己也在分享一个临时码（不是 B 那个）：用来证明它不该被误清
      engine.generateTempCode();
      final ownTempBefore = engine.tempCode;
      expect(ownTempBefore, isNotEmpty);
      expect(ownTempBefore, isNot(temp), reason: '两台设备各自的临时码不同');

      // 接收端那边因失败累计把自己的临时码作废了（当前实现是闸门全局计数）
      await exhaustTempCode(gate);
      expect(gate.tempCode, isEmpty, reason: '接收端的临时码已被作废');

      final peer = DiscoveredPeer(
        deviceId: 'f5-peer',
        deviceName: '对端',
        ip: '127.0.0.1',
        port: server.port,
        lastSeen: DateTime.now(),
      );
      try {
        final ok = await engine.syncWith(peer, source: '测试');
        expect(ok, isFalse, reason: '临时码已作废，同步应当失败');
        // ① 发送端**不能**清自己的码（它只是用对端的码连过去）
        expect(engine.tempCode, ownTempBefore,
            reason: 'F5：作废的是对端的码，不能把本机正在分享的码一起清掉');
        // ② 提示必须指向真正的作废方
        expect(engine.statusMessage, contains('对端临时码已作废'),
            reason: 'F5：提示要说清楚是谁的码失效了');
        expect(engine.statusMessage, contains('重新生成'));
        expect(engine.statusMessage.contains('本机'), isFalse,
            reason: '不能再说成本机自己的码作废');
      } finally {
        await engine.stop();
        await server.stop();
      }
    });

    test('接收端临时码未作废时：出示对端码被拒也不该清本机码（无 403 头）', () async {
      // 对照：接收端没有作废自己的临时码（只是这个码不对/过期），
      // 服务端 403 里不带 x-sync-temp-code → 发送端同样不该动自己的码。
      final gate = receiverGate(); // 不设临时码
      final server = await startReceiverB(gate);
      final engine = SyncEngine.forTest(
        discovery: SyncDiscovery(),
        server: SyncServer(),
        repository: SyncRepository(),
        isAndroid: () => false,
      );
      addTearDown(engine.stop);
      await engine.start(autoSync: false);
      engine.applyPeerCode('87654321');
      engine.generateTempCode();
      final ownTempBefore = engine.tempCode;

      final peer = DiscoveredPeer(
        deviceId: 'f5-peer-2',
        deviceName: '对端',
        ip: '127.0.0.1',
        port: server.port,
        lastSeen: DateTime.now(),
      );
      try {
        final ok = await engine.syncWith(peer, source: '测试');
        expect(ok, isFalse);
        expect(engine.tempCode, ownTempBefore, reason: '本机码不受对端拒绝影响');
      } finally {
        await engine.stop();
        await server.stop();
      }
    });
  });
}
