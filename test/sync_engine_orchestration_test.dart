import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/device_service.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/sync/sync_pair_payload.dart';
import 'package:flashcard_app/services/sync/sync_repository.dart';
import 'package:flashcard_app/services/sync/sync_server.dart';

/// P1-8 + t15：**真实 `SyncEngine`** 的编排回归网（无 skip）。
///
/// 现有 `lan_sync_test.dart` 覆盖的是 SyncServer / SyncCode / SyncRepository，
/// settings 页测试用的是 `implements SyncEngine` 的假引擎；真正处理编排的
/// `SyncEngine`（配对门禁、临时码、自动同步开关、推送+合并的交换流程）此前
/// 没有任何测试。本文件分两半：
///
/// 1. `SyncEngine.instance`（真实单例）：
///    - 传输层用**进程内 fake 对端**（`HttpServer` 绑 127.0.0.1 随机端口）：
///      不发往局域网/外网，不依赖真实设备，响应由测试逐条编排；
///    - 落库走真实 `DatabaseService`（sqflite_common_ffi + 临时库文件），
///      这样「推送本地快照 → 合并对端快照 → 回调刷新」是端到端真跑。
/// 2. `SyncEngine.forTest(...)`（t15 注入点，见文件后半段那组）：假发现层 +
///    假服务端 + 假仓库 + 假 HTTP 客户端 + 假时钟 + 假平台判据，于是
///    「start 接线 / 发现驱动自动同步 / 120s 冷却 / 组播锁 / 64MB 上限」
///    这些原本碰不到的分支都能真跑（t9 时它们要么是 skip、要么干脆没写）。
///
/// 仍需注意：`start()` 走真实实现时（第 1 组）会真绑 UDP 并扫描全网段，
/// 单测一律不调用；第 1 组只驱动 `syncWith` / `manualSync` / 配对状态机。
class _CapturedRequest {
  _CapturedRequest(this.method, this.path, this.headers, this.body);

  final String method;
  final String path;
  final Map<String, String> headers;
  final String body;
}

/// 进程内 fake 对端：只监听回环地址，响应内容/状态码/时序由测试控制。
class _FakePeerServer {
  _FakePeerServer._(this._server);

  final HttpServer _server;
  final List<_CapturedRequest> captured = [];
  final Completer<void> firstRequest = Completer<void>();

  /// 响应状态码（默认 200）。
  int status = 200;

  /// 200 时返回的快照（JSON 编码后写出）。
  Map<String, dynamic>? snapshot;

  /// 非空时原样写出该文本（用来造「响应不是合法 JSON」）。
  String? rawBody;

  /// 回应前的闸门：用来把一次交换挂在半途，测「进行中不再开第二条」。
  Future<void> Function()? beforeRespond;

  /// 该假对端持有的识别码列表（用于响应 /sync/challenge 与签发响应体 HMAC）。
  List<String> serverCodes = ['K9MQ2V7X4TR58PZN', 'ABCDEFGH23456789'];

  /// 模拟未配对/伪造对端：返回错误挑战证明或省略响应签名。
  bool spoofChallenge = false;
  bool omitResponseSignature = false;

  int get port => _server.port;

  static Future<_FakePeerServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final peer = _FakePeerServer._(server);
    server.listen(peer._handle, onError: (_) {});
    return peer;
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path == '/sync/challenge' && request.method == 'GET') {
      final clientNonce = request.uri.queryParameters['nonce'] ?? '';
      final serverNonce = 'fake-server-nonce';
      final proofs = spoofChallenge
          ? <String>['0' * 64]
          : <String>[
              for (final c in serverCodes)
                SyncCode.signChallenge(
                  code: c,
                  clientNonce: clientNonce,
                  serverNonce: serverNonce,
                ),
            ];
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'server_nonce': serverNonce, 'proofs': proofs}));
      await request.response.close();
      return;
    }

    final body = await utf8.decoder.bind(request).join();
    final headers = <String, String>{};
    request.headers.forEach((name, values) => headers[name] = values.join(','));
    captured.add(
        _CapturedRequest(request.method, request.uri.path, headers, body));
    if (!firstRequest.isCompleted) firstRequest.complete();
    final gate = beforeRespond;
    if (gate != null) await gate();
    try {
      request.response.statusCode = status;
      List<int> respBytes = const [];
      if (rawBody != null) {
        respBytes = utf8.encode(rawBody!);
      } else if (snapshot != null) {
        request.response.headers.contentType = ContentType.json;
        respBytes = utf8.encode(jsonEncode(snapshot));
      }
      if (status == 200 && !omitResponseSignature) {
        final reqCode = headers[SyncServer.codeHeader] ?? '';
        final reqNonce = headers[SyncServer.nonceHeader] ?? '';
        if (reqCode.isNotEmpty && reqNonce.isNotEmpty) {
          request.response.headers.set(
            SyncServer.responseSignatureHeader,
            SyncCode.signResponse(
              code: reqCode,
              requestNonce: reqNonce,
              body: respBytes,
            ),
          );
        }
      }
      if (respBytes.isNotEmpty) {
        request.response.add(respBytes);
      }
      await request.response.close();
    } catch (_) {
      // 客户端已经放弃（停止/拆连），忽略
    }
  }

  Future<void> stop() => _server.close(force: true);
}

