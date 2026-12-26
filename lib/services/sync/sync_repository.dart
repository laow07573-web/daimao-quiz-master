import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../database_service.dart';
import '../debug_log_service.dart';
import '../device_service.dart';
import '../../models/question_image.dart';
import '../../utils/image_safety.dart';
import 'sync_models.dart';

/// 局域网同步：快照导出与合并入库
///
/// 合并规则：
/// - 题库/题目/会话/作答记录：按全局 `uid` upsert（新则插、已有按时间取新）
/// - 批注：按 `(题目, 设备)` 隔离，他端批注存其 `device_id` 下，绝不覆盖本机批注
/// - 错题：按 `(题目, 来源设备)` 共存，两端同一题错题互不覆盖
/// - 本地外键（bank_id/question_id/session_id）导入时按 uid 映射为本地自增 id；
///   孤儿引用（对应实体未同步到）跳过，不产生悬空记录
class SyncRepository {
  static const int protocolVersion = 1;

  final DatabaseService _db = DatabaseService.instance;

  /// 导出本机同步快照。
  ///
  /// [banksOnly] = true 时**只导出题库与题目（含配图）**，不带刷题会话、
  /// 作答记录、错题本与批注——这是 2026-10-08 用户要的「只同步题库」模式，
  /// 设计目标是用户之间互相分享题库，不该把自己的学习记录一并交出去。
  ///
  /// [banksOnly] = false 时是整库快照（局域网数据量小，全量合并；
  /// 模拟数据与未完成会话不参与同步）。
  Future<Map<String, dynamic>> exportSnapshot({bool banksOnly = false}) async {
    final db = await _db.database;
    final deviceId = await DeviceService.instance.deviceId;
    final deviceName = await DeviceService.instance.deviceName;

    final banks = await db.rawQuery('''
      SELECT uid, name, file_source, question_count, subject, created_at,
             COALESCE(updated_at, created_at) AS updated_at
      FROM question_banks
    ''');

    final questions = await db.rawQuery('''
      SELECT q.uid AS uid, qb.uid AS bank_uid, q.title, q.options,
             q.correct_answer, q.analysis, q.question_type, q.source,
             q.knowledge_point, q.chapter, q.material, q.group_key,
             q.group_order, q.occlusion_json, q.created_at,
             COALESCE(q.updated_at, q.created_at) AS updated_at
      FROM questions q
      JOIN question_banks qb ON qb.id = q.bank_id
    ''');

    // v12 配图随题同步（图片是题目的一部分）：BLOB 转 base64 走 JSON
    final images = (await db.rawQuery('''
      SELECT q.uid AS question_uid, qi.position, qi.mime, qi.width, qi.height,
             qi.anchor, qi.content
      FROM question_images qi
      JOIN questions q ON q.id = qi.question_id
      ORDER BY q.uid, qi.position
    ''')).map((r) {
      final m = Map<String, dynamic>.from(r);
      final content = m['content'];
      m['content'] = content is List<int> ? base64Encode(content) : '';
      return m;
    }).toList();

    // 仅题库：到这里就结束，记录类数据一律不出门
    if (banksOnly) {
      return {
        'protocol': protocolVersion,
        'device_id': deviceId,
        'device_name': deviceName,
        'scope': 'banks',
        'banks': banks,
        'questions': questions,
        'question_images': images,
        'sessions': const [],
        'answer_records': const [],
        'error_book': const [],
        'annotations': const [],
      };
    }

    // 本地题库 id → uid（会话的 bank_ids 文本导出时按 uid 对应）
    final bankRows = await db.rawQuery('SELECT id, uid FROM question_banks');
    final bankUidById = <int, String>{
      for (final r in bankRows)
        if (r['uid'] != null) r['id'] as int: r['uid'] as String,
    };

    // 只同步已完成（有 end_time）的真实会话；模拟数据不跨设备
    final sessionRows = await db.rawQuery('''
      SELECT uid, bank_ids, mode, total_questions, correct_count, wrong_count,
             start_time, end_time, duration_seconds, source
      FROM quiz_sessions
      WHERE source = 'real' AND end_time IS NOT NULL AND end_time != ''
    ''');
    final sessions = sessionRows.map((r) {
      final m = Map<String, dynamic>.from(r);
      m['bank_ids'] =
          _mapBankIdsToUids(m['bank_ids'] as String? ?? '', bankUidById);
      return m;
    }).toList();

    final records = await db.rawQuery('''
      SELECT ar.uid AS uid, q.uid AS question_uid, qs.uid AS session_uid,
             ar.user_answer, ar.is_correct, ar.ai_analysis, ar.answered_at,
             ar.hidden, ar.source, ar.origin_device
      FROM answer_records ar
      JOIN questions q ON q.id = ar.question_id
      LEFT JOIN quiz_sessions qs ON qs.id = ar.session_id
      WHERE ar.source = 'real'
    ''');

    final errors = await db.rawQuery('''
      SELECT eb.uid AS uid, q.uid AS question_uid, eb.origin_device, eb.added_at
      FROM error_book eb
      JOIN questions q ON q.id = eb.question_id
    ''');

    final annotations = await db.rawQuery('''
      SELECT qa.device_id, q.uid AS question_uid, qa.data, qa.updated_at
      FROM question_annotations qa
      JOIN questions q ON q.id = qa.question_id
    ''');

    return {
      'protocol': protocolVersion,
      'device_id': deviceId,
      'device_name': deviceName,
      'banks': banks,
      'questions': questions,
      'question_images': images,
      'sessions': sessions,
      'answer_records': records,
      'error_book': errors,
      'annotations': annotations,
    };
  }

  /// bank_ids 文本中的本地数字 id 替换为题库 uid；非数字标记
  /// （'simulation'/'all' 等）原样保留
  String _mapBankIdsToUids(String bankIds, Map<int, String> bankUidById) {
    if (bankIds.isEmpty) return bankIds;
    return bankIds.split(',').map((token) {
      final id = int.tryParse(token);
      if (id == null) return token;
      return bankUidById[id] ?? token;
    }).join(',');
  }

  /// 反向：bank_ids 文本中的题库 uid 还原为本地数字 id
  String _mapUidsToBankIds(String bankIds, Map<String, int> bankLocalByUid) {
    if (bankIds.isEmpty) return bankIds;
    return bankIds.split(',').map((token) {
      final id = bankLocalByUid[token];
      return id != null ? '$id' : token;
    }).join(',');
  }

