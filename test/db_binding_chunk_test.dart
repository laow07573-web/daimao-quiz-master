import 'dart:io';
import 'dart:typed_data';

import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/question_image.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// P1-6 回归：`IN (...)` 批量查询/预取必须按 [DatabaseService.maxBindingVars]（500）分块。
///
/// 为什么这条测试值得存在：
///   SQLite < 3.32（Android ≤ 11 出厂自带版本）单语句绑定变量上限是 **999**；
///   本机 FFI 是 3.42，上限 32766（已实测：32767 个占位符即抛
///   `too many SQL variables`）。于是分三档：
///     - **>500 档（600）** 与 **>999 档（1200）**：分块后结果必须与「一条 IN」
///       等价——跨块的题都要取到、题内 position 升序、重复 id 不重复追加图；
///       两档在旧机（上限 999）上正是「不分块就炸」的量级。
///     - **>32766 档（40100）**：在开发机上也超过引擎硬上限，未分块时必然抛异常，
///       是用来咬住「真的分块了、没有偷偷退化成一条语句」的真回归档。
void main() {
  late Directory tmp;
  const now = '2026-10-01T00:00:00.000';
  final db = DatabaseService.instance;

  setUp(() async {
    await db.close();
    tmp = Directory.systemTemp.createTempSync('mj_dbchunk_');
    DatabaseService.overrideDbPath = '${tmp.path}/flashcard.db';
  });

  tearDown(() async {
    await db.close();
    DatabaseService.overrideDbPath = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  QuestionImage img(int pos, List<int> bytes) => QuestionImage(
        position: pos,
        width: 20,
        height: 10,
        content: Uint8List.fromList(bytes),
      );

  Question q(int bankId, String title, List<QuestionImage> images) => Question(
        bankId: bankId,
        title: title,
        correctAnswer: 'A',
        createdAt: now,
        images: images,
      );

  /// 造 [count] 道题；[imageSlots] 指定「第 i 题带几张图」，返回落库后的 id（同序）
  Future<List<int>> seedQuestions(
      int count, Map<int, int> imageSlots) async {
    final bankId =
        await db.insertBank(QuestionBank(name: 'T', createdAt: now));
    final qs = <Question>[
      for (var i = 0; i < count; i++)
        q(bankId, 'q$i{{img:0}}', [
          for (var s = 0; s < (imageSlots[i] ?? 0); s++)
            img(s, [i % 251, s]),
        ]),
    ];
    return db.insertQuestions(qs);
  }

  group('getImagesForQuestions 分块', () {
    test('>500 档（600 个 id，乱序 + 重复）：跨块合并，题内按 position 升序', () async {
      // 499 是第 1 块（0..499）的最后一项、500 是第 2 块的第一项：
      // 故意让带图的题横跨块边界
      final ids = await seedQuestions(600, {499: 2, 500: 1});
      final shuffled = <int>[...ids.reversed, ids[499], ids.first];

      final map = await db.getImagesForQuestions(shuffled);

      expect(map.length, 2);
      // 与原先「单条 IN + ORDER BY question_id」一致：key 升序
      expect(map.keys.toList(), equals(map.keys.toList()..sort()));
      expect(map[ids[499]]!.map((i) => i.position), [0, 1]);
      expect(map[ids[500]]!.single.position, 0);
      // 重复 id（分块后被去重）不能让同一张图追加两次
      expect(map[ids[499]]!.map((i) => i.content), [
        [499 % 251, 0],
        [499 % 251, 1],
      ]);
    });

    test('>999 档（1200 个 id）：三块合并后每题都不丢图', () async {
      final ids = await seedQuestions(1200, {499: 1, 500: 2, 999: 1, 1199: 2});

      final map = await db.getImagesForQuestions(ids);

      expect(map.length, 4);
      expect(map[ids[499]]!.single.position, 0);
      expect(map[ids[500]]!.map((i) => i.position), [0, 1]);
      expect(map[ids[999]]!.single.position, 0);
      expect(map[ids[1199]]!.map((i) => i.position), [0, 1]);
    });

    test('>32766 档（40100 个 id）：不抛 too many SQL variables', () async {
      // 40000 个合成 id（本机引擎上限 32766：不分块这一条语句直接编译失败）
      // + 2 道真实存在的题，用来确认分块没有把结果丢掉
      final ids = await seedQuestions(2, {0: 1});
      final synthetic = <int>[for (var i = 1; i <= 40100; i++) i];

      final map = await db.getImagesForQuestions(synthetic);

      expect(map[ids[0]]!.single.position, 0);
      expect(map.containsKey(ids[1]), isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('insertSessionQuestions 分块预取 uid', () {
    /// 建 [count] 道真题 + 一个会话，把带 id 的题交给 insertSessionQuestions。
    /// 返回 (sessionId, 落库 id 列表)
    Future<(int, List<int>)> seedSession(int count) async {
      final bankId =
          await db.insertBank(QuestionBank(name: 'T', createdAt: now));
      final qs = [
        for (var i = 0; i < count; i++) q(bankId, 'q$i', const []),
      ];
      final ids = await db.insertQuestions(qs);
      final sid = await db.insertSession(QuizSession(
        bankIds: '$bankId',
        mode: 'single',
        totalQuestions: count,
        startTime: now,
      ));
      final withIds = <Question>[
        for (var i = 0; i < count; i++)
          Question(
            id: ids[i],
            bankId: bankId,
            title: 'q$i',
            correctAnswer: 'A',
            createdAt: now,
          ),
      ];
      await db.insertSessionQuestions(sid, withIds);
      return (sid, ids);
    }

    /// 断言：会话题目全量落库，且 question_uid 预取一条不漏（跨块合并正确）
    Future<void> expectAllLinked(int sid, int count) async {
      final raw = await db.database;
      final rows = await raw.rawQuery(
          'SELECT question_id, question_uid FROM session_questions WHERE session_id = ?',
          [sid]);
      expect(rows, hasLength(count));
      expect(rows.where((r) => r['question_uid'] == null), isEmpty);
      final joined = await raw.rawQuery(
          'SELECT COUNT(*) AS c FROM session_questions sq '
          'JOIN questions q ON q.id = sq.question_id AND q.uid = sq.question_uid '
          'WHERE sq.session_id = ?',
          [sid]);
      expect(joined.first['c'], count, reason: '每题都要在预取块里拿到自己的 uid');
    }

    test('>500 档（600 题）', () async {
      final (sid, _) = await seedSession(600);
      await expectAllLinked(sid, 600);
    });

    test('>999 档（1200 题）', () async {
      final (sid, _) = await seedSession(1200);
      await expectAllLinked(sid, 1200);
    });

    test('>32766 档（33000 题）：不抛 too many SQL variables', () async {
      final (sid, _) = await seedSession(33000);
      await expectAllLinked(sid, 33000);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
