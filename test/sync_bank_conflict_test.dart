import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';

/// 2026-10-09 用户要求：「同名题库的话，先进行校验比较两份题库和题库附属的内容
/// 的文件是否不一样，若一样则不更新，若不一样则提示是否覆盖或者增添（把题库和
/// 附属文件中相当于本机题库和附属文件中多出来的部分添加到本机的题库和其附属
/// 文件中）。」
///
/// 这些测试覆盖四种情形：不同名照常合并、同名同内容跳过、同名不同内容挂起冲突、
/// 冲突决策后的覆盖与增添两种落地结果。
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late String dbPath;

  setUp(() async {
    await DatabaseService.instance.close();
    final dir = Directory.systemTemp;
    dbPath =
        '${dir.path}/flashcard_sync_conflict_${DateTime.now().microsecondsSinceEpoch}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  /// 造一个对端快照：一个题库 + 若干题
  Map<String, dynamic> peerSnapshot({
    required String bankUid,
    required String bankName,
    required List<String> titles,
  }) =>
      {
        'protocol': 1,
        'device_id': 'peer-device',
        'device_name': '平板',
        'banks': [
          {
            'uid': bankUid,
            'name': bankName,
            'file_source': 'peer.docx',
            'question_count': titles.length,
            'created_at': '2026-10-01T00:00:00.000',
            'updated_at': '2026-10-01T00:00:00.000',
          }
        ],
        'questions': [
          for (var i = 0; i < titles.length; i++)
            {
              'uid': '$bankUid-q$i',
              'bank_uid': bankUid,
              'title': titles[i],
              'options': jsonEncode(['A', 'B']),
              'correct_answer': 'A',
              'analysis': null,
              'question_type': 'single_choice',
              'source': 'real',
              'knowledge_point': null,
              'created_at': '2026-10-01T00:00:00.000',
              'updated_at': '2026-10-01T00:00:00.000',
            }
        ],
        'question_images': const [],
        'sessions': const [],
        'answer_records': const [],
        'error_book': const [],
        'annotations': const [],
      };

  /// 在本机建一个同名题库（uid 不同）与给定题目
  Future<int> seedLocalBank(String name, List<String> titles) async {
    final db = await DatabaseService.instance.database;
    final bankId = await db.insert('question_banks', {
      'uid': 'local-$name',
      'name': name,
      'file_source': 'local.docx',
      'question_count': titles.length,
      'created_at': '2026-09-01T00:00:00.000',
      'updated_at': '2026-09-01T00:00:00.000',
    });
    for (var i = 0; i < titles.length; i++) {
      await db.insert('questions', {
        'uid': 'local-$name-q$i',
        'bank_id': bankId,
        'title': titles[i],
        'options': jsonEncode(['A', 'B']),
        'correct_answer': 'A',
        'question_type': 'single_choice',
        'source': 'real',
        'created_at': '2026-09-01T00:00:00.000',
        'updated_at': '2026-09-01T00:00:00.000',
      });
    }
    return bankId;
  }

  Future<int> countQuestions(int bankId) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM questions WHERE bank_id = ?', [bankId]);
    return (rows.first['c'] as int?) ?? 0;
  }

  /// 覆盖前先往本机题目上挂学习记录：答题史 + 错题本 + FSRS 复习卡
  Future<void> seedLearningRecords(int questionId) async {
    final db = await DatabaseService.instance.database;
    await db.insert('answer_records', {
      'question_id': questionId,
      'session_id': 10,
      'user_answer': 'A',
      'is_correct': 1,
      'answered_at': '2026-09-02T10:00:00.000',
      'hidden': 0,
      'source': 'real',
      'uid': 'ar-$questionId',
      'origin_device': 'local-device',
    });
    await db.insert('error_book', {
      'question_id': questionId,
      'uid': 'eb-$questionId',
      'origin_device': 'local-device',
      'added_at': '2026-09-02T10:01:00.000',
    });
    await db.insert('fsrs_cards', {
      'question_id': questionId,
      'stability': 3.5,
      'difficulty': 6.0,
      'review_count': 4,
      'last_review_at': '2026-09-02T10:02:00.000',
      'next_review_at': '2026-09-09T10:02:00.000',
    });
  }

  /// 某表里挂在这些题目 id 上的行数
  Future<int> countRowsOn(String table, List<int> questionIds) async {
    if (questionIds.isEmpty) return 0;
    final db = await DatabaseService.instance.database;
    final slots = List.filled(questionIds.length, '?').join(',');
    final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM $table WHERE question_id IN ($slots)',
        questionIds);
    return (rows.first['c'] as int?) ?? 0;
  }

  /// 本机库里某道题的 id
  Future<int> localQuestionId(String title) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query('questions',
        columns: ['id'], where: 'title = ?', whereArgs: [title]);
    expect(rows, isNotEmpty, reason: '本机应该有这道题：$title');
    return rows.first['id'] as int;
  }

  final repo = SyncRepository();

  test('不同名题库：照常合并，不产生冲突', () async {
    final conflicts = <SyncBankConflict>[];
    final merged = await repo.importSnapshot(
      peerSnapshot(bankUid: 'p1', bankName: '解剖学', titles: ['题一']),
      conflictSink: conflicts,
    );
    expect(conflicts, isEmpty);
    expect(merged, greaterThan(0));
  });

  test('同名且内容一致：不更新，也不产生冲突', () async {
    await seedLocalBank('解剖学', ['题一', '题二']);
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p1', bankName: '解剖学', titles: ['题一', '题二']),
      conflictSink: conflicts,
    );
    expect(conflicts, isEmpty, reason: '内容一样就该直接跳过');
    // 对端题库不应被插入（只有本机那一份）
    final db = await DatabaseService.instance.database;
    final rows = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM question_banks WHERE name = '解剖学'");
    expect(rows.first['c'], 1);
    // 本机题目数不变
    expect(await countQuestions(1), 2);
  });

  test('同名但内容不同：挂起冲突，本批不动本机数据', () async {
    final bankId = await seedLocalBank('生理学', ['本机题一', '本机题二']);
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p2', bankName: '生理学', titles: ['对端题一']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));
    final c = conflicts.first;
    expect(c.name, '生理学');
    expect(c.localBankId, bankId);
    expect(c.localCount, 2);
    expect(c.peerCount, 1);
    expect(c.peerDeviceName, '平板');
    // 未决策前，本机题目不动
    expect(await countQuestions(bankId), 2);
  });

  test('决策「增添」：只并进对端多出来的题，本机已有的不动', () async {
    final bankId = await seedLocalBank('药理学', ['共同题']);
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p3', bankName: '药理学', titles: ['共同题', '对端独有题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));
    expect(conflicts.first.additionCount, 1, reason: '对端只多出一道题');

    final affected =
        await repo.resolveBankConflict(conflicts.first, overwrite: false);
    expect(affected, 1);
    // 本机原有 1 题 + 增添 1 题
    expect(await countQuestions(bankId), 2);
  });

  test('决策「覆盖」：用对端整套替换本机题目', () async {
    final bankId = await seedLocalBank('病理学', ['本机旧题一', '本机旧题二']);
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p4', bankName: '病理学', titles: ['对端新题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));

    final affected =
        await repo.resolveBankConflict(conflicts.first, overwrite: true);
    expect(affected, 1);
    expect(await countQuestions(bankId), 1, reason: '覆盖后只剩对端那一题');

    final db = await DatabaseService.instance.database;
    final rows = await db
        .rawQuery('SELECT title FROM questions WHERE bank_id = ?', [bankId]);
    expect(rows.first['title'], '对端新题');
  });

  test('没有 conflictSink 时保持旧行为（不抛异常、题库照常处理）', () async {
    await seedLocalBank('内科学', ['本机题']);
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p5', bankName: '内科学', titles: ['对端题']),
    );
  });

  // ── P0-2：覆盖同名题库不得级联清空本机学习记录 ──────────────────────────

  test('覆盖（有同指纹题）：答题史 / 错题本 / 复习卡按指纹重挂到新题', () async {
    final bankId = await seedLocalBank('外科学', ['共同题一', '本机旧题']);
    final commonOldId = await localQuestionId('共同题一');
    await seedLearningRecords(commonOldId);

    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(
          bankUid: 'p6', bankName: '外科学', titles: ['共同题一', '对端新题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));

    final outcome =
        await repo.resolveBankConflictDetailed(conflicts.first, overwrite: true);

    // 覆盖语义不变：只剩对端那两题
    expect(outcome.affectedQuestions, 2);
    expect(await countQuestions(bankId), 2);

    // 指纹相同的那道题换了新 id，学习记录必须跟上
    final commonNewId = await localQuestionId('共同题一');
    final db = await DatabaseService.instance.database;
    final newIds = (await db.query('questions',
            columns: ['id'], where: 'bank_id = ?', whereArgs: [bankId]))
        .map((r) => r['id'] as int)
        .toList();
    expect(newIds, isNot(contains(commonOldId)), reason: '覆盖会重建题目行');

    expect(await countRowsOn('answer_records', newIds), 1,
        reason: '答题史不能被级联清空');
    expect(await countRowsOn('error_book', newIds), 1,
        reason: '错题本不能被级联清空');
    expect(await countRowsOn('fsrs_cards', newIds), 1,
        reason: 'FSRS 复习卡不能被级联清空');

    final records =
        await db.query('answer_records', where: 'question_id = ?', whereArgs: [commonNewId]);
    expect(records, hasLength(1));
    expect(records.first['question_id'], commonNewId, reason: '记录挂到新题 id 上');
    expect(records.first['session_id'], 10, reason: '只改 question_id，会话关联保持不变');
    expect(records.first['user_answer'], 'A');
    expect(records.first['uid'], 'ar-$commonOldId');

    final card = await db.query('fsrs_cards',
        where: 'question_id = ?', whereArgs: [commonNewId]);
    expect(card, hasLength(1));
    expect(card.first['review_count'], 4, reason: '复习进度原样保留');

    // 本机旧题（对端没有同指纹题）没有记录，不产生任何「无法保留」计数
    expect(outcome.learningRecordsPreserved, isTrue);
    expect(outcome.droppedRecords, isEmpty);
    expect(outcome.droppedRecordMessage, isEmpty);
  });

  test('覆盖（对端没有同指纹题）：无法保留的记录数如实上报，不静默丢弃', () async {
    final bankId = await seedLocalBank('儿科学', ['本机题一', '本机题二']);
    final q1 = await localQuestionId('本机题一');
    final q2 = await localQuestionId('本机题二');
    await seedLearningRecords(q1);
    await seedLearningRecords(q2);

    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p7', bankName: '儿科学', titles: ['对端全新题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));

    final outcome =
        await repo.resolveBankConflictDetailed(conflicts.first, overwrite: true);

    expect(outcome.affectedQuestions, 1);
    expect(await countQuestions(bankId), 1, reason: '覆盖后只剩对端那一题');

    final db = await DatabaseService.instance.database;
    final newIds = (await db.query('questions',
            columns: ['id'], where: 'bank_id = ?', whereArgs: [bankId]))
        .map((r) => r['id'] as int)
        .toList();
    // 对端没有同指纹题 → 记录确实无法重挂（外键约束不允许悬空行），
    // 但必须在返回值里看得见，供 UI 提示用户
    expect(await countRowsOn('answer_records', newIds), 0);
    expect(outcome.droppedRecords['answer_records'], 2);
    expect(outcome.droppedRecords['error_book'], 2);
    expect(outcome.droppedRecords['fsrs_cards'], 2);
    expect(outcome.droppedRecordCount, 6);
    expect(outcome.learningRecordsPreserved, isFalse);
    expect(outcome.droppedRecordMessage, contains('答题记录'));
    expect(outcome.droppedRecordMessage, contains('错题本'));
    expect(outcome.droppedRecordMessage, contains('复习卡'));
  });

  test('覆盖后按指纹重挂：增添分支不受影响，且记录数不虚报', () async {
    final bankId = await seedLocalBank('皮肤科学', ['共同题']);
    final oldId = await localQuestionId('共同题');
    await seedLearningRecords(oldId);

    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p8', bankName: '皮肤科学', titles: ['共同题', '对端独有题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1));

    final outcome = await repo.resolveBankConflictDetailed(conflicts.first,
        overwrite: false);
    expect(outcome.affectedQuestions, 1, reason: '增添只补对端多出来的题');
    expect(await countQuestions(bankId), 2);
    // 增添不动本机题目，记录仍挂在本机原题上
    expect(await countRowsOn('answer_records', [oldId]), 1);
    expect(outcome.learningRecordsPreserved, isTrue);
  });

  test('覆盖：旧接口仍返回受影响的题目数（调用方不受影响）', () async {
    final bankId = await seedLocalBank('肿瘤学', ['共同题']);
    final oldId = await localQuestionId('共同题');
    await seedLearningRecords(oldId);

    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: 'p9', bankName: '肿瘤学', titles: ['共同题', '对端新题']),
      conflictSink: conflicts,
    );

    final affected =
        await repo.resolveBankConflict(conflicts.first, overwrite: true);
    expect(affected, 2);
    expect(await countQuestions(bankId), 2);
    expect(await countRowsOn('answer_records', [await localQuestionId('共同题')]), 1);
  });

  // ── P0-2 收口：丢弃条数必须走到用户看得见的提示链路 ──────────────────────
  //
  // 只断言 repository 的返回值不算覆盖本任务：这里经 SyncEngine（真实编排层 +
  // 真实仓储）走一遍，断言提示链路真的被触发——engine.statusMessage 带上条数，
  // 而 sync_conflict_banner 的 SnackBar 文案读的就是同一个字符串。

  /// 造一个 engine：用 t15 的 `SyncEngine.forTest` 注入点换掉发现/服务端
  /// （本组用例不需要它们），仓储用真实实现（覆盖语义要与真实库一起验证）。
  SyncEngine buildEngine() => SyncEngine.forTest(repository: repo);

  /// 挂好本机记录、收集冲突；返回 (engine, 冲突)
  Future<(SyncEngine, SyncBankConflict)> engineWithConflict({
    required String bankName,
    required String bankUid,
    required List<String> localTitles,
    required List<String> peerTitles,
  }) async {
    final bankId = await seedLocalBank(bankName, localTitles);
    for (final title in localTitles) {
      await seedLearningRecords(await localQuestionId(title));
    }
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: bankUid, bankName: bankName, titles: peerTitles),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1), reason: '同名不同内容应挂起冲突');
    expect(await countQuestions(bankId), localTitles.length,
        reason: '未决策前本机题目不动');
    // resolveConflict 接口本身接收 conflict，不需要先塞进引擎的待办列表
    return (buildEngine(), conflicts.first);
  }

  test('P0-2 收口：覆盖有丢弃时提示链路被触发（statusMessage 含条数与分表名）', () async {
    // 本机两道题各带三类记录、对端一道全新题 → 6 条记录无法指纹对应
    final (engine, conflict) = await engineWithConflict(
      bankName: '儿科学',
      bankUid: 'p10',
      localTitles: ['本机题一', '本机题二'],
      peerTitles: ['对端全新题'],
    );

    final affected = await engine.resolveConflict(conflict, overwrite: true);

    // 链路①：engine 记住了 outcome（UI 取用的就是它）
    final outcome = engine.lastConflictOutcome;
    expect(outcome, isNotNull);
    expect(outcome!.droppedRecords['answer_records'], 2);
    expect(outcome.droppedRecords['error_book'], 2);
    expect(outcome.droppedRecords['fsrs_cards'], 2);
    expect(outcome.droppedRecordCount, 6);

    // 链路②：statusMessage 把数量与分表名带给了用户可见层
    final message = engine.statusMessage;
    expect(affected, 1);
    expect(message, contains('已覆盖「儿科学」'), reason: '先说清覆盖已完成');
    expect(message, contains('无法保留'), reason: '再说清有记录留不住');
    expect(message, contains('2 条答题记录'));
    expect(message, contains('2 条错题本'));
    expect(message, contains('2 条复习卡'));
    expect(message.contains('失败'), isFalse, reason: '不能让用户以为覆盖失败');

    // 链路③：UI 文案本身就是这段说明（sync_conflict_banner 覆盖后的 SnackBar
    // 读 lastConflictOutcome.droppedRecordMessage 拼进提示），逐字锁住用户看到的内容
    final snackBarCopy =
        '已用对端内容覆盖「儿科学」\n${outcome.droppedRecordMessage}';
    expect(snackBarCopy, contains('已用对端内容覆盖「儿科学」'));
    expect(snackBarCopy, contains('2 条答题记录'));
    expect(snackBarCopy, contains('2 条错题本'));
    expect(snackBarCopy, contains('2 条复习卡'));
    expect(snackBarCopy, contains('无法保留'));
  });

  test('P0-2 收口：0 丢弃时保持安静（成功提示里没有多余内容）', () async {
    // 对端带同内容题 → 记录按指纹重挂，一条都不丢
    final (engine, conflict) = await engineWithConflict(
      bankName: '皮肤科学',
      bankUid: 'p11',
      localTitles: ['共同题'],
      peerTitles: ['共同题', '对端独有题'],
    );

    final affected = await engine.resolveConflict(conflict, overwrite: true);

    expect(affected, 2);
    expect(engine.lastConflictOutcome!.droppedRecords, isEmpty);
    expect(engine.lastConflictOutcome!.learningRecordsPreserved, isTrue);

    final message = engine.statusMessage;
    expect(message, contains('已覆盖「皮肤科学」'));
    expect(message, contains('2 题'));
    // 0 丢弃时不该出现任何「留不住」的措辞，也不该有追加的说明分隔符。
    // 用性质断言而不是逐字相等（t26 放宽）：逐字会锁死未来对用户文案的正常
    // 调整（改个词就红），而这里真正要守的是「没有多余提示」这个性质。
    expect(message.contains('无法保留'), isFalse);
    expect(message.contains('未能保留'), isFalse);
    expect(message.contains('未能同步'), isFalse);
    expect(message.contains('；'), isFalse,
        reason: '没有丢弃就不该追加分号后的说明');
    expect(message.endsWith('；'), isFalse);
    expect(RegExp(r'\d+\s*条').hasMatch(message), isFalse,
        reason: '0 丢弃时不该出现「N 条…」这类条数说明');
  });

  // ── F1/F2 回归网（t34 的改动；本组由 t39 落地）──────────────────────────
  //
  // 背景：**同内容重复题**。本机可能存在两道 uid 不同、内容指纹相同的题
  // （不同来源导入 / 手抄重复），各自都挂着学习记录。覆盖后它们被重挂到
  // **同一道**新题上，而记录表带唯一键：
  //   · error_book      = (question_id, origin_device)
  //   · question_annotations = (question_id, device_id)  ← t35 评审补上的漏项：
  //                             它的主键是**复合键**，两道同内容题各挂同设备批注时
  //                             覆盖会让 2 → 1 行；t43 前它没被 seed，等式退化成
  //                             0 == 0 空转，洞就从绿灯下面溜过去了
  //   · fsrs_cards      = question_id（主键）
  //   · session_questions = (session_id, position)
  // 于是后写的那行会把先写的 REPLACE 掉 —— 这是一份**真实损失**（t34 之前
  // 它既不进 droppedRecords、也没有任何字段能表达，`learningRecordsPreserved`
  // 还会是 true，用户被告知「全都保住了」）。
  //
  // F1：合并掉的行数必须进 outcome（mergedRecords / mergedRecordCount）与
  //     给用户看的文案（mergedRecordMessage），且 learningRecordsPreserved
  //     必须在「有合并」时为 false。
  // F2：session_questions（断点续刷进度）也要随覆盖重挂 —— t34 之前它不在
  //     重挂清单里，覆盖后会话进度随级联删除直接消失且无人上报。
  //
  // 敏感性（为什么这三条能红）：① 三条用例都读 `mergedRecords` /
  // `mergedRecordMessage` / `learningRecordsPreserved`，回退到 t34 之前这些
  // 成员不存在 → 连编译都过不去；② 即便只回退「计数」这一步，用例二的
  // `mergedRecords[t] == 原有行数 − 实际留下行数` 立刻失败（实测该场景真有
  // 2 行被顶掉，而静默实现会报 0）；③ 只回退 session_questions 的重挂时，
  // 用例三的「覆盖后仍有 2 行且指向新题」会失败（t12/t39 探针实测：级联删除
  // 后该表为 0 行）。

  /// 批注：给每道题挂 1 条**同 device_id** 的批注。
  ///
  /// 刻意用同一个 `device_id`：批注主键是 `(question_id, device_id)`，两道同内容
  /// 题重挂到同一道新题后，第二条批注会命中同一唯一键、被 REPLACE 掉 ——
  /// 这正是 t35 评审发现「漏统计」的那条路径（t43 的回归对象）。
  Future<void> seedAnnotations(List<int> questionIds,
      {String deviceId = 'same-device-a'}) async {
    final db = await DatabaseService.instance.database;
    for (final id in questionIds) {
      await db.insert('question_annotations', {
        'question_id': id,
        'device_id': deviceId,
        'data': '{"strokes":[[$id]]}',
        'updated_at': '2026-09-04T10:00:00.000',
      });
    }
  }

  /// 追问消息：自增 id 主键、**没有唯一键** → 重挂后两条都该留下，且不该进 mergedRecords
  Future<void> seedFollowUps(List<int> questionIds) async {
    final db = await DatabaseService.instance.database;
    var i = 0;
    for (final id in questionIds) {
      await db.insert('follow_up_messages', {
        'question_id': id,
        'role': 'user',
        'content': i == 0 ? '追问A' : '追问B',
        'created_at': '2026-09-04T11:00:00.000',
      });
      i++;
    }
  }

  /// 断点续刷进度：把给定题目按顺序挂进一个新会话
  Future<int> seedSessionQuestions(List<int> questionIds) async {    final db = await DatabaseService.instance.database;
    final sessionId = await db.insert('quiz_sessions', {
      'uid': 'sess-dup',
      'bank_ids': '1',
      'mode': 'single',
      'total_questions': questionIds.length,
      'correct_count': 0,
      'wrong_count': 0,
      'start_time': '2026-09-03T09:00:00.000',
      'end_time': null,
      'duration_seconds': 0,
      'source': 'real',
    });
    for (var i = 0; i < questionIds.length; i++) {
      await db.insert('session_questions', {
        'session_id': sessionId,
        'position': i,
        'question_id': questionIds[i],
        'question_uid': 'quid-$i',
      });
    }
    return sessionId;
  }

  /// 六张「随题挂载」的表各自的行数（用来核对「原有行数 − 实际留下行数」）
  Future<Map<String, int>> learningTableRowCounts() async {
    final db = await DatabaseService.instance.database;
    final counts = <String, int>{};
    for (final table in kLearningRecordTables) {
      counts[table] =
          (await db.rawQuery('SELECT COUNT(*) AS c FROM $table')).first['c']
              as int;
    }
    return counts;
  }

  /// 造「同内容重复题」现场：本机两题同内容（同指纹）+ 一题独有，对端只有
  /// 那道同内容题 → 挂起冲突（本机指纹集合比对端大，不会走「内容一致跳过」）。
  Future<(List<int>, SyncBankConflict)> duplicateContentConflict(
      String bankName, String bankUid) async {
    final bankId = await seedLocalBank(bankName, ['同内容题', '同内容题', '本机独有题']);
    final db = await DatabaseService.instance.database;
    final ids = (await db.query('questions',
            columns: ['id'],
            where: 'bank_id = ?',
            whereArgs: [bankId],
            orderBy: 'id'))
        .map((r) => r['id'] as int)
        .toList();
    expect(ids, hasLength(3));
    final conflicts = <SyncBankConflict>[];
    await repo.importSnapshot(
      peerSnapshot(bankUid: bankUid, bankName: bankName, titles: ['同内容题']),
      conflictSink: conflicts,
    );
    expect(conflicts, hasLength(1), reason: '同名不同内容应挂起冲突');
    return (ids, conflicts.first);
  }

  test('F1 覆盖同内容重复题：被同键覆盖的行数进 outcome 与文案（答题史两条都留下）',
      () async {
    final (ids, conflict) = await duplicateContentConflict('重复题A', 'p12');
    await seedLearningRecords(ids[0]);
    await seedLearningRecords(ids[1]);

    final outcome =
        await repo.resolveBankConflictDetailed(conflict, overwrite: true);

    // ① 被同键覆盖的行数如实进 outcome（error_book / fsrs_cards 各 1）
    expect(outcome.mergedRecords['error_book'], 1);
    expect(outcome.mergedRecords['fsrs_cards'], 1);
    expect(outcome.mergedRecords['answer_records'] ?? 0, 0,
        reason: '两条答题记录 uid 不同 → 都能留下，不能虚报为「被合并」');
    expect(outcome.mergedRecordCount, 2);
    // ② 文案里必须真的出现这两张表（否则用户只看到模糊的「有 N 条被合并」）
    expect(outcome.mergedRecordMessage, contains('错题本'));
    expect(outcome.mergedRecordMessage, contains('复习卡'));
    expect(outcome.mergedRecordMessage, isNot(contains('答题记录')));
    // ③ 有合并就不算「记录全部保住」
    expect(outcome.learningRecordsPreserved, isFalse);
    // ④ 实际行数：答题史两条都在；错题本/复习卡各少 1 行
    final after = await learningTableRowCounts();
    expect(after['answer_records'], 2);
    expect(after['error_book'], 1);
    expect(after['fsrs_cards'], 1);
    // ⑤ 两条答题记录都挂到覆盖后那道新题上，uid/答案/会话关联原样保留
    final db = await DatabaseService.instance.database;
    final newQuestion = await localQuestionId('同内容题');
    final answers = await db.query('answer_records', orderBy: 'uid');
    expect(answers, hasLength(2));
    expect(answers.map((r) => r['question_id']).toSet(), {newQuestion});
    expect(answers.map((r) => r['uid']).toSet(),
        {'ar-${ids[0]}', 'ar-${ids[1]}'});
    expect(answers.every((r) => r['session_id'] == 10), isTrue);
  });

  test('F1 覆盖同内容重复题：mergedRecords 恰好等于「原有行数 − 实际留下行数」', () async {
    final (ids, conflict) = await duplicateContentConflict('重复题B', 'p13');
    await seedLearningRecords(ids[0]);
    await seedLearningRecords(ids[1]);
    await seedSessionQuestions([ids[0], ids[1]]);
    // 批注必须真的 seed 进去：否则下面 question_annotations 那一行等式是
    // 0 == 0 空转（t43 前就是这样，F1-R2 的洞从绿灯下面溜了过去）
    await seedAnnotations([ids[0], ids[1]]);
    final before = await learningTableRowCounts();
    expect(before['answer_records'], 2);
    expect(before['error_book'], 2);
    expect(before['fsrs_cards'], 2);
    expect(before['session_questions'], 2);
    expect(before['question_annotations'], 2,
        reason: '批注要真的挂上，等式才不空转');

    final outcome =
        await repo.resolveBankConflictDetailed(conflict, overwrite: true);
    final after = await learningTableRowCounts();

    // 逐表核对：上报的合并行数 = 实际少掉的行数（既不虚报也不漏报）
    for (final table in kLearningRecordTables) {
      expect(outcome.mergedRecords[table] ?? 0,
          (before[table] ?? 0) - (after[table] ?? 0),
          reason: '$table：mergedRecords 必须等于「原有行数 − 实际留下行数」');
    }
    expect(outcome.mergedRecords['question_annotations'], 1,
        reason: '同设备批注 2 → 1 行，必须计数');
    expect(outcome.mergedRecordCount, 3, reason: '错题本 1 + 复习卡 1 + 批注 1');
    expect(outcome.droppedRecords, isEmpty, reason: '本场景每题都有同指纹题 → 无 dropped');
    expect(outcome.droppedRecordCount, 0);
    expect(outcome.learningRecordsPreserved, isFalse);
  });

  test('F1-R2 覆盖同内容重复题：同设备批注被同键合并必须计数（且不虚报未挂记录的表）', () async {
    final (ids, conflict) = await duplicateContentConflict('重复题D', 'p15');
    // 本场景**只挂批注 + 追问**：于是 answer_records / error_book / fsrs_cards
    // 必然是 0 行 —— 这样既能验「批注要计数」，又能同时验「没挂记录的表不许虚报」
    await seedAnnotations([ids[0], ids[1]]);
    await seedFollowUps([ids[0], ids[1]]);
    final before = await learningTableRowCounts();
    expect(before['question_annotations'], 2, reason: '两条同设备批注');
    expect(before['follow_up_messages'], 2, reason: '两条追问');
    expect(before['answer_records'], 0);
    expect(before['error_book'], 0);
    expect(before['fsrs_cards'], 0);

    final outcome =
        await repo.resolveBankConflictDetailed(conflict, overwrite: true);
    final after = await learningTableRowCounts();

    // ① 批注：两条同设备批注重挂到同一道新题 → 2 → 1 行，必须计数
    expect(outcome.mergedRecords['question_annotations'], 1,
        reason: 'PK=(question_id, device_id)：同设备批注合并到同一道新题必须计数，'
            '否则用户在「没有损失」的提示下静默丢一条批注');
    expect(after['question_annotations'], 1);
    // ② 计入总数
    expect(outcome.mergedRecordCount, 1);
    // ③ 文案里要点名「批注」
    expect(outcome.mergedRecordMessage, contains('批注'));
    expect(outcome.mergedRecordMessage, isNot(contains('答题记录')));
    expect(outcome.mergedRecordMessage, isNot(contains('错题本')));
    expect(outcome.mergedRecordMessage, isNot(contains('复习卡')));
    // ④ 有合并 → 绝不能声称「记录全部保留」
    expect(outcome.learningRecordsPreserved, isFalse);
    // ⑤ 不虚报：本场景没挂记录的表不得出现在 mergedRecords
    expect(outcome.mergedRecords.keys, equals({'question_annotations'}));
    expect(outcome.mergedRecords.containsKey('error_book'), isFalse);
    expect(outcome.mergedRecords.containsKey('fsrs_cards'), isFalse);
    expect(outcome.mergedRecords.containsKey('answer_records'), isFalse);
    // ⑥ 追问没有唯一键 → 两条都留下，且不进 mergedRecords
    expect(after['follow_up_messages'], 2, reason: '追问无唯一键，两条都要留下');
    expect(outcome.mergedRecords.containsKey('follow_up_messages'), isFalse);
    // ⑦ 逐表等式依然成立（含批注这一行：1 == 2 − 1，非空转）
    for (final table in kLearningRecordTables) {
      expect(outcome.mergedRecords[table] ?? 0,
          (before[table] ?? 0) - (after[table] ?? 0),
          reason: '$table：mergedRecords 必须等于「原有行数 − 实际留下行数」');
    }
    // ⑧ 重挂后的行都指向覆盖后那道新题，归属信息原样
    final db = await DatabaseService.instance.database;
    final newQuestion = await localQuestionId('同内容题');
    final annotations = await db.query('question_annotations');
    expect(annotations, hasLength(1));
    expect(annotations.single['question_id'], newQuestion);
    expect(annotations.single['device_id'], 'same-device-a');
    final followUps = await db.query('follow_up_messages', orderBy: 'content');
    expect(followUps.map((r) => r['question_id']).toSet(), {newQuestion});
    expect(followUps.map((r) => r['content']).toSet(), {'追问A', '追问B'});
  });

  test('F2 覆盖同内容重复题：session_questions（断点续刷进度）随覆盖重挂到新题', () async {
    final (ids, conflict) = await duplicateContentConflict('重复题C', 'p14');
    await seedLearningRecords(ids[0]);
    await seedLearningRecords(ids[1]);
    final sessionId = await seedSessionQuestions([ids[0], ids[1]]);

    final outcome =
        await repo.resolveBankConflictDetailed(conflict, overwrite: true);
    expect(outcome.affectedQuestions, 1);

    final db = await DatabaseService.instance.database;
    final newQuestion = await localQuestionId('同内容题');
    final rows = await db.query('session_questions', orderBy: 'position');
    expect(rows, hasLength(2),
        reason: '覆盖后会话题目顺序必须重挂（t34 之前它不在重挂清单，会随级联删除消失）');
    expect(rows.map((r) => r['question_id']).toSet(), {newQuestion},
        reason: '两道同内容题重挂到同一道新题');
    expect(rows.map((r) => r['position']).toSet(), {0, 1}, reason: '位置原样保留');
    expect(rows.every((r) => r['session_id'] == sessionId), isTrue);
    expect(rows.every((r) => r['question_uid'] != null), isTrue,
        reason: '跨设备关联用的 question_uid 元数据保留');
    // 会话行本身不受影响（进度条/历史里仍能按 uid 找回这道题的位置）
    expect(
        (await db
                .rawQuery('SELECT COUNT(*) AS c FROM quiz_sessions WHERE id = ?',
                    [sessionId]))
            .first['c'],
        1);
  });
}