  /// 本机某题库的**题目内容指纹**集合（用于同名题库比对）。
  ///
  /// 指纹只取「题目本身的内容」——题干、选项、答案、题型、知识点，
  /// 外加配图的槽位与内容摘要；不含 uid、时间戳这类每端都会不同的字段，
  /// 否则同名题库永远判为「不一样」。
  Future<Set<String>> _questionFingerprints(
      DatabaseExecutor txn, int bankId) async {
    final rows = await txn.rawQuery('''
      SELECT q.uid AS uid, q.title, q.options, q.correct_answer, q.analysis,
             q.question_type, q.knowledge_point, q.chapter, q.material,
             q.occlusion_json
      FROM questions q WHERE q.bank_id = ?
    ''', [bankId]);
    final imagesByQuestion = <String, List<String>>{};
    final imgRows = await txn.rawQuery('''
      SELECT q.uid AS q_uid, qi.position, qi.mime, qi.anchor, qi.content
      FROM question_images qi
      JOIN questions q ON q.id = qi.question_id
      WHERE q.bank_id = ?
    ''', [bankId]);
    for (final r in imgRows) {
      final qUid = r['q_uid'] as String? ?? '';
      imagesByQuestion.putIfAbsent(qUid, () => []).add(
          _imageSignature(r['position'], r['mime'], r['anchor'], r['content']));
    }
    return {
      for (final r in rows)
        _questionSignature(r, imagesByQuestion[r['uid'] as String? ?? '']),
    };
  }

  /// 对端快照里某题库的题目内容指纹集合
  Set<String> _fingerprintsOf(
    List<Map<String, dynamic>> questions,
    Map<String, List<Map<String, dynamic>>> imagesByQuestion,
  ) {
    return {
      for (final q in questions)
        _questionSignature(
          q,
          (imagesByQuestion[q['uid']] ?? const [])
              .map((i) => _imageSignature(
                  i['position'], i['mime'], i['anchor'], i['content']))
              .toList(),
        ),
    };
  }

  static String _questionSignature(
      Map<String, dynamic> q, List<String>? imageSigs) {
    final parts = [
      (q['title'] ?? '').toString(),
      (q['options'] ?? '').toString(),
      (q['correct_answer'] ?? '').toString(),
      (q['question_type'] ?? '').toString(),
      (q['knowledge_point'] ?? '').toString(),
      (q['chapter'] ?? '').toString(),
      (q['material'] ?? '').toString(),
      (q['occlusion_json'] ?? '').toString(),
    ];
    final imgs = [...?imageSigs]..sort();
    return sha1
        .convert(
            utf8.encode('${parts.join('\u0001')}\u0002${imgs.join('\u0001')}'))
        .toString();
  }

  static String _imageSignature(
      Object? position, Object? mime, Object? anchor, Object? content) {
    // 本机是 BLOB，对端快照是 base64 —— 统一成字节再取摘要
    List<int> bytes;
    if (content is List<int>) {
      bytes = content;
    } else if (content is String) {
      bytes = _tryBase64(content);
    } else {
      bytes = const [];
    }
    final digest = sha1.convert(bytes).toString();
    return '${position ?? ''}|${mime ?? ''}|${anchor ?? ''}|$digest';
  }

  static List<int> _tryBase64(String s) {
    try {
      return base64Decode(s);
    } catch (_) {
      return utf8.encode(s);
    }
  }

  /// 落地一条同名题库冲突（用户在首页做的决定）。
  ///
  /// [overwrite] = true → 用对端题库整行替换本机同名题库（题目/配图全换）；
  /// false → 「增添」：只把**对端多出来**的题目并进本机该题库
  /// （按内容指纹去重，本机已有的题不动）。
  /// 返回受影响的题目数。
  Future<int> resolveBankConflict(SyncBankConflict conflict,
      {required bool overwrite}) async {
    final outcome =
        await resolveBankConflictDetailed(conflict, overwrite: overwrite);
    return outcome.affectedQuestions;
  }