DiscoveredPeer _peerOf(
  _FakePeerServer peer, {
  String deviceId = 'peer-tablet-1',
  String name = '对端平板',
}) =>
    DiscoveredPeer(
      deviceId: deviceId,
      deviceName: name,
      ip: '127.0.0.1',
      port: peer.port,
      lastSeen: DateTime.now(),
    );

/// 对端回传的快照：1 个题库 + 1 道题（device_id 必须与本机不同，否则被跳过）。
Map<String, dynamic> _peerSnapshot({
  required String bankUid,
  required String title,
}) =>
    {
      'protocol': 1,
      'device_id': 'peer-tablet-1',
      'device_name': '对端平板',
      'scope': 'full',
      'banks': [
        {
          'uid': bankUid,
          'name': '对端题库',
          'file_source': 'peer.docx',
          'question_count': 1,
          'created_at': '2026-10-01T00:00:00.000',
          'updated_at': '2026-10-01T00:00:00.000',
        }
      ],
      'questions': [
        {
          'uid': '$bankUid-q0',
          'bank_uid': bankUid,
          'title': title,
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

void main() {
  // 需要 flutter_test 的 binding 来装 MethodChannel 替身（组播锁那一组）。
  // 但 binding 会装一层 HttpOverrides，把所有 HTTP 短路成 400——本文件前半段
  // 的交换用例要走真实回环 socket，所以立即把 override 去掉（= 回到默认实现）。
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  /// 走一遍 normalize 仍是自己的 16 位设备码形式（不含 I/L/O，避免宽容映射）。
  const peerCode = 'K9MQ2V7X4TR58PZN';

  late String dbPath;
  late _FakePeerServer peer;
  late SyncEngine engine;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await DatabaseService.instance.close();
    dbPath = '${Directory.systemTemp.path}/flashcard_sync_engine_'
        '${DateTime.now().microsecondsSinceEpoch}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();

    engine = SyncEngine.instance;
    // SyncEngine 是单例且没有 reset API：逐项把公开状态还原到初始值，
    // 避免用例之间互相带状态（这也是缺注入点的一个副作用，见交付说明）。
    engine.onSyncApplied = null;
    engine.applyPeerCode('');
    engine.clearTempCode();
    engine.applyBanksOnly(false);
    await engine.applyAutoSync(false);
    for (final conflict in engine.pendingConflicts.toList()) {
      engine.dismissConflict(conflict);
    }

    peer = await _FakePeerServer.start();
  });

  tearDown(() async {
    await peer.stop();
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  /// 给单例挂一个「通知计数」监听器，用例结束自动摘掉；
  /// 返回读取当前计数的函数（闭包，不是快照值）。
  int Function() attachCounter() {
    var count = 0;
    void onNotify() => count++;
    engine.addListener(onNotify);
    addTearDown(() => engine.removeListener(onNotify));
    return () => count;
  }

  /// 等一小会儿，用来断言「这段时间内没有任何请求发出」。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 80));

  group('配对状态流转（真实 SyncEngine）', () {
    test('未配对是硬门禁：拒绝同步、给出提示、一个请求都不发', () async {
      expect(engine.paired, isFalse);
      expect(engine.peerCode, isEmpty);
      expect(engine.syncing, isFalse);

      final ok = await engine.syncWith(_peerOf(peer));
      expect(ok, isFalse, reason: '未输入对端识别码时绝不允许同步');
      expect(engine.statusMessage, contains('识别码'));
      await settle();
      expect(peer.captured, isEmpty, reason: '门禁必须在建连/发请求之前生效');
    });

    test('applyPeerCode：归一化输入、置为已配对、仅在变化时通知', () {
      var notifications = 0;
      void onNotify() => notifications++;
      engine.addListener(onNotify);
      addTearDown(() => engine.removeListener(onNotify));

      engine.applyPeerCode('k9mq-2v7x-4tr5-8pzn');
      expect(engine.peerCode, peerCode, reason: '去连字符 + 大写');
      expect(engine.paired, isTrue);
      expect(notifications, 1);

      engine.applyPeerCode('o0i-1l');
      expect(engine.peerCode, '00111', reason: 'Crockford 宽容映射 O→0、I/L→1');
      expect(notifications, 2);

      engine.applyPeerCode('  o0i 1l ');
      expect(notifications, 2, reason: '归一化后相同的值不重复通知');

      engine.applyPeerCode('');
      expect(engine.peerCode, isEmpty);
      expect(engine.paired, isFalse, reason: '空串 = 解除配对');
      expect(notifications, 3);
      expect(engine.statusMessage, isNotEmpty, reason: '解绑要给用户可见的反馈');
    });

    test('pairFromScan：无地址载荷只保存识别码，等发现机制接手', () async {
      final ok = await engine.pairFromScan(
          const SyncPairPayload(code: 'abcd-efgh-2345-6789', deviceName: '平板'));
      expect(ok, isTrue);
      expect(engine.peerCode, 'ABCDEFGH23456789');
      expect(engine.paired, isTrue);
      expect(engine.statusMessage, isNotEmpty);
      await settle();
      expect(peer.captured, isEmpty, reason: '二维码没带地址时不该盲发请求');
    });
  });

  group('临时码生命周期', () {
    test('生成：数字码、位数与协议常量一致、首位非 0、有效期 = TTL', () {
      final before = DateTime.now();
      expect(engine.tempCodeAlive, isFalse, reason: '初始没有临时码');

      engine.generateTempCode();
      final code = engine.tempCode;
      expect(code, isNotEmpty);
      expect(code.length, SyncCode.tempCodeLength,
          reason: '位数由 SyncCode 常量决定，改协议时测试跟着走');
      expect(RegExp(r'^[0-9]+$').hasMatch(code), isTrue, reason: '临时码是纯数字');
      expect(code[0], isNot('0'), reason: '首位不为 0，便于口头报读');
      expect(engine.tempExpiry, isNotNull);
      expect(engine.tempCodeAlive, isTrue);

      final ttl = engine.tempExpiry!.difference(before);
      expect(
          ttl,
          greaterThanOrEqualTo(
              SyncCode.tempCodeTtl - const Duration(seconds: 5)));
      expect(
          ttl,
          lessThanOrEqualTo(
              SyncCode.tempCodeTtl + const Duration(seconds: 5)));
    });

    test('重新生成覆盖上一个码：任何时刻只有一个有效临时码', () {
      engine.generateTempCode();
      final first = engine.tempCode;
      var attempts = 0;
      while (engine.tempCode == first && attempts < 5) {
        engine.generateTempCode();
        attempts++;
      }
      expect(engine.tempCode, isNot(first),
          reason: '连续 6 次 Random.secure 都撞同一个码的概率可忽略，视为生成逻辑退化');
      expect(engine.tempCode.length, SyncCode.tempCodeLength);
      expect(engine.tempCodeAlive, isTrue);
    });

    test('作废：码与有效期同时清空、不再放行，且重复作废不重复通知', () {
      engine.generateTempCode();
      final code = engine.tempCode;

      final notifications = attachCounter();
      engine.clearTempCode();
      expect(engine.tempCode, isEmpty);
      expect(engine.tempExpiry, isNull);
      expect(engine.tempCodeAlive, isFalse);
      expect(notifications(), 1);

      engine.clearTempCode();
      expect(notifications(), 1, reason: '没有可作废的码时是 no-op');

      // 引擎把门禁接成 SyncCode.accepts(...)，作废后这个码必须过不去
      final accepted = SyncCode.accepts(
        presented: code,
        deviceCode: 'ZZZZZZZZZZZZZZZZ',
        tempCode: engine.tempCodeAlive ? engine.tempCode : null,
        tempExpiry: engine.tempExpiry,
      );
      expect(accepted, isFalse, reason: '作废的临时码不得再被接受');
    });

    test('有效期语义：未过期放行、过期即拒绝（引擎把 tempExpiry 交给 SyncCode.accepts）',
        () {
      engine.generateTempCode();
      final code = engine.tempCode;
      final expiry = engine.tempExpiry!;
      const otherDeviceCode = 'ZZZZZZZZZZZZZZZZ';

      bool gate(DateTime now) => SyncCode.accepts(
            presented: code,
            deviceCode: otherDeviceCode,
            tempCode: engine.tempCodeAlive ? engine.tempCode : null,
            tempExpiry: engine.tempExpiry,
            now: now,
          );

      expect(gate(expiry.subtract(const Duration(seconds: 1))), isTrue);
      expect(gate(expiry), isFalse, reason: '到点即失效');
      expect(gate(expiry.add(const Duration(seconds: 1))), isFalse);
      // 过期后 tempCodeAlive 也是 false：引擎会把 tempCode 传 null（第二重拒绝）
      expect(
        SyncCode.tempCodeAlive(code, expiry,
            now: expiry.add(const Duration(seconds: 1))),
        isFalse,
      );
    });
  });

  group('自动同步开关编排', () {
    test('applyAutoSync：只改「发现后是否自动同步」，幂等，且未启动时不发任何请求', () async {
      final notifications = attachCounter();
      expect(engine.autoSync, isFalse);

      await engine.applyAutoSync(true);
      expect(engine.autoSync, isTrue);
      expect(notifications(), 1);

      await engine.applyAutoSync(true);
      expect(notifications(), 1, reason: '同值不重复通知');

      await engine.applyAutoSync(false);
      expect(engine.autoSync, isFalse);
      expect(notifications(), 2);

      // start() 会真的绑 UDP 端口并扫描全网段（见文件头说明），单测不调用；
      // 这里断言的是：开关本身不产生任何网络副作用。
      expect(engine.started, isFalse);
      await settle();
      expect(peer.captured, isEmpty);
      expect(engine.syncing, isFalse);
    });

    test('manualSync：未配对先提示；已配对但没有已发现对端 → (0,0) 且不发请求', () async {
      expect(await engine.manualSync(), (0, 0));
      expect(engine.statusMessage, contains('识别码'));

      engine.applyPeerCode(peerCode);
      expect(await engine.manualSync(), (0, 0),
          reason: '发现列表为空时手动同步无事可做，但不应报错');
      await settle();
      expect(peer.captured, isEmpty);
    });
  });

  group('与对端的完整交换编排（进程内 fake 对端，无外部网络）', () {
    test('已配对 + 对端可达：推送快照 → 合并回传快照 → 回调刷新 → 置成功状态', () async {
      engine.applyPeerCode(peerCode);
      peer.snapshot = _peerSnapshot(bankUid: 'peer-bank-1', title: '对端的题');
      var applied = 0;
      engine.onSyncApplied = () => applied++;

      final ok = await engine.syncWith(_peerOf(peer), source: '手动');
      expect(ok, isTrue, reason: engine.statusMessage);
      expect(peer.captured, hasLength(1));
      final request = peer.captured.single;
      expect(request.method, 'POST');
      expect(request.path, '/sync/exchange', reason: '两端约定的交换接口');
      expect(request.headers[SyncServer.codeHeader], peerCode,
          reason: '识别码必须随请求出示（对端据此放行/拒绝）');
      expect(request.headers[SyncServer.scopeHeader], 'full');
      final pushed = jsonDecode(request.body) as Map<String, dynamic>;
      expect(pushed['banks'], isA<List<dynamic>>(),
          reason: '请求体是本机快照（题库/题目/记录都在里面）');

      expect(engine.statusMessage, contains('同步完成'));
      expect(engine.lastSyncAt, isNotNull);
      expect(engine.syncing, isFalse, reason: '无论成败都要复位');
      expect(applied, 1, reason: '对端快照并入库后要通知主入口刷新');

      final db = await DatabaseService.instance.database;
      final rows = await db
          .query('question_banks', where: 'uid = ?', whereArgs: ['peer-bank-1']);
      expect(rows, hasLength(1), reason: '对端题库应真的落库（端到端，不是打桩）');
      final questions = await db.query('questions',
          where: 'bank_id = ?', whereArgs: [rows.single['id']]);
      expect(questions, hasLength(1));
    });

    test('仅题库范围：banksOnly=true 时请求头声明 banks', () async {
      engine.applyPeerCode(peerCode);
      engine.applyBanksOnly(true);
      peer.snapshot = _peerSnapshot(bankUid: 'peer-bank-2', title: '别人的题');

      expect(await engine.syncWith(_peerOf(peer)), isTrue);
      expect(peer.captured.single.headers[SyncServer.scopeHeader], 'banks');
      expect(engine.banksOnly, isTrue);
    });

    test('对端 403（识别码不匹配）：同步失败、提示识别码，且状态复位', () async {
      engine.applyPeerCode(peerCode);
      peer.status = 403;

      final ok = await engine.syncWith(_peerOf(peer));
      expect(ok, isFalse);
      expect(engine.statusMessage, contains('识别码'));
      expect(engine.statusMessage, contains('失败'));
      expect(engine.syncing, isFalse);
    });

    test('对端 500：同步失败但异常不漏给调用方', () async {
      engine.applyPeerCode(peerCode);
      peer.status = 500;

      final ok = await engine.syncWith(_peerOf(peer));
      expect(ok, isFalse);
      expect(engine.statusMessage, contains('失败'));
      expect(engine.statusMessage, contains('500'));
      expect(engine.syncing, isFalse);
    });

    test('响应不是 JSON 对象：同步失败而不是崩溃', () async {
      engine.applyPeerCode(peerCode);
      peer.rawBody = 'not-json';

      final ok = await engine.syncWith(_peerOf(peer));
      expect(ok, isFalse);
      expect(engine.statusMessage, contains('失败'));
      expect(engine.syncing, isFalse);
    });

    test('同一时刻只跑一次交换：进行中再调用被直接拒绝', () async {
      engine.applyPeerCode(peerCode);
      final gate = Completer<void>();
      peer.beforeRespond = () => gate.future;
      peer.snapshot = _peerSnapshot(bankUid: 'peer-bank-3', title: '并发用例');

      final first = engine.syncWith(_peerOf(peer));
      try {
        await peer.firstRequest.future;
        expect(engine.syncing, isTrue);

        final second = await engine.syncWith(_peerOf(peer, deviceId: 'peer-2'));
        expect(second, isFalse, reason: '进行中不再开第二条会话');
        expect(peer.captured, hasLength(1));
      } finally {
        if (!gate.isCompleted) gate.complete();
      }
      expect(await first, isTrue);
      expect(engine.syncing, isFalse);
    });

    test('扫码配对（载荷带地址）：立即向该地址发起一次同步', () async {
      peer.snapshot = _peerSnapshot(bankUid: 'peer-bank-scan', title: '扫码同步的题');

      final ok = await engine.pairFromScan(SyncPairPayload(
        code: 'abcd-efgh-2345-6789',
        deviceName: '平板',
        ip: '127.0.0.1',
        port: peer.port,
      ));
      expect(ok, isTrue);
      expect(engine.peerCode, 'ABCDEFGH23456789');
      expect(peer.captured, hasLength(1));
      expect(peer.captured.single.headers[SyncServer.codeHeader],
          'ABCDEFGH23456789');
    });
  });

  // ─────────── t15 注入点：把原本「碰不到」的编排变成真跑 ───────────

  group('forTest 注入点：start 接线 / 发现驱动 / 冷却 / 组播锁 / 64MB', () {
    const multicastChannel = MethodChannel('com.flashcard.app/sync');

    late _FakeDiscovery discovery;
    late _FakeServer server;
    late _FakeRepository repository;
    late _FakeHttpClient client;
    late SyncEngine injected;

    /// 假时钟：冷却与临时码有效期都读它，不用真的等 120 秒 / 10 分钟。
    late DateTime clockNow;

    /// 假平台判据：组播锁只认 Android，宿主上必须能打开。
    late bool androidProbe;

    setUp(() {
      discovery = _FakeDiscovery();
      server = _FakeServer();
      repository = _FakeRepository();
      client = _FakeHttpClient();
      clockNow = DateTime(2026, 10, 14, 12, 0, 0);
      androidProbe = false;
      injected = SyncEngine.forTest(
        discovery: discovery,
        server: server,
        repository: repository,
        clientFactory: () => client,
        clock: () => clockNow,
        isAndroid: () => androidProbe,
      );
    });

    tearDown(() async {
      await injected.stop();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(multicastChannel, null);
    });

    /// 等一个条件成立（自动同步是 fire-and-forget，只能轮询）。
    Future<void> waitUntil(bool Function() condition,
        {Duration timeout = const Duration(seconds: 5)}) async {
      final deadline = DateTime.now().add(timeout);
      while (!condition()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('等待条件超时');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    void mockMulticastChannel(List<MethodCall> calls) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(multicastChannel, (call) async {
        calls.add(call);
        return null;
      });
    }

    test('start：服务端常开、信标广播、信标不含 device_id（一次性 token 上线）', () async {
      final localDeviceId = await DeviceService.instance.deviceId;
      await injected.start(autoSync: false);

      expect(injected.started, isTrue);
      expect(discovery.startCalls, 1);
      expect(discovery.startedBroadcast, isTrue,
          reason: '信标常广播（关自动同步也要能被发现）');
      expect(server.startCalls, 1);
      expect(server.running, isTrue);

      // 信标：上线的是 token，不是 device_id（P1-5 的核心修复）
      final beacon = await discovery.beaconBuilder!();
      expect(beacon.token, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(discovery.startedDeviceId, beacon.token,
          reason: '发现层去重用的就是同一个一次性 token');
      expect(beacon.token, isNot(localDeviceId));
      final encoded = beacon.encode();
      expect(encoded, contains(SyncBeacon.tokenField));
      expect(encoded, isNot(contains('device_id')));
      expect(encoded, isNot(contains(localDeviceId)),
          reason: '信标明文广播，绝不能带上真实 device_id');
      expect(beacon.port, server.port);
    });

    test('start：verifyCode 与签名校验被真正接线（含来源网段与 nonce 防重放）', () async {
      await injected.start(autoSync: false);
      expect(server.verifyCode, isNotNull);
      expect(server.signatureVerifier, isNotNull);

      // ① 没配对时，认不出的码一律拒
      expect(server.verifyCode!('SOMEBODY-ELSE-CODE', sourceIp: '127.0.0.1'),
          isFalse);
      // ② 配对过的对端码 + 回环来源 → 放行
      injected.applyPeerCode(peerCode);
      expect(server.verifyCode!(peerCode, sourceIp: '127.0.0.1'), isTrue);
      // ③ 本机自己的设备码：跨端握手时对端出示的**正是它**（对方拿本机设备码
      //    来连本机），所以接收端必须放行（t26 修正；此前会 403，导致设备码
      //    配对端到端不可用）。来源校验仍是硬约束：同一张码从非本机网段来照样拒。
      expect(server.verifyCode!(injected.deviceCode, sourceIp: '127.0.0.1'),
          isTrue,
          reason: '设备码配对：对端出示本机设备码时必须放行（t26）');
      expect(server.verifyCode!(injected.deviceCode, sourceIp: '8.8.8.8'),
          isFalse,
          reason: '放行不等于无条件放行：来源必须在本机局域网内');
      // ④ 来源不在本机网段 → 拒（地址级防护）
      expect(server.verifyCode!(peerCode, sourceIp: '8.8.8.8'), isFalse);

      // ⑤ 临时码：门禁侧的有效期判定用**真实**时钟（闸门自己持有 tempExpiry
      //    副本、没有时钟注入点；它的过期/限流行为在 sync_code_test 的
      //    SyncAuthGate 组覆盖），所以这里先把引擎时钟对齐真实时钟。
      clockNow = DateTime.now();
      injected.generateTempCode();
      expect(injected.tempCodeAlive, isTrue);
      expect(server.verifyCode!(injected.tempCode, sourceIp: '127.0.0.1'),
          isTrue);
      expect(server.verifyCode!(injected.tempCode, sourceIp: '8.8.8.8'),
          isFalse,
          reason: '临时码同样要求来源在本机网段');

      // ⑥ 签名：正确签名通过；改 body 不通过；同一 nonce 再来一次 = 重放；
      //    未过期临时码也在候选密钥里；假时钟推过有效期后就不再认它
      final body = utf8.encode('{"device_id":"peer"}');
      String? verifySignature({
        required String signature,
        required String timestamp,
        required String nonce,
        List<int>? signedBody,
      }) =>
          server.signatureVerifier!(
            method: 'POST',
            path: '/sync/exchange',
            scope: 'full',
            signature: signature,
            timestamp: timestamp,
            nonce: nonce,
            body: signedBody ?? body,
          );
      String sign(String code, String ts, String nonce, List<int> payload) =>
          SyncCode.signExchange(
            code: code,
            method: 'POST',
            path: '/sync/exchange',
            scope: 'full',
            timestamp: ts,
            nonce: nonce,
            body: payload,
          );

      final (ts1, nonce1) = SyncCode.newSignatureStamp();
      expect(
          verifySignature(
            signature: sign(injected.deviceCode, ts1, nonce1, body),
            timestamp: ts1,
            nonce: nonce1,
          ),
          isNull,
          reason: '对端出示的是「本机发给它的设备码」，用这个码签的请求必须放行'
              '——服务端的候选签名密钥就是本机设备码/临时码');

      final (ts2, nonce2) = SyncCode.newSignatureStamp();
      expect(
          verifySignature(
            signature: sign(injected.deviceCode, ts2, nonce2, body),
            timestamp: ts2,
            nonce: nonce2,
            signedBody: utf8.encode('{"device_id":"tampered"}'),
          ),
          'signature mismatch',
          reason: 'body 被改过，签名必须对不上');

      expect(
          verifySignature(
            signature: sign(injected.deviceCode, ts1, nonce1, body),
            timestamp: ts1,
            nonce: nonce1,
          ),
          'nonce replayed',
          reason: '同一个 nonce 第二次必须被拒（防重放）');

      final (ts3, nonce3) = SyncCode.newSignatureStamp();
      expect(
          verifySignature(
            signature: sign(injected.tempCode, ts3, nonce3, body),
            timestamp: ts3,
            nonce: nonce3,
          ),
          isNull,
          reason: '未过期临时码也是本机的候选签名密钥');

      clockNow = clockNow.add(SyncCode.tempCodeTtl + const Duration(seconds: 1));
      expect(injected.tempCodeAlive, isFalse, reason: '假时钟推进后临时码过期');
      final (ts4, nonce4) = SyncCode.newSignatureStamp();
      expect(
          verifySignature(
            signature: sign(injected.tempCode, ts4, nonce4, body),
            timestamp: ts4,
            nonce: nonce4,
          ),
          'signature mismatch',
          reason: '过期临时码不该再作为签名密钥候选（假时钟推进，不必真等 10 分钟）');
    });

    test('组播锁：平台判据为 Android 时 start 取锁、stop 释放；非 Android 不碰通道', () async {
      final calls = <MethodCall>[];
      mockMulticastChannel(calls);

      // ① 非 Android（默认）：一次都不该碰通道
      await injected.start(autoSync: false);
      await injected.stop();
      expect(calls, isEmpty);

      // ② Android：取锁 / 释放
      androidProbe = true;
      await injected.start(autoSync: false);
      expect(calls.map((c) => c.method), contains('acquireMulticastLock'));
      await injected.stop();
      expect(calls.map((c) => c.method), contains('releaseMulticastLock'));
    });

    test('发现驱动自动同步：已配对 + autoSync 开 → 触发一次「自动」同步', () async {
      await injected.start(autoSync: true);
      injected.applyPeerCode(peerCode);
      repository.snapshot = const {
        'device_id': 'self',
        'banks': <dynamic>[],
      };
      client.snapshot = const {'device_id': 'peer-tablet-1'};

      final discovered = _peerFor(server.port);
      discovery.onPeerDiscovered!(discovered);
      await waitUntil(() => client.sent.isNotEmpty);
      await waitUntil(() => !injected.syncing);

      expect(client.sent, hasLength(1));
      expect(client.sent.single.headers[SyncServer.codeHeader], peerCode);
      expect(injected.statusMessage, contains('自动同步完成'));
      expect(injected.lastSyncAt, isNotNull);
    });

    test('未配对时发现新设备：一次请求都不发（识别码硬门禁）', () async {
      await injected.start(autoSync: true);
      repository.snapshot = const {'device_id': 'self'};
      client.snapshot = const {'device_id': 'peer-tablet-1'};

      discovery.onPeerDiscovered!(_peerFor(server.port));
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(client.sent, isEmpty, reason: '未输入对端识别码绝不自动同步');
      expect(injected.syncing, isFalse);
    });

    test('自动同步冷却：120s 内重复发现不重复同步，冷却过后再来一次', () async {
      await injected.start(autoSync: true);
      injected.applyPeerCode(peerCode);
      client.snapshot = const {'device_id': 'peer-tablet-1'};
      final discovered = _peerFor(server.port);

      // 第一次发现 → 同步一次
      discovery.onPeerDiscovered!(discovered);
      await waitUntil(() => client.sent.isNotEmpty);
      await waitUntil(() => !injected.syncing);

      // 30 秒后再发现（同一台设备）→ 冷却期内，不发第二次
      clockNow = clockNow.add(const Duration(seconds: 30));
      discovery.onPeerDiscovered!(discovered);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(client.sent, hasLength(1), reason: '120s 冷却内不该重复全量同步');

      // 越过冷却窗口 → 允许再同步
      clockNow = clockNow.add(SyncEngine.autoSyncCooldown);
      discovery.onPeerDiscovered!(discovered);
      await waitUntil(() => client.sent.length == 2);
      expect(injected.statusMessage, contains('自动同步完成'));
    });

    test('manualSync：对已发现的每个对端逐一同步（peers 由注入的发现层提供）', () async {
      await injected.start(autoSync: false);
      injected.applyPeerCode(peerCode);
      client.snapshot = const {'device_id': 'peer-tablet-1'};
      discovery.peersList
        ..add(_peerFor(server.port, deviceId: 'peer-a', name: 'A'))
        ..add(_peerFor(server.port, deviceId: 'peer-b', name: 'B'));

      final (attempted, ok) = await injected.manualSync();
      expect((attempted, ok), (2, 2));
      expect(client.sent, hasLength(2));
      expect(injected.statusMessage, contains('手动同步完成'));
    });

    test('64MB 上限：本地快照超限 → 明确失败且一个请求都不发', () async {
      await injected.start(autoSync: false);
      injected.applyPeerCode(peerCode);
      repository.snapshot = {
        'device_id': 'self',
        'junk': 'x' * (SyncServer.maxBodyBytes + 1024),
      };

      final ok = await injected.syncWith(_peerFor(server.port));
      expect(ok, isFalse);
      expect(injected.statusMessage, contains('64MB'),
          reason: '超限要给出清晰提示，而不是把大半请求发过去让对端拒收');
      expect(client.sent, isEmpty);
      expect(injected.syncing, isFalse);
    });

    test('stop：发现层与服务端都被停掉，stop→start 后请求仍能发出', () async {
      await injected.start(autoSync: false);
      await injected.stop();
      expect(injected.started, isFalse);
      expect(discovery.stopCalls, 1);
      expect(server.stopCalls, 1);

      client.snapshot = const {'device_id': 'peer-tablet-1'};
      await injected.start(autoSync: false);
      injected.applyPeerCode(peerCode);
      expect(await injected.syncWith(_peerFor(server.port)), isTrue,
          reason: 'P2：stop→start 后客户端由工厂重建，不该 "Client is already closed"');
      expect(client.sent, hasLength(1));
    });

    test('跨端流程一致性：设备码配对与临时码配对的接收端判定都放行', () async {
      // 复刻两端真实流程：A 扫/抄了 B 的设备码（A 的 _peerCode = B 的设备码，
      // 也就是 A 发请求时出示并用于签名的那个码）。B 收到的正是 **B 自己的设备码**
      // —— t26 起闸门放行这一情形（此前会 403，导致设备码配对端到端不可用）；
      // 来源仍是硬约束，非本机网段照样拒。
      final originalDeviceId = await DeviceService.instance.deviceId;
      addTearDown(
          () => DeviceService.instance.overrideDeviceId(originalDeviceId));

      final bServer = _FakeServer();
      final a = SyncEngine.forTest(
        discovery: _FakeDiscovery(),
        server: _FakeServer(),
        repository: _FakeRepository(),
        clientFactory: () => _FakeHttpClient(),
        isAndroid: () => false,
      );
      final b = SyncEngine.forTest(
        discovery: _FakeDiscovery(),
        server: bServer,
        repository: _FakeRepository(),
        clientFactory: () => _FakeHttpClient(),
        isAndroid: () => false,
      );
      addTearDown(() async {
        await a.stop();
        await b.stop();
      });

      // 两台设备 = 两个 deviceId（单进程里靠注入区分，语义与真机一致）
      DeviceService.instance.overrideDeviceId('qa-t15-device-A');
      await a.start(autoSync: false);
      DeviceService.instance.overrideDeviceId('qa-t15-device-B');
      await b.start(autoSync: false);
      expect(a.deviceCode, isNot(b.deviceCode), reason: '两台设备码必须不同');

      a.applyPeerCode(b.deviceCode); // A 配对：存下 B 的设备码
      expect(a.peerCode, b.deviceCode, reason: 'A 出示的就是这个码');
      expect(bServer.verifyCode!(a.peerCode, sourceIp: '127.0.0.1'), isTrue,
          reason: 'B 收到的是自己的设备码，跨端握手必须放行（t26 修复）');
      expect(bServer.verifyCode!(a.peerCode, sourceIp: '8.8.8.8'), isFalse,
          reason: '放行不等于无条件：非本机网段照样拒');

      // 对照：临时码分享流程同样自洽（对端出示的是本机临时码 → 放行）
      b.generateTempCode();
      a.applyPeerCode(b.tempCode);
      expect(bServer.verifyCode!(a.peerCode, sourceIp: '127.0.0.1'), isTrue,
          reason: '临时码流程通：接收端认自己的临时码');
    });
  });
}

DiscoveredPeer _peerFor(int port,
        {String deviceId = 'peer-tablet-1', String name = '对端平板'}) =>
    DiscoveredPeer(
      deviceId: deviceId,
      deviceName: name,
      ip: '127.0.0.1',
      port: port,
      lastSeen: DateTime.now(),
    );

/// 假发现层：不绑任何端口，peers 与发现事件都由测试喂。
class _FakeDiscovery extends SyncDiscovery {
  final List<DiscoveredPeer> peersList = [];
  String? startedDeviceId;
  Future<SyncBeacon> Function()? beaconBuilder;
  bool startedBroadcast = false;
  int startCalls = 0;
  int stopCalls = 0;

  @override
  List<DiscoveredPeer> get peers => List.of(peersList);

  @override
  Future<void> start({
    required String deviceId,
    required Future<SyncBeacon> Function() beacon,
    bool broadcast = false,
  }) async {
    startCalls++;
    startedDeviceId = deviceId;
    beaconBuilder = beacon;
    startedBroadcast = broadcast;
  }

  @override
  Future<void> setBroadcasting(bool enabled) async {}

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// 假服务端：不绑端口，只记录引擎注入进来的校验器。
class _FakeServer extends SyncServer {
  int startCalls = 0;
  int stopCalls = 0;
  int fakePort = 51630;

  @override
  int get port => fakePort;

  @override
  bool get running => startCalls > stopCalls;

  @override
  Future<void> start({
    required Future<void> Function(Map<String, dynamic>) onReceived,
    required Future<Map<String, dynamic>> Function({required bool banksOnly})
        snapshot,
    InternetAddress? bindAddress,
  }) async {
    startCalls++;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// 假仓库：快照/合并都由测试编排，不碰真实数据库。
class _FakeRepository extends SyncRepository {
  Map<String, dynamic> snapshot = const {
    'device_id': 'self',
    'banks': <dynamic>[],
  };
  int exportCalls = 0;
  int importCalls = 0;
  int mergedOnImport = 0;

  @override
  Future<Map<String, dynamic>> exportSnapshot({bool banksOnly = false}) async {
    exportCalls++;
    return snapshot;
  }

  @override
  Future<int> importSnapshot(Map<String, dynamic> snapshot,
      {List<SyncBankConflict>? conflictSink, bool banksOnly = false}) async {
    importCalls++;
    return mergedOnImport;
  }
}

/// 假 HTTP 客户端：拦下 `send` 就拦下了整条交换链路（无真实 socket）。
class _FakeHttpClient extends http.BaseClient {
  final List<_CapturedRequest> sent = [];

  /// 响应状态码（默认 200）；可按请求定制。
  int Function(_CapturedRequest request)? statusFor;

  /// 200 时返回的 JSON 体。
  Map<String, dynamic>? snapshot;

  /// 额外响应头（如 x-sync-temp-code: invalidated）。
  Map<String, String> responseHeaders = const {};

  /// 回应前的闸门（测「进行中不再开第二条」用）。
  Future<void> Function()? beforeRespond;

  /// 假对端持有的码列表（用于响应 /sync/challenge 并签名响应体）。
  List<String> serverCodes = ['K9MQ2V7X4TR58PZN', 'ABCDEFGH23456789'];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path == '/sync/challenge' && request.method == 'GET') {
      final clientNonce = request.url.queryParameters['nonce'] ?? '';
      const serverNonce = 'fake-client-server-nonce';
      final body = utf8.encode(jsonEncode({
        'server_nonce': serverNonce,
        'proofs': [
          for (final c in serverCodes)
            SyncCode.signChallenge(
              code: c,
              clientNonce: clientNonce,
              serverNonce: serverNonce,
            ),
        ],
      }));
      return http.StreamedResponse(
        Stream<List<int>>.value(body),
        200,
        headers: const {'content-type': 'application/json'},
        contentLength: body.length,
      );
    }

    final bytes = request is http.Request ? request.bodyBytes : <int>[];
    final captured = _CapturedRequest(
      request.method,
      request.url.path,
      Map<String, String>.from(request.headers),
      utf8.decode(bytes, allowMalformed: true),
    );
    sent.add(captured);
    final gate = beforeRespond;
    if (gate != null) await gate();
    final status = statusFor?.call(captured) ?? 200;
    final body = utf8.encode(snapshot == null ? '{}' : jsonEncode(snapshot));
    final outHeaders = Map<String, String>.from(responseHeaders);
    if (status == 200) {
      final reqCode = captured.headers[SyncServer.codeHeader] ?? '';
      final reqNonce = captured.headers[SyncServer.nonceHeader] ?? '';
      if (reqCode.isNotEmpty && reqNonce.isNotEmpty) {
        outHeaders[SyncServer.responseSignatureHeader] = SyncCode.signResponse(
          code: reqCode,
          requestNonce: reqNonce,
          body: body,
        );
      }
    }
    return http.StreamedResponse(
      Stream<List<int>>.value(body),
      status,
      headers: outHeaders,
      contentLength: body.length,
    );
  }
}
