import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/device_service.dart';

/// **P1-3 残留的永久回归网**（t12 独立验证抓到、t28 修好、t32 取证固化）。
///
/// 原缺陷形态：建表语句原本分散在 `oldVersion < 2/3/4/8/9/10/12` 各分支里，
/// 只有「从更早版本一路升上来」才会执行。一旦 `user_version` 被外部工具/备份
/// 导入/回滚改成**中间值**（如 6）而库里又缺后面版本的表，这些分支一个都不进
/// → 缺表永远不补 → 紧接着 `_createIndexes` 直接 `no such table` →
/// **整个库打不开**（用户侧表现：App 起不来 / 一读数据就崩）。
/// 实测旧行为：`user_version=6` + 缺 `ai_cache`/`error_book` →
/// `SqfliteFfiException ... no such table: main.ai_cache`
/// （Causing statement: `CREATE INDEX IF NOT EXISTS idx_ai_cache_question_id ...`）。
///
/// 为什么必须有这条网：P1-3 的**第一版修复就是不完整的**（只补了
/// question_banks / quiz_sessions / settings 三张基础表），是靠独立验证才被抓到；
/// 这类缺陷一旦回归，用户是直接起不来 App，代价最高、也最不该漏。
///
/// 四个用例（对应 t28 修好后的形态）：
/// 1. `user_version=6` + 缺 `error_book`/`ai_cache`（t12 的原始反例）；
/// 2. `user_version=6` + 缺 8 张表（缺表数量参数化）；
/// 3. `user_version=3` + 缺 `ai_cache`/`fsrs_cards`（更低的中间版本号）；
/// 4. v10 形态的 `error_book`（单列 UNIQUE）/ `question_annotations`（单列主键）
///    仍要被重建为 v11 的 (题, 设备) 形态，且既有行保留、归属列回填。
///
/// 每例都断言四件事：**库能打开（open 本身不抛）**、**结构逐表齐全**、
/// **已知数据保留**、**二次打开幂等**（结构不重复、数据不变）。
///
/// 结构比对的数据源：`DatabaseService.requiredSchemaColumns`（13 张表 + 必需列）
/// 与 `DatabaseService.requiredSchemaIndexes`（16 个索引）——即实现自己声明的
/// v12 契约；另用本文件硬编码的 13 张表名做交叉核对，防止「缩小清单让测试变绿」。
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  /// v13 应有的 15 张用户表（硬编码，独立于实现清单）。
  const expectedTables = <String>[
    'question_banks',
    'questions',
    'question_images',
    'quiz_sessions',
    'session_questions',
    'session_banks',
    'answer_records',
    'error_book',
    'fsrs_cards',
    'ai_cache',
    'follow_up_messages',
    'question_annotations',
    'settings',
    'bank_groups',
    'bank_group_refs',
  ];

  late String dbPath;
  late String deviceId;
  late _Seed seed;

  setUp(() async {
    DatabaseService.overrideDbPath = null;
    await DatabaseService.instance.close();
    dbPath = '${Directory.systemTemp.path}/t32_migration_residual_'
        '${DateTime.now().microsecondsSinceEpoch}.db';
    final f = File(dbPath);
    if (f.existsSync()) f.deleteSync();
    deviceId = await DeviceService.instance.deviceId;
  });

  tearDown(() async {
    DatabaseService.overrideDbPath = null;
    await DatabaseService.instance.close();
    final f = File(dbPath);
    if (f.existsSync()) f.deleteSync();
  });

  // ────────────────────────── 工具 ──────────────────────────

  /// 造一个 v12 完整库 + 几行已知数据（题目/答题记录/错题/复习卡/批注），
  /// 供「数据保留」断言使用。
  Future<_Seed> seedV12(String path) async {
    DatabaseService.overrideDbPath = path;
    final db = await DatabaseService.instance.database; // 本身就是 v12 完整结构
    final now = DateTime.now().toIso8601String();
    final bankId = await db.insert('question_banks', {
      'uid': 't32-bank',
      'name': '迁移题库',
      'file_source': 't32.docx',
      'question_count': 2,
      'created_at': now,
      'updated_at': now,
    });
    Future<int> addQuestion(String uid, String title) => db.insert('questions', {
          'uid': uid,
          'bank_id': bankId,
          'title': title,
          'options': '["A","B"]',
          'correct_answer': 'A',
          'question_type': 'single_choice',
          'source': 'real',
          'created_at': now,
          'updated_at': now,
        });
    final q1 = await addQuestion('t32-q1', '已知题一');
    final q2 = await addQuestion('t32-q2', '已知题二');
    await db.insert('answer_records', {
      'uid': 't32-ar1',
      'question_id': q1,
      'user_answer': 'A',
      'is_correct': 1,
      'answered_at': now,
      'hidden': 0,
      'source': 'real',
      'origin_device': deviceId,
    });
    await db.insert('error_book', {
      'uid': 't32-eb1',
      'question_id': q1,
      'origin_device': deviceId,
      'added_at': now,
    });
    await db.insert('fsrs_cards', {
      'question_id': q2,
      'stability': 5.0,
      'difficulty': 5.0,
      'review_count': 1,
      'last_review_at': now,
      'next_review_at': now,
    });
    await db.insert('question_annotations', {
      'question_id': q2,
      'device_id': deviceId,
      'data': '{"strokes":[[1,2,3]]}',
      'updated_at': now,
    });
    return _Seed(bankId: bankId, q1: q1, q2: q2);
  }

  /// 每个用例开头：造一个 v12 完整库 + 几行已知数据（随后在本用例里做手术）。
  Future<void> prepareSeed() async {
    seed = await seedV12(dbPath);
    await DatabaseService.instance.close();
  }

  /// 直接在库文件上做手术（模拟外部工具/备份导入/回滚后的残缺状态）。
  ///
  /// 手术后**立刻核对手术真的生效**（版本号 = [expectVersion]、[expectMissing]
  /// 里的表确实不存在）——否则用例可能因为「手术没生效」而变成空转，
  /// 那正是回归网最怕的假绿。
  Future<void> mutateRaw(String Function() buildSql,
      {required int expectVersion, List<String> expectMissing = const []}) async {
    await DatabaseService.instance.close();
    final raw = await databaseFactory.openDatabase(dbPath);
    await raw.execute(buildSql());

    final version =
        (await raw.rawQuery('PRAGMA user_version')).first.values.first as int;
    expect(version, expectVersion,
        reason: '手术未生效：user_version 应为 $expectVersion');
    final tables = (await raw.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table'"))
        .map((r) => r['name'] as String)
        .toSet();
    for (final t in expectMissing) {
      expect(tables, isNot(contains(t)),
          reason: '手术未生效：$t 应该已经被 DROP（否则用例测不到缺表形态）');
    }
    await raw.close();
  }

  /// 打开库并且**把「open 不抛」当作断言**——原缺陷的形态就是 open 直接抛。
  Future<Database> reopen(String label) async {
    DatabaseService.overrideDbPath = dbPath;
    try {
      return await DatabaseService.instance.database;
    } catch (e) {
      fail('[$label] 打开失败——这正是 P1-3 原缺陷的形态（open 抛 no such table）：$e');
    }
  }

  /// 结构逐表/逐列/逐索引比对（数据源 = 实现声明的 v12 契约 + 硬编码表名）。
  Future<void> expectSchemaComplete(Database db, String label) async {
    final tables = (await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table'"))
        .map((r) => r['name'] as String)
        .where((t) => !t.startsWith('sqlite_'))
        .toSet();
    for (final t in expectedTables) {
      expect(tables, contains(t), reason: '[$label] 缺表：$t');
    }
    expect(tables.length, expectedTables.length,
        reason: '[$label] 用户表数量应为 ${expectedTables.length}（多出来通常意味着重复建表）');

    for (final entry in DatabaseService.requiredSchemaColumns.entries) {
      final cols = (await db.rawQuery('PRAGMA table_info(${entry.key})'))
          .map((r) => r['name'] as String)
          .toSet();
      for (final c in entry.value) {
        expect(cols, contains(c), reason: '[$label] ${entry.key} 缺列：$c');
      }
    }

    final indexes = (await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='index'"))
        .map((r) => r['name'] as String)
        .toSet();
    for (final i in DatabaseService.requiredSchemaIndexes) {
      expect(indexes, contains(i), reason: '[$label] 缺索引：$i');
    }

    final version =
        (await db.rawQuery('PRAGMA user_version')).first.values.first as int;
    expect(version, 13, reason: '[$label] 结构补齐后版本号必须抬到 13');
  }

  /// 数据保留：题库/题目/答题记录/（可选）复习卡/错题/批注的行数与关键值。
  /// [cards]/[errorBook]/[annotations] 置 false 表示该表是被本用例**故意 DROP**
  /// 掉的那张（模拟损坏），重建后应当为空、不该被断言为保留。
  Future<void> expectSeedPreserved(Database db, String label,
      {bool cards = true,
      bool errorBook = true,
      bool annotations = true}) async {
    final bank = await db
        .query('question_banks', where: 'id = ?', whereArgs: [seed.bankId]);
    expect(bank, hasLength(1), reason: '[$label] 题库行丢失');
    expect(bank.single['name'], '迁移题库');

    final questions = await db.query('questions',
        where: 'bank_id = ?', whereArgs: [seed.bankId], orderBy: 'id');
    expect(questions.map((r) => r['title']).toList(), ['已知题一', '已知题二'],
        reason: '[$label] 题目必须原样保留（补齐结构不能丢数据）');

    final answers = await db
        .query('answer_records', where: 'question_id = ?', whereArgs: [seed.q1]);
    expect(answers, hasLength(1), reason: '[$label] 答题记录丢失');
    expect(answers.single['uid'], 't32-ar1');
    expect(answers.single['user_answer'], 'A');

    if (cards) {
      final cardRows = await db
          .query('fsrs_cards', where: 'question_id = ?', whereArgs: [seed.q2]);
      expect(cardRows, hasLength(1), reason: '[$label] 复习卡丢失');
      expect(cardRows.single['stability'], 5.0);
    }
    if (errorBook) {
      final ebRows = await db.query('error_book',
          where: 'question_id = ?', whereArgs: [seed.q1]);
      expect(ebRows, hasLength(1), reason: '[$label] 错题行丢失');
      expect(ebRows.single['uid'], 't32-eb1');
    }
    if (annotations) {
      final anRows = await db.query('question_annotations',
          where: 'question_id = ?', whereArgs: [seed.q2]);
      expect(anRows, hasLength(1), reason: '[$label] 批注丢失');
      expect(anRows.single['data'], '{"strokes":[[1,2,3]]}');
    }
  }

  /// 结构指纹（表.列 集合 + 索引集合 + 表清单），用于「二次打开不产生副作用」。
  Future<String> structureSignature(Database db) async {
    final parts = <String>[];
    for (final t in expectedTables) {
      final cols = (await db.rawQuery('PRAGMA table_info($t)'))
          .map((r) => r['name'] as String)
          .toList()
        ..sort();
      parts.add('$t(${cols.join(',')})');
    }
    final idx = (await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='index'"))
        .map((r) => r['name'] as String)
        .toList()
      ..sort();
    parts.add('indexes:${idx.join(',')}');
    return parts.join('|');
  }

  Future<Map<String, int>> rowCounts(Database db) async {
    final counts = <String, int>{};
    for (final t in expectedTables) {
      final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM $t');
      counts[t] = rows.first['c'] as int;
    }
    return counts;
  }

  /// 幂等：close → 再打开一次，结构指纹与各表行数必须完全不变。
  Future<Database> expectIdempotent(
      Database first, String label, Future<void> Function(Database) extra) async {
    final sigBefore = await structureSignature(first);
    final countsBefore = await rowCounts(first);
    await extra(first);

    await DatabaseService.instance.close();
    final second = await reopen('$label：二次打开');
    await expectSchemaComplete(second, '$label：二次打开');
    expect(await structureSignature(second), sigBefore,
        reason: '[$label] 二次打开后结构发生变化（出现了重复建表/重复建索引）');
    expect(await rowCounts(second), countsBefore,
        reason: '[$label] 二次打开后行数发生变化（数据被重复写入或删除）');
    await extra(second);
    return second;
  }

  // ────────────────────────── 用例 ① ──────────────────────────

  test('① user_version=6 且缺 error_book/ai_cache → 能打开、结构齐全、数据保留、幂等', () async {
    await prepareSeed();
    await mutateRaw(
        () => '''
      DROP TABLE error_book;
      DROP TABLE ai_cache;
      PRAGMA user_version = 6;
    ''',
        expectVersion: 6,
        expectMissing: ['error_book', 'ai_cache']);

    final db = await reopen('① v6 缺 error_book/ai_cache');
    await expectSchemaComplete(db, '① v6 缺 error_book/ai_cache');
    // 被 DROP 的 error_book 由本用例构造（其原有行随表一起没了），其余数据保留
    await expectSeedPreserved(db, '① v6 缺 error_book/ai_cache',
        errorBook: false);
    // 被 DROP 的两张表要真的回来（且 error_book 是 v11 复合形态）
    final ebCols = (await db.rawQuery('PRAGMA table_info(error_book)'))
        .map((r) => r['name'] as String)
        .toSet();
    expect(ebCols, containsAll(['uid', 'origin_device']));
    expect(await db.rawQuery('SELECT COUNT(*) AS c FROM ai_cache'), hasLength(1));

    await expectIdempotent(db, '①', (d) async {
      // 幂等用例里再核对一次数据（第二次打开后）；口径与首次一致
      await expectSeedPreserved(d, '①：二次打开', errorBook: false);
    });
  });

  // ────────────────────────── 用例 ② ──────────────────────────

  test('② user_version=6 且缺 8 张表 → 同样补齐、数据保留、幂等', () async {
    await prepareSeed();
    const missing = [
      'fsrs_cards',
      'session_questions',
      'session_banks',
      'follow_up_messages',
      'question_annotations',
      'question_images',
      'ai_cache',
      'error_book',
    ];
    await mutateRaw(
        () => '''
      ${missing.map((t) => 'DROP TABLE $t;').join('\n')}
      PRAGMA user_version = 6;
    ''',
        expectVersion: 6,
        expectMissing: missing);

    final db = await reopen('② v6 缺 8 张表');
    await expectSchemaComplete(db, '② v6 缺 8 张表');
    for (final t in missing) {
      final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM $t');
      expect(rows, hasLength(1), reason: '[$t] 必须被重新建出来（而不是 no such table）');
    }
    // question_annotations 是被 DROP 的 → 重建为空表；其余已知数据保留
    await expectSeedPreserved(db, '② v6 缺 8 张表',
        cards: false, errorBook: false, annotations: false);
    expect(
        (await db.query('question_annotations',
                where: 'question_id = ?', whereArgs: [seed.q2]))
            .isEmpty,
        isTrue,
        reason: '批注表是被本用例 DROP 掉的（模拟损坏），重建后自然为空——不臆造数据');

    await expectIdempotent(db, '②', (d) async {
      await expectSeedPreserved(d, '②：二次打开',
          cards: false, errorBook: false, annotations: false);
    });
  });

  // ────────────────────────── 用例 ③ ──────────────────────────

  test('③ user_version=3 且缺 ai_cache/fsrs_cards → 补齐、数据保留、幂等', () async {
    await prepareSeed();
    await mutateRaw(
        () => '''
      DROP TABLE ai_cache;
      DROP TABLE fsrs_cards;
      PRAGMA user_version = 3;
    ''',
        expectVersion: 3,
        expectMissing: ['ai_cache', 'fsrs_cards']);

    final db = await reopen('③ v3 缺 ai_cache/fsrs_cards');
    await expectSchemaComplete(db, '③ v3 缺 ai_cache/fsrs_cards');
    await expectSeedPreserved(db, '③ v3 缺 ai_cache/fsrs_cards',
        cards: false);
    // 被 DROP 的复习卡表回来但是空的；ai_cache 同样
    expect(
        (await db.query('fsrs_cards',
                where: 'question_id = ?', whereArgs: [seed.q2]))
            .isEmpty,
        isTrue,
        reason: '复习卡表被本用例 DROP 掉，重建后为空（不臆造数据）');

    await expectIdempotent(db, '③', (d) async {
      await expectSeedPreserved(d, '③：二次打开', cards: false);
    });
  });

  // ────────────────────────── 用例 ④ ──────────────────────────

  test('④ v10 形态的 error_book/question_annotations 仍被重建为 (题,设备) 且既有行保留', () async {
    await prepareSeed();
    final now = DateTime.now().toIso8601String();
    await mutateRaw(
        () => '''
      DROP TABLE error_book;
      CREATE TABLE error_book (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL UNIQUE,
        added_at TEXT NOT NULL
      );
      INSERT INTO error_book (question_id, added_at) VALUES (${seed.q1}, '$now');
      DROP TABLE question_annotations;
      CREATE TABLE question_annotations (
        question_id INTEGER PRIMARY KEY,
        data TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
      INSERT INTO question_annotations (question_id, data, updated_at)
        VALUES (${seed.q2}, '{"v10":true}', '$now');
      PRAGMA user_version = 10;
    ''',
        expectVersion: 10);

    // 手术核对：两张表确实还是 v10 形态（缺归属列）且各有 1 行既有数据
    {
      final raw = await databaseFactory.openDatabase(dbPath);
      final ebCols = (await raw.rawQuery('PRAGMA table_info(error_book)'))
          .map((r) => r['name'] as String)
          .toSet();
      expect(ebCols, isNot(contains('origin_device')),
          reason: '手术未生效：error_book 应仍是 v10 的单列 UNIQUE 形态');
      expect(ebCols, contains('question_id'));
      final anCols = (await raw.rawQuery('PRAGMA table_info(question_annotations)'))
          .map((r) => r['name'] as String)
          .toSet();
      expect(anCols, isNot(contains('device_id')),
          reason: '手术未生效：question_annotations 应仍是 v10 的单列主键形态');
      expect(
          (await raw.rawQuery('SELECT COUNT(*) AS c FROM error_book')).first['c'],
          1);
      expect(
          (await raw.rawQuery('SELECT COUNT(*) AS c FROM question_annotations'))
              .first['c'],
          1);
      await raw.close();
    }

    final db = await reopen('④ v10 形态表');
    await expectSchemaComplete(db, '④ v10 形态表');

    // error_book：既有行保留，uid/origin_device 回填
    final eb = (await db.rawQuery(
            'SELECT id, question_id, uid, origin_device, added_at FROM error_book'))
        .single;
    expect(eb['question_id'], seed.q1, reason: '错题行的题目 id 不能变');
    expect(eb['uid'], isNotNull, reason: '重建时必须补 uid（否则同步唯一索引建不出来）');
    expect(eb['origin_device'], deviceId,
        reason: 'v10 行没有归属 → 回填成本机（而不是留空/丢弃）');
    expect(eb['added_at'], now, reason: '收藏时间必须保留');

    // question_annotations：既有行保留，device_id 回填
    final an = (await db.rawQuery(
            'SELECT question_id, device_id, data, updated_at FROM question_annotations'))
        .single;
    expect(an['question_id'], seed.q2);
    expect(an['device_id'], deviceId);
    expect(an['data'], '{"v10":true}', reason: '批注内容必须原样保留');

    // 本用例把 error_book / question_annotations 换成了 v10 形态（原行随 DROP 消失），
    // 这两张表的「既有行保留」在上面已逐列断言过
    await expectSeedPreserved(db, '④ v10 形态表',
        errorBook: false, annotations: false);

    // 幂等 + 关键：已是 v11 形态的表**不能**被重复重建（换个新 uid 就等于丢同步身份）
    final before = (await db.rawQuery(
            'SELECT id, question_id, uid, origin_device FROM error_book'))
        .single;
    final second = await expectIdempotent(db, '④', (d) async {});
    final after = (await second.rawQuery(
            'SELECT id, question_id, uid, origin_device FROM error_book'))
        .single;
    expect(after['uid'], before['uid'],
        reason: '二次打开不得重建已迁移的表（重建会换 uid → 同步身份丢失）');
    expect(after['origin_device'], before['origin_device']);
    final anAfter = (await second.rawQuery(
            'SELECT question_id, device_id, data FROM question_annotations'))
        .single;
    expect(anAfter['device_id'], deviceId);
    expect(anAfter['data'], '{"v10":true}');
  });
}

/// 用例里用到的几行已知数据的主键。
class _Seed {
  const _Seed({required this.bankId, required this.q1, required this.q2});

  final int bankId;
  final int q1;
  final int q2;
}
