import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/question_image.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';

/// 1) 真实网卡级诊断：同一台主机起两个发现实例（各绑一个信标端口），
///    验证广播信标能否被真实收发（走真实套接字与真实定时器，非假异步）。
///    若此测试失败，说明平台层广播收发有问题（需换多播或加诊断日志）。
///    2026-10-14 P1-5：信标改为携带一次性对端标识 [SyncBeacon.token]（不再
///    广播 device_id），发现层用该标识去重与忽略自己，故断言比对 token。
///
/// 2) P0-1b：同一事务内的数据库写入必须都在 txn 上完成——事务失败时配图
///    写入一并回滚、不残留。旧写法（mergeQuestionImages 不传 txn 时走全局
///    database + 自己的 batch）会把配图写在事务之外，回滚后残留。
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('真实 UDP：两实例互相发现（广播收发端到端）', (tester) async {
    await tester.runAsync(() async {
      final a = SyncDiscovery();
      final b = SyncDiscovery();
      // 信标身份 = 一次性对端标识（不再是 device_id）
      final tokenA = SyncBeacon.newToken();
      final tokenB = SyncBeacon.newToken();
      final seenByA = <String>{};
      final seenByB = <String>{};
      a.onPeerDiscovered = (p) => seenByA.add(p.deviceId);
      b.onPeerDiscovered = (p) => seenByB.add(p.deviceId);

      try {
        await a.start(
          deviceId: tokenA,
          beacon: () async =>
              SyncBeacon(token: tokenA, deviceName: '诊断A', port: 51630),
          broadcast: true,
        );
        await b.start(
          deviceId: tokenB,
          beacon: () async =>
              SyncBeacon(token: tokenB, deviceName: '诊断B', port: 51631),
          broadcast: true,
        );
      } catch (e) {
        fail('发现服务启动失败（端口绑定问题）: $e');
      }

      // 等 4 个信标周期（周期 3s），真实等待
      await Future<void>.delayed(const Duration(seconds: 13));

      await a.stop();
      await b.stop();

      // 断言的是「A 收到了 B 的信标、B 收到了 A 的信标」这个跨实例事实：
      // 各实例只应看到**对方**的标识，不应看到自己的。
      expect(seenByA.contains(tokenB), isTrue,
          reason: 'A 应通过广播发现 B（真实套接字收发）');
      expect(seenByB.contains(tokenA), isTrue,
          reason: 'B 应通过广播发现 A（真实套接字收发）');
      expect(seenByA.contains(tokenA), isFalse,
          reason: '不能把自己的回环信标当成对端');
      expect(seenByB.contains(tokenB), isFalse,
          reason: '不能把自己的回环信标当成对端');
    });
  });

  group('P0-1b：同一事务内的写入必须都在 txn 上（回滚后配图不残留）', () {
    late String dbPath;

    setUp(() async {
      await DatabaseService.instance.close();
      final dir = Directory.systemTemp;
      dbPath =
          '${dir.path}/flashcard_txn_image_${DateTime.now().microsecondsSinceEpoch}.db';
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

    /// 建一个题库 + 一道题，返回题目 id
    Future<int> seedQuestion(DatabaseService svc, String name) async {
      final bankId = await svc.insertBank(
          QuestionBank(name: name, createdAt: '2026-10-01T00:00:00'));
      final db = await svc.database;
      return db.insert('questions', {
        'uid': '$name-q1',
        'bank_id': bankId,
        'title': '$name题',
        'options': '[]',
        'correct_answer': 'A',
        'question_type': 'single_choice',
        'source': 'real',
        'created_at': '2026-10-01T00:00:00',
      });
    }

    Future<int> countImages(int questionId) async {
      final db = await DatabaseService.instance.database;
      final rows = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM question_images WHERE question_id = ?',
          [questionId]);
      return (rows.first['c'] as int?) ?? 0;
    }

    test('事务内配图写入随回滚一起消失（旧写法会残留）', () async {
      final svc = DatabaseService.instance;
      final questionId = await seedQuestion(svc, '回滚库');
      final image = QuestionImage(
        position: 0,
        mime: 'image/jpeg',
        width: 1,
        height: 1,
        anchor: null,
        content: Uint8List.fromList([1, 2, 3, 4, 5]),
      );

      Object? caught;
      try {
        await (await svc.database).transaction((txn) async {
          // 与同步合并快照时完全相同的调用口径：把当前事务传下去
          await svc.mergeQuestionImages(questionId, [image], txn: txn);
          // 事务内可见 → 确实写在同一个事务上（旧写法此时看不到自己的批次）
          final inside = await txn.rawQuery(
              'SELECT COUNT(*) AS c FROM question_images WHERE question_id = ?',
              [questionId]);
          expect(inside.first['c'], 1,
              reason: '同一事务内应能立刻读到刚合并的配图');
          throw StateError('模拟合并中途失败');
        });
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<StateError>(), reason: '异常必须冒出来，事务被回滚');

      expect(await countImages(questionId), 0,
          reason: '配图写入必须在事务内：回滚后不应残留');
    });

    test('不传 txn 的旧调用方式仍可用（向后兼容）', () async {
      final svc = DatabaseService.instance;
      final questionId = await seedQuestion(svc, '兼容库');
      await svc.mergeQuestionImages(questionId, [
        QuestionImage(
          position: 0,
          mime: 'image/jpeg',
          width: 1,
          height: 1,
          anchor: null,
          content: Uint8List.fromList([9, 9, 9]),
        ),
      ]);
      expect(await countImages(questionId), 1);
    });
  });
}