  /// 同 [resolveBankConflict]，但额外给出**本机学习记录的处置结果**。
  ///
  /// 覆盖（overwrite）曾直接 `DELETE FROM questions WHERE bank_id = ?`，
  /// 而 answer_records / error_book / fsrs_cards（以及批注、追问）都声明了
  /// `question_id ... ON DELETE CASCADE` 且 `PRAGMA foreign_keys = ON` 生效
  /// —— 用户在冲突弹窗里点一次「覆盖」，本机该题库的答题史、错题本、
  /// FSRS 复习卡就被级联清空（P0-2）。
  ///
  /// 现在的口径是**按题目内容指纹重挂**：
  /// 1. 删除前读出本机该题库的「题目 id → 内容指纹」与挂在题目上的学习记录；
  /// 2. 删除并写入对端整套题后，按指纹把记录挂回指纹相同的新题；
  /// 3. 本机有记录但**对端没有同指纹题**的行（对端已删掉或改写了这道题）
  ///    无法重挂，只能随旧题一并删除——其数量通过
  ///    [SyncBankConflictOutcome.droppedRecords]（按表分开）返回给上层，
  ///    由 UI 明确告诉用户「有几条记录因对端已删除这道题而无法保留」，
  ///    绝不静默丢弃。
  Future<SyncBankConflictOutcome> resolveBankConflictDetailed(
      SyncBankConflict conflict,
      {required bool overwrite}) async {
    final db = await _db.database;
    final now = DateTime.now().toIso8601String();
    var affected = 0;

    // 覆盖前收集的学习记录（只记指纹，行原样暂存到事务内重挂）
    var suppressed = const <String, List<Map<String, dynamic>>>{};
    var suppressedFingerprints = const <String, List<String>>{};
    final dropped = <String, int>{};
    var merged = const <String, int>{};
    var uidHitsOtherBank = const <String>{};

    await db.transaction((txn) async {
      final localBankId = conflict.localBankId;

      // 本机当前「指纹 → 题目 id」，覆盖前先算好（删除后就算不出来了）
      final beforeByFingerprint =
          await _fingerprintIndex(txn, localBankId);
      final savedNotes = <({
        int oldQid,
        String? note,
        String? meta,
        String? fp,
      })>[];

      if (overwrite) {
        // 保存本库题目关联的本地笔记与元数据（避免覆盖删题时丢失旧笔记或使新笔记脱钩）
        final fpByOldQid = <int, String>{};
        for (final e in beforeByFingerprint.entries) {
          for (final qid in e.value) {
            fpByOldQid[qid] = e.key;
          }
        }
        if (fpByOldQid.isNotEmpty) {
          final keys = <String>[
            for (final qid in fpByOldQid.keys) ...[
              'q_note_$qid',
              'q_note_meta_$qid',
            ],
          ];
          final noteMap = <String, String>{};
          for (var start = 0; start < keys.length; start += 400) {
            final end = (start + 400 < keys.length) ? start + 400 : keys.length;
            final slice = keys.sublist(start, end);
            final ph = List.filled(slice.length, '?').join(',');
            final rows = await txn.query(
              'settings',
              columns: ['key', 'value'],
              where: 'key IN ($ph)',
              whereArgs: slice,
            );
            for (final r in rows) {
              final k = r['key'] as String?;
              final v = r['value'] as String?;
              if (k != null && v != null) noteMap[k] = v;
            }
          }
          for (final qid in fpByOldQid.keys) {
            final note = noteMap['q_note_$qid'];
            final meta = noteMap['q_note_meta_$qid'];
            if ((note != null && note.trim().isNotEmpty) || meta != null) {
              savedNotes.add((
                oldQid: qid,
                note: note,
                meta: meta,
                fp: fpByOldQid[qid],
              ));
            }
          }
        }

        final collected = await _collectBankLearningRecords(
            txn, localBankId, beforeByFingerprint);
        suppressed = collected.$1;
        suppressedFingerprints = collected.$2;
        await _deleteBankQuestions(txn, localBankId);
        // 本库题目已删；此时还「占着」对端 uid 的题只可能落在别的题库里
        // （uid 全库唯一）。出现这种情形说明覆盖的影响会越出本库，必须显式
        // 上报、不能静默：正常流程下这里恒为空集合。
        uidHitsOtherBank = await _collectUidCrossBankCollisions(
            txn, conflict.peerQuestions, localBankId);
        // 题库行本身更新为对端的名称/来源等
        await txn.update(
          'question_banks',
          {
            'name': conflict.peerBank['name'] ?? conflict.name,
            'file_source': conflict.peerBank['file_source'],
            'question_count': conflict.peerBank['question_count'] ?? 0,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [localBankId],
        );
      }

      // 现有指纹（覆盖模式下此时为空集）
      final existing = await _questionFingerprints(txn, localBankId);
      final imagesByQuestion = <String, List<Map<String, dynamic>>>{};
      for (final img in conflict.peerImages) {
        final qUid = img['question_uid'] as String?;
        if (qUid == null || qUid.isEmpty) continue;
        imagesByQuestion.putIfAbsent(qUid, () => []).add(img);
      }

      for (final q in conflict.peerQuestions) {
        final fp = _questionSignature(
          q,
          (imagesByQuestion[q['uid']] ?? const [])
              .map((i) => _imageSignature(
                  i['position'], i['mime'], i['anchor'], i['content']))
              .toList(),
        );
        if (!overwrite && existing.contains(fp)) continue; // 增添：本机已有则跳过
        final qid = await _db.upsertQuestionByUid(txn, {
          'uid': q['uid'],
          'bank_id': localBankId,
          'title': q['title'] ?? '',
          'options': q['options'] ?? '[]',
          'correct_answer': q['correct_answer'] ?? '',
          'analysis': q['analysis'],
          'question_type': q['question_type'] ?? 'single_choice',
          'source': q['source'],
          'knowledge_point': q['knowledge_point'],
          if (q.containsKey('chapter')) 'chapter': q['chapter'],
          if (q.containsKey('material')) 'material': q['material'],
          if (q.containsKey('group_key')) 'group_key': q['group_key'],
          if (q.containsKey('group_order')) 'group_order': q['group_order'],
          if (q.containsKey('occlusion_json'))
            'occlusion_json': q['occlusion_json'],
          'created_at': q['created_at'] ?? now,
          'updated_at': q['updated_at'],
        });
        affected++;
        // 配图随题：复用与 importSnapshot 相同的严格 base64 + 体积上限 + ImageSafety 校验，
        // 首写槽位生效，不覆盖本机已有槽位
        for (final img in imagesByQuestion[q['uid']] ?? const []) {
          final data = img['content'];
          if (data is! String ||
              data.isEmpty ||
              data.length > (ImageSafety.maxRawImageBytes * 4 ~/ 3) + 16) {
            continue;
          }
          Uint8List bytes;
          try {
            bytes = base64Decode(data);
          } catch (_) {
            continue;
          }
          final info = ImageSafety.inspect(bytes);
          if (info == null) continue;
          // 事务内直接写：这里用 INSERT OR IGNORE 保持「首写槽位生效」，
          // 不调用 mergeQuestionImages（后者是按题覆盖/追加语义，与此处不同）
          await txn.insert(
            'question_images',
            {
              'question_id': qid,
              'position': (img['position'] as num?)?.toInt() ?? 0,
              'mime': info.mime,
              'width': info.width,
              'height': info.height,
              'anchor': img['anchor'],
              'content': bytes,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      if (overwrite) {
        // 覆盖后新题的「指纹 → 题目 id」，用同一口径重挂学习记录
        final afterByFingerprint = await _fingerprintIndex(txn, localBankId);
        final mat = _questionIdRemap(beforeByFingerprint, afterByFingerprint);
        // 对端有同指纹题的指纹集合（这些题的记录能重挂）
        final matched = <String>{
          for (final fp in beforeByFingerprint.keys)
            if ((beforeByFingerprint[fp] ?? const <int>[]).any(mat.containsKey))
              fp,
        };
        final reattached = await _reattachLearningRecords(txn, suppressed, mat);
        final attached = reattached.$1;
        merged = reattached.$2;
        // 迁移命中指纹的本地笔记到新 question_id；重复指纹合并而不静默覆盖；
        // 对端已删除且无指纹命中的旧题，清理孤儿 q_note_* / q_note_meta_* 键。
        final writtenNoteByNewQid = <int, String>{};
        final writtenMetaByNewQid = <int, String>{};
        for (final sn in savedNotes) {
          final newQid = mat[sn.oldQid];
          if (newQid == null) {
            if (sn.note != null) {
              await txn.delete(
                'settings',
                where: 'key = ?',
                whereArgs: ['q_note_${sn.oldQid}'],
              );
            }
            if (sn.meta != null) {
              await txn.delete(
                'settings',
                where: 'key = ?',
                whereArgs: ['q_note_meta_${sn.oldQid}'],
              );
            }
            continue;
          }
          if (sn.note != null) {
            final prev = writtenNoteByNewQid[newQid];
            final mergedNote = (prev != null &&
                    prev.trim().isNotEmpty &&
                    sn.note!.trim().isNotEmpty &&
                    prev.trim() != sn.note!.trim())
                ? '$prev\n\n---\n\n${sn.note!}'
                : (prev != null && sn.note!.trim().isEmpty ? prev : sn.note!);
            writtenNoteByNewQid[newQid] = mergedNote;
            await txn.insert(
              'settings',
              {'key': 'q_note_$newQid', 'value': mergedNote},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            if (newQid != sn.oldQid) {
              await txn.delete(
                'settings',
                where: 'key = ?',
                whereArgs: ['q_note_${sn.oldQid}'],
              );
            }
          }
          if (sn.meta != null) {
            final prevMeta = writtenMetaByNewQid[newQid];
            var mergedMeta = sn.meta!;
            if (prevMeta != null) {
              try {
                final pm = jsonDecode(prevMeta);
                final cm = jsonDecode(sn.meta!);
                if (pm is Map && cm is Map) {
                  final pStars = (pm['stars'] as num?)?.toInt() ?? 0;
                  final cStars = (cm['stars'] as num?)?.toInt() ?? 0;
                  mergedMeta = cStars >= pStars ? sn.meta! : prevMeta;
                } else {
                  mergedMeta = prevMeta;
                }
              } catch (_) {
                mergedMeta = prevMeta;
              }
            }
            writtenMetaByNewQid[newQid] = mergedMeta;
            await txn.insert(
              'settings',
              {'key': 'q_note_meta_$newQid', 'value': mergedMeta},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            if (newQid != sn.oldQid) {
              await txn.delete(
                'settings',
                where: 'key = ?',
                whereArgs: ['q_note_meta_${sn.oldQid}'],
              );
            }
          }
        }
        // 有记录、但对端没有同指纹题 → 无法重挂，数量如实上报
        for (final table in kLearningRecordTables) {
          final fps = suppressedFingerprints[table];
          if (fps == null || fps.isEmpty) continue;
          final n = fps.where((fp) => !matched.contains(fp)).length;
          if (n > 0) dropped[table] = n;
        }
        DebugLogService.instance.log('SYNC',
            '覆盖「${conflict.name}」：重挂学习记录 $attached 条'
            '${dropped.isEmpty ? '' : '，另有 $dropped 条因对端无同指纹题无法保留'}'
            '${merged.isEmpty ? '' : '，$merged 条因同内容重复题被合并'}'
            '${kClearedOnOverwriteTables.isEmpty ? '' : '，${kClearedOnOverwriteTables.join('/')} 随覆盖清空'}');
      }

      // 题目数变了，题库行的计数跟着更新
      final countRows = await txn.rawQuery(
          'SELECT COUNT(*) AS c FROM questions WHERE bank_id = ?',
          [localBankId]);
      final count = (countRows.first['c'] as int?) ?? 0;
      await txn.update('question_banks', {'question_count': count},
          where: 'id = ?', whereArgs: [localBankId]);
    });

    final crossBankNote = uidHitsOtherBank.isEmpty
        ? ''
        : '；注意：对端有 ${uidHitsOtherBank.length} 个 uid 命中了本机其他题库'
            '（${uidHitsOtherBank.take(3).join('、')}'
            '${uidHitsOtherBank.length > 3 ? '…' : ''}），按 uid 合并可能移动其归属题库，'
            '本次覆盖的影响越出了本库';
    DebugLogService.instance.log('SYNC',
        '同名题库「${conflict.name}」已${overwrite ? '覆盖' : '增添'}，影响 $affected 题'
        '$crossBankNote');
    return SyncBankConflictOutcome(
      affectedQuestions: affected,
      droppedRecords: dropped,
      mergedRecords: overwrite ? merged : const <String, int>{},
      // AI 解析缓存随覆盖清空（刻意不重挂），且只在覆盖分支发生
      clearedTables: overwrite ? kClearedOnOverwriteTables : const <String>[],
      uidHitsOtherBank: overwrite ? uidHitsOtherBank : const <String>{},
    );
  }

  /// 覆盖时对端 uid 已存在于**其他题库**的情形（正常流程恒为空）。
  ///
  /// 为什么值得单独查一遍：题目按 uid 全库唯一 upsert，落库时只按 uid 找行，
  /// **不看 bank_id**；而删除与重挂都发生在本题库范围内。若某个对端 uid 恰好
  /// 是别的题库里的题，那这道「对端题」会留在别人的库里（外键上不属于本库，
  /// 覆盖也不该动它），本库实际题数就会少于对端快照声明的数目 —— 这是一个
  /// 越库的边界，必须在日志与 outcome 里显式暴露，而不是让计数悄悄对不上。
  Future<Set<String>> _collectUidCrossBankCollisions(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> peerQuestions,
    int localBankId,
  ) async {
    final hits = <String>{};
    for (final q in peerQuestions) {
      final uid = q['uid'] as String?;
      if (uid == null || uid.isEmpty) continue;
      final rows = await txn.query('questions',
          columns: ['bank_id'],
          where: 'uid = ? AND bank_id != ?',
          whereArgs: [uid, localBankId],
          limit: 1);
      if (rows.isNotEmpty) hits.add(uid);
    }
    return hits;
  }

  /// 本机某题库的「题目内容指纹 → 题目 id 列表」。
  ///
  /// 与 [_questionFingerprints] 同一套口径；覆盖前后各算一次，
  /// 指纹相同即同一道题，学习记录据此重挂。
  Future<Map<String, List<int>>> _fingerprintIndex(
      DatabaseExecutor txn, int bankId) async {
    final rows = await txn.rawQuery('''
      SELECT q.id AS id, q.uid AS uid, q.title, q.options, q.correct_answer,
             q.analysis, q.question_type, q.knowledge_point,
             q.chapter, q.material, q.occlusion_json
      FROM questions q WHERE q.bank_id = ?
    ''', [bankId]);
    final imagesByQuestion = <String, List<String>>{};
    final imgRows = await txn.rawQuery('''
      SELECT q.uid AS q_uid, qi.position, qi.mime, qi.anchor, qi.content
      FROM question_images qi
      JOIN questions q ON q.id = qi.question_id
      WHERE q.bank_id = ?
    ''', [bankId]);
    for (final r in imgRows) {
      final qUid = r['q_uid'] as String? ?? '';
      imagesByQuestion.putIfAbsent(qUid, () => []).add(
          _imageSignature(r['position'], r['mime'], r['anchor'], r['content']));
    }
    final index = <String, List<int>>{};
    for (final r in rows) {
      final fp = _questionSignature(
          r, imagesByQuestion[r['uid'] as String? ?? '']);
      index.putIfAbsent(fp, () => []).add(r['id'] as int);
    }
    return index;
  }

  /// 指纹相同的旧题 → 新题 id 映射（无同指纹新题的旧题不在映射里）
  Map<int, int> _questionIdRemap(Map<String, List<int>> before,
      Map<String, List<int>> after) {
    final remap = <int, int>{};
    for (final entry in before.entries) {
      final newIds = after[entry.key];
      if (newIds == null || newIds.isEmpty) continue;
      for (var i = 0; i < entry.value.length; i++) {
        remap[entry.value[i]] = i < newIds.length ? newIds[i] : newIds.last;
      }
    }
    return remap;
  }

  /// 覆盖前把本机该题库的全部依赖行读出来：表名 → 行。
  ///
  /// 这些表都以 `question_id` 外键挂 `questions` 且 `ON DELETE CASCADE`，
  /// 不先取出来就会随旧题一起消失。每行带上它所在题目的内容指纹，
  /// 覆盖后据此挂回同指纹的新题（见 [_reattachLearningRecords]）。
  Future<(Map<String, List<Map<String, dynamic>>>,
          Map<String, List<String>>)> _collectBankLearningRecords(
      DatabaseExecutor txn, int bankId,
      Map<String, List<int>> byFingerprint) async {
    final collected = <String, List<Map<String, dynamic>>>{};
    final collectedFingerprints = <String, List<String>>{};
    if (byFingerprint.isEmpty) return (collected, collectedFingerprints);
    // 题目 id → 指纹（同一道题只属于一个指纹）
    final fingerprintByQuestionId = <int, String>{};
    for (final entry in byFingerprint.entries) {
      for (final id in entry.value) {
        fingerprintByQuestionId[id] = entry.key;
      }
    }
    for (final table in kLearningRecordTables) {
      final rows = await txn.rawQuery('''
        SELECT t.* FROM $table t
        JOIN questions q ON q.id = t.question_id
        WHERE q.bank_id = ?
      ''', [bankId]);
      final kept = <Map<String, dynamic>>[];
      final fingerprints = <String>[];
      for (final r in rows) {
        final qid = r['question_id'] as int?;
        final fp = qid == null ? null : fingerprintByQuestionId[qid];
        if (fp == null) continue;
        final m = Map<String, dynamic>.from(r);
        // 指纹只作暂存键，写回时不落库
        m[kRecordFingerprintKey] = fp;
        kept.add(m);
        fingerprints.add(fp);
      }
      if (kept.isNotEmpty) {
        collected[table] = kept;
        collectedFingerprints[table] = fingerprints;
      }
    }
    return (collected, collectedFingerprints);
  }

  /// 按 [remap] 把暂存的学习记录挂回覆盖后的新题。
  ///
  /// 只改 `question_id`，其余字段（会话关联、答案、判定、时间、
  /// 难度/稳定度/复习次数、来源设备）原样搬回。
  ///
  /// 返回 (成功写入行数, 被覆盖行数按表统计)：**被覆盖**指同一张表里后写的
  /// 那行命中了先写行的唯一键，`INSERT OR REPLACE` 把先写行删掉了 —— 也就是
  /// 本机原本分开的两道题（同内容重复题）合并到同一道新题时，其中一份
  /// 学习记录没能留下来。这部分损失必须如实上报，不能算成「全部保留」。
  Future<(int, Map<String, int>)> _reattachLearningRecords(
    DatabaseExecutor txn,
    Map<String, List<Map<String, dynamic>>> suppressed,
    Map<int, int> remap,
  ) async {
    var attached = 0;
    final merged = <String, int>{};
    // 覆盖分支不会把对端该题库的记录写进来（冲突题库的记录随快照被跳过），
    // 所以这里的唯一键冲突只可能发生在**本机自己**的多行之间 —— 即
    // 「同内容重复题」场景；不再声称「以本机状态为准」这种做不到的语义。
    for (final table in kLearningRecordTables) {
      final rows = suppressed[table];
      if (rows == null || rows.isEmpty) continue;
      final conflictKey = kReattachConflictKeys[table];
      final checkedColumns = <String>{};
      for (final row in rows) {
        final oldId = row['question_id'] as int?;
        final newId = oldId == null ? null : remap[oldId];
        if (oldId == null || newId == null) continue;
        final copy = Map<String, dynamic>.from(row)
          ..remove(kRecordFingerprintKey)
          ..['question_id'] = newId;
        if (conflictKey != null &&
            await _rowExists(txn, table, copy, conflictKey,
                checked: checkedColumns)) {
          merged[table] = (merged[table] ?? 0) + 1;
        }
        await txn.insert(table, copy,
            conflictAlgorithm: ConflictAlgorithm.replace);
        attached++;
      }
    }
    return (attached, merged);
  }

  /// 这行将要落库时，是否已经有同唯一键的行存在（会被 REPLACE 覆盖掉）。
  ///
  /// [checked] 用于「每表每次重挂只核对一次键列」：表结构不可能在事务中途变化，
  /// 所以第一次查询时把 [keyColumns] 与真实列集核一遍（debug 下断言），
  /// 避免 [kReattachConflictKeys] 写错列名时**静默退化成不计数**
  /// （t35 评审发现 question_annotations 就是这样漏掉的）。
  Future<bool> _rowExists(
    DatabaseExecutor txn,
    String table,
    Map<String, dynamic> row,
    List<String> keyColumns, {
    Set<String>? checked,
  }) async {
    if (checked != null && checked.add(table)) {
      assert(await _assertKeyColumnsExist(txn, table, keyColumns));
    }
    final columns = <String>[];
    final args = <Object?>[];
    for (final col in keyColumns) {
      if (row[col] == null) return false; // 键上有 NULL，SQLite 唯一约束不生效
      columns.add('$col = ?');
      args.add(row[col]);
    }
    final existing = await txn.query(
      table,
      columns: ['rowid'],
      where: columns.join(' AND '),
      whereArgs: args,
      limit: 1,
    );
    return existing.isNotEmpty;
  }

  /// [kReattachConflictKeys] 里的列必须真的存在于表上（写错就计数不到任何东西）
  Future<bool> _assertKeyColumnsExist(
      DatabaseExecutor txn, String table, List<String> keyColumns) async {
    final actual = (await txn.rawQuery('PRAGMA table_info($table)'))
        .map((r) => r['name'] as String)
        .toSet();
    return keyColumns.every(actual.contains);
  }

  /// 清掉本机该题库的题目与其依赖行（配图 / 学习记录 / 批注 / 追问）。
  ///
  /// 依赖行本来会被外键级联删掉；这里显式删除只是让「覆盖＝先清后写」
  /// 的语义写在明处，删完再按指纹重挂 (见 [_reattachLearningRecords])。
  ///
  /// **影响范围说明（维护约定）**：这里按 `bank_id` 限定，删的是本机该题库
  /// 名下的题目行；而重挂阶段用的是题目 id（`question_id`），**没有**再核对
  /// uid 归属。当前数据模型下一道题只属于一个题库，所以两者等价；若将来出现
  /// 「同一 uid 的题落在别的题库」（例如覆盖时 uid 命中了另一库的同名题），
  /// 覆盖的影响就会越出本库 —— 遇到那种情形应当显式上报或跳过，而不是静默
  /// 覆盖。见 [resolveBankConflictDetailed] 里对 uid 命中他库的检查。
  Future<void> _deleteBankQuestions(DatabaseExecutor txn, int bankId) async {
    for (final table in kLearningRecordTables) {
      await txn.rawDelete(
          'DELETE FROM $table WHERE question_id IN '
          '(SELECT id FROM questions WHERE bank_id = ?)',
          [bankId]);
    }
    await txn.delete('question_images',
        where: 'question_id IN (SELECT id FROM questions WHERE bank_id = ?)',
        whereArgs: [bankId]);
    await txn.delete('questions', where: 'bank_id = ?', whereArgs: [bankId]);
  }

  /// 合并对端快照入库（单事务）。返回处理的实体数；
  /// 快照来自本机（device_id 相同）时直接跳过。
  ///
  /// [conflictSink] 非空时，遇到**同名但内容不同**的题库会把冲突收集进去
  /// （2026-10-09 用户要求：一样就不更新，不一样就提示覆盖或增添）。
  /// 冲突题库及其题目在本批中**不合并**，等用户决策后走
  /// [resolveBankConflict] 落地。
  Future<int> importSnapshot(
    Map<String, dynamic> snapshot, {
    List<SyncBankConflict>? conflictSink,
    bool banksOnly = false,
  }) async {
    final deviceId = await DeviceService.instance.deviceId;
    if (snapshot['device_id'] == deviceId) return 0; // 不合并自己的快照
    final db = await _db.database;
    final now = DateTime.now().toIso8601String();
    var merged = 0;

    // 对端题库按 uid 归档，便于同名比对时取到它名下的题目与配图
    final peerQuestionsByBank = <String, List<Map<String, dynamic>>>{};
    for (final raw in (snapshot['questions'] as List? ?? const [])) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final bankUid = m['bank_uid'] as String?;
      if (bankUid == null || bankUid.isEmpty) continue;
      peerQuestionsByBank.putIfAbsent(bankUid, () => []).add(m);
    }
    final peerImagesByQuestion = <String, List<Map<String, dynamic>>>{};
    for (final raw in (snapshot['question_images'] as List? ?? const [])) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final qUid = m['question_uid'] as String?;
      if (qUid == null || qUid.isEmpty) continue;
      peerImagesByQuestion.putIfAbsent(qUid, () => []).add(m);
    }

    await db.transaction((txn) async {
      // 1. 题库
      final bankLocalByUid = <String, int>{};
      // 同名冲突 / 内容一致的题库：本批跳过它们的题库行与题目
      final deferredBankUids = <String>{};
      for (final raw in (snapshot['banks'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final uid = m['uid'] as String?;
        if (uid == null || uid.isEmpty) continue;
        final name = (m['name'] ?? '').toString();

        // 同名检测：uid 不同但题库名相同 → 先比内容
        final sameName = await txn.query(
          'question_banks',
          columns: ['id', 'uid'],
          where: 'name = ?',
          whereArgs: [name],
          limit: 1,
        );
        if (sameName.isNotEmpty && sameName.first['uid'] != uid) {
          final localBankId = sameName.first['id'] as int;
          final peerQuestions = peerQuestionsByBank[uid] ?? const [];
          final localFp = await _questionFingerprints(txn, localBankId);
          final peerFp = _fingerprintsOf(
            peerQuestions,
            peerImagesByQuestion,
          );
          if (localFp.length == peerFp.length && localFp.containsAll(peerFp)) {
            // ① 内容完全一致 → 不更新（用户要求：若一样则不更新）
            deferredBankUids.add(uid);
            DebugLogService.instance.log('SYNC', '同名题库「$name」内容一致，跳过');
            continue;
          }
          // ② 内容不同 → 挂起冲突，等用户在首页选择覆盖或增添
          deferredBankUids.add(uid);
          final addition = peerFp.difference(localFp).length;
          conflictSink?.add(SyncBankConflict(
            name: name,
            peerBankUid: uid,
            peerBank: m,
            peerQuestions:
                peerQuestions.map((e) => Map<String, dynamic>.from(e)).toList(),
            peerImages: [
              for (final q in peerQuestions)
                ...(peerImagesByQuestion[q['uid']] ?? const []),
            ],
            localBankId: localBankId,
            localCount: localFp.length,
            peerCount: peerFp.length,
            additionCount: addition,
            peerDeviceName: (snapshot['device_name'] ?? '').toString(),
          ));
          DebugLogService.instance.log('SYNC',
              '同名题库「$name」内容不同（本机 ${localFp.length} / 对端 ${peerFp.length}），已挂起待决策');
          continue;
        }

        bankLocalByUid[uid] = await _db.upsertBankByUid(txn, {
          'uid': uid,
          'name': name,
          'file_source': m['file_source'],
          'question_count': m['question_count'] ?? 0,
          if (m.containsKey('subject')) 'subject': m['subject'],
          'created_at': m['created_at'] ?? now,
          'updated_at': m['updated_at'],
        });
        merged++;
      }

      // 2. 题目（bank_uid 映射为本地 bank_id；未知题库的题跳过）
      final questionLocalByUid = <String, int>{};
      for (final raw in (snapshot['questions'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final uid = m['uid'] as String?;
        if (uid == null || uid.isEmpty) continue;
        final bankUid = m['bank_uid'] as String?;
        // 同名冲突/内容一致题库的题目本批不落库
        if (bankUid != null && deferredBankUids.contains(bankUid)) continue;
        final id = await _db.upsertQuestionByUid(txn, {
          'uid': uid,
          'bank_id': bankUid != null ? bankLocalByUid[bankUid] : null,
          'title': m['title'] ?? '',
          'options': m['options'] ?? '[]',
          'correct_answer': m['correct_answer'] ?? '',
          'analysis': m['analysis'],
          'question_type': m['question_type'] ?? 'single_choice',
          'source': m['source'],
          'knowledge_point': m['knowledge_point'],
          if (m.containsKey('chapter')) 'chapter': m['chapter'],
          if (m.containsKey('material')) 'material': m['material'],
          if (m.containsKey('group_key')) 'group_key': m['group_key'],
          if (m.containsKey('group_order')) 'group_order': m['group_order'],
          if (m.containsKey('occlusion_json'))
            'occlusion_json': m['occlusion_json'],
          'created_at': m['created_at'] ?? now,
          'updated_at': m['updated_at'],
        });
        if (id > 0) questionLocalByUid[uid] = id;
        merged++;
      }

      // 兜底：对端引用了更早同步过的实体（本批未重发）时按库内 uid 查
      Future<int?> questionIdByUid(String? uid) async {
        if (uid == null || uid.isEmpty) return null;
        final cached = questionLocalByUid[uid];
        if (cached != null) return cached;
        final row = await _db.questionRowByUid(txn, uid);
        if (row == null) return null;
        questionLocalByUid[uid] = row['id'] as int;
        return questionLocalByUid[uid];
      }

      // 2b. 题目配图（图片是题目的一部分，随题合并）。
      //     首写槽位生效、不覆盖本机已有——本地题目文本的占位符与本地
      //     图片槽位是对齐的，覆盖会错位；删除型差异不跨设备传播
      for (final raw in (snapshot['question_images'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final questionId = await questionIdByUid(m['question_uid'] as String?);
        if (questionId == null) continue;
        final data = m['content'];
        if (data is! String ||
            data.isEmpty ||
            data.length > (ImageSafety.maxRawImageBytes * 4 ~/ 3) + 16) {
          continue;
        }
        Uint8List bytes;
        try {
          bytes = base64Decode(data);
        } catch (_) {
          continue;
        }
        final info = ImageSafety.inspect(bytes);
        if (info == null) continue;
        // P0-1b：必须把当前事务传进去。mergeQuestionImages 不传 txn 时
        // 会走全局 database + 自己的 batch —— 那会排在本次事务之后
        // （sqflite 自阻塞/死锁），并且配图写在事务之外、回滚不彻底。
        await _db.mergeQuestionImages(questionId, [
          QuestionImage(
            position: (m['position'] as num?)?.toInt() ?? 0,
            mime: info.mime,
            width: info.width,
            height: info.height,
            anchor: m['anchor'] as String?,
            content: bytes,
          ),
        ], txn: txn);
        merged++;
      }

      if (!banksOnly) {
        // 3. 会话（bank_ids 的 uid 还原为本地 id）
        final sessionLocalByUid = <String, int>{};
        for (final raw in (snapshot['sessions'] as List? ?? const [])) {
          if (raw is! Map) continue;
          final m = Map<String, dynamic>.from(raw);
          final uid = m['uid'] as String?;
          if (uid == null || uid.isEmpty) continue;
          sessionLocalByUid[uid] = await _db.upsertSessionByUid(txn, {
            'uid': uid,
            'bank_ids': _mapUidsToBankIds(
                m['bank_ids'] as String? ?? '', bankLocalByUid),
            'mode': m['mode'] ?? 'single',
            'total_questions': m['total_questions'] ?? 0,
            'correct_count': m['correct_count'] ?? 0,
            'wrong_count': m['wrong_count'] ?? 0,
            'start_time': m['start_time'] ?? now,
            'end_time': m['end_time'],
            'duration_seconds': m['duration_seconds'] ?? 0,
            'source': m['source'] ?? 'real',
          });
          merged++;
        }

        // 4. 作答记录（题目/会话 uid 映射；孤儿记录跳过）
        for (final raw in (snapshot['answer_records'] as List? ?? const [])) {
          if (raw is! Map) continue;
          final m = Map<String, dynamic>.from(raw);
          final uid = m['uid'] as String?;
          if (uid == null || uid.isEmpty) continue;
          final questionId =
              await questionIdByUid(m['question_uid'] as String?);
          if (questionId == null) continue;
          final sessionUid = m['session_uid'] as String?;
          int? sessionId =
              sessionUid != null ? sessionLocalByUid[sessionUid] : null;
          if (sessionId == null &&
              sessionUid != null &&
              sessionUid.isNotEmpty) {
            final row = await _db.sessionRowByUid(txn, sessionUid);
            sessionId = row?['id'] as int?;
          }
          await _db.upsertAnswerRecordByUid(txn, {
            'uid': uid,
            'question_id': questionId,
            'session_id': sessionId,
            'user_answer': m['user_answer'],
            'is_correct': m['is_correct'] ?? 0,
            'ai_analysis': m['ai_analysis'],
            'answered_at': m['answered_at'] ?? now,
            'hidden': m['hidden'] ?? 0,
            'source': m['source'] ?? 'real',
            'origin_device': m['origin_device'] ?? snapshot['device_id'],
          });
          merged++;
        }

        // 5. 错题（按 题+来源设备 共存，两端各自保留）
        for (final raw in (snapshot['error_book'] as List? ?? const [])) {
          if (raw is! Map) continue;
          final m = Map<String, dynamic>.from(raw);
          final questionId =
              await questionIdByUid(m['question_uid'] as String?);
          if (questionId == null) continue;
          await _db.upsertErrorBookEntry(txn, {
            'question_id': questionId,
            'uid': m['uid'],
            'origin_device':
                (m['origin_device'] as String?)?.isNotEmpty == true
                    ? m['origin_device']
                    : snapshot['device_id'],
            'added_at': m['added_at'] ?? now,
          });
          merged++;
        }

        // 6. 批注（按 题+设备 隔离：他端批注存其 device_id 下，
        //    绝不允许对端伪造本机 device_id 覆盖本机批注）
        for (final raw in (snapshot['annotations'] as List? ?? const [])) {
          if (raw is! Map) continue;
          final m = Map<String, dynamic>.from(raw);
          final questionId =
              await questionIdByUid(m['question_uid'] as String?);
          if (questionId == null) continue;
          final owner = m['device_id'] as String?;
          if (owner == null || owner.isEmpty || owner == deviceId) continue;
          await _db.upsertAnnotationByDevice(txn, {
            'question_id': questionId,
            'device_id': owner,
            'data': m['data'] ?? '',
            'updated_at': m['updated_at'] ?? now,
          });
          merged++;
        }
      }
      // 重算受影响题库的真实题数，防止对端 question_count 偏差或增量合并后计数失真
      for (final localBankId in bankLocalByUid.values.toSet()) {
        final cntRows = await txn.rawQuery(
            'SELECT COUNT(*) AS c FROM questions WHERE bank_id = ?',
            [localBankId]);
        final cnt = (cntRows.first['c'] as int?) ?? 0;
        await txn.update('question_banks', {'question_count': cnt},
            where: 'id = ?', whereArgs: [localBankId]);
      }
    });
    return merged;
  }
}

/// 覆盖同名题库时要「先存后挂」的表：都以 `question_id` 外键挂 `questions`
/// 且声明了 `ON DELETE CASCADE`。
///
/// 前三张是用户的学习资产（答题史 / 错题本 / FSRS 复习卡，P0-2 的主对象）；
/// 后三张同样会被级联清掉，一并保住：
/// - `question_annotations`：按设备隔离的手写批注；
/// - `follow_up_messages`：聊天气泡式追问历史；
/// - `session_questions`：断点续刷的会话题目顺序（表内有 `question_uid`，
///   重挂后仍能按 uid 找回对应会话位置）。
///
/// **刻意不在表内的**：`ai_cache`（AI 解析缓存）—— 它与题干强相关、无法按
/// 内容指纹安全复用，覆盖后会清空、按需重新生成；这条事实由
/// [kClearedOnOverwriteTables] 流到 outcome 与 UI，避免被读成「全部保留」。
const List<String> kLearningRecordTables = [
  'answer_records',
  'error_book',
  'fsrs_cards',
  'question_annotations',
  'follow_up_messages',
  'session_questions',
];

/// 暂存学习记录行时挂的指纹键（只活在内存里，写回前会摘掉）
const String kRecordFingerprintKey = '__sync_fingerprint';

/// 重挂时**按唯一键判重**的表（值 = 该表的唯一键列）。
///
/// 只列 `kLearningRecordTables` 里带唯一约束的表；表不在其中表示它没有
/// 唯一键（如 `follow_up_messages` 自增 id），不会发生「后写覆盖先写」。
///
/// - `answer_records`：`uid` 唯一（见 `idx_answer_records_uid`）
/// - `error_book`：`(question_id, origin_device)` 唯一
/// - `fsrs_cards`：`question_id` 即主键
/// - `question_annotations`：`(question_id, device_id)` 即复合主键
///   —— 同内容重复题合并时，同一设备的批注必然撞键、后写覆盖先写（t35 评审
///   探针发现此处原先漏统计，属于 F1「同键覆盖必须计数」的一部分）
/// - `session_questions`：`(session_id, position)` 即主键
const Map<String, List<String>> kReattachConflictKeys = {
  'answer_records': ['uid'],
  'error_book': ['question_id', 'origin_device'],
  'fsrs_cards': ['question_id'],
  'question_annotations': ['question_id', 'device_id'],
  'session_questions': ['session_id', 'position'],
};

/// 覆盖同名题库时**会随覆盖清空、但本轮不做重挂**的表。
///
/// `ai_cache` 按 `question_id` 唯一存 AI 解析缓存；它随旧题级联删除，
/// 而解析结果与题干强相关、无法按内容指纹安全复用（重挂会做出错误解析），
/// 因此**刻意不重挂**：覆盖后该题库的 AI 解析缓存会清空、按需重新生成。
/// 这条事实必须在 UI 与文档里显式说明 —— 不能让 droppedRecords 为空
/// 被读成「本机状态全部保留」。
const List<String> kClearedOnOverwriteTables = ['ai_cache'];

/// [SyncRepository.resolveBankConflictDetailed] 的结果。
///
/// 覆盖同名题库后本机学习记录的去向，交给冲突处理 UI 如实告知用户：
/// 重挂了多少、有几条实在留不住、有几条被同键覆盖。
class SyncBankConflictOutcome {
  const SyncBankConflictOutcome({
    required this.affectedQuestions,
    this.droppedRecords = const <String, int>{},
    this.mergedRecords = const <String, int>{},
    this.clearedTables = const <String>[],
    this.uidHitsOtherBank = const <String>{},
  });

  /// 本次落地的题目数（覆盖＝对端题数；增添＝补进来的题数）
  final int affectedQuestions;

  /// 无法重挂、只能随旧题删除的记录数：表名 → 条数。
  ///
  /// 只在「本机这道题上有记录、但对端整套题里没有同指纹题」时非空
  /// （对端删掉了这道题或改写了题干）。
  final Map<String, int> droppedRecords;

  /// 重挂时被同唯一键覆盖掉的本机行数：表名 → 条数。
  ///
  /// 场景：本机有两道**同内容重复题**（指纹相同），覆盖后它们都指向同一道
  /// 新题，于是两份学习记录落在同一个唯一键上，后写的那份把先写的顶掉。
  /// 这也是一种真实损失，不能算进「成功重挂」。
  final Map<String, int> mergedRecords;

  /// 覆盖后会被清空、且本轮不做重挂的表（见 [kClearedOnOverwriteTables]）。
  /// 典型是 `ai_cache`：AI 解析缓存会随覆盖清空，按需重新生成。
  final List<String> clearedTables;

  /// 对端题目 uid 已存在于**本机其他题库**的 uid 集合（正常流程为空）。
  ///
  /// 非空表示这次覆盖的影响越出了本库：那些「对端题」落在别的题库里，
  /// 本库题目数会少于对端快照声明的数目 —— 必须显式上报而不是静默。
  final Set<String> uidHitsOtherBank;

  /// 无法保留的记录总数（0 表示本机学习记录全部跟上了新题）
  int get droppedRecordCount =>
      droppedRecords.values.fold(0, (sum, n) => sum + n);

  /// 被同键覆盖掉的行数合计
  int get mergedRecordCount =>
      mergedRecords.values.fold(0, (sum, n) => sum + n);

  /// 是否全部本机学习记录都按指纹重挂成功。
  ///
  /// 注意口径：被同键覆盖的行（[mergedRecords]）也算损失，所以这里必须
  /// 两者都为 0 才为 true —— 否则 droppedRecords 为空会被读成「全都保住了」。
  bool get learningRecordsPreserved =>
      droppedRecordCount == 0 && mergedRecordCount == 0;

  static const Map<String, String> _tableLabels = {
    'answer_records': '答题记录',
    'error_book': '错题本',
    'fsrs_cards': '复习卡',
    'question_annotations': '批注',
    'follow_up_messages': '追问',
    'session_questions': '断点续刷进度',
    'ai_cache': 'AI 解析缓存',
  };

  /// 给 UI 用的一句中文说明（没有任何损失时返回空串）
  String get droppedRecordMessage {
    final parts = <String>[
      for (final table in kLearningRecordTables)
        if ((droppedRecords[table] ?? 0) > 0)
          '${droppedRecords[table]} 条${_tableLabels[table] ?? table}',
    ];
    if (parts.isEmpty) return '';
    return '${parts.join('、')}因对端题库里没有这道题而无法保留';
  }

  /// 被同内容重复题合并掉的那部分记录说明（没有时返回空串）
  String get mergedRecordMessage {
    final parts = <String>[
      for (final table in kLearningRecordTables)
        if ((mergedRecords[table] ?? 0) > 0)
          '${mergedRecords[table]} 条${_tableLabels[table] ?? table}',
    ];
    if (parts.isEmpty) return '';
    return '${parts.join('、')}因本机存在同内容重复题被合并';
  }

  /// 会被清空、本轮不重挂的表的说明（没有时返回空串）
  String get clearedTableMessage {
    if (clearedTables.isEmpty) return '';
    final labels = [
      for (final table in clearedTables) _tableLabels[table] ?? table,
    ];
    return '${labels.join('、')}会随覆盖清空（按需重新生成）';
  }

  /// 越库说明（正常流程返回空串）。
  ///
  /// 措辞刻意中性且准确（t35 评审 F6）：题目按 uid **全库**唯一 upsert，落库时
  /// 只按 uid 找行、不看 bank_id；所以当对端某个 uid 恰好是本机**别的题库**里的
  /// 题时，这次覆盖会把那道题的 `bank_id` 改成当前库 —— 也就是**移动了它的归属
  /// 题库**，而不是「没落进来」。原文案「这些题未落入本库」是错的（把移动说成了
  /// 丢失），会让人以为是数据丢失；如实说法是「影响越出了本库」。
  String get crossBankHitMessage {
    if (uidHitsOtherBank.isEmpty) return '';
    return '有 ${uidHitsOtherBank.length} 个对端题 uid 命中了本机其他题库'
        '（按 uid 合并，可能移动该题的归属题库），本次覆盖的影响越出了本库';
  }

  /// 覆盖后本机状态**记录级损失**的完整说明：无法保留 / 被同键合并 / 越库命中。
  ///
  /// 引擎与冲突处理 UI 读的就是这一句（[SyncEngine.resolveConflict] →
  /// `statusMessage` → banner 的 SnackBar）。没有任何记录级损失时返回空串，
  /// 此时保持安静、不给用户多余提示。
  ///
  /// **刻意不含 [clearedTableMessage]**：`ai_cache` 是每次覆盖都会清空的表，
  /// 若并进这句，用户每次覆盖都会看到同样的提示，反而把「真的丢了记录」这类
  /// 需要留意的信息淹掉。它仍然必须在 outcome 里可取（[clearedTables] /
  /// [clearedTableMessage]）并有代码注释与文档说明 —— 只是不进这句逐次提示。
  /// 见 KClearedOnOverwriteTables 与 `docs/同步认证重做提案.md` §8。
  String get lossSummary {
    final clauses = <String>[
      droppedRecordMessage,
      mergedRecordMessage,
      crossBankHitMessage,
    ].where((s) => s.isNotEmpty).toList();
    return clauses.join('；');
  }

  @override
  String toString() => 'SyncBankConflictOutcome(affected: $affectedQuestions, '
      'dropped: $droppedRecords, merged: $mergedRecords, '
      'cleared: $clearedTables)';
}
