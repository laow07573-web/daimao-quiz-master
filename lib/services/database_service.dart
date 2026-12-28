import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:path/path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';
import '../models/question.dart';
import '../models/question_image.dart';
import '../models/question_bank.dart';
import '../models/quiz_session.dart';
import '../models/answer_record.dart';
import '../models/bank_group.dart';
import '../models/question_note.dart';
import 'api_endpoint.dart';
import 'backup_crypto.dart';
import 'debug_log_service.dart';
import 'device_service.dart';
import 'fsrs_service.dart';
import 'key_crypto.dart';
import 'secure_key_storage.dart';

class DatabaseService {
  // ======================== 数据来源过滤开关 ========================
  //
  // 默认只统计真实作答（source='real'）；模拟长期使用产生的数据带
  // source='simulation'，默认被排除，避免污染真实刷题量/正确率/连击/
  // 热力图（v1.0.2 设计评审决定，测试亦有断言）。
  //
  // 但「模拟长期使用」是开发者用来预览「有数据时界面长什么样」的工具，
  // 若永远不可见该功能就没有意义 —— 因此提供本开关：开发者显式打开后，
  // 统计口径包含模拟数据；关闭即恢复只认真实数据。
  static bool includeSimulatedData = false;

  /// 数据来源过滤片段（SQL 内联用）。
  /// 注意：值来自本类静态字段，非用户输入，无注入风险。
  /// 单条 SQL 里允许的最大绑定变量数（留足余量）。
  ///
  /// SQLite < 3.32 的 `SQLITE_MAX_VARIABLE_NUMBER` 默认是 **999**，而 Android ≤ 11
  /// 出厂自带的 SQLite 恰在此列（12 才到 3.32）。所有 `IN (...)` 批量查询都必须
  /// 按这个数分块，否则在旧机上抛 `too many SQL variables`。
  static const int maxBindingVars = 500;

  static String get sourceFilter =>
      includeSimulatedData ? "('real','simulation')" : "('real')";

  static DatabaseService? _instance;
  static Database? _database;
  static Future<Database>? _initFuture;
  static int _lifecycleEpoch = 0;
  static Completer<void>? _exclusiveOp;

  /// 测试用：覆盖数据库文件路径（多测试文件并行时按文件隔离，防互相清库）
  static String? overrideDbPath;

  DatabaseService._();

  static DatabaseService get instance {
    _instance ??= DatabaseService._();
    return _instance!;
  }

  /// 串行化数据库破坏性生命周期变更（reset / importBackup），防止恢复窗口被并发查询重开库。
  Future<T> _runLifecycleExclusive<T>(Future<T> Function() action) async {
    while (_exclusiveOp != null) {
      await _exclusiveOp!.future;
    }
    final gate = Completer<void>();
    _exclusiveOp = gate;
    _lastLifecycleWasClose = false;
    _lifecycleEpoch++;
    try {
      return await action();
    } finally {
      if (identical(_exclusiveOp, gate)) {
        _exclusiveOp = null;
      }
      if (!gate.isCompleted) gate.complete();
    }
  }

  /// 关闭当前已打开或正在初始化中的数据库实例（必须在生命周期互斥内调用）。
  Future<Database?> _drainAndCloseActiveDb() async {
    final inflight = _initFuture;
    _initFuture = null;
    if (inflight != null) {
      try {
        final d = await inflight.timeout(const Duration(seconds: 5));
        if (d.isOpen) await d.close();
      } catch (_) {}
    }
    final db = _database;
    _database = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
    return db;
  }

  Future<Database> get database async {
    while (true) {
      while (_exclusiveOp != null) {
        await _exclusiveOp!.future;
      }
      final existing = _database;
      if (existing != null) return existing;
      final epoch = _lifecycleEpoch;
      final init = _initFuture ??= _initDatabase().then((db) async {
        if (epoch != _lifecycleEpoch) {
          // 期间发生了 close / reset / importBackup：立即关闭旧句柄并结束 inflight，
          // 绝不在 inflight 内部等待 _exclusiveOp（防止与 _drainAndCloseActiveDb 互等死锁）。
          if (db.isOpen) await db.close();
          return db;
        }
        _database = db;
        return db;
      }).whenComplete(() {
        if (epoch == _lifecycleEpoch) {
          _initFuture = null;
        }
      });
      final db = await init;
      if (epoch != _lifecycleEpoch) {
        while (_exclusiveOp != null) {
          await _exclusiveOp!.future;
        }
        final replacement = _database;
        if (replacement != null && replacement.isOpen) return replacement;
        if (!_lastLifecycleWasClose) continue;
      }
      return db;
    }
  }

  bool _lastLifecycleWasClose = false;

  Future<String> _resolveDbPath() async {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }

    if (overrideDbPath != null) {
      return overrideDbPath!;
    } else if (Platform.isAndroid) {
      return join(await getDatabasesPath(), 'flashcard.db');
    } else {
      final dbPath = join(
        Platform.environment['LOCALAPPDATA'] ??
            Platform.environment['HOME'] ??
            '.',
        'flashcard_app',
        'flashcard.db',
      );
      await Directory(dirname(dbPath)).create(recursive: true);
      return dbPath;
    }
  }

  Future<Database> _initDatabase() async {
    final dbPath = await _resolveDbPath();

    return await openDatabase(
      dbPath,
      version: schemaVersion,
      onConfigure: _onConfigure,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
      onOpen: _onOpen,
    );
  }

  /// 同版本覆盖安装自愈：若已有库的 user_version 已经等于 [schemaVersion]
  /// （例如 v13 老包升级到新增了 chapter/subject 列的 v13 新包），sqflite 不会触发
  /// onUpgrade；这里做一次轻量列检查，发现缺列立即幂等补齐，避免 `no such column`。
  Future<void> _onOpen(Database db) async {
    if (!await _hasCompleteSchema(db)) {
      await _ensureSchema(db);
      await _ensureColumns(db);
      await _ensureV11Tables(db);
      await _ensureIndexes(db);
    }
  }

  static String _questionNoteKey(int questionId) => 'q_note_$questionId';
  static String _questionNoteMetaKey(int questionId) =>
      'q_note_meta_$questionId';
  static const String _noteSubjectMergesKey = 'note_subject_merges';

  /// 读取单题文字笔记（存入既有 settings 表，兼容全部存量库与加密备份）
  Future<String> getQuestionNote(int questionId) async {
    final db = await database;
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [_questionNoteKey(questionId)],
      limit: 1,
    );
    if (rows.isEmpty) return '';
    return (rows.first['value'] as String?) ?? '';
  }

  /// 读取单题笔记元数据（星级重要度、更新时间、自定义学科）
  Future<QuestionNoteMeta> getQuestionNoteMeta(int questionId) async {
    final db = await database;
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [_questionNoteMetaKey(questionId)],
      limit: 1,
    );
    if (rows.isEmpty) return const QuestionNoteMeta();
    return QuestionNoteMeta.fromJson(rows.first['value'] as String?);
  }

  /// 读取某题在库中的完整题目快照（含题库名、学科、配图数）。
  Future<QuestionNoteSnapshot?> _captureQuestionSnapshot(
    DatabaseExecutor db,
    int questionId,
  ) async {
    final qRows = await db.query(
      'questions',
      where: 'id = ?',
      whereArgs: [questionId],
      limit: 1,
    );
    if (qRows.isEmpty) return null;
    final q = Question.fromMap(qRows.first);
    final bRows = await db.query(
      'question_banks',
      columns: ['name', 'subject'],
      where: 'id = ?',
      whereArgs: [q.bankId],
      limit: 1,
    );
    final bankName = bRows.isEmpty
        ? '题库 #${q.bankId}'
        : ((bRows.first['name'] as String?) ?? '题库 #${q.bankId}');
    final bankSubject =
        bRows.isEmpty ? null : bRows.first['subject'] as String?;
    final imgRows = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM question_images WHERE question_id = ?',
      [questionId],
    );
    final imageCount = (imgRows.first['cnt'] as int?) ?? 0;
    return QuestionNoteSnapshot.fromQuestion(
      q,
      bankName: bankName,
      bankSubject: bankSubject,
      imageCount: imageCount,
      capturedAt: DateTime.now(),
    );
  }

  /// 在删题/删库前，为仍存有非空笔记但尚未写入快照的老记录补齐完整原题快照，
  /// 确保用户的本地笔记及原题信息在删题/删库后不会丢失。
  Future<void> _archiveNoteSnapshotsBeforeDelete(
    DatabaseExecutor txn,
    List<int> questionIds,
  ) async {
    for (final qid in questionIds) {
      final noteRows = await txn.query(
        'settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [_questionNoteKey(qid)],
        limit: 1,
      );
      if (noteRows.isEmpty) continue;
      final noteText = (noteRows.first['value'] as String?)?.trim() ?? '';
      if (noteText.isEmpty) continue;

      final metaRows = await txn.query(
        'settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [_questionNoteMetaKey(qid)],
        limit: 1,
      );
      final existing = metaRows.isEmpty
          ? const QuestionNoteMeta()
          : QuestionNoteMeta.fromJson(metaRows.first['value'] as String?);
      if (existing.snapshot != null) continue;

      final snap = await _captureQuestionSnapshot(txn, qid);
      if (snap == null) continue;
      final nextMeta = existing.copyWith(
        updatedAt: existing.updatedAt ?? DateTime.now(),
        snapshot: snap,
      );
      await txn.insert(
        'settings',
        {'key': _questionNoteMetaKey(qid), 'value': nextMeta.toJson()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  /// 保存单题文字笔记（自动记录完整题目快照；空内容删除内容与元数据记录）
  Future<void> saveQuestionNote(int questionId, String content) async {
    await saveQuestionNoteWithMeta(questionId, content);
  }

  /// 保存单题文字笔记及元数据（星级、自定义学科、更新时间、完整题目快照）
  Future<void> saveQuestionNoteWithMeta(
    int questionId,
    String content, {
    int? stars,
    String? customSubject,
    bool clearCustomSubject = false,
    QuestionNoteSnapshot? snapshot,
  }) async {
    final db = await database;
    final noteKey = _questionNoteKey(questionId);
    final metaKey = _questionNoteMetaKey(questionId);
    final trimmed = content.trim();
    if (trimmed.isEmpty) {
      await db.transaction((txn) async {
        await txn.delete('settings', where: 'key = ?', whereArgs: [noteKey]);
        await txn.delete('settings', where: 'key = ?', whereArgs: [metaKey]);
      });
      return;
    }
    final existing = await getQuestionNoteMeta(questionId);
    final capturedSnap = snapshot ??
        await _captureQuestionSnapshot(db, questionId) ??
        existing.snapshot;
    final nextMeta = existing.copyWith(
      stars: stars,
      updatedAt: DateTime.now(),
      customSubject: customSubject,
      clearCustomSubject: clearCustomSubject,
      snapshot: capturedSnap,
    );
    await db.transaction((txn) async {
      await txn.insert(
        'settings',
        {'key': noteKey, 'value': trimmed},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'settings',
        {'key': metaKey, 'value': nextMeta.toJson()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  /// 仅更新已存在笔记的元数据（例如在「我的笔记」列表里直点五星评分）
  Future<void> updateQuestionNoteMeta(
    int questionId, {
    int? stars,
    String? customSubject,
    bool clearCustomSubject = false,
  }) async {
    final existing = await getQuestionNoteMeta(questionId);
    final nextMeta = existing.copyWith(
      stars: stars,
      updatedAt: DateTime.now(),
      customSubject: customSubject,
      clearCustomSubject: clearCustomSubject,
    );
    final db = await database;
    await db.insert(
      'settings',
      {'key': _questionNoteMetaKey(questionId), 'value': nextMeta.toJson()},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除单题笔记及其元数据
  Future<void> deleteQuestionNote(int questionId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('settings',
          where: 'key = ?', whereArgs: [_questionNoteKey(questionId)]);
      await txn.delete('settings',
          where: 'key = ?', whereArgs: [_questionNoteMetaKey(questionId)]);
    });
  }

  /// 读取学科合并映射（源学科 -> 目标学科）
  Future<Map<String, String>> getNoteSubjectMerges() async {
    final raw = await getSetting(_noteSubjectMergesKey);
    if (raw == null || raw.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String &&
              entry.value is String &&
              (entry.value as String).trim().isNotEmpty)
            entry.key as String: (entry.value as String).trim(),
      };
    } catch (_) {
      return const {};
    }
  }

  /// 保存学科合并映射
  Future<void> saveNoteSubjectMerges(Map<String, String> merges) async {
    if (merges.isEmpty) {
      await deleteSetting(_noteSubjectMergesKey);
      return;
    }
    await setSetting(_noteSubjectMergesKey, jsonEncode(merges));
  }

  /// 统计有效本地笔记条数（包含原题仍在库中，或原题已删但携带完整快照的归档笔记）
  Future<int> getQuestionNoteCount() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT key
      FROM settings
      WHERE key LIKE 'q_note_%'
        AND key NOT LIKE 'q_note_meta_%'
        AND TRIM(value) != ''
    ''');
    if (rows.isEmpty) return 0;
    final ids = <int>[];
    for (final r in rows) {
      final k = r['key'] as String? ?? '';
      final id = int.tryParse(k.substring('q_note_'.length));
      if (id != null) ids.add(id);
    }
    if (ids.isEmpty) return 0;

    final aliveIds = <int>{};
    for (var i = 0; i < ids.length; i += maxBindingVars) {
      final chunk = ids.sublist(i, min(i + maxBindingVars, ids.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final res = await db.rawQuery(
        'SELECT id FROM questions WHERE id IN ($placeholders)',
        chunk,
      );
      for (final row in res) {
        final id = row['id'] as int?;
        if (id != null) aliveIds.add(id);
      }
    }

    final missingIds = ids.where((id) => !aliveIds.contains(id)).toList();
    if (missingIds.isEmpty) return aliveIds.length;

    var archivedCount = 0;
    for (final id in missingIds) {
      final meta = await getQuestionNoteMeta(id);
      if (meta.snapshot != null) archivedCount++;
    }
    return aliveIds.length + archivedCount;
  }

  /// 读取全部有效单题笔记（关联活题信息；原题已删时自动用快照完整还原）。
  Future<List<QuestionNoteRecord>> getAllQuestionNotes() async {
    final db = await database;
    final noteRows = await db.rawQuery('''
      SELECT key, value
      FROM settings
      WHERE key LIKE 'q_note_%'
        AND key NOT LIKE 'q_note_meta_%'
        AND TRIM(value) != ''
    ''');
    if (noteRows.isEmpty) return const [];

    final contentByQid = <int, String>{};
    for (final r in noteRows) {
      final key = r['key'] as String? ?? '';
      final qid = int.tryParse(key.substring('q_note_'.length));
      final value = (r['value'] as String?)?.trim() ?? '';
      if (qid != null && value.isNotEmpty) {
        contentByQid[qid] = value;
      }
    }
    if (contentByQid.isEmpty) return const [];

    final qids = contentByQid.keys.toList();
    final questionsById = <int, Question>{};
    for (var i = 0; i < qids.length; i += maxBindingVars) {
      final chunk = qids.sublist(i, min(i + maxBindingVars, qids.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final qMaps = await db.query(
        'questions',
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
      for (final m in qMaps) {
        final q = Question.fromMap(m);
        if (q.id != null) questionsById[q.id!] = q;
      }
    }

    final metaRows = await db.rawQuery('''
      SELECT key, value
      FROM settings
      WHERE key LIKE 'q_note_meta_%'
    ''');
    final metaByQid = <int, QuestionNoteMeta>{};
    for (final r in metaRows) {
      final key = r['key'] as String? ?? '';
      final qid = int.tryParse(key.substring('q_note_meta_'.length));
      if (qid != null) {
        metaByQid[qid] = QuestionNoteMeta.fromJson(r['value'] as String?);
      }
    }

    final bankIds = questionsById.values.map((q) => q.bankId).toSet().toList();
    final bankById = <int, ({String name, String? subject})>{};
    for (var i = 0; i < bankIds.length; i += maxBindingVars) {
      final chunk = bankIds.sublist(i, min(i + maxBindingVars, bankIds.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final bMaps = await db.query(
        'question_banks',
        columns: ['id', 'name', 'subject'],
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
      for (final m in bMaps) {
        final id = m['id'] as int?;
        if (id != null) {
          bankById[id] = (
            name: (m['name'] as String?) ?? '题库 #$id',
            subject: m['subject'] as String?,
          );
        }
      }
    }

    final aliveImageCounts = questionsById.isEmpty
        ? const <int, int>{}
        : await getImageCountsByQuestions(questionsById.keys.toList());

    final merges = await getNoteSubjectMerges();
    final out = <QuestionNoteRecord>[];
    for (final entry in contentByQid.entries) {
      final qid = entry.key;
      final content = entry.value;
      final meta = metaByQid[qid] ?? const QuestionNoteMeta();
      final liveQ = questionsById[qid];

      if (liveQ != null) {
        final bank = bankById[liveQ.bankId];
        final bankName = bank?.name ?? meta.snapshot?.bankName ?? '题库 #${liveQ.bankId}';
        final bankSubject = bank?.subject ?? meta.snapshot?.bankSubject;
        final liveSnap = QuestionNoteSnapshot.fromQuestion(
          liveQ,
          bankName: bankName,
          bankSubject: bankSubject,
          imageCount: aliveImageCounts[qid] ?? 0,
          capturedAt: meta.snapshot?.capturedAt ?? meta.updatedAt,
        );
        final effectiveSubject = resolveEffectiveSubject(
          customSubject: meta.customSubject,
          bankSubject: bankSubject,
          bankName: bankName,
          merges: merges,
        );
        out.add(
          QuestionNoteRecord(
            question: liveQ,
            bankName: bankName,
            bankSubject: bankSubject,
            content: content,
            stars: meta.clampedStars,
            updatedAt: meta.updatedAt,
            customSubject: meta.customSubject,
            effectiveSubject: effectiveSubject,
            snapshot: liveSnap,
            isArchivedQuestion: false,
          ),
        );
      } else if (meta.snapshot != null) {
        final snap = meta.snapshot!;
        final effectiveSubject = resolveEffectiveSubject(
          customSubject: meta.customSubject,
          bankSubject: snap.bankSubject,
          bankName: snap.bankName,
          merges: merges,
        );
        out.add(
          QuestionNoteRecord(
            question: snap.toQuestion(),
            bankName: snap.bankName,
            bankSubject: snap.bankSubject,
            content: content,
            stars: meta.clampedStars,
            updatedAt: meta.updatedAt,
            customSubject: meta.customSubject,
            effectiveSubject: effectiveSubject,
            snapshot: snap,
            isArchivedQuestion: true,
          ),
        );
      }
    }

    out.sort((a, b) {
      final s = b.stars.compareTo(a.stars);
      if (s != 0) return s;
      final bt = b.updatedAt?.millisecondsSinceEpoch ?? 0;
      final at = a.updatedAt?.millisecondsSinceEpoch ?? 0;
      if (bt != at) return bt.compareTo(at);
      return (b.question.id ?? 0).compareTo(a.question.id ?? 0);
    });
    return out;
  }

  /// 外键级联删除生效（v1.0.2：PRAGMA foreign_keys = ON）与 schema 防护
  Future<void> _onConfigure(Database db) async {
    await db.execute('PRAGMA trusted_schema = OFF');
    await db.execute('PRAGMA foreign_keys = ON');
  }

  /// 索引统一创建（onCreate / onUpgrade 共用，幂等）。
  /// v1.0.2 设计审查修复：补 answered_at / start_time 高频过滤索引，
  /// 并让升级库与全新安装库的索引集保持一致。
  ///
  /// ⚠️ 这里只能放「v2–v6 阶段表就已存在」的索引：本方法在 **v7 迁移**里被调用，
  /// 而 `question_images` 要到 v12 才建表——它的索引必须留在
  /// [_createQuestionImagesTable]（onCreate 与 v12 迁移都会走到）。
  /// 否则 v7 之前的旧库升级时会撞 `no such table: main.question_images`
  /// 而整个 onUpgrade 失败（P1-3 相关：迁移必须能在任意起点跑通）。
  Future<void> _createIndexes(Database db) async {
    const indexes = [
      'CREATE INDEX IF NOT EXISTS idx_questions_bank_id ON questions(bank_id)',
      'CREATE INDEX IF NOT EXISTS idx_answer_records_question_id ON answer_records(question_id)',
      'CREATE INDEX IF NOT EXISTS idx_answer_records_session_id ON answer_records(session_id)',
      'CREATE INDEX IF NOT EXISTS idx_answer_records_answered_at ON answer_records(answered_at)',
      'CREATE INDEX IF NOT EXISTS idx_quiz_sessions_start_time ON quiz_sessions(start_time)',
      'CREATE INDEX IF NOT EXISTS idx_ai_cache_question_id ON ai_cache(question_id)',
    ];
    for (final s in indexes) {
      await db.execute(s);
    }
  }

  /// 同步相关索引（uid 唯一 + 批注设备过滤，v11）。幂等，
  /// onCreate 与 onUpgrade(v11) 共用
  Future<void> _createSyncIndexes(Database db) async {
    const indexes = [
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_question_banks_uid ON question_banks(uid)',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_questions_uid ON questions(uid)',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_quiz_sessions_uid ON quiz_sessions(uid)',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_answer_records_uid ON answer_records(uid)',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_error_book_uid ON error_book(uid)',
      'CREATE INDEX IF NOT EXISTS idx_question_annotations_device ON question_annotations(device_id)',
    ];
    for (final s in indexes) {
      await db.execute(s);
    }
  }

  // ══════════════════════════════════════════════════════════════
  // 结构体检（P1-3 半迁移防护）
  // ══════════════════════════════════════════════════════════════
  //
  // user_version 不可信：备份导入、外部 DB 工具、装回旧版本都会把它改小。
  // 「结构是否完整」是此时唯一可靠的判据，于是把当前 schema（v12）的结构
  // 显式列成清单，逐表逐列核对。
  //
  // ⚠️ 维护约定：**新增 schema 版本时，必须同步扩充下面两份清单**（新表/新列/
  // 新索引），否则老库会被误判成「结构已完整」而跳过后面的迁移。
  // 漏判的后果：查询直接 `no such table` / `no such column`。

  /// v12 完整结构：表 → 必需列（列名取自 [_onCreate] 与 v3–v11 各迁移之和）
  static const Map<String, List<String>> requiredSchemaColumns = {
    'question_banks': ['id', 'name', 'created_at', 'uid', 'updated_at', 'subject'],
    'bank_groups': [
      'id',
      'name',
      'sort_order',
      'created_at',
      'uid',
      'updated_at',
    ],
    'bank_group_refs': ['group_id', 'bank_id', 'created_at'],
    'questions': [
      'id',
      'bank_id',
      'title',
      'options',
      'correct_answer',
      'analysis',
      'question_type',
      'source',
      'knowledge_point',
      'chapter',
      'material',
      'group_key',
      'group_order',
      'occlusion_json',
      'created_at',
      'uid',
      'updated_at',
    ],
    'question_images': [
      'id',
      'question_id',
      'position',
      'mime',
      'width',
      'height',
      'anchor',
      'content',
    ],
    'quiz_sessions': [
      'id',
      'bank_ids',
      'mode',
      'total_questions',
      'start_time',
      'source',
      'uid',
    ],
    'answer_records': [
      'id',
      'question_id',
      'is_correct',
      'answered_at',
      'hidden',
      'source',
      'uid',
      'origin_device',
    ],
    'ai_cache': ['id', 'question_id', 'analysis', 'created_at'],
    'settings': ['key', 'value'],
    'error_book': ['id', 'question_id', 'uid', 'origin_device', 'added_at'],
    'fsrs_cards': [
      'question_id',
      'stability',
      'difficulty',
      'review_count',
      'last_review_at',
      'next_review_at',
    ],
    'session_questions': [
      'session_id',
      'position',
      'question_id',
      'question_uid',
    ],
    'session_banks': ['session_id', 'bank_id'],
    'follow_up_messages': [
      'id',
      'question_id',
      'role',
      'content',
      'created_at',
    ],
    'question_annotations': [
      'question_id',
      'device_id',
      'data',
      'updated_at',
    ],
  };

  /// v12 必需索引（[_createIndexes] + [_createSyncIndexes] + 两张表的专属索引）
  static const List<String> requiredSchemaIndexes = [
    'idx_questions_bank_id',
    'idx_answer_records_question_id',
    'idx_answer_records_session_id',
    'idx_answer_records_answered_at',
    'idx_quiz_sessions_start_time',
    'idx_ai_cache_question_id',
    'idx_question_images_question',
    'idx_question_images_slot',
    'idx_question_banks_uid',
    'idx_questions_uid',
    'idx_quiz_sessions_uid',
    'idx_answer_records_uid',
    'idx_error_book_uid',
    'idx_question_annotations_device',
    'idx_session_questions_session',
    'idx_follow_up_question',
    'idx_bank_groups_uid',
    'idx_bank_group_refs_bank',
  ];

  /// 库里已有的表名（含 sqlite_ 内部表，调用方自行忽略）
  Future<Set<String>> _tableNames(DatabaseExecutor db) async {
    final rows = await db
        .rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'");
    return {for (final r in rows) r['name'] as String};
  }

  /// 某张表的列名集合（表不存在时为空集）
  Future<Set<String>> _tableColumns(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    return {for (final r in rows) r['name'] as String};
  }

  /// 补列：列已存在就跳过（迁移可重复执行；半迁移的库可能已物理含该列）
  Future<void> _addColumnIfMissing(
      DatabaseExecutor db, String table, String column, String type) async {
    final cols = await _tableColumns(db, table);
    if (cols.contains(column)) return;
    await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
  }

  /// 结构体检：表、列、索引是否全部到位。
  ///
  /// 宁可判成「不完整」（多跑一遍幂等迁移，毫秒级），也绝不把缺表/缺列的库
  /// 误判成最新——那正是 P1-3 的半迁移事故。
  Future<bool> _hasCompleteSchema(DatabaseExecutor db) async {
    final tables = await _tableNames(db);
    for (final entry in requiredSchemaColumns.entries) {
      if (!tables.contains(entry.key)) return false;
      final cols = await _tableColumns(db, entry.key);
      for (final c in entry.value) {
        if (!cols.contains(c)) return false;
      }
    }
    final indexes = (await db
            .rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'"))
        .map((r) => r['name'] as String)
        .toSet();
    for (final i in requiredSchemaIndexes) {
      if (!indexes.contains(i)) return false;
    }
    return true;
  }

  /// 幂等建表（**不依赖版本号**）：把 v12 的全部表按 `CREATE TABLE IF NOT EXISTS`
  /// 建一遍，每张表取各版本里的**最新形态**（v11 的 uid / 设备列、v12 的配图表都已并入）。
  ///
  /// 为什么必须与 oldVersion 解耦（t12 抓到的真事故）：这些建表语句原本分散在
  /// `oldVersion < 2/3/4/8/9/10/12` 各分支里，只有**从更早版本一路升上来**才会执行。
  /// 一旦 user_version 被外部改小成中间值（如 6）而库又缺后面版本的表，
  /// 这些分支全都不进 → 缺表永远不补，紧接着 `_createIndexes` 直接
  /// `no such table`，库彻底打不开（实测：user_version=6 + 缺 ai_cache/error_book →
  /// `no such table: main.ai_cache`）。现在只要结构体检不通过就先无条件跑这一遍，
  /// 任意残缺状态都能补齐。
  Future<void> _ensureSchema(Database db) async {
    // 基础表（v1 起就有）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS question_banks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        file_source TEXT,
        question_count INTEGER DEFAULT 0,
        created_at TEXT NOT NULL,
        uid TEXT,
        updated_at TEXT,
        subject TEXT
      )
    ''');
    // v13 题库分组：分组是标签，题库与分组多对多；
    // 「未分组」= 没有关联行的题库（删分组只删标签，不动题库）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bank_groups (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        sort_order INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        uid TEXT,
        updated_at TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bank_group_refs (
        group_id INTEGER NOT NULL,
        bank_id INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        PRIMARY KEY (group_id, bank_id),
        FOREIGN KEY (group_id) REFERENCES bank_groups(id) ON DELETE CASCADE,
        FOREIGN KEY (bank_id) REFERENCES question_banks(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS quiz_sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bank_ids TEXT NOT NULL,
        mode TEXT NOT NULL,
        total_questions INTEGER NOT NULL,
        correct_count INTEGER DEFAULT 0,
        wrong_count INTEGER DEFAULT 0,
        start_time TEXT NOT NULL,
        end_time TEXT,
        duration_seconds INTEGER DEFAULT 0,
        source TEXT NOT NULL DEFAULT 'real',
        uid TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    // v2 起（options 由固定列改成 JSON 文本列）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS questions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bank_id INTEGER NOT NULL,
        title TEXT NOT NULL,
        options TEXT NOT NULL DEFAULT '[]',
        correct_answer TEXT NOT NULL,
        analysis TEXT,
        question_type TEXT DEFAULT 'single_choice',
        source TEXT,
        knowledge_point TEXT,
        chapter TEXT,
        material TEXT,
        group_key TEXT,
        group_order INTEGER,
        occlusion_json TEXT,
        created_at TEXT NOT NULL,
        uid TEXT,
        updated_at TEXT,
        FOREIGN KEY (bank_id) REFERENCES question_banks(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS answer_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL,
        session_id INTEGER,
        user_answer TEXT,
        is_correct INTEGER NOT NULL,
        ai_analysis TEXT,
        answered_at TEXT NOT NULL,
        hidden INTEGER NOT NULL DEFAULT 0,
        source TEXT NOT NULL DEFAULT 'real',
        uid TEXT,
        origin_device TEXT,
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ai_cache (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL UNIQUE,
        analysis TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    // v3 / v4（error_book 取 v11 形态：真正需要老形态的库由 [_ensureV11Tables] 负责重建）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS error_book (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL,
        uid TEXT,
        origin_device TEXT NOT NULL DEFAULT '',
        added_at TEXT NOT NULL,
        UNIQUE (question_id, origin_device),
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS fsrs_cards (
        question_id INTEGER PRIMARY KEY,
        stability REAL DEFAULT 0.5,
        difficulty REAL DEFAULT 5.0,
        review_count INTEGER DEFAULT 0,
        last_review_at TEXT,
        next_review_at TEXT,
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    // v8 / v9 / v10（同样取 v11 形态）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS session_questions (
        session_id INTEGER NOT NULL,
        position INTEGER NOT NULL,
        question_id INTEGER NOT NULL,
        question_uid TEXT,
        PRIMARY KEY (session_id, position),
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS session_banks (
        session_id INTEGER NOT NULL,
        bank_id INTEGER NOT NULL,
        PRIMARY KEY (session_id, bank_id),
        FOREIGN KEY (bank_id) REFERENCES question_banks(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS follow_up_messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL,
        role TEXT NOT NULL,
        content TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS question_annotations (
        question_id INTEGER NOT NULL,
        device_id TEXT NOT NULL,
        data TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (question_id, device_id),
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    // v12 配图表（连带它的两个索引）
    await _createQuestionImagesTable(db);
  }

  /// 列补齐（幂等、不依赖版本号）：v5–v11 引入的列。表由 [_ensureSchema] 保证存在。
  ///
  /// 复合主键那两张表（error_book / question_annotations）的**形态**不在这里补，
  /// 交给 [_ensureV11Tables] 按列存在性决定是否重建。
  Future<void> _ensureColumns(Database db) async {
    await _addColumnIfMissing(db, 'questions', 'knowledge_point', 'TEXT');
    await _addColumnIfMissing(db, 'questions', 'chapter', 'TEXT'); // F5 章节
    await _addColumnIfMissing(db, 'questions', 'material', 'TEXT'); // P2 共用材料
    await _addColumnIfMissing(db, 'questions', 'group_key', 'TEXT'); // P2 材料分组键
    await _addColumnIfMissing(db, 'questions', 'group_order', 'INTEGER'); // P2 组内序号
    await _addColumnIfMissing(db, 'questions', 'occlusion_json', 'TEXT'); // P3 图片遮挡框
    await _addColumnIfMissing(db, 'question_banks', 'subject', 'TEXT'); // F3b 学科
    await _addColumnIfMissing(
        db, 'answer_records', 'hidden', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(
        db, 'answer_records', 'source', "TEXT NOT NULL DEFAULT 'real'");
    await _addColumnIfMissing(
        db, 'quiz_sessions', 'source', "TEXT NOT NULL DEFAULT 'real'");
    // v11 同步列
    await _addColumnIfMissing(db, 'question_banks', 'uid', 'TEXT');
    await _addColumnIfMissing(db, 'question_banks', 'updated_at', 'TEXT');
    await _addColumnIfMissing(db, 'questions', 'uid', 'TEXT');
    await _addColumnIfMissing(db, 'questions', 'updated_at', 'TEXT');
    await _addColumnIfMissing(db, 'quiz_sessions', 'uid', 'TEXT');
    await _addColumnIfMissing(db, 'session_questions', 'question_uid', 'TEXT');
    await _addColumnIfMissing(db, 'answer_records', 'uid', 'TEXT');
    await _addColumnIfMissing(db, 'answer_records', 'origin_device', 'TEXT');
    await _addColumnIfMissing(db, 'error_book', 'uid', 'TEXT');
  }

  /// 索引收尾（幂等、不依赖版本号）：两套索引 + 两张表的专属索引。
  /// 必须在建表与补列之后跑（`_createSyncIndexes` 依赖 uid / device_id 列）。
  Future<void> _ensureIndexes(Database db) async {
    await _createIndexes(db);
    await db.execute('CREATE INDEX IF NOT EXISTS idx_session_questions_session '
        'ON session_questions(session_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_follow_up_question '
        'ON follow_up_messages(question_id)');
    await _createSyncIndexes(db);
    // v13 题库分组索引（分组唯一标识 + 按题库反查关联）
    await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_bank_groups_uid '
        'ON bank_groups(uid)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_bank_group_refs_bank '
        'ON bank_group_refs(bank_id)');
  }

  /// 结构缺失时的补齐入口（onUpgrade 与「版本号被重置」的 onCreate 共用）。
  ///
  /// 顺序有讲究，且**与 oldVersion 解耦**——原因见 [_ensureSchema]：
  ///   ① v1→v2 的破坏性重建（仅当 questions 还是 v1 固定列形态；必须在建表之前，
  ///      否则刚建出来的新表又被 DROP）；
  ///   ② [_ensureSchema] 幂等建全部表；
  ///   ③ [_ensureColumns] 幂等补列；
  ///   ④ v11 的**数据**迁移（uid 回填等）只在 oldVersion<11 时做——给已经迁好的库
  ///      换 uid 会破坏同步身份；表形态修复 [_ensureV11Tables] 则无条件做（幂等）；
  ///   ⑤ [_ensureIndexes] 幂等建索引。
  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    // ── P1-3 半迁移防护 ──────────────────────────────────────────────
    // oldVersion 不可信（备份/外部工具/装回旧版都会把它改小），所以先做结构体检：
    // **结构已完整**才允许直接抬版本号跳过迁移；否则一律往下走正常迁移补齐。
    // 旧实现只看「questions 表在不在」就整体早退，结果把缺表/缺列的半迁移库
    // 当成「已是最新」，之后一路 no such table / no such column。
    if (await _hasCompleteSchema(db)) {
      await db.execute('PRAGMA user_version = $newVersion');
      return;
    }

    // ① v1 → v2：options 从「固定列」改成 JSON 文本列，旧形态必须重建（会丢题，
    //    所以只在确认还不是 v2 形态时做）。
    if (oldVersion < 2) {
      final qCols = await _tableColumns(db, 'questions');
      if (qCols.isNotEmpty && !qCols.contains('options')) {
        await db.execute('DROP TABLE IF EXISTS questions');
        await db.execute('DROP TABLE IF EXISTS answer_records');
        await db.execute('DROP TABLE IF EXISTS ai_cache');
      }
    }

    // ②③ 幂等建表 + 补列（不依赖版本号）
    await _ensureSchema(db);
    await _ensureColumns(db);

    // ④ v11 数据迁移（版本门控）+ v11 表形态修复（幂等）
    if (oldVersion < 11) {
      await _migrateDataToV11(db);
    }
    await _ensureV11Tables(db);

    // ⑤ 索引
    await _ensureIndexes(db);
  }

  /// 题目配图表（v12）。图片随题存取、随题级联删除；
  /// position 为题内槽位，与题目文本里的 `{{img:N}}` 占位符对应。
  Future<void> _createQuestionImagesTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS question_images (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        question_id INTEGER NOT NULL,
        position INTEGER NOT NULL,
        mime TEXT NOT NULL DEFAULT 'image/jpeg',
        width INTEGER NOT NULL DEFAULT 0,
        height INTEGER NOT NULL DEFAULT 0,
        anchor TEXT,
        content BLOB NOT NULL,
        FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
      )
    ''');
    // 槽位唯一：同步合并按 (题, 槽位) 幂等补插（INSERT OR IGNORE）；
    // 查询索引与 onCreate/升级两条路径共用（IF NOT EXISTS 幂等）
    await db.execute('CREATE INDEX IF NOT EXISTS idx_question_images_question '
        'ON question_images(question_id)');
    await db
        .execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_question_images_slot '
            'ON question_images(question_id, position)');
  }

  /// v10→v11 的**数据**迁移（只在 oldVersion<11 时跑）：
  /// 同步实体补 uid（含既有行 uuid v4 回填）、既有批注/错题/作答记录的归属设备
  /// 记为本机、session_questions.question_uid 按题目关联回填。
  /// 表形态（复合主键 / 唯一约束）不在这里改，见 [_ensureV11Tables]。
  Future<void> _migrateDataToV11(Database db) async {
    final deviceId = await DeviceService.instance.deviceId;
    const uuid = Uuid();

    Future<void> addCol(String table, String col, String type) async {
      final cols = (await db.rawQuery('PRAGMA table_info($table)'))
          .map((r) => r['name'] as String)
          .toList();
      if (!cols.contains(col)) {
        await db.execute('ALTER TABLE $table ADD COLUMN $col $type');
      }
    }

    await addCol('question_banks', 'uid', 'TEXT');
    await addCol('question_banks', 'updated_at', 'TEXT');
    await addCol('questions', 'uid', 'TEXT');
    await addCol('questions', 'updated_at', 'TEXT');
    await addCol('quiz_sessions', 'uid', 'TEXT');
    await addCol('session_questions', 'question_uid', 'TEXT');
    await addCol('answer_records', 'uid', 'TEXT');
    await addCol('answer_records', 'origin_device', 'TEXT');

    // uid 回填（批量）
    Future<void> backfillUid(String table) async {
      final rows = await db.rawQuery('SELECT id FROM $table WHERE uid IS NULL');
      if (rows.isEmpty) return;
      final batch = db.batch();
      for (final r in rows) {
        batch.update(table, {'uid': uuid.v4()},
            where: 'id = ?', whereArgs: [r['id']]);
      }
      await batch.commit(noResult: true);
    }

    await backfillUid('question_banks');
    await backfillUid('questions');
    await backfillUid('quiz_sessions');
    await backfillUid('answer_records');

    await db.execute(
        'UPDATE question_banks SET updated_at = created_at WHERE updated_at IS NULL');
    await db.execute(
        'UPDATE questions SET updated_at = created_at WHERE updated_at IS NULL');
    await db.execute(
        "UPDATE answer_records SET origin_device = ? WHERE origin_device IS NULL OR origin_device = ''",
        [deviceId]);
    // session_questions.question_uid 按题目关联回填（悬空引用保持 NULL）
    await db.execute('''
      UPDATE session_questions SET question_uid = (
        SELECT q.uid FROM questions q WHERE q.id = session_questions.question_id
      ) WHERE question_uid IS NULL
    ''');
  }

  /// v11 的**表形态**修复（幂等、与版本号无关，内部按列存在性判断）：
  /// - error_book：`question_id UNIQUE` → `(question_id, origin_device)` 唯一；
  /// - question_annotations：单列主键 → `(question_id, device_id)` 复合主键。
  /// SQLite 改不了主键/唯一约束，只能重建；这也是唯一能修「表在但形态不对」的地方
  /// （ALTER 补不出复合主键），所以它不能只在 oldVersion<11 时跑。
  ///
  /// 已经是 v11 形态（含 origin_device / device_id 列）就原样保留：重建会给既有行
  /// 换新 uid、把归属一律写成本机——重复执行会破坏同步身份、把他端数据误判为本机。
  Future<void> _ensureV11Tables(Database db) async {
    String? cachedDeviceId;
    Future<String> getDeviceId() async =>
        cachedDeviceId ??= await DeviceService.instance.deviceId;
    const uuid = Uuid();

    // 兜底：万一 error_book 已是 v11 形态却缺 uid 列（半迁移），在这里补上——
    // [_createSyncIndexes] 会给 error_book.uid 建唯一索引，缺列会直接报错。
    await _addColumnIfMissing(db, 'error_book', 'uid', 'TEXT');
    if (!(await _tableColumns(db, 'error_book')).contains('origin_device')) {
      final ebRows = await db.rawQuery(
        'SELECT e.id, e.question_id, e.added_at FROM error_book e '
        'INNER JOIN questions q ON q.id = e.question_id',
      );
      await db.execute('DROP TABLE error_book');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS error_book (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          question_id INTEGER NOT NULL,
          uid TEXT,
          origin_device TEXT NOT NULL DEFAULT '',
          added_at TEXT NOT NULL,
          UNIQUE (question_id, origin_device),
          FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
        )
      ''');
      if (ebRows.isNotEmpty) {
        final deviceId = await getDeviceId();
        final batch = db.batch();
        for (final r in ebRows) {
          batch.insert('error_book', {
            'id': r['id'],
            'question_id': r['question_id'],
            'uid': uuid.v4(),
            'origin_device': deviceId,
            'added_at': r['added_at'],
          });
        }
        await batch.commit(noResult: true);
      }
    }

    if (!(await _tableColumns(db, 'question_annotations'))
        .contains('device_id')) {
      final anRows = await db.rawQuery(
        'SELECT a.question_id, a.data, a.updated_at FROM question_annotations a '
        'INNER JOIN questions q ON q.id = a.question_id',
      );
      await db.execute('DROP TABLE question_annotations');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS question_annotations (
          question_id INTEGER NOT NULL,
          device_id TEXT NOT NULL,
          data TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          PRIMARY KEY (question_id, device_id),
          FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
        )
      ''');
      if (anRows.isNotEmpty) {
        final deviceId = await getDeviceId();
        final batch = db.batch();
        for (final r in anRows) {
          batch.insert('question_annotations', {
            'question_id': r['question_id'],
            'device_id': deviceId,
            'data': r['data'],
            'updated_at': r['updated_at'],
          });
        }
        await batch.commit(noResult: true);
      }
    }
  }

  /// 建库。注意：sqflite 对 `user_version == 0` **一律回调 onCreate**——库文件
  /// 已存在、只是版本号被外部工具/备份/回滚重置为 0 的老库也会走到这里
  /// （见 sqflite_common 的 `oldVersion == 0 → onCreate` 分支）。
  /// 若按「空库」重建，第一条 CREATE TABLE 就会撞上
  /// `table question_banks already exists`，整个库再也打不开（P1-3）。
  /// 因此库里已经有表时改走与 [_onUpgrade] 同一套幂等补齐，而不是重建。
  Future<void> _onCreate(Database db, int version) async {
    if ((await _tableNames(db)).isNotEmpty) {
      await _onUpgrade(db, 0, version);
      return;
    }
    // 幂等建表 + 两套索引：与 onUpgrade 共用同一份实现（[_ensureSchema] /
    // [_ensureIndexes]），今后加表只改一处，onCreate 与迁移不会再分叉。
    await _ensureSchema(db);
    await _ensureIndexes(db);
  }

  // ======================== 局域网同步 DAO（v11） ========================
  //
  // 同步引擎按 uid 合并：新则插、已有按时间取新。批注按 (题,设备) 隔离，
  // 绝不覆盖他端批注。参数统一收 DatabaseExecutor，便于仓库层包进单事务。
  // 以下 [row] 均为已完成本地 id 映射后的列集（不含自增 id）。

  /// 按 uid 查本地题库行（不存在返回 null）
  Future<Map<String, dynamic>?> bankRowByUid(
      DatabaseExecutor db, String uid) async {
    final rows =
        await db.query('question_banks', where: 'uid = ?', whereArgs: [uid]);
    return rows.isEmpty ? null : rows.first;
  }

  /// 按 uid 查本地题目行（不存在返回 null）
  Future<Map<String, dynamic>?> questionRowByUid(
      DatabaseExecutor db, String uid) async {
    final rows =
        await db.query('questions', where: 'uid = ?', whereArgs: [uid]);
    return rows.isEmpty ? null : rows.first;
  }

  /// 按 uid 查本地会话行（不存在返回 null）
  Future<Map<String, dynamic>?> sessionRowByUid(
      DatabaseExecutor db, String uid) async {
    final rows =
        await db.query('quiz_sessions', where: 'uid = ?', whereArgs: [uid]);
    return rows.isEmpty ? null : rows.first;
  }

  /// 按 uid upsert 题库：新则插；已有且传入 updated_at 更新则更新名/题数。
  /// 返回本地 id
  Future<int> upsertBankByUid(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    final existing = await bankRowByUid(db, row['uid'] as String);
    if (existing == null) {
      return await db.insert('question_banks', row);
    }
    final id = existing['id'] as int;
    final oldAt = (existing['updated_at'] as String?) ?? '';
    final newAt = (row['updated_at'] as String?) ?? '';
    if (newAt.compareTo(oldAt) > 0) {
      await db.update(
          'question_banks',
          {
            'name': row['name'],
            'file_source': row['file_source'],
            'question_count': row['question_count'],
            if (row.containsKey('subject')) 'subject': row['subject'],
            'updated_at': newAt.isEmpty ? null : newAt,
          },
          where: 'id = ?',
          whereArgs: [id]);
    }
    return id;
  }

  /// 按 uid upsert 题目：新则插；已有且传入 updated_at 更新则更新内容。
  /// [row] 的 bank_id 必须已映射为本地 id。返回本地 id；
  /// bank_id 为 null（对端题库未同步到）返回 -1 表示跳过。
  Future<int> upsertQuestionByUid(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    if (row['bank_id'] == null) return -1;
    final existing = await questionRowByUid(db, row['uid'] as String);
    if (existing == null) {
      return await db.insert('questions', row);
    }
    final id = existing['id'] as int;
    final oldAt = (existing['updated_at'] as String?) ?? '';
    final newAt = (row['updated_at'] as String?) ?? '';
    if (newAt.compareTo(oldAt) > 0) {
      await db.update(
          'questions',
          {
            'bank_id': row['bank_id'],
            'title': row['title'],
            'options': row['options'],
            'correct_answer': row['correct_answer'],
            'analysis': row['analysis'],
            'question_type': row['question_type'],
            'source': row['source'],
            'knowledge_point': row['knowledge_point'],
            if (row.containsKey('chapter')) 'chapter': row['chapter'],
            if (row.containsKey('material')) 'material': row['material'],
            if (row.containsKey('group_key')) 'group_key': row['group_key'],
            if (row.containsKey('group_order')) 'group_order': row['group_order'],
            if (row.containsKey('occlusion_json'))
              'occlusion_json': row['occlusion_json'],
            'updated_at': newAt.isEmpty ? null : newAt,
          },
          where: 'id = ?',
          whereArgs: [id]);
    }
    return id;
  }

  /// 按 uid upsert 会话：新则插；已有则按 (end_time ?? start_time) 取新，
  /// 会话只在创建设备上完结，取新即收敛。返回本地 id。
  Future<int> upsertSessionByUid(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    final existing = await sessionRowByUid(db, row['uid'] as String);
    if (existing == null) {
      return await db.insert('quiz_sessions', row);
    }
    final id = existing['id'] as int;
    String stamp(Map<String, dynamic> r) =>
        (r['end_time'] as String?) ?? (r['start_time'] as String? ?? '');
    if (stamp(row).compareTo(stamp(existing)) > 0) {
      await db.update(
          'quiz_sessions',
          {
            'bank_ids': row['bank_ids'],
            'mode': row['mode'],
            'total_questions': row['total_questions'],
            'correct_count': row['correct_count'],
            'wrong_count': row['wrong_count'],
            'start_time': row['start_time'],
            'end_time': row['end_time'],
            'duration_seconds': row['duration_seconds'],
            'source': row['source'],
          },
          where: 'id = ?',
          whereArgs: [id]);
    }
    return id;
  }

  /// 按 uid upsert 作答记录：新则插；已有且 answered_at 更新则更新答案/判定。
  /// [row] 的 question_id 必须已映射为本地 id；session_id 可为 null
  Future<void> upsertAnswerRecordByUid(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    if (row['question_id'] == null) return; // 对应题目未同步到，丢弃孤儿记录
    final uid = row['uid'] as String;
    final rows =
        await db.query('answer_records', where: 'uid = ?', whereArgs: [uid]);
    if (rows.isEmpty) {
      await db.insert('answer_records', row);
      return;
    }
    final oldAt = (rows.first['answered_at'] as String?) ?? '';
    final newAt = (row['answered_at'] as String?) ?? '';
    if (newAt.compareTo(oldAt) > 0) {
      await db.update(
          'answer_records',
          {
            'user_answer': row['user_answer'],
            'is_correct': row['is_correct'],
            'ai_analysis': row['ai_analysis'],
            'answered_at': newAt,
            'hidden': row['hidden'],
            'session_id': row['session_id'],
          },
          where: 'id = ?',
          whereArgs: [rows.first['id']]);
    }
  }

  /// 按 (question_id, origin_device) upsert 错题：新则插；已有保持最早收藏时间，
  /// 两端同一题错题共存互不覆盖。重复推送（同 uid）幂等。
  Future<void> upsertErrorBookEntry(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    if (row['question_id'] == null) return;
    final originDevice = row['origin_device'];
    if (originDevice is! String || originDevice.trim().isEmpty) return;
    final uid = row['uid'];
    if (uid is String && uid.isNotEmpty) {
      final byUid = await db.query(
        'error_book',
        columns: ['id'],
        where: 'uid = ?',
        whereArgs: [uid],
        limit: 1,
      );
      if (byUid.isNotEmpty) return;
    }
    final rows = await db.query('error_book',
        where: 'question_id = ? AND origin_device = ?',
        whereArgs: [row['question_id'], originDevice]);
    if (rows.isEmpty) {
      await db.insert(
        'error_book',
        row,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return;
    }
    // 旧库回填前 uid 可能为空：补上，保证重复推送幂等
    if (rows.first['uid'] == null && row['uid'] != null) {
      await db.update('error_book', {'uid': row['uid']},
          where: 'id = ?', whereArgs: [rows.first['id']]);
    }
  }

  /// 按 (question_id, device_id) upsert 批注：他端批注存其 device_id 下，
  /// 绝不覆盖本机批注；同设备重复推送按 updated_at 取新。
  Future<void> upsertAnnotationByDevice(
      DatabaseExecutor db, Map<String, dynamic> row) async {
    if (row['question_id'] == null) return;
    final rows = await db.query('question_annotations',
        where: 'question_id = ? AND device_id = ?',
        whereArgs: [row['question_id'], row['device_id']]);
    if (rows.isEmpty) {
      await db.insert('question_annotations', row);
      return;
    }
    final oldAt = (rows.first['updated_at'] as String?) ?? '';
    final newAt = (row['updated_at'] as String?) ?? '';
    if (newAt.compareTo(oldAt) > 0) {
      await db.update(
          'question_annotations',
          {
            'data': row['data'],
            'updated_at': newAt,
          },
          where: 'question_id = ? AND device_id = ?',
          whereArgs: [row['question_id'], row['device_id']]);
    }
  }

  /// 按设备取某题批注行（刷题页只显示本机；同步拉取他端用全量查询）
  Future<List<Map<String, dynamic>>> getAnnotationsByDevice(
      int questionId, String deviceId) async {
    final db = await database;
    return await db.query('question_annotations',
        where: 'question_id = ? AND device_id = ?',
        whereArgs: [questionId, deviceId]);
  }

  /// 替换会话题目顺序（同步他端断点续刷数据：先删后插）
  Future<void> replaceSessionQuestions(DatabaseExecutor db, int sessionId,
      List<Map<String, dynamic>> entries) async {
    await db.delete('session_questions',
        where: 'session_id = ?', whereArgs: [sessionId]);
    if (entries.isEmpty) return;
    final batch = db.batch();
    for (final e in entries) {
      batch.insert('session_questions', e,
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  // ======================== QuestionBank CRUD ========================

  Future<int> insertBank(QuestionBank bank) async {
    final db = await database;
    final map = bank.toMap();
    // v11 同步：新题库自动分配全局 uid（跨设备一致标识）
    map['uid'] ??= const Uuid().v4();
    map['updated_at'] ??= bank.createdAt;
    return await db.insert('question_banks', map);
  }

  Future<List<QuestionBank>> getAllBanks() async {
    final db = await database;
    final maps = await db.query('question_banks', orderBy: 'created_at DESC');
    return maps.map((m) => QuestionBank.fromMap(m)).toList();
  }

  Future<void> updateBankQuestionCount(int bankId, int count) async {
    final db = await database;
    await db.update(
        'question_banks',
        {
          'question_count': count,
          // v11 同步：题数变化可被对端按 updated_at 取新合并
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [bankId]);
  }

  /// F3b：更新题库学科标签。
  Future<void> updateBankSubject(int bankId, String? subject) async {
    final db = await database;
    await db.update(
      'question_banks',
      {'subject': subject, 'updated_at': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: [bankId],
    );
  }

  Future<void> deleteBank(int bankId) async {
    final db = await database;
    // v1.0.2 设计审查修复：单条 IN 删除 + 事务，替代逐题循环（N+1 且无事务）
    await db.transaction((txn) async {
      // 删除题库前先把关联笔记补齐完整原题快照，防止笔记随题库丢失
      final qIdRows = await txn.query(
        'questions',
        columns: ['id'],
        where: 'bank_id = ?',
        whereArgs: [bankId],
      );
      final qIds = [
        for (final r in qIdRows)
          if (r['id'] is int) r['id'] as int,
      ];
      if (qIds.isNotEmpty) {
        await _archiveNoteSnapshotsBeforeDelete(txn, qIds);
      }
      // 显式清理 answer_records（外键级联兜底）
      await txn.delete('answer_records',
          where: 'question_id IN (SELECT id FROM questions WHERE bank_id = ?)',
          whereArgs: [bankId]);
      // v1.0.3 手写批注：随题库删除清理（外键级联兜底，与 answer_records 同模式）
      await txn.delete('question_annotations',
          where: 'question_id IN (SELECT id FROM questions WHERE bank_id = ?)',
          whereArgs: [bankId]);
      await txn.delete('questions', where: 'bank_id = ?', whereArgs: [bankId]);
      // v13 分组关联随题库删除（外键级联兜底）
      await txn
          .delete('bank_group_refs', where: 'bank_id = ?', whereArgs: [bankId]);
      await txn.delete('question_banks', where: 'id = ?', whereArgs: [bankId]);
    });
  }

  // ======================== BankGroup CRUD（v13 题库分组）========================

  Future<List<BankGroup>> getAllGroups() async {
    final db = await database;
    final maps =
        await db.query('bank_groups', orderBy: 'sort_order ASC, id ASC');
    return maps.map((m) => BankGroup.fromMap(m)).toList();
  }

  Future<int> insertGroup(BankGroup group) async {
    final db = await database;
    var order = group.sortOrder;
    if (order == 0) {
      // sortOrder 未指定 → 追加到末尾
      final rows = await db.rawQuery(
          'SELECT COALESCE(MAX(sort_order), 0) AS m FROM bank_groups');
      order = ((rows.first['m'] as int?) ?? 0) + 1;
    }
    final map = group.copyWith(sortOrder: order).toMap();
    map['uid'] ??= const Uuid().v4();
    map['updated_at'] ??= group.createdAt;
    return await db.insert('bank_groups', map);
  }

  Future<void> renameGroup(int groupId, String name) async {
    final db = await database;
    await db.update(
        'bank_groups',
        {
          'name': name,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [groupId]);
  }

  /// 按传入顺序重写 sort_order（1 起）
  Future<void> reorderGroups(List<int> orderedIds) async {
    final db = await database;
    await db.transaction((txn) async {
      for (var i = 0; i < orderedIds.length; i++) {
        await txn.update('bank_groups', {'sort_order': i + 1},
            where: 'id = ?', whereArgs: [orderedIds[i]]);
      }
    });
  }

  /// 删分组 = 只删标签；组内题库自然回到「未分组」（关联行一并清理）
  Future<void> deleteGroup(int groupId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('bank_group_refs',
          where: 'group_id = ?', whereArgs: [groupId]);
      await txn.delete('bank_groups', where: 'id = ?', whereArgs: [groupId]);
    });
  }

  /// 题库 → 分组 id 列表（题库页一次取全量映射）
  Future<Map<int, List<int>>> getBankGroupMap() async {
    final db = await database;
    final rows = await db.query('bank_group_refs',
        columns: ['bank_id', 'group_id'], orderBy: 'group_id ASC');
    final map = <int, List<int>>{};
    for (final r in rows) {
      (map[r['bank_id'] as int] ??= []).add(r['group_id'] as int);
    }
    return map;
  }

  /// 把若干题库放进指定分组（幂等：已在组内的忽略）
  Future<void> addBanksToGroup(int groupId, List<int> bankIds) async {
    if (bankIds.isEmpty) return;
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final batch = db.batch();
    for (final bankId in bankIds) {
      batch.insert('bank_group_refs',
          {'group_id': groupId, 'bank_id': bankId, 'created_at': now},
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// 把题库移出分组（拖到「未分组」或取消勾选时用）
  Future<void> removeBanksFromGroup(int groupId, List<int> bankIds) async {
    if (bankIds.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(bankIds.length, '?').join(',');
    await db.delete('bank_group_refs',
        where: 'group_id = ? AND bank_id IN ($placeholders)',
        whereArgs: [groupId, ...bankIds]);
  }

  /// 整体替换某题库的分组归属（编辑分组弹窗保存时用）
  Future<void> setBankGroups(int bankId, List<int> groupIds) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      await txn
          .delete('bank_group_refs', where: 'bank_id = ?', whereArgs: [bankId]);
      final batch = txn.batch();
      for (final gid in groupIds) {
        batch.insert('bank_group_refs',
            {'group_id': gid, 'bank_id': bankId, 'created_at': now},
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await batch.commit(noResult: true);
    });
  }

  /// 某分组下的题库 id 列表
  Future<List<int>> getBankIdsInGroup(int groupId) async {
    final db = await database;
    final rows = await db.query('bank_group_refs',
        columns: ['bank_id'], where: 'group_id = ?', whereArgs: [groupId]);
    return rows.map((r) => r['bank_id'] as int).toList();
  }

  // ======================== Question CRUD ========================

  /// 批量插题，返回插入后的题目 id（与入参同序）。
  /// v12：题带配图时一并写入 question_images——图片是题目的一部分，随题落库。
  Future<List<int>> insertQuestions(List<Question> questions) async {
    final db = await database;
    // v1.27 导入提速：包显式事务（无事务时每条插入独立 fsync，
    // 大题库导入慢一个数量级；与 simulateLongTermUse 同策略）
    return await db.transaction((txn) async {
      final batch = txn.batch();
      for (final q in questions) {
        final map = q.toMap();
        // v11 同步：新题自动分配全局 uid；updated_at 缺省同 created_at
        map['uid'] ??= const Uuid().v4();
        map['updated_at'] ??= q.createdAt;
        batch.insert('questions', map);
      }
      final results = await batch.commit(noResult: false);
      final ids = results.map((e) => e as int).toList();

      final imgBatch = txn.batch();
      var hasImages = false;
      for (var i = 0; i < questions.length; i++) {
        for (final img in questions[i].images) {
          hasImages = true;
          imgBatch.insert(
              'question_images',
              img.toMap()
                ..['question_id'] = ids[i]
                ..remove('id'));
        }
      }
      if (hasImages) await imgBatch.commit(noResult: true);
      return ids;
    });
  }

  /// 批量装载题目配图（题内按 position 升序），返回 questionId → images
  ///
  /// 按 [maxBindingVars] 分块：整库/整错题集上千个 id 塞进一条 `IN (...)`，在
  /// SQLite < 3.32（Android ≤ 11 出厂版本，绑定变量上限 999）上会抛
  /// `too many SQL variables`（与 [getFsrsCardsByIds] 同口径）。
  /// 分块会打乱跨块顺序，因此结果显式按 question_id 升序重建，
  /// 与原先「单条查询 + ORDER BY question_id, position」的语义保持一致。
  Future<Map<int, List<QuestionImage>>> getImagesForQuestions(
      List<int> questionIds) async {
    if (questionIds.isEmpty) return {};
    final db = await database;
    // 先去重：同一个 id 落在两个块里会让同一张图被追加两次
    // （原先单条 IN 天然不会重复）
    final ids = questionIds.toSet().toList();
    final collected = <int, List<QuestionImage>>{};
    for (var i = 0; i < ids.length; i += maxBindingVars) {
      final chunk = ids.sublist(i, min(i + maxBindingVars, ids.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final maps = await db.query('question_images',
          where: 'question_id IN ($placeholders)',
          whereArgs: chunk,
          orderBy: 'question_id, position');
      for (final m in maps) {
        final img = QuestionImage.fromMap(m);
        collected.putIfAbsent(img.questionId ?? -1, () => []).add(img);
      }
    }
    final out = <int, List<QuestionImage>>{};
    for (final key in collected.keys.toList()..sort()) {
      out[key] = collected[key]!;
    }
    return out;
  }

  /// 轻量查询：这些题各自有几张图（列表页「图 N」徽标用，不载 BLOB）。
  /// 按 [maxBindingVars] 分块，防止 Android ≤ 11 超过 999 SQL 变量上限崩溃。
  Future<Map<int, int>> getImageCountsByQuestions(List<int> questionIds) async {
    final db = await database;
    if (questionIds.isEmpty) return {};
    final out = <int, int>{};
    for (var start = 0; start < questionIds.length; start += maxBindingVars) {
      final chunk = questionIds.sublist(
        start,
        min(start + maxBindingVars, questionIds.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery(
          'SELECT question_id, COUNT(*) AS cnt FROM question_images '
          'WHERE question_id IN ($placeholders) GROUP BY question_id',
          chunk);
      for (final r in rows) {
        out[r['question_id'] as int] = r['cnt'] as int;
      }
    }
    return out;
  }

  /// 整题替换配图（编辑后删图/改槽位）
  Future<void> replaceQuestionImages(
      int questionId, List<QuestionImage> images) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('question_images',
          where: 'question_id = ?', whereArgs: [questionId]);
      if (images.isEmpty) return;
      final batch = txn.batch();
      for (final img in images) {
        batch.insert(
            'question_images',
            img.toMap()
              ..['question_id'] = questionId
              ..remove('id'));
      }
      await batch.commit(noResult: true);
    });
  }

  /// 合并配图（同步用）：本地缺的槽位补插，已有槽位不覆盖
  /// （本地题目文本的占位符与本地槽位对齐，覆盖会错位）。
  /// 幂等：靠 (题, 槽位) 唯一索引 INSERT OR IGNORE
  ///
  /// [txn]：调用方已在事务里时必须传入（同步导入是单事务）。传 null 才去取全局
  /// [database]——事务内改用全局连接，写入会排在**自己所在事务之后**：轻则图落在
  /// 事务外（异常回滚不彻底），重则自等自死锁。`DatabaseExecutor` 同时覆盖
  /// `Database` 与 `Transaction`，`batch()` 接口一致。
  Future<void> mergeQuestionImages(int questionId, List<QuestionImage> images,
      {DatabaseExecutor? txn}) async {
    if (images.isEmpty) return;
    final executor = txn ?? await database;
    final batch = executor.batch();
    for (final img in images) {
      batch.insert(
          'question_images',
          img.toMap()
            ..['question_id'] = questionId
            ..remove('id'),
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// 更新题目内容。[options]/[analysis] 仅在传入时覆盖
  /// （编辑配图需同步清掉不可编辑字段里的占位符）。
  Future<void> updateQuestion(
      int id, String title, String correctAnswer, String questionType,
      {List<String>? options, String? analysis}) async {
    final db = await database;
    await db.update(
        'questions',
        {
          'title': title,
          'correct_answer': correctAnswer,
          'question_type': questionType,
          if (options != null) 'options': jsonEncode(options),
          if (analysis != null) 'analysis': analysis,
          // v11 同步：编辑后对端可按 updated_at 取新合并，不被旧数据覆盖
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id]);
  }

  Future<List<Question>> getQuestionsByBank(int bankId) async {
    final db = await database;
    final maps =
        await db.query('questions', where: 'bank_id = ?', whereArgs: [bankId]);
    return maps.map((m) => Question.fromMap(m)).toList();
  }

  /// 按「题库原有顺序」取题（v1.30 循序渐进模式用）。
  ///
  /// 顺序口径：入库顺序 = `id ASC`（导入时按题目顺序插入，所以题号即原序）。
  /// [offset]/[limit] 下推 SQL，区间刷题不必把整库读进内存。
  Future<List<Question>> getQuestionsByBankOrdered(int bankId,
      {int? offset, int? limit}) async {
    final db = await database;
    final maps = await db.query('questions',
        where: 'bank_id = ?',
        whereArgs: [bankId],
        orderBy: 'id ASC',
        offset: offset,
        limit: limit);
    return maps.map((m) => Question.fromMap(m)).toList();
  }

  /// 更新单题的图片遮挡框 JSON（P3：在刷题页直接画框/删除框后持久保存）。
  Future<void> updateQuestionOcclusion(
      int questionId, String? occlusionJson) async {
    final db = await database;
    await db.update(
      'questions',
      {
        'occlusion_json': occlusionJson,
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [questionId],
    );
  }

  /// 获取题库内所有非空章节名（按首次出现顺序）。F5 章节功能。
  Future<List<String>> getBankChapters(int bankId) async {
    final db = await database;
    final rows = await db.rawQuery(
      "SELECT DISTINCT chapter FROM questions WHERE bank_id = ? AND chapter IS NOT NULL AND chapter != '' ORDER BY id ASC",
      [bankId],
    );
    return rows.map((r) => r['chapter'] as String).toList();
  }

  /// 单题在题库内的序号（1 起，按 id ASC 计），用于「上次刷到第几题」
  Future<int> getQuestionOrdinal(int bankId, int questionId) async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT COUNT(*) AS cnt FROM questions WHERE bank_id = ? AND id <= ?',
        [bankId, questionId]);
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 删除单题：题目 + 配图 + 批注 + 作答记录 + FSRS 卡 + AI 缓存 + 追问 + 错题本行，
  /// 并把所属题库的题数减一（全在事务内查 bank_id 并按 deletedCount 守卫，防双击重复扣减）。
  /// 用户保存的本地笔记与完整题目快照予以保留（归档状态），直到用户在笔记中心/抽屉主动删除。
  Future<void> deleteQuestion(int questionId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query('questions',
          columns: ['bank_id'], where: 'id = ?', whereArgs: [questionId]);
      final bankId = rows.isEmpty ? null : rows.first['bank_id'] as int?;
      await _archiveNoteSnapshotsBeforeDelete(txn, [questionId]);
      for (final table in const [
        'question_images',
        'question_annotations',
        'answer_records',
        'fsrs_cards',
        'ai_cache',
        'follow_up_messages',
        'error_book',
        'session_questions',
      ]) {
        await txn
            .delete(table, where: 'question_id = ?', whereArgs: [questionId]);
      }
      final deleted = await txn
          .delete('questions', where: 'id = ?', whereArgs: [questionId]);
      if (deleted > 0 && bankId != null) {
        await txn.rawUpdate(
            'UPDATE question_banks '
            'SET question_count = MAX(0, question_count - 1), updated_at = ? '
            'WHERE id = ?',
            [DateTime.now().toIso8601String(), bankId]);
      }
    });
  }

  /// 重置单题的作答记录与复习卡（编辑对话框「同时重置该题记录」用）。
  /// 不动 ai_cache（AI 解析是题目内容的一部分，与作答历史无关）。
  Future<void> resetQuestionRecords(int questionId) async {
    final db = await database;
    await db.transaction((txn) async {
      for (final table in const [
        'answer_records',
        'fsrs_cards',
        'error_book'
      ]) {
        await txn
            .delete(table, where: 'question_id = ?', whereArgs: [questionId]);
      }
    });
  }

  /// 按题库取题。[limit] 下推 SQL LIMIT（随机抽取时避免全量加载进内存），
  /// 调用方不再需要二次 shuffle/take
  /// 按题库统计各题型的题目数量（用于发起刷题弹窗的题型多选筛选）。
  Future<Map<String, int>> getQuestionTypeCountsByBanks(
      List<int> bankIds) async {
    if (bankIds.isEmpty) return const {};
    final db = await database;
    final counts = <String, int>{};
    for (var start = 0; start < bankIds.length; start += maxBindingVars) {
      final chunk = bankIds.sublist(
        start,
        min(start + maxBindingVars, bankIds.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery('''
        SELECT question_type, COUNT(*) AS cnt
        FROM questions
        WHERE bank_id IN ($placeholders)
        GROUP BY question_type
      ''', chunk);
      for (final r in rows) {
        final t = (r['question_type'] as String?) ?? 'single_choice';
        final c = (r['cnt'] as int?) ?? 0;
        if (c > 0) counts[t] = (counts[t] ?? 0) + c;
      }
    }
    return counts;
  }

  Future<List<Question>> getQuestionsByBanks(
    List<int> bankIds, {
    bool random = true,
    int? limit,
    Set<String>? questionTypes,
  }) async {
    final db = await database;
    if (bankIds.isEmpty) return <Question>[]; // 防御：空集合不生成 IN () 语法错误
    if (limit != null && limit <= 0) return <Question>[];
    final typesList = (questionTypes != null && questionTypes.isNotEmpty)
        ? questionTypes.toList()
        : null;
    final typeSql = typesList == null
        ? ''
        : ' AND question_type IN (${List.filled(typesList.length, '?').join(',')})';
    if (!random) {
      // 严格按传入题库顺序 + 各题库导入原序（id ASC）逐库取题，不受绑定变量上限影响。
      final out = <Question>[];
      for (final bankId in bankIds) {
        final remaining = limit == null ? null : (limit - out.length);
        if (remaining != null && remaining <= 0) break;
        final maps = await db.query(
          'questions',
          where: 'bank_id = ?$typeSql',
          whereArgs: [bankId, if (typesList != null) ...typesList],
          orderBy: 'id ASC',
          limit: remaining,
        );
        out.addAll(maps.map((m) => Question.fromMap(m)));
      }
      return out;
    }
    final typeArgsCount = typesList?.length ?? 0;
    final chunkBudget = max(1, maxBindingVars - typeArgsCount);
    if (bankIds.length <= chunkBudget) {
      final placeholders = List.filled(bankIds.length, '?').join(',');
      final maps = await db.query('questions',
          where: 'bank_id IN ($placeholders)$typeSql',
          whereArgs: [...bankIds, if (typesList != null) ...typesList],
          orderBy: 'RANDOM()',
          limit: limit);
      return maps.map((m) => Question.fromMap(m)).toList();
    }
    final all = <Question>[];
    for (var start = 0; start < bankIds.length; start += chunkBudget) {
      final chunk = bankIds.sublist(
        start,
        min(start + chunkBudget, bankIds.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final maps = await db.query('questions',
          where: 'bank_id IN ($placeholders)$typeSql',
          whereArgs: [...chunk, if (typesList != null) ...typesList]);
      all.addAll(maps.map((m) => Question.fromMap(m)));
    }
    all.shuffle();
    if (limit != null && all.length > limit) {
      return all.sublist(0, limit);
    }
    return all;
  }

  /// 智能排序出题：按 4 档优先级（FSRS 已到期 > 薄弱/错题 > 未做新题 > 已掌握熟题）排布，
  /// 同档内结合紧急度与轻量随机扰动，避免每次机械重复。
  Future<List<Question>> getQuestionsByBanksSmart(
    List<int> bankIds, {
    int? limit,
    DateTime? now,
    Set<String>? questionTypes,
  }) async {
    final db = await database;
    if (bankIds.isEmpty) return <Question>[];
    if (limit != null && limit <= 0) return <Question>[];
    final typesList = (questionTypes != null && questionTypes.isNotEmpty)
        ? questionTypes.toList()
        : null;
    final typeSql = typesList == null
        ? ''
        : ' AND q.question_type IN (${List.filled(typesList.length, '?').join(',')})';
    final chunkBudget = max(1, maxBindingVars - (typesList?.length ?? 0));

    final rows = <Map<String, dynamic>>[];
    for (var start = 0; start < bankIds.length; start += chunkBudget) {
      final chunk = bankIds.sublist(
        start,
        min(start + chunkBudget, bankIds.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final chunkRows = await db.rawQuery('''
        SELECT q.*,
               fc.next_review_at,
               COALESCE(s.total, 0) AS answered_count,
               COALESCE(s.correct, 0) AS correct_count,
               COALESCE(s.total, 0) - COALESCE(s.correct, 0) AS wrong_count,
               s.last_answered_at,
               (
                 SELECT ar2.is_correct
                 FROM answer_records ar2
                 WHERE ar2.question_id = q.id
                   AND ar2.hidden = 0
                   AND ar2.source IN ${DatabaseService.sourceFilter}
                 ORDER BY ar2.answered_at DESC, ar2.id DESC
                 LIMIT 1
               ) AS latest_is_correct
        FROM questions q
        LEFT JOIN fsrs_cards fc ON fc.question_id = q.id
        LEFT JOIN (
          SELECT question_id,
                 COUNT(*) AS total,
                 SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
                 MAX(answered_at) AS last_answered_at
          FROM answer_records
          WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
          GROUP BY question_id
        ) s ON s.question_id = q.id
        WHERE q.bank_id IN ($placeholders)$typeSql
      ''', [...chunk, if (typesList != null) ...typesList]);
      rows.addAll(chunkRows);
    }

    if (rows.isEmpty) return <Question>[];

    final refNow = now ?? DateTime.now();
    final todayEnd = DateTime(refNow.year, refNow.month, refNow.day, 23, 59, 59, 999);
    final rng = Random();

    final scored = rows.map((m) {
      final nextReviewRaw = m['next_review_at'] as String?;
      final nextReviewAt =
          nextReviewRaw != null ? DateTime.tryParse(nextReviewRaw) : null;
      final answered = (m['answered_count'] as int?) ?? 0;
      final correct = (m['correct_count'] as int?) ?? 0;
      final wrong = (m['wrong_count'] as int?) ?? 0;
      final latestCorrect = m['latest_is_correct'] as int?;
      final lastAnsweredRaw = m['last_answered_at'] as String?;
      final lastAnsweredAt =
          lastAnsweredRaw != null ? DateTime.tryParse(lastAnsweredRaw) : null;
      final acc = answered > 0 ? correct / answered : 0.0;

      final isDue = nextReviewAt != null && !nextReviewAt.isAfter(todayEnd);
      final isWeak = wrong > 0 && (latestCorrect == 0 || acc < 0.6);

      final int tier;
      final double subScore;
      final jitter = rng.nextDouble();

      if (isDue) {
        // 第 0 档：FSRS 已到期，到期越早越靠前
        tier = 0;
        subScore = nextReviewAt.millisecondsSinceEpoch.toDouble() / 86400000.0 +
            jitter * 0.25;
      } else if (isWeak) {
        // 第 1 档：薄弱/刚错题，错得越多、正确率越低越靠前
        tier = 1;
        subScore = -(wrong * 10.0) + acc * 5.0 + jitter * 0.5;
      } else if (answered == 0) {
        // 第 2 档：未刷过新题，同档随机打散
        tier = 2;
        subScore = jitter;
      } else {
        // 第 3 档：已掌握/未到期熟题，下次复习越近或最久未做优先
        tier = 3;
        final nextEpoch = nextReviewAt?.millisecondsSinceEpoch.toDouble() ??
            (lastAnsweredAt?.millisecondsSinceEpoch.toDouble() ?? 0.0);
        subScore = nextEpoch / 86400000.0 + jitter * 0.25;
      }

      return (
        question: Question.fromMap(m),
        tier: tier,
        subScore: subScore,
      );
    }).toList();

    scored.sort((a, b) {
      final t = a.tier.compareTo(b.tier);
      if (t != 0) return t;
      return a.subScore.compareTo(b.subScore);
    });

    final picked =
        limit != null && scored.length > limit ? scored.take(limit) : scored;
    return picked.map((e) => e.question).toList();
  }

  /// 按题库和 group_key 批量补全复合材料题的同组小题（用于随机抽题后保序成簇）。
  Future<List<Question>> getQuestionsByGroupKeys(
      Map<int, Set<String>> groupKeysByBank) async {
    if (groupKeysByBank.isEmpty) return const [];
    final db = await database;
    final out = <Question>[];
    for (final entry in groupKeysByBank.entries) {
      final keys = entry.value.where((k) => k.trim().isNotEmpty).toList();
      if (keys.isEmpty) continue;
      final limit = max(1, maxBindingVars - 1);
      for (var i = 0; i < keys.length; i += limit) {
        final chunk = keys.sublist(i, min(i + limit, keys.length));
        final placeholders = List.filled(chunk.length, '?').join(',');
        final maps = await db.query(
          'questions',
          where: 'bank_id = ? AND group_key IN ($placeholders)',
          whereArgs: [entry.key, ...chunk],
        );
        out.addAll(maps.map((m) => Question.fromMap(m)));
      }
    }
    return out;
  }

  Future<int> getQuestionCountByBank(int bankId) async {
    final db = await database;
    final result = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM questions WHERE bank_id = ?', [bankId]);
    return result.first['cnt'] as int;
  }

  // ======================== QuizSession CRUD ========================

  Future<int> insertSession(QuizSession session) async {
    final db = await database;
    final map = session.toMap();
    // v11 同步：会话全局 uid（作答记录按会话 uid 跨设备关联）
    map['uid'] ??= const Uuid().v4();
    return await db.insert('quiz_sessions', map);
  }

  Future<void> updateSession(QuizSession session) async {
    final db = await database;
    await db.update('quiz_sessions', session.toMap(),
        where: 'id = ?', whereArgs: [session.id]);
  }

  /// 删除会话及其作答记录（放弃会话用：练习模式退出/未作答退出）。
  /// v1.0.2 七项改进：级联清理 session_questions / session_banks，全在单事务内原子完成。
  Future<void> deleteSessionWithRecords(int sessionId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('answer_records',
          where: 'session_id = ?', whereArgs: [sessionId]);
      await txn.delete('session_questions',
          where: 'session_id = ?', whereArgs: [sessionId]);
      await txn.delete('session_banks',
          where: 'session_id = ?', whereArgs: [sessionId]);
      await txn
          .delete('quiz_sessions', where: 'id = ?', whereArgs: [sessionId]);
    });
  }

  // ======================== v1.0.2 七项改进：会话题目/题库关联 ========================

  /// 写入会话-题库关联（startQuiz / 错题复习建会话后调用）
  Future<void> insertSessionBanks(int sessionId, List<int> bankIds) async {
    if (bankIds.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final id in bankIds) {
      batch.insert(
          'session_banks',
          {
            'session_id': sessionId,
            'bank_id': id,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// 写入会话题目顺序（断点续刷恢复用）。
  /// v11 同步：同步写入 question_uid（跨设备关联）
  Future<void> insertSessionQuestions(
      int sessionId, List<Question> questions) async {
    if (questions.isEmpty) return;
    final db = await database;
    // 预取 uid 映射，避免逐题查库（uid 由 insertQuestions 生成）。
    // 按 [maxBindingVars] 分块：整库/整错题集练习一次传入上千题时，
    // 一条 `IN (...)` 在旧 SQLite 上会抛 `too many SQL variables`。
    final ids = questions.where((q) => q.id != null).map((q) => q.id!).toList();
    final uidMap = <int, String>{};
    for (var i = 0; i < ids.length; i += maxBindingVars) {
      final chunk = ids.sublist(i, min(i + maxBindingVars, ids.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery(
          'SELECT id, uid FROM questions WHERE id IN ($placeholders)', chunk);
      for (final r in rows) {
        final uid = r['uid'];
        if (uid != null) uidMap[r['id'] as int] = uid as String;
      }
    }
    final batch = db.batch();
    for (var i = 0; i < questions.length; i++) {
      final q = questions[i];
      if (q.id == null) continue;
      batch.insert(
          'session_questions',
          {
            'session_id': sessionId,
            'position': i,
            'question_id': q.id!,
            'question_uid': uidMap[q.id],
          },
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// 按记录顺序取会话题目（断点续刷恢复用）
  Future<List<Question>> getSessionQuestions(int sessionId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT q.* FROM session_questions sq
      JOIN questions q ON q.id = sq.question_id
      WHERE sq.session_id = ?
      ORDER BY sq.position
    ''', [sessionId]);
    return rows.map((m) => Question.fromMap(m)).toList();
  }

  // ======================== 追问消息（聊天气泡式持久化） ========================

  /// 保存一条追问消息（role: 'user' | 'assistant'）
  Future<void> saveFollowUpMessage(
      int questionId, String role, String content) async {
    final db = await database;
    await db.insert('follow_up_messages', {
      'question_id': questionId,
      'role': role,
      'content': content,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// 某题的追问历史（按时间正序，最多 50 条）
  Future<List<Map<String, dynamic>>> getFollowUpMessages(int questionId) async {
    final db = await database;
    return await db.query(
      'follow_up_messages',
      where: 'question_id = ?',
      whereArgs: [questionId],
      orderBy: 'created_at ASC, id ASC',
      limit: 50,
    );
  }

  /// 清空某题的追问历史（用户主动"清空对话"）
  Future<void> deleteFollowUpMessages(int questionId) async {
    final db = await database;
    await db.delete('follow_up_messages',
        where: 'question_id = ?', whereArgs: [questionId]);
  }

  /// 某会话的全部作答记录（question_id → 记录，断点续刷恢复历史用）
  Future<Map<int, AnswerRecord>> getAnswerRecordsBySession(
      int sessionId) async {
    final db = await database;
    final maps = await db.query('answer_records',
        where: 'session_id = ?', whereArgs: [sessionId]);
    return {
      for (final m in maps) (m['question_id'] as int): AnswerRecord.fromMap(m),
    };
  }

  /// 是否是「库已关闭」这类**可预期竞态**异常。
  ///
  /// 典型来源：页面在首帧/initState 发起异步查询，而查询返回前库已经被关闭
  /// （退出应用、重置数据库、备份导入重开、测试 tearDown）。这类异常对 UI
  /// 只意味着「这次数据拿不到了」，不该当成未捕获错误炸到 zone 上。
  ///
  /// 判据直接复用 sqflite 官方实现（同时覆盖 FFI 的
  /// `This database has already been closed` 与原生 Android 的 `database_closed`）；
  /// 语法错误 / no such table / 约束冲突等**真正的错误不算**，不能被静默吞掉。
  static bool isDatabaseClosedError(Object error) =>
      error is DatabaseException && error.isDatabaseClosedError();

  /// 最新一条未完成会话（end_time 为空且会话题目顺序仍在）。
  /// 返回 null 表示无可继续的会话
  ///
  /// 库已关闭时也返回 null（qa t9 全量首跑抓到的真竞态）：本查询由页面
  /// initState/首帧发起，返回前库可能已被关闭——对 UI 而言这只等于
  /// 「没有可继续的会话」，不该让 SqfliteFfiException 逃到未捕获 zone。
  /// 两个窗口都堵：查询发出前句柄已关（[Database.isOpen]），以及查询发出后
  /// 库在返回前被关（捕获 [DatabaseException.isDatabaseClosedError]）。
  /// 其它异常一律照旧上抛。
  Future<(QuizSession, int)?> getLatestUnfinishedSession() async {
    final db = await database;
    if (!db.isOpen) return null;
    final List<Map<String, Object?>> maps;
    try {
      maps = await db.rawQuery('''
      SELECT s.*,
        COALESCE(SUM(CASE WHEN ar.is_correct = 1 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_correct,
        COALESCE(SUM(CASE WHEN ar.is_correct = 0 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_wrong,
        (SELECT COUNT(*) FROM session_questions sq WHERE sq.session_id = s.id) as q_count
      FROM quiz_sessions s
      LEFT JOIN answer_records ar ON ar.session_id = s.id
      WHERE s.source IN ${DatabaseService.sourceFilter} AND (s.end_time IS NULL OR s.end_time = '')
      GROUP BY s.id
      HAVING q_count > 0
      ORDER BY s.start_time DESC
      LIMIT 1
    ''');
    } on DatabaseException catch (e) {
      if (e.isDatabaseClosedError()) return null;
      rethrow;
    }
    if (maps.isEmpty) return null;
    final session = _sessionFromRow(maps.first);
    final answered = session.correctCount + session.wrongCount;
    return (session, answered);
  }

  /// 清空全部未完成会话的断档记录（会话行 + 题目顺序 + 题库关联）。
  /// 开始新会话时调用：上一次未完成的会话被新会话取代，
  /// 续刷卡片与历史列表不再显示。已落库的作答记录保留，
  /// 统计/错题本口径不受影响（answer_records.session_id 无外键，容忍悬空）。
  /// 返回清理的会话数
  Future<int> deleteUnfinishedSessions() async {
    final db = await database;
    return await db.transaction((txn) async {
      final rows = await txn.query('quiz_sessions',
          columns: ['id'],
          where:
              "source IN ${DatabaseService.sourceFilter} AND (end_time IS NULL OR end_time = '')");
      if (rows.isEmpty) return 0;
      final ids = rows.map((r) => r['id'] as int).toList();
      for (var start = 0; start < ids.length; start += maxBindingVars) {
        final chunk = ids.sublist(start, min(start + maxBindingVars, ids.length));
        final placeholders = List.filled(chunk.length, '?').join(',');
        await txn.delete('session_questions',
            where: 'session_id IN ($placeholders)', whereArgs: chunk);
        await txn.delete('session_banks',
            where: 'session_id IN ($placeholders)', whereArgs: chunk);
        await txn.delete('quiz_sessions',
            where: 'id IN ($placeholders)', whereArgs: chunk);
      }
      return ids.length;
    });
  }

  /// 会话关联的题库 id（按 session_banks）
  Future<List<int>> getSessionBankIds(int sessionId) async {
    final db = await database;
    final rows = await db.query('session_banks',
        columns: ['bank_id'], where: 'session_id = ?', whereArgs: [sessionId]);
    return rows.map((r) => r['bank_id'] as int).toList();
  }

  /// 会话关联的题库名（历史列表副标题用）
  Future<List<String>> getSessionBankNames(int sessionId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT qb.name FROM session_banks sb
      JOIN question_banks qb ON qb.id = sb.bank_id
      WHERE sb.session_id = ?
      ORDER BY qb.name
    ''', [sessionId]);
    return rows.map((r) => r['name'] as String).toList();
  }

  /// 批量读取多个会话关联的题库名（消除历史列表 N+1 SQL 查询）
  Future<Map<int, List<String>>> getSessionBankNamesBatch(
      List<int> sessionIds) async {
    if (sessionIds.isEmpty) return const {};
    final db = await database;
    final placeholders = List.filled(sessionIds.length, '?').join(',');
    final rows = await db.rawQuery('''
      SELECT sb.session_id, qb.name FROM session_banks sb
      JOIN question_banks qb ON qb.id = sb.bank_id
      WHERE sb.session_id IN ($placeholders)
      ORDER BY qb.name
    ''', sessionIds);
    final result = <int, List<String>>{};
    for (final r in rows) {
      final sid = (r['session_id'] as num?)?.toInt();
      final name = r['name'] as String?;
      if (sid != null && name != null) {
        (result[sid] ??= []).add(name);
      }
    }
    return result;
  }

  /// 全部真实会话（按开始时间倒序）。correct/wrong 为派生值
  /// （LEFT JOIN 汇总未隐藏的真实作答），与统计口径一致：
  /// 进程被杀后的未完成会话也能显示真实正确率，隐藏今日后同步剔除。
  /// [limit] 非空时下推 LIMIT（getRecentSessions 不再全量加载）
  Future<List<QuizSession>> getAllSessions({int? limit}) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT s.*,
        COALESCE(SUM(CASE WHEN ar.is_correct = 1 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_correct,
        COALESCE(SUM(CASE WHEN ar.is_correct = 0 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_wrong
      FROM quiz_sessions s
      LEFT JOIN answer_records ar ON ar.session_id = s.id
      WHERE s.source IN ${DatabaseService.sourceFilter}
      GROUP BY s.id
      ORDER BY s.start_time DESC
      ${limit != null ? 'LIMIT ?' : ''}
    ''', limit != null ? [limit] : []);
    return maps.map(_sessionFromRow).toList();
  }

  Future<QuizSession?> getLastSession() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT s.*,
        COALESCE(SUM(CASE WHEN ar.is_correct = 1 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_correct,
        COALESCE(SUM(CASE WHEN ar.is_correct = 0 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_wrong
      FROM quiz_sessions s
      LEFT JOIN answer_records ar ON ar.session_id = s.id
      WHERE s.source IN ${DatabaseService.sourceFilter}
      GROUP BY s.id
      ORDER BY s.start_time DESC
      LIMIT 1
    ''');
    if (maps.isEmpty) return null;
    return _sessionFromRow(maps.first);
  }

  /// 按 id 查单个会话（改判后局部刷新用，不受 getRecentSessions 条数限制）。
  /// correct/wrong 同样为派生值
  Future<QuizSession?> getSessionById(int id) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT s.*,
        COALESCE(SUM(CASE WHEN ar.is_correct = 1 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_correct,
        COALESCE(SUM(CASE WHEN ar.is_correct = 0 AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
                          THEN 1 ELSE 0 END), 0) as d_wrong
      FROM quiz_sessions s
      LEFT JOIN answer_records ar ON ar.session_id = s.id
      WHERE s.id = ?
      GROUP BY s.id
    ''', [id]);
    if (maps.isEmpty) return null;
    return _sessionFromRow(maps.first);
  }

  /// 会话行 → QuizSession：correct/wrong 优先取派生值（d_correct/d_wrong），
  /// 无派生列的查询（如 insertSession 回读）回退存储值
  static QuizSession _sessionFromRow(Map<String, dynamic> m) {
    final s = QuizSession.fromMap(m);
    return QuizSession(
      id: s.id,
      bankIds: s.bankIds,
      mode: s.mode,
      totalQuestions: s.totalQuestions,
      correctCount: (m['d_correct'] as int?) ?? s.correctCount,
      wrongCount: (m['d_wrong'] as int?) ?? s.wrongCount,
      startTime: s.startTime,
      endTime: s.endTime,
      durationSeconds: s.durationSeconds,
      // 必须显式透传：本方法重建了 QuizSession，漏传会让 source 回落到
      // 默认 'real'，导致模拟数据在历史记录里被当成真实记录（曾发生）。
      source: s.source,
    );
  }

  // ======================== AnswerRecord CRUD ========================

  Future<int> insertAnswerRecord(AnswerRecord record) async {
    final db = await database;
    final map = record.toMap();
    // v11 同步：作答记录全局 uid + 来源设备（跨设备统计合并）
    map['uid'] ??= const Uuid().v4();
    map['origin_device'] ??= await DeviceService.instance.deviceId;
    return await db.insert('answer_records', map);
  }

  /// 查某会话中某题的作答记录（重新作答用；同一会话同一题只应有一条）
  Future<AnswerRecord?> getAnswerRecordBySessionQuestion(
      int sessionId, int questionId) async {
    final db = await database;
    final maps = await db.query('answer_records',
        where: 'session_id = ? AND question_id = ?',
        whereArgs: [sessionId, questionId],
        limit: 1);
    if (maps.isEmpty) return null;
    return AnswerRecord.fromMap(maps.first);
  }

  /// 更新一条作答记录的答案与判定结果（重新作答用）。
  /// v11 同步：answered_at 同步刷新，对端可按时间取新合并重答结果
  Future<void> updateAnswerRecordAnswer(
      int id, String userAnswer, bool isCorrect, DateTime answeredAt) async {
    final db = await database;
    await db.update(
      'answer_records',
      {
        'user_answer': userAnswer,
        'is_correct': isCorrect ? 1 : 0,
        'answered_at': answeredAt.toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 获取单题统计：作答次数、正确次数（排除隐藏记录与模拟数据）
  Future<Map<String, int>> getQuestionStats(int questionId) async {
    final db = await database;
    final total = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM answer_records WHERE question_id = ? AND hidden = 0 AND source IN ${DatabaseService.sourceFilter}",
        [questionId]);
    final correct = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM answer_records WHERE question_id = ? AND is_correct = 1 AND hidden = 0 AND source IN ${DatabaseService.sourceFilter}",
        [questionId]);
    return {
      'total': total.first['cnt'] as int,
      'correct': correct.first['cnt'] as int,
    };
  }

  // ======================== AI Cache ========================

  Future<String?> getCachedAnalysis(int questionId) async {
    final db = await database;
    final maps = await db
        .query('ai_cache', where: 'question_id = ?', whereArgs: [questionId]);
    if (maps.isEmpty) return null;
    return maps.first['analysis'] as String;
  }

  Future<void> cacheAnalysis(int questionId, String analysis) async {
    final db = await database;
    await db.insert(
      'ai_cache',
      {
        'question_id': questionId,
        'analysis': analysis,
        'created_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ======================== Settings ========================

  Future<void> setSetting(String key, String value) async {
    final db = await database;
    await db.insert(
      'settings',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String?> getSetting(String key) async {
    final db = await database;
    final maps = await db.query('settings', where: 'key = ?', whereArgs: [key]);
    if (maps.isEmpty) return null;
    return maps.first['value'] as String;
  }

  Future<void> deleteSetting(String key) async {
    final db = await database;
    await db.delete('settings', where: 'key = ?', whereArgs: [key]);
  }

  // ======================== 统计查询 ========================

  /// 累计刷题总时长（秒）。
  /// 口径与 getPeriodStats 的 duration 一致：只计真实会话，且会话至少
  /// 有一条未隐藏作答记录（隐藏今日后时长同步剔除）
  Future<int> getTotalPracticeDuration() async {
    final db = await database;
    final result = await db.rawQuery('''
      SELECT COALESCE(SUM(s.duration_seconds), 0) as total
      FROM quiz_sessions s
      WHERE s.source IN ${DatabaseService.sourceFilter}
        AND EXISTS (SELECT 1 FROM answer_records ar2
                    WHERE ar2.session_id = s.id AND ar2.hidden = 0
                      AND ar2.source IN ${DatabaseService.sourceFilter})
    ''');
    return result.first['total'] as int;
  }

  /// 累计总刷题量（排除隐藏记录与模拟数据）
  Future<int> getTotalQuestionsAnswered() async {
    final db = await database;
    final result = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM answer_records WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}");
    return result.first['cnt'] as int;
  }

  /// 整体平均正确率（排除隐藏记录与模拟数据）
  Future<double> getOverallAccuracy() async {
    final db = await database;
    final total = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM answer_records WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}");
    final correct = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM answer_records WHERE is_correct = 1 AND hidden = 0 AND source IN ${DatabaseService.sourceFilter}");
    final t = total.first['cnt'] as int;
    final c = correct.first['cnt'] as int;
    return t > 0 ? (c / t) * 100 : 0;
  }

  /// 各题库的正确率（用于薄弱点分析）
  Future<List<Map<String, dynamic>>> getAccuracyByBank() async {
    final db = await database;
    return await db.rawQuery('''
      SELECT 
        qb.id as bank_id,
        qb.name as bank_name,
        COUNT(ar.id) as total,
        SUM(CASE WHEN ar.is_correct = 1 THEN 1 ELSE 0 END) as correct
      FROM answer_records ar
      JOIN questions q ON ar.question_id = q.id
      JOIN question_banks qb ON q.bank_id = qb.id
      WHERE ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
      GROUP BY qb.id
    ''');
  }

  /// 关闭数据库（若当前无已打开实例则直接返回，不再误开新库或跨 Zone 卡死）
  Future<void> close() async {
    while (_exclusiveOp != null) {
      await _exclusiveOp!.future;
    }
    _lifecycleEpoch++;
    _lastLifecycleWasClose = true;
    _initFuture = null;
    final db = _database;
    _database = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
  }

  /// 重置数据库（启动恢复页用）：关闭并删除当前库文件（含 wal/shm/journal），
  /// 下次访问自动重建空库
  Future<void> resetDatabase() async {
    await _runLifecycleExclusive(() async {
      final db = await _drainAndCloseActiveDb();
      final path = db?.path ?? await _resolveDbPath();
      for (final p in [path, '$path-wal', '$path-shm', '$path-journal']) {
        final f = File(p);
        if (f.existsSync()) await f.delete();
      }
    });
  }

  // ======================== 错题本 ========================

  /// 加入错题本（本机维度）。
  /// v11 同步：记录带来源设备与全局 uid；(题,设备) 唯一，
  /// 两端同一题错题共存互不覆盖；本机重复收藏幂等。
  /// 错题复习查询保持全设备并集（题库共享，哪台都能复习）
  Future<void> addToErrorBook(int questionId) async {
    final db = await database;
    await db.insert(
        'error_book',
        {
          'question_id': questionId,
          'uid': const Uuid().v4(),
          'origin_device': await DeviceService.instance.deviceId,
          'added_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// 移出错题本：只删本机收藏，不动其他设备的错题记录（各自保留）
  Future<void> removeFromErrorBook(int questionId) async {
    final db = await database;
    await db.delete('error_book',
        where: 'question_id = ? AND origin_device = ?',
        whereArgs: [questionId, await DeviceService.instance.deviceId]);
  }

  /// 本机是否已收藏（刷题页收藏状态只反映本机，不误删他端记录）
  Future<bool> isInErrorBook(int questionId) async {
    final db = await database;
    final result = await db.query('error_book',
        where: 'question_id = ? AND origin_device = ?',
        whereArgs: [questionId, await DeviceService.instance.deviceId]);
    return result.isNotEmpty;
  }

  // ======================== FSRS 间隔重复 ========================

  /// 读取一道题的 FSRS 状态，不存在返回 null
  Future<FSRSCardState?> getFSRSCard(int questionId) async {
    final db = await database;
    final maps = await db
        .query('fsrs_cards', where: 'question_id = ?', whereArgs: [questionId]);
    if (maps.isEmpty) return null;
    return FSRSCardState.fromMap(maps.first);
  }

  /// 写入或更新 FSRS 状态
  Future<void> upsertFSRSCard(FSRSCardState card) async {
    final db = await database;
    await db.insert('fsrs_cards', card.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 某题库下今天到期的复习卡数（模拟 dueToday 校验用）
  Future<int> countDueReviewCards(int bankId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT COUNT(*) as cnt FROM fsrs_cards
      WHERE question_id IN (SELECT id FROM questions WHERE bank_id = ?)
        AND date(next_review_at) <= date('now', 'localtime')
    ''', [bankId]);
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 某题库的「知识点目录」：题量、已作答次数、正确次数、今日到期卡数。
  ///
  /// 只用于首页工作台的知识点列表，不参与判题/统计口径。`answered` 是作答
  /// 次数（同一题重做会累加），正确率按次数算；`due` 按题去重。
  Future<List<Map<String, dynamic>>> getKnowledgePointOverview(int bankId,
      {int limit = 5}) async {
    final db = await database;
    return db.rawQuery('''
      SELECT COALESCE(NULLIF(TRIM(q.knowledge_point), ''), '未分类') AS name,
             COUNT(DISTINCT q.id) AS total,
             COUNT(ar.id) AS answered,
             SUM(CASE WHEN ar.is_correct = 1 THEN 1 ELSE 0 END) AS correct,
             COUNT(DISTINCT CASE
               WHEN fc.next_review_at IS NOT NULL
                AND date(fc.next_review_at) <= date('now', 'localtime')
               THEN q.id END) AS due
      FROM questions q
      LEFT JOIN answer_records ar
        ON ar.question_id = q.id
       AND ar.hidden = 0
       AND ar.source IN ${DatabaseService.sourceFilter}
      LEFT JOIN fsrs_cards fc ON fc.question_id = q.id
      WHERE q.bank_id = ?
      GROUP BY name
      ORDER BY total DESC, name ASC
      LIMIT ?
    ''', [bankId, limit]);
  }

  /// 全部复习卡数
  Future<int> countAllFsrsCards() async {
    final db = await database;
    final rows = await db.rawQuery('SELECT COUNT(*) as cnt FROM fsrs_cards');
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 今天到期的复习卡总数
  Future<int> countDueFsrsCards() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT COUNT(*) as cnt FROM fsrs_cards
      WHERE date(next_review_at) <= date('now', 'localtime')
    ''');
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 查询截至 [asOf]（本地时间，默认此刻）到期的 FSRS 题目摘要，供定时提醒通知使用。
  ///
  /// 返回：
  /// - `total`: 到期总题数
  /// - `banks`: 按到期数降序排列的 `[{name, count}]`
  /// - `samples`: 最早到期的 3 道题干预览（已去掉 `{{img:N}}` 占位与换行）
  Future<Map<String, dynamic>> getDueReminderSummary({DateTime? asOf}) async {
    final db = await database;
    final cutoff = (asOf ?? DateTime.now()).toIso8601String();
    final bankRows = await db.rawQuery('''
      SELECT COALESCE(NULLIF(TRIM(qb.name), ''), '未命名题库') AS name,
             COUNT(DISTINCT q.id) AS cnt
      FROM fsrs_cards fc
      INNER JOIN questions q ON q.id = fc.question_id
      LEFT JOIN question_banks qb ON qb.id = q.bank_id
      WHERE date(fc.next_review_at) <= date(?)
      GROUP BY q.bank_id, name
      ORDER BY cnt DESC, name ASC
    ''', [cutoff]);

    var total = 0;
    final banks = <Map<String, dynamic>>[];
    for (final r in bankRows) {
      final cnt = (r['cnt'] as int?) ?? 0;
      if (cnt <= 0) continue;
      total += cnt;
      banks.add({'name': r['name'] as String, 'count': cnt});
    }

    if (total == 0) {
      return {
        'total': 0,
        'banks': const <Map<String, dynamic>>[],
        'samples': const <String>[],
      };
    }

    final sampleRows = await db.rawQuery('''
      SELECT q.title, q.knowledge_point
      FROM fsrs_cards fc
      INNER JOIN questions q ON q.id = fc.question_id
      WHERE date(fc.next_review_at) <= date(?)
      ORDER BY datetime(fc.next_review_at) ASC, q.id ASC
      LIMIT 3
    ''', [cutoff]);

    final samples = <String>[];
    for (final r in sampleRows) {
      final raw = ((r['title'] as String?) ?? '')
          .replaceAll(RegExp(r'\{\{img:\d+\}\}'), '[图]')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (raw.isEmpty) continue;
      samples.add(raw.length > 22 ? '${raw.substring(0, 22)}…' : raw);
    }

    return {
      'total': total,
      'banks': banks,
      'samples': samples,
    };
  }

  /// 获取到期的 FSRS 错题（按题库分组）
  Future<Map<int, List<Question>>> getDueReviewQuestionsByBank() async {
    final db = await database;
    final results = await db.rawQuery('''
      SELECT DISTINCT q.* FROM questions q
      WHERE q.id IN (
        SELECT question_id FROM fsrs_cards
        WHERE date(next_review_at) <= date('now', 'localtime')
        UNION
        SELECT question_id FROM error_book
      )
      ORDER BY q.bank_id, RANDOM()
    ''');
    final questions = results.map((m) => Question.fromMap(m)).toList();
    final map = <int, List<Question>>{};
    for (final q in questions) {
      map.putIfAbsent(q.bankId, () => []).add(q);
    }
    return map;
  }

  /// 批量取题目复习卡（question_id → 卡；FSRS 可见化：错题本逐题「下次复习」显示用）
  /// 批量取 FSRS 复习卡。
  ///
  /// 按 500 分块：SQLite < 3.32（Android ≤ 11 出厂版本）单条语句的绑定变量上限是
  /// **999**，一次传入上千个 id 会抛 `too many SQL variables`——而调用方
  /// （错题导出、知识点弹窗）传的正是全量错题 id。
  Future<Map<int, FSRSCardState>> getFsrsCardsByIds(
      List<int> questionIds) async {
    if (questionIds.isEmpty) return const {};
    final db = await database;
    final out = <int, FSRSCardState>{};
    for (var i = 0; i < questionIds.length; i += maxBindingVars) {
      final chunk =
          questionIds.sublist(i, min(i + maxBindingVars, questionIds.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final maps = await db.query('fsrs_cards',
          where: 'question_id IN ($placeholders)', whereArgs: chunk);
      for (final m in maps) {
        out[m['question_id'] as int] = FSRSCardState.fromMap(m);
      }
    }
    return out;
  }

  /// 按题库获取错题统计（到期题数 + 收藏题数 + 全部去重数）。
  /// v1.0.2 FSRS 可见化：加 next_due_at（该题库到期卡中最早的到期时间）
  Future<List<Map<String, dynamic>>> getErrorStatsByBank() async {
    final db = await database;
    return await db.rawQuery('''
      SELECT
        qb.id as bank_id,
        qb.name as bank_name,
        COUNT(DISTINCT CASE
          WHEN fc.next_review_at IS NOT NULL AND date(fc.next_review_at) <= date('now', 'localtime')
          THEN q.id END
        ) as due_count,
        COUNT(DISTINCT CASE WHEN eb.question_id IS NOT NULL THEN q.id END) as bookmark_count,
        COUNT(DISTINCT CASE
          WHEN (fc.next_review_at IS NOT NULL AND date(fc.next_review_at) <= date('now', 'localtime'))
            OR eb.question_id IS NOT NULL
          THEN q.id END
        ) as all_count,
        MIN(CASE
          WHEN fc.next_review_at IS NOT NULL AND date(fc.next_review_at) <= date('now', 'localtime')
          THEN fc.next_review_at END
        ) as next_due_at
      FROM question_banks qb
      LEFT JOIN questions q ON q.bank_id = qb.id
      LEFT JOIN fsrs_cards fc ON fc.question_id = q.id
      LEFT JOIN error_book eb ON eb.question_id = q.id
      GROUP BY qb.id
      HAVING due_count > 0 OR bookmark_count > 0
      ORDER BY qb.name
    ''');
  }

  // ======================== v1.0.2 新增：统计/模拟/备份 ========================

  /// 错题筛选口径：
  /// 'all'      = 到期 ∪ 收藏（去重）
  /// 'wrong'    = 纯到期（FSRS 到期）
  /// 'bookmark' = 纯收藏
  String _errorIdSubquery(String mode) {
    switch (mode) {
      case 'wrong':
        return "SELECT question_id FROM fsrs_cards "
            "WHERE date(next_review_at) <= date('now', 'localtime')";
      case 'bookmark':
        return 'SELECT question_id FROM error_book';
      default:
        return "SELECT question_id FROM fsrs_cards "
            "WHERE date(next_review_at) <= date('now', 'localtime') "
            "UNION SELECT question_id FROM error_book";
    }
  }

  /// 按筛选模式取错题全量题列表（复习范围与统计口径一致）
  Future<List<Question>> getFullErrorQuestions(String mode,
      {Set<int>? bankIds}) async {
    final db = await database;
    final bankWhere = (bankIds != null && bankIds.isNotEmpty)
        ? 'AND q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})'
        : '';
    final args =
        bankIds != null && bankIds.isNotEmpty ? bankIds.toList() : <Object>[];
    final rows = await db.rawQuery('''
      SELECT DISTINCT q.* FROM questions q
      WHERE q.id IN (${_errorIdSubquery(mode)}) $bankWhere
      ORDER BY RANDOM()
    ''', args);
    return rows.map((m) => Question.fromMap(m)).toList();
  }

  /// 按筛选模式的错题总数
  Future<int> getFullErrorCount(String mode, {Set<int>? bankIds}) async {
    final db = await database;
    final bankWhere = (bankIds != null && bankIds.isNotEmpty)
        ? 'AND q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})'
        : '';
    final args =
        bankIds != null && bankIds.isNotEmpty ? bankIds.toList() : <Object>[];
    final rows = await db.rawQuery('''
      SELECT COUNT(DISTINCT q.id) as cnt FROM questions q
      WHERE q.id IN (${_errorIdSubquery(mode)}) $bankWhere
    ''', args);
    return rows.first['cnt'] as int;
  }

  /// 知识点分组统计（与 getFullErrorQuestions 同口径）。
  /// 与里程碑一致：空知识点并入「未打标签」分组。
  /// v1.0.2 设计审查修复：AI 失败标记（AI请求失败/AI服务返回错误/AI解析生成失败）
  /// 与正确率排行同口径排除，不再出现伪分组
  Future<List<Map<String, dynamic>>> getKnowledgePointStats(String mode,
      {Set<int>? bankIds}) async {
    final db = await database;
    final bankWhere = (bankIds != null && bankIds.isNotEmpty)
        ? 'AND q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})'
        : '';
    final args =
        bankIds != null && bankIds.isNotEmpty ? bankIds.toList() : <Object>[];
    return await db.rawQuery('''
      SELECT
        CASE
          WHEN q.knowledge_point IS NULL OR q.knowledge_point = '' THEN '未打标签'
          ELSE q.knowledge_point
        END as kp,
        COUNT(DISTINCT q.id) as cnt
      FROM questions q
      WHERE q.id IN (${_errorIdSubquery(mode)}) $bankWhere
        AND (q.knowledge_point IS NULL OR q.knowledge_point = ''
             OR (q.knowledge_point NOT LIKE 'AI请求失败%'
                 AND q.knowledge_point NOT LIKE 'AI服务返回错误%'
                 AND q.knowledge_point NOT LIKE 'AI解析生成失败%'))
      GROUP BY
        CASE
          WHEN q.knowledge_point IS NULL OR q.knowledge_point = '' THEN '未打标签'
          ELSE q.knowledge_point
        END
      ORDER BY cnt DESC
    ''', args);
  }

  /// 按知识点取题（复习范围与主列表同口径；'未打标签' 匹配空知识点）
  Future<List<Question>> getFullQuestionsByKnowledgePoint(
      String kp, String mode,
      {Set<int>? bankIds}) async {
    final db = await database;
    final bankWhere = (bankIds != null && bankIds.isNotEmpty)
        ? 'AND q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})'
        : '';
    final untagged = kp == '未打标签';
    // 占位符顺序：bankWhere（bankIds）在前，knowledge_point 在后
    final args = bankIds != null && bankIds.isNotEmpty
        ? <Object>[
            ...bankIds,
            ...(untagged ? <Object>[] : [kp])
          ]
        : (untagged ? <Object>[] : [kp]);
    final rows = await db.rawQuery('''
      SELECT DISTINCT q.* FROM questions q
      WHERE q.id IN (${_errorIdSubquery(mode)}) $bankWhere
        ${untagged ? "AND (q.knowledge_point IS NULL OR q.knowledge_point = '')" : 'AND q.knowledge_point = ?'}
      ORDER BY RANDOM()
    ''', args);
    return rows.map((m) => Question.fromMap(m)).toList();
  }

  // ======================== v1.0.2 对齐里程碑：AI 打标签 ========================

  /// 未打知识标签的题目数（全库，不限错题；设置页角标与按钮可用性）。
  ///
  /// 此前限定 `q.id IN (SELECT question_id FROM error_book)`：模板导入的题、
  /// 从未做错的题永远不在范围，设置页既数不到也打不到标签。
  Future<int> getUntaggedQuestionCount() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT COUNT(*) as cnt
      FROM questions q
      WHERE (q.knowledge_point IS NULL OR TRIM(q.knowledge_point) = '')
    ''');
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 未打知识标签的题目（limit 批处理上限；覆盖模板导入等未做错的题）
  Future<List<Question>> getUntaggedQuestions({int limit = 200}) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT q.* FROM questions q
      WHERE (q.knowledge_point IS NULL OR TRIM(q.knowledge_point) = '')
      ORDER BY q.id
      LIMIT ?
    ''', [limit]);
    return rows.map((m) => Question.fromMap(m)).toList();
  }

  /// 更新题目知识点标签（v11 同步：同步刷新 updated_at）
  Future<void> updateQuestionKnowledgePoint(int questionId, String kp) async {
    final db = await database;
    await db.update(
        'questions',
        {
          'knowledge_point': kp,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [questionId]);
  }

  // ======================== v1.0.2 对齐里程碑：改判 / 隐藏今日记录 ========================

  /// 改判一条作答记录（会话统计同步修正；FSRS 卡片按新结果补一次复习）。
  /// v1.0.2 设计审查修复：三条写操作包进事务，中途失败整体回滚，
  /// 不再出现记录已改而会话计数未改的永久失同步
  Future<void> rejudgeAnswerRecord(int recordId, bool isCorrect,
      {bool skipFsrs = false}) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn
          .query('answer_records', where: 'id = ?', whereArgs: [recordId]);
      if (rows.isEmpty) return;
      final record = rows.first;
      final oldCorrect = (record['is_correct'] as int) == 1;
      if (oldCorrect == isCorrect) return;

      final oldAtStr = (record['answered_at'] as String?) ?? '';
      final oldDt = DateTime.tryParse(oldAtStr);
      String nextAtStr;
      if (oldDt != null) {
        // 同日微增时间戳，确保 LAN 同步按 answered_at 传播改判且不改变日历统计归属日
        final bumped = oldDt.add(const Duration(milliseconds: 1));
        final sameDay = bumped.year == oldDt.year &&
            bumped.month == oldDt.month &&
            bumped.day == oldDt.day;
        nextAtStr = sameDay
            ? bumped.toIso8601String()
            : oldDt.add(const Duration(microseconds: 1)).toIso8601String();
      } else {
        nextAtStr = DateTime.now().toIso8601String();
      }
      await txn.update(
          'answer_records',
          {'is_correct': isCorrect ? 1 : 0, 'answered_at': nextAtStr},
          where: 'id = ?',
          whereArgs: [recordId]);

      // 会话统计修正
      final sessionId = record['session_id'];
      if (sessionId != null) {
        final sessions = await txn
            .query('quiz_sessions', where: 'id = ?', whereArgs: [sessionId]);
        if (sessions.isNotEmpty) {
          final s = sessions.first;
          final correct =
              (s['correct_count'] as int? ?? 0) + (isCorrect ? 1 : -1);
          final wrong = (s['wrong_count'] as int? ?? 0) + (isCorrect ? -1 : 1);
          await txn.update(
              'quiz_sessions',
              {
                'correct_count': correct < 0 ? 0 : correct,
                'wrong_count': wrong < 0 ? 0 : wrong
              },
              where: 'id = ?',
              whereArgs: [sessionId]);
        }
      }

      if (skipFsrs) return;

      // FSRS：以改判后的结果补记一次（事务内直读直写，保证原子性）
      final questionId = record['question_id'] as int;
      final now = DateTime.now();
      final existingRows = await txn.query('fsrs_cards',
          where: 'question_id = ?', whereArgs: [questionId]);
      if (existingRows.isNotEmpty) {
        final existing = FSRSCardState.fromMap(existingRows.first);
        await txn.insert('fsrs_cards',
            FSRSService.schedule(existing, isCorrect ? 3 : 1, now).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace);
      } else {
        await txn.insert(
          'fsrs_cards',
          FSRSService.initCard(
            questionId,
            now,
            rating: isCorrect ? 3 : 1,
          ).toMap(),
        );
      }
    });
  }

  /// 隐藏今日全部作答记录（统计口径：今日从打卡/统计中剔除）
  Future<int> hideTodayRecords() async {
    final db = await database;
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    return await db.rawUpdate('''
      UPDATE answer_records SET hidden = 1
      WHERE hidden = 0 AND date(answered_at) = date(?)
    ''', [day.toIso8601String()]);
  }

  /// 恢复全部被隐藏的今日作答记录
  Future<int> restoreTodayRecords() async {
    final db = await database;
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    return await db.rawUpdate('''
      UPDATE answer_records SET hidden = 0
      WHERE hidden = 1 AND date(answered_at) = date(?)
    ''', [day.toIso8601String()]);
  }

  /// 今日被隐藏的作答记录条数
  Future<int> getHiddenTodayRecordCount() async {
    final db = await database;
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    final rows = await db.rawQuery('''
      SELECT COUNT(*) as cnt FROM answer_records
      WHERE hidden = 1 AND date(answered_at) = date(?)
    ''', [day.toIso8601String()]);
    return (rows.first['cnt'] as int?) ?? 0;
  }

  /// 稀疏读取全部有作答记录的日期与题量（key: 'YYYY-MM-DD'），
  /// 避免「全部」周期连击统计分配 3650 天占位列表。
  Future<Map<String, int>> getActiveDailyTotals() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT date(answered_at) as day, COUNT(*) as total
      FROM answer_records
      WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
      GROUP BY date(answered_at)
      ORDER BY day ASC
    ''');
    return {
      for (final r in rows)
        if (r['day'] is String) r['day'] as String: (r['total'] as num?)?.toInt() ?? 0,
    };
  }

  /// 最近 N 天每日刷题量（无记录天补占位 total=0，COUNT 保证 int）
  Future<List<Map<String, dynamic>>> getDailyStats(int days) async {
    final db = await database;
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day - (days - 1));
    final rows = await db.rawQuery('''
      SELECT date(answered_at) as day, COUNT(*) as total
      FROM answer_records
      WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter} AND date(answered_at) >= date(?)
      GROUP BY date(answered_at)
    ''', [start.toIso8601String()]);
    final byDay = <String, int>{};
    for (final r in rows) {
      byDay[r['day'] as String] = r['total'] as int;
    }
    final result = <Map<String, dynamic>>[];
    for (var i = 0; i < days; i++) {
      final d = DateTime(start.year, start.month, start.day + i);
      final key = _dateKey(d);
      result.add({'date': d, 'total': byDay[key] ?? 0});
    }
    return result;
  }

  static String _dateKey(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// dailyTotals（key: 'YYYY-MM-DD'）里最早的一天；没有可解析的 key 返回 null。
  /// 用于给连击回溯定下界（P1-2）。
  static DateTime? _earliestDay(Map<String, int> dailyTotals) {
    DateTime? earliest;
    for (final key in dailyTotals.keys) {
      final parsed = DateTime.tryParse(key);
      if (parsed == null) continue;
      final day = DateTime(parsed.year, parsed.month, parsed.day);
      if (earliest == null || day.isBefore(earliest)) earliest = day;
    }
    return earliest;
  }

  /// 「连击」回溯的硬上限（天）。与「最早记录日」一起兜住回溯循环：
  /// 正常情况由数据下界提前终止，这一层只防病态输入（例如假期区间被设成
  /// 横跨数十年）把主 isolate 拖死（P1-2）。10 年远超任何真实的每日 50 题连击。
  static const int maxStreakLookbackDays = 3660;

  /// 连续打卡天数（纯函数）：从 upTo（默认昨天）往前数，
  /// 每日刷题量 >= threshold 记 1 天；假期日期跳过（不中断也不计入）。
  /// [vacationDays] 精确日期列表；[vacationStart]/[vacationEnd] 区间判断
  /// （v1.0.2 设计审查修复：区间不再逐日展开，长假期也不会生成大列表）
  ///
  /// [countTodayIfMet]（P1-1）：true 时**从今天起算**，但今天尚未达标就自动回退
  /// 到昨天——「今天还没刷」不该把连击直接清零；今天达标则计入当天。
  /// false（默认）永远从昨天起算，供 reminder_service 等分别取「含今天/不含今天」
  /// 两个口径。
  ///
  /// 回溯有确定下界（P1-2）：不早于 dailyTotals 里最早的一天，且最多回溯
  /// [maxStreakLookbackDays] 天；假期区间再长也不会让循环无限走下去。
  static int countConsecutiveDays(
    Map<String, int> dailyTotals, {
    required DateTime now,
    List<DateTime>? vacationDays,
    DateTime? vacationStart,
    DateTime? vacationEnd,
    int threshold = 50,
    DateTime? upTo,
    bool countTodayIfMet = false,
  }) {
    assert(threshold > 0, 'threshold 必须为正数，否则缺失日期会触发无限循环');
    if (threshold <= 0) return 0;
    final vacationSet = <String>{
      ...?vacationDays?.map((d) => _dateKey(d)),
    };
    final hasRange = vacationStart != null && vacationEnd != null;
    final rangeStart = vacationStart != null
        ? DateTime(vacationStart.year, vacationStart.month, vacationStart.day)
        : null;
    final rangeEnd = vacationEnd != null
        ? DateTime(vacationEnd.year, vacationEnd.month, vacationEnd.day)
        : null;
    bool inVacation(DateTime d) {
      if (vacationSet.contains(_dateKey(d))) return true;
      if (hasRange) {
        final k = DateTime(d.year, d.month, d.day);
        if (!k.isBefore(rangeStart!) && !k.isAfter(rangeEnd!)) return true;
      }
      return false;
    }

    final today = DateTime(now.year, now.month, now.day);
    final DateTime end;
    if (upTo != null) {
      end = DateTime(upTo.year, upTo.month, upTo.day);
    } else if (countTodayIfMet &&
        (inVacation(today) ||
            (dailyTotals[_dateKey(today)] ?? 0) >= threshold)) {
      // 今天已达标（或今天放假：跳过它即可，与从昨天起算等价）→ 含今天
      end = today;
    } else {
      end = DateTime(today.year, today.month, today.day - 1);
    }

    // 下界 1（数据下界）：比「最早有记录的一天」更早的日子必然不达标，
    // 本可以靠 break 收尾；但假期跳过会绕过这个 break，所以必须显式设界。
    // 下界 2（硬上限）：最多考察 [maxStreakLookbackDays] 天（含起点当天），
    // 防 dailyTotals 本身跨度异常大或日期计算病态。
    var cursor = end;
    final earliest = _earliestDay(dailyTotals);
    var floor =
        (earliest != null && earliest.isBefore(cursor)) ? earliest : cursor;
    final hardFloor = DateTime(
        cursor.year, cursor.month, cursor.day - (maxStreakLookbackDays - 1));
    if (hardFloor.isAfter(floor)) floor = hardFloor;

    var streak = 0;
    while (!cursor.isBefore(floor)) {
      if (inVacation(cursor)) {
        cursor = DateTime(cursor.year, cursor.month, cursor.day - 1);
        continue;
      }
      if ((dailyTotals[_dateKey(cursor)] ?? 0) >= threshold) {
        streak++;
        cursor = DateTime(cursor.year, cursor.month, cursor.day - 1);
      } else {
        break;
      }
    }
    return streak;
  }

  /// 最近 N 天每日正确率（total/correct，与 getDailyStats 同日口径）。
  /// v1.0.2 设计审查修复：无记录天补 0，与 getDailyStats 结构对齐，
  /// 避免调用方依赖外层合并才能得到完整数组
  Future<List<Map<String, dynamic>>> getDailyAccuracy(int days) async {
    final db = await database;
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day - (days - 1));
    final rows = await db.rawQuery('''
      SELECT date(answered_at) as day, COUNT(*) as total,
             SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) as correct
      FROM answer_records
      WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter} AND date(answered_at) >= date(?)
      GROUP BY date(answered_at)
    ''', [start.toIso8601String()]);
    final byDay = <String, Map<String, dynamic>>{
      for (final r in rows) r['day'] as String: r,
    };
    final result = <Map<String, dynamic>>[];
    for (var i = 0; i < days; i++) {
      final d = DateTime(start.year, start.month, start.day + i);
      final key = _dateKey(d);
      final r = byDay[key];
      result.add({
        'day': key,
        'total': (r?['total'] as int?) ?? 0,
        'correct': (r?['correct'] as int?) ?? 0,
      });
    }
    return result;
  }

  /// 按知识点的正确率排行（排除隐藏记录；AI 失败标记不入排行）
  Future<List<Map<String, dynamic>>> getAccuracyByKnowledgePoint(
      {Set<int>? bankIds}) async {
    final db = await database;
    // 与错题本「薄弱知识点」面板同口径：给定时只统计这些题库，
    // 否则面板收窄后正确率仍是全库的，两者混在一起送给 AI 会得出错误结论
    final bankWhere = (bankIds != null && bankIds.isNotEmpty)
        ? 'AND q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})'
        : '';
    final args =
        bankIds != null && bankIds.isNotEmpty ? bankIds.toList() : <Object>[];
    return await db.rawQuery('''
      SELECT q.knowledge_point as name, COUNT(ar.id) as total,
             SUM(CASE WHEN ar.is_correct = 1 THEN 1 ELSE 0 END) as correct
      FROM answer_records ar
      JOIN questions q ON ar.question_id = q.id
      WHERE ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter} AND q.knowledge_point IS NOT NULL
        AND q.knowledge_point != ''
        AND q.knowledge_point NOT LIKE 'AI请求失败%'
        AND q.knowledge_point NOT LIKE 'AI服务返回错误%'
        AND q.knowledge_point NOT LIKE 'AI解析生成失败%'
        $bankWhere
      GROUP BY q.knowledge_point
      ORDER BY total DESC
    ''', args);
  }

  /// 某周期（week/month/all）的答题统计
  Future<Map<String, dynamic>> getPeriodStats(String period) async {
    final db = await database;
    final now = DateTime.now();
    DateTime? start;
    switch (period) {
      case 'week':
        start = DateTime(now.year, now.month, now.day - (now.weekday - 1));
        break;
      case 'month':
        start = DateTime(now.year, now.month, 1);
        break;
      default:
        start = null;
    }
    final rows = await db.rawQuery(
        '''
      SELECT
        COUNT(*) as questions,
        SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) as correct,
        COALESCE((SELECT SUM(s.duration_seconds) FROM quiz_sessions s
          WHERE s.source IN ${DatabaseService.sourceFilter}
            ${start != null ? 'AND s.start_time >= ?' : ''}
            AND EXISTS (SELECT 1 FROM answer_records ar2
                    WHERE ar2.session_id = s.id AND ar2.hidden = 0
                      AND ar2.source IN ${DatabaseService.sourceFilter})), 0) as duration
      FROM answer_records
      WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
        ${start != null ? 'AND answered_at >= ?' : ''}
    ''',
        start != null
            ? [start.toIso8601String(), start.toIso8601String()]
            : []);
    final r = rows.first;
    return {
      'questions': (r['questions'] as int?) ?? 0,
      'correct': (r['correct'] as int?) ?? 0,
      'duration': (r['duration'] as int?) ?? 0,
    };
  }

  /// 会话详情：answer_records JOIN questions 逐题展示。
  /// 与统计口径一致：隐藏记录与模拟记录不展示
  Future<List<Map<String, dynamic>>> getSessionDetail(int sessionId) async {
    final db = await database;
    return await db.rawQuery('''
      SELECT ar.id, ar.question_id, ar.user_answer, ar.is_correct,
             ar.ai_analysis, ar.answered_at,
             q.title as question_title, q.correct_answer, q.question_type
      FROM answer_records ar
      JOIN questions q ON ar.question_id = q.id
      WHERE ar.session_id = ? AND ar.hidden = 0 AND ar.source IN ${DatabaseService.sourceFilter}
      ORDER BY ar.id
    ''', [sessionId]);
  }

  /// 模拟长期使用（v1.0.2 对齐里程碑）：
  /// 基于当前题库生成过去 N 天的刷题记录、错题与复习卡；
  /// 重复执行会先清理上次模拟的数据，可放心多试。
  /// [randomWeakKp]：随机 1~2 个知识点作为薄弱点（打标签 + 降低答对率）
  /// [dueToday]：把所有复习卡设为今天到期（错题本的「待复习」数量会全部增加）
  /// 返回 (error, 记录条数, 复习卡数)；error 非空表示失败（如题库为空）
  Future<({String? error, int records, int cards})> simulateLongTermUse({
    int days = 90,
    bool randomWeakKp = false,
    bool dueToday = false,
  }) async {
    final db = await database;

    // 基于当前题库：空题库拦截
    final allQuestions =
        await db.rawQuery('SELECT * FROM questions ORDER BY id LIMIT 500');
    final pool = allQuestions.map((m) => Question.fromMap(m)).toList();
    if (pool.isEmpty) {
      return (error: '题库为空，请先导入题库再模拟', records: 0, cards: 0);
    }

    // 重复执行会先清理上次模拟的数据（模拟会话 id + 模拟产生的复习卡/错题条目）
    final simSessionsRaw = await getSetting('sim_sessions');
    if (simSessionsRaw != null) {
      final ids =
          (jsonDecode(simSessionsRaw) as List).map((e) => e as int).toList();
      for (final id in ids) {
        await db
            .delete('answer_records', where: 'session_id = ?', whereArgs: [id]);
        await db.delete('quiz_sessions', where: 'id = ?', whereArgs: [id]);
      }
    }
    // 上次模拟写入的 fsrs_cards / error_book（按 question 集合精确清理；
    // 只删模拟自己产生/打标记的条目，不动用户真实复习进度与手动收藏）
    final simQuestionsRaw = await getSetting('sim_questions');
    if (simQuestionsRaw != null) {
      final simQ = jsonDecode(simQuestionsRaw) as Map<String, dynamic>;
      final cardIds = (simQ['cards'] as List? ?? []).cast<int>();
      final bookmarkIds = (simQ['bookmarks'] as List? ?? []).cast<int>();
      if (cardIds.isNotEmpty) {
        await db.delete('fsrs_cards',
            where:
                'question_id IN (${List.filled(cardIds.length, '?').join(',')})',
            whereArgs: cardIds);
      }
      if (bookmarkIds.isNotEmpty) {
        await db.delete('error_book',
            where:
                'question_id IN (${List.filled(bookmarkIds.length, '?').join(',')})',
            whereArgs: bookmarkIds);
      }
    }
    await db.delete('settings',
        where: "key = 'sim_sessions' OR key = 'sim_questions'");
    final simIds = <int>[];
    final simCardIds = <int>{};
    final simBookmarkIds = <int>{};

    // v1.0.2 设计审查修复：预取真实复习卡/收藏的题号集合。
    // 此前模拟对已有复习卡直接 replace（覆盖真实复习进度）、对已有收藏
    // 仍记入锚点，导致「清除模拟数据」按题号删除时误删用户真实收藏/复习卡。
    // 现在：模拟遇到已有真实数据的题一律跳过，锚点只记模拟真正新建的条目
    final existingCardIds = <int>{
      for (final r in await db.rawQuery('SELECT question_id FROM fsrs_cards'))
        r['question_id'] as int,
    };
    final existingBookmarkIds = <int>{
      for (final r in await db.rawQuery('SELECT question_id FROM error_book'))
        r['question_id'] as int,
    };

    final anchor = DateTime.now().subtract(Duration(days: days - 1));
    final rng = Random(20260808); // 固定种子 → 同一题库下重复执行数据量一致

    // 随机 1~2 个知识点作为薄弱点（若启用）：给部分题打标签。
    // v1.0.2 定位调整：医学课程知识点（医学生通用，不再绑定具体专业）
    const kpPool = ['解剖学', '生理学', '病理学', '药理学', '内科学'];
    final weakKps = randomWeakKp
        ? (kpPool.toList()..shuffle(rng)).take(rng.nextInt(2) + 1).toList()
        : <String>[];
    if (weakKps.isNotEmpty) {
      for (var i = 0; i < pool.length; i++) {
        if (i % 5 < 3) {
          await db.update(
              'questions', {'knowledge_point': weakKps[i % weakKps.length]},
              where: 'id = ?', whereArgs: [pool[i].id]);
        }
      }
    }

    var recordCount = 0;
    var cardCount = 0;
    final dayZero = DateTime(anchor.year, anchor.month, anchor.day);
    // v1.0.2 性能修复：全部生成包在单个事务内执行（ffi 下事务内插入
    // 快 10 倍+；此前逐天 batch 在无事务环境下每条 fsync，90 天 4000+
    // 条记录需 15s+，导致测试超时与用户等待）
    await db.transaction((txn) async {
      for (var day = 0; day < days; day++) {
        final d = dayZero.add(Duration(days: day));
        // 最后一天（今天）不生成数据，避免影响实时打卡/连击
        final count = day == days - 1 ? 0 : rng.nextInt(80) + 10;
        if (count == 0) continue;
        final sessionId = await txn.insert(
            'quiz_sessions',
            QuizSession(
              bankIds: 'simulation',
              mode: 'single',
              totalQuestions: count,
              correctCount: (count * 0.75).round(),
              wrongCount: count - (count * 0.75).round(),
              startTime: DateTime(d.year, d.month, d.day, 9).toIso8601String(),
              endTime:
                  DateTime(d.year, d.month, d.day, 9, 40).toIso8601String(),
              durationSeconds: 2400,
            ).toMap()
              ..['source'] = 'simulation');
        simIds.add(sessionId);
        for (var i = 0; i < count; i++) {
          final q = pool[rng.nextInt(pool.length)];
          // 薄弱知识点的题答对率更低，从而成为统计中的薄弱点
          final isWeak =
              q.knowledgePoint != null && weakKps.contains(q.knowledgePoint);
          final isCorrect = rng.nextDouble() < (isWeak ? 0.4 : 0.75);
          await txn.insert('answer_records', {
            'question_id': q.id!,
            'session_id': sessionId,
            'user_answer': isCorrect ? q.correctAnswer : 'B',
            'is_correct': isCorrect ? 1 : 0,
            'answered_at': DateTime(d.year, d.month, d.day, 9, rng.nextInt(30))
                .toIso8601String(),
            // v1.0.2 设计审查修复：source 标记模拟数据，统计 SQL 统一排除，
            // 模拟不再污染真实刷题量/正确率/连击/热力图
            'source': 'simulation',
          });
          recordCount++;
          if (!isCorrect) {
            // 答错的题自动进错题本并建复习卡。
            // v1.0.2 设计审查修复：已有真实复习卡/收藏的题跳过（不覆盖、
            // 不记锚点），否则「清除模拟数据」会误删用户真实数据。
            // 插入后同步更新内存集合：同一题多次答错只建一次卡/收藏
            if (!existingCardIds.contains(q.id)) {
              existingCardIds.add(q.id!);
              simCardIds.add(q.id!);
              await txn.insert('fsrs_cards', {
                ...FSRSService.initCard(q.id!, DateTime(d.year, d.month, d.day))
                    .toMap(),
              });
              cardCount++;
            }
            if (!existingBookmarkIds.contains(q.id)) {
              existingBookmarkIds.add(q.id!);
              simBookmarkIds.add(q.id!);
              await txn.insert('error_book', {
                'question_id': q.id!,
                'added_at': DateTime.now().toIso8601String(),
              });
            }
          }
        }
      }
    });

    if (dueToday) {
      // 把所有复习卡设为今天到期，便于测试错题复习（「待复习」数量全部增加）。
      // 只更新本次模拟产生的卡，避免影响用户真实复习进度
      if (simCardIds.isNotEmpty) {
        await db.rawUpdate(
            'UPDATE fsrs_cards SET next_review_at = ? WHERE question_id IN '
            '(${List.filled(simCardIds.length, '?').join(',')})',
            [DateTime.now().toIso8601String(), ...simCardIds]);
        cardCount = simCardIds.length;
      } else {
        cardCount = 0;
      }
    }

    await setSetting('sim_sessions', jsonEncode(simIds));
    await setSetting(
        'sim_questions',
        jsonEncode({
          'cards': simCardIds.toList(),
          'bookmarks': simBookmarkIds.toList(),
        }));
    return (error: null, records: recordCount, cards: cardCount);
  }

  /// 当前是否存有模拟长期使用产生的数据（开发者模式）。
  ///
  /// 用途：模拟数据默认不计入统计口径，用户关掉「统计包含模拟数据」后，
  /// 这些数据会在所有统计里静默消失。统计页据此给出「检测到模拟数据但未
  /// 纳入统计」的提示 + 一键纳入，避免用户以为数据丢了。
  Future<bool> hasSimulatedData() async {
    try {
      final raw = await getSetting('sim_sessions');
      if (raw == null) return false;
      return (jsonDecode(raw) as List).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 清除模拟长期使用产生的全部数据（v1.0.2）：
  /// 删除模拟会话与作答记录、模拟产生的复习卡与错题条目、设置锚点。
  /// 只清理模拟自己产生/打标记的数据，不动用户真实复习进度与手动收藏。
  /// 返回删除的会话数。
  Future<int> clearSimulatedData() async {
    final db = await database;
    var removedSessions = 0;
    final simSessionsRaw = await getSetting('sim_sessions');
    if (simSessionsRaw != null) {
      final ids =
          (jsonDecode(simSessionsRaw) as List).map((e) => e as int).toList();
      for (final id in ids) {
        await db
            .delete('answer_records', where: 'session_id = ?', whereArgs: [id]);
        await db.delete('quiz_sessions', where: 'id = ?', whereArgs: [id]);
        removedSessions++;
      }
    }
    final simQuestionsRaw = await getSetting('sim_questions');
    if (simQuestionsRaw != null) {
      final simQ = jsonDecode(simQuestionsRaw) as Map<String, dynamic>;
      final cardIds = (simQ['cards'] as List? ?? []).cast<int>();
      final bookmarkIds = (simQ['bookmarks'] as List? ?? []).cast<int>();
      if (cardIds.isNotEmpty) {
        await db.delete('fsrs_cards',
            where:
                'question_id IN (${List.filled(cardIds.length, '?').join(',')})',
            whereArgs: cardIds);
      }
      if (bookmarkIds.isNotEmpty) {
        await db.delete('error_book',
            where:
                'question_id IN (${List.filled(bookmarkIds.length, '?').join(',')})',
            whereArgs: bookmarkIds);
      }
    }
    await db.delete('settings',
        where: "key = 'sim_sessions' OR key = 'sim_questions'");
    return removedSessions;
  }

  /// 当前 schema 版本（唯一事实来源）。
  /// `openDatabase(version:)` 与备份校验的版本上界都用它，
  /// 避免「升了版本但备份闸门忘了改」这类漏改。
  static const int schemaVersion = 13;

  static const int _maxEncryptedBackupBytes = 256 * 1024 * 1024;
  static const Set<String> _allowedBackupTables = {
    'question_banks',
    'bank_groups',
    'bank_group_refs',
    'quiz_sessions',
    'settings',
    'questions',
    'answer_records',
    'ai_cache',
    'error_book',
    'fsrs_cards',
    'session_questions',
    'session_banks',
    'follow_up_messages',
    'question_annotations',
    'question_images',
    'android_metadata',
  };

  /// 校验备份文件：SQLite 魔数 + user_version + 核心表存在性。返回 null 表示合法，否则返回错误信息
  Future<String?> validateBackupFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) return '文件不存在';
    if (await file.length() < 8192) {
      // v1.0.2 对齐里程碑：文件不是有效的数据库备份（文件过小）
      return '文件不是有效的数据库备份（文件过小）';
    }
    final raf = await file.open();
    try {
      final header = await raf.read(16);
      // SQLite 魔数: "SQLite format 3\0"
      if (header.length < 16 ||
          String.fromCharCodes(header.sublist(0, 15)) != 'SQLite format 3') {
        // v1.0.2 对齐里程碑：文件不是有效的 SQLite 数据库备份
        return '文件不是有效的 SQLite 数据库备份';
      }
    } finally {
      await raf.close();
    }

    // 核心表 + user_version + 完整性校验：只读打开备份库，不修改或生成侧文件
    Database? tmpDb;
    try {
      tmpDb = await databaseFactory.openDatabase(
        filePath,
        options: OpenDatabaseOptions(readOnly: true),
      );
      await tmpDb.execute('PRAGMA trusted_schema = OFF');
      final checkRows = await tmpDb.rawQuery('PRAGMA quick_check(1)');
      if (checkRows.isEmpty ||
          checkRows.first.values.first?.toString().toLowerCase() != 'ok') {
        return '备份文件已损坏（SQLite 完整性校验未通过）';
      }
      final schemaObjects = await tmpDb
          .rawQuery('SELECT type, name, sql FROM sqlite_master');
      for (final row in schemaObjects) {
        final type = (row['type'] as String? ?? '').toLowerCase();
        final name = row['name'] as String? ?? '';
        final sql = (row['sql'] as String? ?? '').toUpperCase();
        if (type == 'trigger' || type == 'view') {
          return '备份包含不允许的触发器或视图，已拒绝导入';
        }
        if (type == 'table') {
          if (RegExp(r'\bVIRTUAL\s+TABLE\b', caseSensitive: false)
              .hasMatch(sql)) {
            return '备份包含不允许的虚拟表，已拒绝导入';
          }
          if (!name.startsWith('sqlite_') &&
              !_allowedBackupTables.contains(name)) {
            return '备份包含未知数据表: $name';
          }
        }
      }
      final versionRows = await tmpDb.rawQuery('PRAGMA user_version');
      final version =
          versionRows.isNotEmpty ? versionRows.first.values.first as int : 0;
      if (version < 1 || version > schemaVersion) {
        // user_version 0/非法：本 App 正常写出的库不会停在 0，说明是非本 App 生成
        // 或被外部工具重置过；来路不明的库不允许盖到用户现有数据上，直接拒绝
        // （行为不变。注：sqflite 对 user_version == 0 走的是 onCreate →
        //  [_onCreate] 现在会按幂等补齐处理，不再有「破坏性重建」风险）。
        // 版本上界随 schema 走：当前 schema v13（题库分组）
        return '文件不是有效的数据库备份（版本信息缺失或非法）';
      }
      final tables = await tmpDb.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table'");
      final names = tables.map((r) => r['name']).toSet();
      const coreTables = [
        'question_banks',
        'questions',
        'answer_records',
        'settings',
        'quiz_sessions',
        'error_book',
        'fsrs_cards',
        'question_annotations',
        'follow_up_messages',
        'ai_cache',
      ];
      for (final t in coreTables) {
        if (!names.contains(t)) return '备份缺少核心表: $t';
      }
      // v8 新增表存在性（旧版本备份导入后由 onUpgrade 建表，故只校验 v8+ 备份）
      if (version >= 8) {
        for (final t in ['session_banks', 'session_questions']) {
          if (!names.contains(t)) return '备份缺少核心表: $t';
        }
      }
      if (version >= 12 && !names.contains('question_images')) {
        return '备份缺少核心表: question_images';
      }
      if (version >= 13) {
        for (final t in ['bank_groups', 'bank_group_refs']) {
          if (!names.contains(t)) return '备份缺少核心表: $t';
        }
      }
      // v1.0.2 设计审查修复：关键列存在性校验（防 user_version 伪造但缺列的库）。
      // 旧版本备份导入后由 onUpgrade 补列，故只校验该版本应当已存在的列
      final colChecks = <int, Map<String, List<String>>>{
        6: {
          'answer_records': ['hidden']
        },
        7: {
          'answer_records': ['hidden', 'source'],
          'quiz_sessions': ['source']
        },
        // v11 同步字段：缺列的库导入后由 onUpgrade 补，故只作完整性提示校验
        11: {
          'question_banks': ['uid'],
          'questions': ['uid'],
          'quiz_sessions': ['uid'],
          'answer_records': ['uid', 'origin_device'],
        },
      };
      for (var v = 6; v <= version; v++) {
        final checks = colChecks[v];
        if (checks == null) continue;
        for (final entry in checks.entries) {
          final cols = await tmpDb.rawQuery('PRAGMA table_info(${entry.key})');
          final colNames = cols.map((r) => r['name']).toSet();
          for (final c in entry.value) {
            if (!colNames.contains(c)) return '备份缺少必要字段: ${entry.key}.$c';
          }
        }
      }
    } catch (e) {
      return '文件不是有效的数据库备份（无法打开: ${e.toString().split('\n').first}）';
    } finally {
      await tmpDb?.close();
    }
    return null;
  }

  /// 导入备份：校验后关闭当前库，用备份文件替换，下次访问自动重开。
  /// v1.0.2 设计审查修复：全程 try/catch、旧库先改名留底（失败可还原）、
  /// 清理 wal/shm 残留，异常不再冒泡为未捕获错误
  ///
  /// 口令加密的备份（见 [BackupCrypto]）需传入 [password]：先用口令解出明文
  /// 落成临时文件，再走与明文备份相同的替换流程。调用方可以先用
  /// [isEncryptedBackup] 判断是否需要向用户索要口令。
  Future<String?> importBackup(String filePath, {String? password}) async {
    final fileSize = File(filePath).existsSync() ? File(filePath).lengthSync() : -1;
    DebugLogService.instance.log('DB', 'importBackup start: file=${DebugLogService.sanitizePath(filePath)} size=$fileSize encrypted=${password != null && password.isNotEmpty}');
    try {
      var effectivePath = filePath;
      File? decryptedTmp;
      Directory? decryptedTmpDir;

      if (await isEncryptedBackup(filePath)) {
        if (password == null || password.isEmpty) {
          return '这是口令加密的备份，请输入导出时设置的备份口令';
        }
        final encLen = await File(filePath).length();
        if (encLen > _maxEncryptedBackupBytes) {
          return '加密备份文件过大（超过 256MB 上限）';
        }
        final container = await File(filePath).readAsBytes();
        final plain =
            await Isolate.run(() => BackupCrypto.decrypt(container, password));
        if (plain == null) {
          return '口令错误，或备份文件已损坏';
        }
        // 明文临时库放系统临时目录，不落在用户选的备份目录（同目录可能是
        // 网盘/共享文件夹；进程在 finally 前被杀会留下可读的整库明文）。
        decryptedTmpDir =
            await Directory.systemTemp.createTemp('maojuan_backup_');
        decryptedTmp = File('${decryptedTmpDir.path}/backup.db');
        await decryptedTmp.writeAsBytes(plain, flush: true);
        effectivePath = decryptedTmp.path;
      }

      try {
        final err = await validateBackupFile(effectivePath);
        if (err != null) return err;
        final swapErr = await _runLifecycleExclusive<String?>(() async {
          final db = await _drainAndCloseActiveDb();
          final target = db?.path ?? await _resolveDbPath();
          // 先复制到临时文件，成功后再替换，避免复制中断产生半写入库
          final tmpPath = '$target.importing';
          await File(effectivePath).copy(tmpPath);
          final tmpErr = await validateBackupFile(tmpPath);
          if (tmpErr != null) {
            try {
              await File(tmpPath).delete();
            } catch (_) {}
            return '导入失败：临时文件校验未通过（$tmpErr）';
          }
          final backupOld = '$target.pre-import';
          final hadOld = File(target).existsSync();
          if (hadOld) {
            try {
              await File(backupOld).delete();
            } catch (_) {}
            await File(target).rename(backupOld);
          }
          try {
            await File(tmpPath).rename(target);
          } catch (e) {
            // 替换失败：还原旧库，数据不丢
            if (hadOld && File(backupOld).existsSync()) {
              try {
                await File(backupOld).rename(target);
              } catch (_) {}
            }
            try {
              await File(tmpPath).delete();
            } catch (_) {}
            return '导入失败：替换数据库失败（已还原原库）';
          }
          // 将旧库伴随的 wal/shm/journal 临时移到备份路径（而非提前删除），
          // 确保新库校验失败回滚时可完整还原未 checkpoint 的旧事务日志。
          final movedSidecars = <String>[];
          for (final suffix in ['-wal', '-shm', '-journal']) {
            final src = File('$target$suffix');
            final bak = File('$backupOld$suffix');
            if (src.existsSync()) {
              try {
                if (bak.existsSync()) await bak.delete();
                await src.rename(bak.path);
                movedSidecars.add(suffix);
              } catch (_) {}
            }
          }
          // 在删除 backupOld 之前必须成功打开并验证新库完整性；失败则回滚旧库与日志
          Database? reopened;
          try {
            reopened = await _initDatabase();
            if (!await _hasCompleteSchema(reopened)) {
              throw StateError('新库表结构不完整');
            }
            await reopened.rawQuery('SELECT COUNT(*) FROM question_banks');
            _database = reopened;
          } catch (e) {
            try {
              if (reopened != null && reopened.isOpen) {
                await reopened.close();
              }
            } catch (_) {}
            _database = null;
            _initFuture = null;
            try {
              if (File(target).existsSync()) await File(target).delete();
            } catch (_) {}
            for (final p in ['$target-wal', '$target-shm', '$target-journal']) {
              final f = File(p);
              if (f.existsSync()) {
                try {
                  await f.delete();
                } catch (_) {}
              }
            }
            if (hadOld && File(backupOld).existsSync()) {
              try {
                await File(backupOld).rename(target);
              } catch (_) {}
            }
            for (final suffix in movedSidecars) {
              final bak = File('$backupOld$suffix');
              if (bak.existsSync()) {
                try {
                  await bak.rename('$target$suffix');
                } catch (_) {}
              }
            }
            return '导入失败：无法打开并校验恢复后的数据库（已还原原库：$e）';
          }
          if (File(backupOld).existsSync()) {
            try {
              await File(backupOld).delete();
            } catch (_) {}
          }
          for (final suffix in movedSidecars) {
            final bak = File('$backupOld$suffix');
            if (bak.existsSync()) {
              try {
                await bak.delete();
              } catch (_) {}
            }
          }
          return null;
        });
        if (swapErr != null) return swapErr;
        // 同步新库中的 API Key 到 Android 安全存储（有则覆盖，无则清空，
        // 避免旧 Keystore 残留覆盖刚恢复的备份配置）。
        try {
          final restoredApiKey = KeyCrypto.decrypt(await getSetting('api_key') ?? '');
          final restoredDsKey = KeyCrypto.decrypt(
              await getSetting('deepseek_official_key') ?? '');
          final restoredVisionKey =
              KeyCrypto.decrypt(await getSetting('vision_api_key') ?? '');
          final wroteApi = await SecureKeyStorage.writeApiKey(restoredApiKey);
          final wroteDs =
              await SecureKeyStorage.writeDeepseekOfficialKey(restoredDsKey);
          final wroteVision =
              await SecureKeyStorage.writeVisionApiKey(restoredVisionKey);
          if (wroteApi) {
            await deleteSetting('api_key');
          }
          if (wroteDs) {
            await deleteSetting('deepseek_official_key');
          }
          if (wroteVision) {
            await deleteSetting('vision_api_key');
          }
        } catch (_) {}
        try {
          final ep = await getSetting('api_endpoint');
          if (ep != null &&
              ep.trim().isNotEmpty &&
              !ApiEndpoint.isSafeEndpoint(ep)) {
            await setSetting('api_endpoint', ApiEndpoint.fallback);
          }
          final vep = await getSetting('vision_api_endpoint');
          if (vep != null &&
              vep.trim().isNotEmpty &&
              !ApiEndpoint.isSafeEndpoint(vep)) {
            await setSetting('vision_api_endpoint', '');
          }
          final oep = await getSetting('online_ocr_endpoint');
          if (oep != null &&
              oep.trim().isNotEmpty &&
              !ApiEndpoint.isSafeEndpoint(oep)) {
            await setSetting('online_ocr_endpoint', '');
          }
        } catch (_) {}
        DebugLogService.instance.log('DB', 'importBackup success');
        return null;
      } finally {
        // 解密出的明文副本用完即删，不留在磁盘上
        if (decryptedTmp != null) {
          try {
            if (decryptedTmp.existsSync()) await decryptedTmp.delete();
          } catch (_) {}
        }
        if (decryptedTmpDir != null) {
          try {
            if (decryptedTmpDir.existsSync()) {
              await decryptedTmpDir.delete(recursive: true);
            }
          } catch (_) {}
        }
      }
    } catch (e) {
      DebugLogService.instance.log('DB', 'importBackup failed: $e');
      return '导入失败：${e.toString().split('\n').first}';
    }
  }

  /// 导出当前数据库备份到指定路径。
  ///
  /// [includeApiKey] 默认 false：备份是整库拷贝，`settings` 表里的 `api_key`
  /// 密文会随之进入备份，而那条密文的密钥是写死在 App 里的（见 [KeyCrypto]）
  /// ——**拿到备份就能解出 API Key**。所以默认在副本里清掉该行；
  /// 只有在用户明确选择「包含 API Key」时才保留，并且必须提供 [password]
  /// 对整个备份文件加密（[BackupCrypto]），否则拒绝导出。
  ///
  /// [password] 非空时，导出完成后把文件整体加密为该口令保护的容器。
  Future<String?> exportBackup(
    String destPath, {
    bool includeApiKey = false,
    String? password,
  }) async {
    DebugLogService.instance.log('DB', 'exportBackup start: includeKey=$includeApiKey encrypted=${password != null && password.isNotEmpty}');
    Directory? stageDir;
    try {
      if (includeApiKey && (password == null || password.isEmpty)) {
        // 不允许「带 Key 但不加密」——那等于把 Key 明文交出去
        return '导出失败：包含 API Key 时必须设置备份口令';
      }
      final db = await database;
      // 始终在私有临时目录里制作并加工快照（去 Key / 注入 Key / 加密），
      // 明文含 Key 副本绝不直接落到目标目录（网盘/共享目录）。
      stageDir = await Directory.systemTemp.createTemp('maojuan_export_');
      final stagedPath = '${stageDir.path}/backup.db';
      try {
        await db.execute('VACUUM INTO ${_sqlStringLiteral(stagedPath)}');
      } catch (_) {
        DebugLogService.instance.log('DB', 'exportBackup: VACUUM INTO failed, falling back to checkpoint+copy');
        await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
        await File(db.path).copy(stagedPath);
      }

      if (includeApiKey) {
        final keyErr = await _injectSecureKeysIntoBackup(stagedPath);
        if (keyErr != null) return keyErr;
      } else {
        final err = await _stripApiKeyFromBackup(stagedPath);
        if (err != null) return err;
      }

      final dest = File(destPath);
      if (await dest.exists()) await dest.delete();
      if (password != null && password.isNotEmpty) {
        final err = await _encryptBackupFile(stagedPath, destPath, password);
        if (err != null) return err;
      } else {
        await File(stagedPath).copy(destPath);
      }
      DebugLogService.instance.log('DB', 'exportBackup success: dest=${DebugLogService.sanitizePath(destPath)}');
      return null;
    } catch (e) {
      DebugLogService.instance.log('DB', 'exportBackup failed: $e');
      return '导出失败：${e.toString().split('\n').first}';
    } finally {
      if (stageDir != null) {
        try {
          if (stageDir.existsSync()) await stageDir.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  /// 将安全存储中的 API Key 加密后写入临时备份副本的 settings 表。
  Future<String?> _injectSecureKeysIntoBackup(String path) async {
    final secApi = await SecureKeyStorage.readApiKey();
    final secDs = await SecureKeyStorage.readDeepseekOfficialKey();
    final secVision = await SecureKeyStorage.readVisionApiKey();
    if ((secApi == null || secApi.isEmpty) &&
        (secDs == null || secDs.isEmpty) &&
        (secVision == null || secVision.isEmpty)) {
      return null;
    }
    Database? copy;
    try {
      copy = await databaseFactory.openDatabase(path);
      await copy.rawQuery('PRAGMA journal_mode = DELETE');
      if (secApi != null && secApi.isNotEmpty) {
        await copy.insert(
          'settings',
          {'key': 'api_key', 'value': KeyCrypto.encrypt(secApi)},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      if (secDs != null && secDs.isNotEmpty) {
        await copy.insert(
          'settings',
          {'key': 'deepseek_official_key', 'value': KeyCrypto.encrypt(secDs)},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      if (secVision != null && secVision.isNotEmpty) {
        await copy.insert(
          'settings',
          {'key': 'vision_api_key', 'value': KeyCrypto.encrypt(secVision)},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await copy.close();
      copy = null;
      for (final sidecar in ['$path-wal', '$path-shm', '$path-journal']) {
        final f = File(sidecar);
        if (f.existsSync()) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      return null;
    } catch (e) {
      try {
        await copy?.close();
      } catch (_) {}
      return '导出失败：写入备份密钥时出错（${e.toString().split('\n').first}）';
    }
  }

  /// 把路径编码成 SQL 字符串字面量（单引号加倍）。
  ///
  /// `VACUUM INTO` 的目标文件名是 SQL 表达式，不能当普通参数绑定。
  static String _sqlStringLiteral(String value) =>
      "'${value.replaceAll("'", "''")}'";

  /// 在备份副本里彻底擦除全部 API Key 行（副本是独立文件，不影响在用数据库）。
  ///
  /// 必须启用 `secure_delete = ON` + `journal_mode = DELETE` + `VACUUM`，
  /// 否则 SQLite 空闲页块（freelist/freeblock）和 `-wal` 侧文件仍会残留
  /// `v3:...` 静态盐密文，可被离线还原。
  Future<String?> _stripApiKeyFromBackup(String path) async {
    Database? copy;
    try {
      copy = await databaseFactory.openDatabase(path);
      await copy.rawQuery('PRAGMA journal_mode = DELETE');
      await copy.rawQuery('PRAGMA secure_delete = ON');
      await copy.delete(
        'settings',
        where: 'key IN (?, ?, ?)',
        whereArgs: ['api_key', 'deepseek_official_key', 'vision_api_key'],
      );
      await copy.execute('VACUUM');
      await copy.close();
      copy = null;
      for (final sidecar in ['$path-wal', '$path-shm', '$path-journal']) {
        final f = File(sidecar);
        if (f.existsSync()) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      return null;
    } catch (e) {
      // 清不掉就当作导出失败：宁可让用户重试，也不能悄悄导出带 Key 的备份
      try {
        await copy?.close();
      } catch (_) {}
      for (final p in [path, '$path-wal', '$path-shm', '$path-journal']) {
        try {
          final f = File(p);
          if (f.existsSync()) await f.delete();
        } catch (_) {}
      }
      return '导出失败：无法从备份中移除 API Key（${e.toString().split('\n').first}）';
    } finally {
      try {
        await copy?.close();
      } catch (_) {}
    }
  }

  /// 把临时明文备份加密为口令保护容器并写到目标路径。
  Future<String?> _encryptBackupFile(
      String srcPath, String destPath, String password) async {
    try {
      final plain = await File(srcPath).readAsBytes();
      final sealed =
          await Isolate.run(() => BackupCrypto.encrypt(plain, password));
      await File(destPath).writeAsBytes(sealed, flush: true);
      return null;
    } catch (e) {
      try {
        await File(destPath).delete(); // 加密失败不留半成品
      } catch (_) {}
      return '导出失败：加密备份时出错（${e.toString().split('\n').first}）';
    }
  }

  /// 判断备份文件是否为口令加密容器（只读文件头，用于导入前决定是否索要口令）。
  Future<bool> isEncryptedBackup(String filePath) async {
    try {
      final f = File(filePath);
      if (!f.existsSync()) return false;
      final raf = await f.open();
      try {
        final head = await raf.read(BackupCrypto.headerLength);
        return BackupCrypto.looksEncrypted(head);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  // ════════════════════════════════════════════════════════════
  // 错题导出与逐题统计
  // ════════════════════════════════════════════════════════════

  /// 批量取「作答次数 / 正确数」。
  ///
  /// 一次 `GROUP BY question_id` 聚合，**不要**逐题调 [getQuestionStats]——
  /// 那是每題两条 SQL，给几十张卡片用就是典型的 N+1。
  /// 口径与全仓统计一致：`hidden = 0 AND source IN (sourceFilter)`。
  /// 返回 `question_id → (作答次数, 正确次数)`；没有作答记录的题不出现。
  Future<Map<int, (int total, int correct)>> getQuestionStatsByIds(
      List<int> questionIds) async {
    if (questionIds.isEmpty) return const {};
    final db = await database;
    final out = <int, (int total, int correct)>{};
    // SQLite 绑定变量有上限（历史上默认 999），按 500 分块
    for (var i = 0; i < questionIds.length; i += maxBindingVars) {
      final chunk =
          questionIds.sublist(i, min(i + maxBindingVars, questionIds.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery('''
        SELECT question_id,
               COUNT(*) AS total,
               SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct
        FROM answer_records
        WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
          AND question_id IN ($placeholders)
        GROUP BY question_id
      ''', chunk);
      for (final r in rows) {
        out[r['question_id'] as int] = (
          (r['total'] as int?) ?? 0,
          (r['correct'] as int?) ?? 0,
        );
      }
    }
    return out;
  }

  /// 取错题（带逐题作答统计）——导出与卡片展示共用同一条查询，避免两处口径分叉。
  ///
  /// - [mode]：与 [getFullErrorQuestions] 同义（all / wrong / bookmark）
  /// - [questionIds]：给定则只取这些题（自定义导出），忽略 [mode] 的错题范围
  /// - [window]：按**最近一次作答时间**过滤，`'7d'` / `'30d'`；null 不限
  /// - [recentFirst]：true = 最近做过的在前；false（默认）= 错得最多的在前
  ///
  /// 返回的每行是 `q.*` 加上 `answered_count` / `correct_count` / `wrong_count` /
  /// `last_answered_at`，因此 `Question.fromMap(row)` 照常可用，统计字段另取。
  Future<List<Map<String, dynamic>>> getErrorQuestionsWithStats(
    String mode, {
    Set<int>? bankIds,
    Set<int>? questionIds,
    String? knowledgePoint,
    String? window,
    bool recentFirst = false,
  }) async {
    // 自定义选题：分块查询再合并。一条 SQL 塞上千个 id 会在旧 SQLite 上抛
    // `too many SQL variables`（见 [maxBindingVars]），而分块会打乱全局排序，
    // 所以合并后统一在 Dart 侧重排（候选集就是用户勾选的那些，量不大）。
    // 传空集合 = 用户一道都没选：返回空，而不是悄悄退回「当前筛选的全部」。
    if (questionIds != null) {
      if (questionIds.isEmpty) return const [];
      final ids = questionIds.toList();
      final merged = <Map<String, dynamic>>[];
      // 每条语句的绑定变量 = questionIds + bankIds + knowledgePoint，
      // 所以每块能放的 id 数要把 bankIds 先扣掉
      final budget = maxBindingVars - ((bankIds?.length ?? 0) + 1);
      final chunkSize = budget < 1 ? 1 : budget;
      for (var i = 0; i < ids.length; i += chunkSize) {
        final chunk = ids.sublist(i, min(i + chunkSize, ids.length));
        merged.addAll(await _errorWithStatsQuery(
          mode,
          bankIds: bankIds,
          questionIds: chunk,
          knowledgePoint: knowledgePoint,
          window: window,
          recentFirst: recentFirst,
        ));
      }
      _sortErrorRows(merged, recentFirst);
      return merged;
    }

    return _errorWithStatsQuery(
      mode,
      bankIds: bankIds,
      knowledgePoint: knowledgePoint,
      window: window,
      recentFirst: recentFirst,
    );
  }

  /// 分块合并后的重排（与 SQL 里的 ORDER BY 保持一致）
  void _sortErrorRows(List<Map<String, dynamic>> rows, bool recentFirst) {
    if (recentFirst) {
      // 并列时按 id 倒序兜底：与 SQL 的 `, q.id DESC` 一致。
      // 少了这一条，List.sort（不稳定）在时间戳并列时可能与直接查库的顺序不同，
      // 同一批题「自定义导出」和「当前筛选导出」的顺序就会对不上。
      rows.sort((a, b) {
        final t = ((b['last_answered_at'] as String?) ?? '')
            .compareTo((a['last_answered_at'] as String?) ?? '');
        if (t != 0) return t;
        return ((b['id'] as int?) ?? 0).compareTo((a['id'] as int?) ?? 0);
      });
    } else {
      rows.sort((a, b) {
        final w = ((b['wrong_count'] as int?) ?? 0)
            .compareTo((a['wrong_count'] as int?) ?? 0);
        if (w != 0) return w;
        final c = ((b['answered_count'] as int?) ?? 0)
            .compareTo((a['answered_count'] as int?) ?? 0);
        if (c != 0) return c;
        return ((b['id'] as int?) ?? 0).compareTo((a['id'] as int?) ?? 0);
      });
    }
  }

  /// 内部：单条查询。调用方保证 [questionIds] 已分块，且
  /// `questionIds + bankIds + knowledgePoint` 的绑定变量总数不超过 [maxBindingVars]
  /// （见 [getErrorQuestionsWithStats] 里按 bankIds 扣减的 chunkSize）。
  Future<List<Map<String, dynamic>>> _errorWithStatsQuery(
    String mode, {
    Set<int>? bankIds,
    List<int>? questionIds,
    String? knowledgePoint,
    String? window,
    bool recentFirst = false,
  }) async {
    final db = await database;
    final where = <String>[];
    final args = <Object>[];

    if (questionIds != null && questionIds.isNotEmpty) {
      where.add('q.id IN (${List.filled(questionIds.length, '?').join(',')})');
      args.addAll(questionIds);
    } else {
      where.add('q.id IN (${_errorIdSubquery(mode)})');
    }
    if (bankIds != null && bankIds.isNotEmpty) {
      where.add('q.bank_id IN (${List.filled(bankIds.length, '?').join(',')})');
      args.addAll(bankIds);
    }
    if (knowledgePoint != null && knowledgePoint.isNotEmpty) {
      // 与 getKnowledgePointStats / getFullQuestionsByKnowledgePoint 同一约定：
      // 分组里的「未打标签」代表**空知识点**，不是字面量标签。新导入的题库默认
      // 没有知识点，这一组常常正是最大的一组；照字面量匹配会命中 0 行，
      // 用户点「最薄弱知识点」导出时只会看到「暂无错题」。
      if (knowledgePoint == '未打标签') {
        where.add("(q.knowledge_point IS NULL OR q.knowledge_point = '')");
      } else {
        where.add('q.knowledge_point = ?');
        args.add(knowledgePoint);
      }
    }
    if (window == '7d' || window == '30d') {
      final days = window == '7d' ? 7 : 30;
      where.add("s.last_answered_at IS NOT NULL AND "
          "datetime(s.last_answered_at) >= datetime('now', 'localtime', '-$days days')");
    }

    final orderBy = recentFirst
        ? 's.last_answered_at DESC, q.id DESC'
        : 'wrong_count DESC, answered_count DESC, q.id DESC';

    final rows = await db.rawQuery('''
      SELECT q.*,
             COALESCE(s.total, 0)   AS answered_count,
             COALESCE(s.correct, 0) AS correct_count,
             COALESCE(s.total, 0) - COALESCE(s.correct, 0) AS wrong_count,
             s.last_answered_at
      FROM questions q
      LEFT JOIN (
        SELECT question_id,
               COUNT(*) AS total,
               SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
               MAX(answered_at) AS last_answered_at
        FROM answer_records
        WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
        GROUP BY question_id
      ) s ON s.question_id = q.id
      WHERE ${where.join(' AND ')}
      ORDER BY $orderBy
    ''', args);
    return rows;
  }

  /// 查询最近时间窗口（默认 24 小时）内答错过的题目及统计。
  /// 不受 FSRS 排期影响，用于考前/日内高频错题速刷。
  Future<List<Map<String, dynamic>>> getRecentWrongQuestionsWithStats({
    Duration window = const Duration(hours: 24),
    DateTime? now,
  }) async {
    final db = await database;
    final cutoff = (now ?? DateTime.now()).subtract(window).toIso8601String();
    final rows = await db.rawQuery('''
      SELECT q.*,
             r24.wrong_24h_count,
             r24.last_wrong_at,
             COALESCE(s.total, 0) AS answered_count,
             COALESCE(s.correct, 0) AS correct_count,
             COALESCE(s.total, 0) - COALESCE(s.correct, 0) AS wrong_count,
             s.last_answered_at,
             (
               SELECT ar2.is_correct
               FROM answer_records ar2
               WHERE ar2.question_id = q.id
                 AND ar2.hidden = 0
                 AND ar2.source IN ${DatabaseService.sourceFilter}
               ORDER BY ar2.answered_at DESC, ar2.id DESC
               LIMIT 1
             ) AS latest_is_correct
      FROM questions q
      INNER JOIN (
        SELECT question_id,
               COUNT(*) AS wrong_24h_count,
               MAX(answered_at) AS last_wrong_at
        FROM answer_records
        WHERE hidden = 0
          AND is_correct = 0
          AND source IN ${DatabaseService.sourceFilter}
          AND datetime(answered_at) >= datetime(?)
        GROUP BY question_id
      ) r24 ON r24.question_id = q.id
      LEFT JOIN (
        SELECT question_id,
               COUNT(*) AS total,
               SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
               MAX(answered_at) AS last_answered_at
        FROM answer_records
        WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
        GROUP BY question_id
      ) s ON s.question_id = q.id
      ORDER BY r24.last_wrong_at DESC, q.id DESC
    ''', [cutoff]);
    return rows;
  }

  /// 批量查询哪些题目在错题本（收藏）中，按 [maxBindingVars] 分块防 SQLite 绑定变量超限。
  Future<Set<int>> getBookmarkedQuestionIds(List<int> questionIds) async {
    if (questionIds.isEmpty) return const {};
    final db = await database;
    final out = <int>{};
    for (var i = 0; i < questionIds.length; i += maxBindingVars) {
      final chunk =
          questionIds.sublist(i, min(i + maxBindingVars, questionIds.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT DISTINCT question_id FROM error_book WHERE question_id IN ($placeholders)',
        chunk,
      );
      for (final r in rows) {
        final id = r['question_id'] as int?;
        if (id != null) out.add(id);
      }
    }
    return out;
  }

  /// 循序渐进全景图：单条 SQL 一次取回某题库所有题目的顺序状态
  /// （作答次数、正确次数、最近一次对错、收藏状态、FSRS 是否到期、章节、题型），
  /// 按入库顺序 `q.id ASC` 返回，零 N+1 查询。
  Future<List<Map<String, dynamic>>> getBankQuestionProgress(int bankId) async {
    final db = await database;
    return await db.rawQuery('''
      SELECT
        q.id,
        q.title,
        q.question_type,
        q.chapter,
        q.knowledge_point,
        COALESCE(s.total, 0) AS answered_count,
        COALESCE(s.correct, 0) AS correct_count,
        COALESCE(s.total, 0) - COALESCE(s.correct, 0) AS wrong_count,
        lr.is_correct AS last_is_correct,
        CASE WHEN eb.question_id IS NOT NULL THEN 1 ELSE 0 END AS is_bookmarked,
        CASE
          WHEN fc.next_review_at IS NOT NULL
               AND date(fc.next_review_at) <= date('now', 'localtime')
          THEN 1 ELSE 0
        END AS is_due
      FROM questions q
      LEFT JOIN (
        SELECT
          question_id,
          COUNT(*) AS total,
          SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
          MAX(id) AS last_record_id
        FROM answer_records
        WHERE hidden = 0 AND source IN ${DatabaseService.sourceFilter}
        GROUP BY question_id
      ) s ON s.question_id = q.id
      LEFT JOIN answer_records lr ON lr.id = s.last_record_id
      LEFT JOIN (
        SELECT DISTINCT question_id FROM error_book
      ) eb ON eb.question_id = q.id
      LEFT JOIN fsrs_cards fc ON fc.question_id = q.id
      WHERE q.bank_id = ?
      ORDER BY q.id ASC
    ''', [bankId]);
  }
}
