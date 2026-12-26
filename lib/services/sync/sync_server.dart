import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../device_service.dart';
import 'sync_error.dart';

/// 局域网同步服务端：本端起 `dart:io` HttpServer，暴露同步接口。
///
/// 接口（仅局域网内明文，无云端）：
/// - `GET  /sync/info`     → 本机设备信息（连通性探测；响应里的 device_id
///   已过识别码 + 签名门禁，只有认得的对端才看得到）
/// - `POST /sync/exchange` → 接收对端快照并合并入库，响应体返回本机快照，
///   对端收到后同样合并——一次请求完成双向同步
///
/// 识别码门禁（2026-10-08 用户要求「以免将数据同步到不想同步的设备里面」）：
/// 两个接口都要求请求头携带 `X-Sync-Code`，由注入的 [verifyCode] 校验
/// （设备长码或未过期的临时码，见 SyncCode）。不匹配一律 403。
/// **未注入校验器时默认拒绝**——避免调用方忘了接线就变成不设防。
///
/// ## 2026-10-14 P1-5 加固
///
/// 报告 §P1-5 指出：识别码 = `HMAC(固定盐, device_id)` 是纯函数，而信标曾明文
/// 广播 device_id、服务端 bind(anyIPv4)、唯一认证只是「请求头里有个能算出来的
/// 字符串」、body 无完整性校验 → 同网段任何人都能算出码、拉走或推入整库。
/// 本轮在不改动用户可见配对流程的前提下补三层：
///
/// 1. **不再无条件接受任意来源**：绑定优先选本机局域网 IPv4（枚举不到才退回
///    通配/回环），来源再由 [SyncAuthGate] 做「同网段 + 配对白名单 + 失败限流」
///    校验；来源不在本机局域网内一律 403（默认从严）。
/// 2. **请求签名**（[signatureVerifier]）：`X-Sync-Sig` 是
///    `HMAC-SHA256(签名密钥, method|path|scope|timestamp|nonce|sha256(body))`，
///    密钥由出示的码派生。校验不过 → 403，且**不读 body、不触发任何合并**。
/// 3. **防重放**：时间戳超出窗口、nonce 重复 → 403。
///
/// 未注入 [signatureVerifier] 时只校验识别码（旧行为，供单测与最小部署），
/// 生产由 [SyncEngine] 注入完整校验。
class SyncServer {
  /// 同步服务端口（被占用时依次尝试备用端口）
  static const List<int> candidatePorts = [51630, 51631, 51632];
  static const int maxBodyBytes = 64 * 1024 * 1024; // 64MB 上限（局域网全量快照）

  /// 识别码请求头
  static const String codeHeader = 'x-sync-code';

  /// 同步范围请求头：`full`（默认，整库）/ `banks`（仅题库，分享场景）
  static const String scopeHeader = 'x-sync-scope';

  /// 请求签名头（P1-5）：签名 / 时间戳（秒）/ 一次性 nonce
  static const String signatureHeader = 'x-sync-sig';
  static const String timestampHeader = 'x-sync-ts';
  static const String nonceHeader = 'x-sync-nonce';

  /// 响应体签名头：绑定请求 nonce 与响应 body 摘要，防对端响应投毒/MITM
  static const String responseSignatureHeader = 'x-sync-resp-sig';

  static const Duration _bodyReadTimeout = Duration(seconds: 30);
  static const int _maxConcurrentExchanges = 2;
  static const int _maxConcurrentChallenges = 4;
  int _activeExchanges = 0;
  int _activeChallenges = 0;

  HttpServer? _server;

  /// 全部监听 socket（同端口在多个本机地址上各绑一份）
  List<HttpServer> _servers = const [];

  /// 实际绑定地址（诊断/测试：不再无条件 anyIPv4）
  InternetAddress? _bindAddress;
  InternetAddress? get bindAddress => _bindAddress;

  /// 实际监听的地址列表（诊断用）
  List<String> get boundAddresses =>
      [for (final s in _servers) s.address.address];

  /// 对端推送的快照合并回调（引擎注入：SyncRepository.importSnapshot）
  Future<void> Function(Map<String, dynamic> snapshot)? onSnapshotReceived;

  /// 带同步范围的快照合并回调（优先级高于 [onSnapshotReceived]，用于强约束 inbound banksOnly）
  Future<void> Function(Map<String, dynamic> snapshot, {required bool banksOnly})?
      onSnapshotReceivedScoped;

  /// 响应给对端的本机快照回调（引擎注入：SyncRepository.exportSnapshot）
  Future<Map<String, dynamic>> Function({required bool banksOnly})?
      buildSnapshot;

  /// 识别码校验器（引擎注入：presented 能否通过本机校验）。
  /// 为 null 时**拒绝所有请求**（默认安全，杜绝漏接线）。
  /// 必要时可用 [sourceIp] 做来源绑定/限流（见 SyncAuthGate）。
  bool Function(String presented, {String sourceIp})? verifyCode;

  /// 请求签名校验器（引擎注入）。返回 null = 通过，否则返回拒绝原因。
  /// 为 null 时跳过签名校验（兼容单测与旧对端）。
  String? Function({
    required String method,
    required String path,
    required String scope,
    required String signature,
    required String timestamp,
    required String nonce,
    required List<int> body,
  })? signatureVerifier;

  /// 识别码与请求签名双双通过后回调（用于仅在真正认证成功后清零失败计数）
  void Function(String sourceIp)? onAuthSuccess;

  /// 切网自愈钩子：每次请求前按 TTL 刷新本机局域网网段缓存。
  Future<void> Function()? refreshNetworks;

  /// 验签失败回调：通知限流器记录来源 IP 失败。
  void Function(String sourceIp)? onSignatureRejected;

  /// 双向握手证明生成器（GET /sync/challenge）：返回 null 表示拒绝来源。
  FutureOr<Map<String, dynamic>?> Function(String clientNonce, {String sourceIp})?
      challengeResponder;

  /// 响应体签名器（绑定请求 nonce 与响应字节，使用本次认证通过的码签名）。
  String? Function({
    required String presentedCode,
    required String requestNonce,
    required List<int> body,
  })? responseSigner;

  /// 403 响应携带本头时表示「本机临时码已被作废」，
  /// 请求方据此把本地缓存的临时码清掉并提示重新生成。
  static const String tempCodeHeader = 'x-sync-temp-code';
  static const String tempCodeInvalidated = 'invalidated';

  /// 校验器判定本次请求作废了临时码时置位（引擎的校验闭包写、响应侧读）
  bool tempCodeRevoked = false;
  bool _explicitBind = false;

  bool get running => _server != null;
  int get port => _server?.port ?? 0;

  Future<void> start({
    required Future<void> Function(Map<String, dynamic>) onReceived,
    required Future<Map<String, dynamic>> Function({required bool banksOnly})
        snapshot,
    InternetAddress? bindAddress,
  }) async {
    if (running) return;
    _explicitBind = bindAddress != null;
    onSnapshotReceived = onReceived;
    buildSnapshot = snapshot;

    // 绑定地址：优先本机真实局域网 IPv4（**不再无条件 anyIPv4**）。
    // 回环也在候选里——单机调试、桌面端无网卡、同机的自动化测试都需要它；
    // 来源是否放行仍由 SyncAuthGate 把关（默认从严）。
    // 显式传入 bindAddress 时只按传入值绑定（受限部署/测试用）。
    final addresses = <InternetAddress>[
      if (bindAddress != null)
        bindAddress
      else ...[
        ...await _localIpv4Addresses(),
        InternetAddress.loopbackIPv4,
      ]
    ];

    // 逐个地址尝试：优先在所有网卡上共用同一个端口（局域网地址排在首位，
    // 确保 SyncServer.port 与对外广播的 LAN socket 一致），全部失败再退回通配。
    final servers = <HttpServer>[];
    int? chosenPort;
    for (final address in addresses) {
      HttpServer? bound;
      if (chosenPort != null) {
        bound = await _bindOrNull(address, chosenPort);
      }
      if (bound == null) {
        for (final p in candidatePorts) {
          bound = await _bindOrNull(address, p);
          if (bound != null) break;
        }
      }
      // 固定端口全被占用时退化为系统分配（信标携带实际端口，不影响发现）
      bound ??= await _bindOrNull(address, 0);
      if (bound == null) continue;
      chosenPort ??= bound.port;
      servers.add(bound);
      if (address.type == InternetAddressType.IPv4 &&
          address.address == '0.0.0.0') {
        break; // 通配已覆盖全部地址
      }
    }
    if (servers.isEmpty) {
      // 所有本机地址都绑不上（例如网卡刚拔出）：退回通配，门禁仍在
      servers.add(await HttpServer.bind(InternetAddress.anyIPv4, 0));
      _bindAddress = InternetAddress.anyIPv4;
    } else {
      _bindAddress = servers.first.address;
    }
    for (final s in servers) {
      s.listen(_handle, onError: (_) {});
    }
    _servers = servers;
    _server = servers.first;
  }

  /// 切网/重连 Wi-Fi 自愈：动态补绑新出现的真实局域网 IPv4（复用现有端口），
  /// 避免软件在连上 Wi-Fi 前启动导致服务端只监听旧地址/回环地址。
  Future<void> ensureBoundToCurrentLan() async {
    if (!running || _explicitBind || _bindAddress == InternetAddress.anyIPv4) {
      return;
    }
    final targetPort = port;
    if (targetPort <= 0) return;
    final boundIps = _servers.map((s) => s.address.address).toSet();
    final currentLan = await _localIpv4Addresses();
    for (final addr in currentLan) {
      if (boundIps.contains(addr.address)) continue;
      final added = await _bindOrNull(addr, targetPort);
      if (added != null) {
        added.listen(_handle, onError: (_) {});
        _servers = [..._servers, added];
        boundIps.add(addr.address);
      }
    }
  }

  Future<HttpServer?> _bindOrNull(InternetAddress address, int port) async {
    try {
      return await HttpServer.bind(address, port);
    } on SocketException {
      return null;
    }
  }

  /// 本机真实局域网 IPv4 地址（过滤虚拟网卡 / VPN / 链路本地 169.254，按优先级排序）
  Future<List<InternetAddress>> _localIpv4Addresses() async {
    final result = <InternetAddress>[];
    try {
      final ifaces = await NetworkInterface.list(
          includeLoopback: false, type: InternetAddressType.IPv4);
      final entries = <({String name, String ip})>[];
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          if (addr.type != InternetAddressType.IPv4) continue;
          if (addr.isLoopback) continue;
          entries.add((name: iface.name, ip: addr.address));
        }
      }
      final ranked = SyncNetworkSelector.rankCandidates(entries, maxCount: 6);
      for (final ip in ranked) {
        result.add(InternetAddress(ip));
      }
    } catch (_) {
      // 枚举失败 → 只剩回环兜底
    }
    return result;
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      await refreshNetworks?.call();
      final sourceIp = _sourceIpOf(request);
      final path = request.uri.path;

      // 0. 双向身份握手：对端先发随机 clientNonce，本机用已持有的码出具 HMAC 证明
      //    （不暴露原始识别码、不回任何题库数据）。客户端验过后才推送快照。
      if (path == '/sync/challenge' && request.method == 'GET') {
        final clientNonce = (request.uri.queryParameters['nonce'] ?? '').trim();
        final responder = challengeResponder;
        if (clientNonce.length < 16 || clientNonce.length > 128 || responder == null) {
          await _respondJson(request, 400, {'error': 'bad challenge'});
          return;
        }
        if (_activeChallenges >= _maxConcurrentChallenges) {
          await _respondJson(request, 429, {'error': 'too many challenges'});
          return;
        }
        _activeChallenges++;
        Map<String, dynamic>? proof;
        try {
          proof = await responder(clientNonce, sourceIp: sourceIp);
        } finally {
          _activeChallenges--;
        }
        if (proof == null) {
          await _respondJson(request, 403, {'error': 'source not allowed'});
          return;
        }
        await _respondJson(request, 200, proof);
        return;
      }

      // 路由与方法预检：拒绝未知路径，避免对 404/GET 请求缓冲 64MB body
      final isInfo = path == '/sync/info' && request.method == 'GET';
      final isExchange = path == '/sync/exchange' && request.method == 'POST';
      if (!isInfo && !isExchange) {
        await _respondJson(request, 404, {'error': 'not found'});
        return;
      }

      // ① 识别码门禁（两个接口都要过；探测接口也不该对陌生设备开口）
      final presented = request.headers.value(codeHeader) ?? '';
      final verifier = verifyCode;
      tempCodeRevoked = false;
      final codeOk = verifier != null && verifier(presented, sourceIp: sourceIp);
      final wasRevoked = tempCodeRevoked;
      if (!codeOk) {
        if (wasRevoked) {
          request.response.headers.set(tempCodeHeader, tempCodeInvalidated);
        }
        await _respondJson(request, 403, {
          'error': 'sync code required',
          'hint': '请求需要携带 X-Sync-Code（已配对的对端码或未过期的临时码），'
              '且来源须在本机局域网内',
          if (wasRevoked) 'temp_code': tempCodeInvalidated,
        });
        return;
      }

      // 并发保护与提前体积拒收：限制同时间 /sync/exchange 数量并在读 body 前占槽，
      // 防止多路慢速 64MB 请求在读取阶段同时积压撑爆内存
      var acquiredExchangeSlot = false;
      if (isExchange) {
        if (request.contentLength > maxBodyBytes) {
          await _respondJson(request, 413, {'error': 'body too large'});
          return;
        }
        if (_activeExchanges >= _maxConcurrentExchanges) {
          await _respondJson(request, 503, {'error': 'sync busy'});
          return;
        }
        _activeExchanges++;
        acquiredExchangeSlot = true;
      }

      try {
        // ② 请求签名（P1-5）：body 完整性 + 时间戳 + nonce 防重放。
        final scope = request.headers.value(scopeHeader) ?? 'full';
        final body = isExchange
            ? await _readBodyLimited(request)
            : const <int>[];
        if (body == null) {
          await _respondJson(request, 413, {'error': 'body too large'});
          return;
        }
        final requestNonce = request.headers.value(nonceHeader) ?? '';
        final signer = signatureVerifier;
        if (signer != null) {
          final failure = signer(
            method: request.method,
            path: request.uri.path,
            scope: scope,
            signature: request.headers.value(signatureHeader) ?? '',
            timestamp: request.headers.value(timestampHeader) ?? '',
            nonce: requestNonce,
            body: body,
          );
          if (failure != null) {
            onSignatureRejected?.call(sourceIp);
            await _respondJson(request, 403, {
              'error': 'signature rejected',
              'reason': failure,
              'hint': '快照交换必须带 X-Sync-Sig / X-Sync-Ts / X-Sync-Nonce，'
                  '签名密钥由出示的识别码派生',
            });
            return;
          }
        }

        if (isInfo) {
          onAuthSuccess?.call(sourceIp);
          await _respondJson(request, 200, {
            'device_id': await DeviceService.instance.deviceId,
            'device_name': await DeviceService.instance.deviceName,
          });
          return;
        }
        onAuthSuccess?.call(sourceIp);
        await _handleExchange(request, body, scope,
            presentedCode: presented, requestNonce: requestNonce);
      } finally {
        if (acquiredExchangeSlot) _activeExchanges--;
      }
    } catch (_) {
      try {
        await _respondJson(request, 500, {'error': 'internal sync error'});
      } catch (_) {}
    }
  }

  /// 请求来源地址（连接层，客户端无法伪造）
  String _sourceIpOf(HttpRequest request) {
    try {
      return request.connectionInfo?.remoteAddress.address ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> _handleExchange(
    HttpRequest request,
    List<int> bytes,
    String scope, {
    String presentedCode = '',
    String requestNonce = '',
  }) async {
    Map<String, dynamic> peerSnapshot;
    try {
      final dynamic parsed = jsonDecode(utf8.decode(bytes));
      if (parsed is! Map<String, dynamic>) {
        await _respondJson(request, 400, {'error': 'bad snapshot'});
        return;
      }
      peerSnapshot = parsed;
    } catch (_) {
      await _respondJson(request, 400, {'error': 'bad snapshot'});
      return;
    }

    // 先合并对端数据，再返回本机快照——对端拿到的快照已含本机最新状态
    final banksOnly = scope == 'banks';
    final scopedReceiver = onSnapshotReceivedScoped;
    if (scopedReceiver != null) {
      await scopedReceiver(peerSnapshot, banksOnly: banksOnly);
    } else {
      final receiver = onSnapshotReceived;
      if (receiver != null) {
        await receiver(peerSnapshot);
      }
    }
    // 同步范围：请求方声明 banks 时只回题库（用户之间分享题库的场景）
    final snapshot = buildSnapshot != null
        ? await buildSnapshot!(banksOnly: banksOnly)
        : <String, dynamic>{};
    final respBytes = utf8.encode(jsonEncode(snapshot));
    final respSig = responseSigner?.call(
      presentedCode: presentedCode,
      requestNonce: requestNonce,
      body: respBytes,
    );
    request.response
      ..statusCode = 200
      ..headers.contentType = ContentType.json;
    if (respSig != null && respSig.isNotEmpty) {
      request.response.headers.set(responseSignatureHeader, respSig);
    }
    request.response.add(respBytes);
    await request.response.close();
  }

  Future<List<int>?> _readBodyLimited(HttpRequest request) async {
    final sink = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(_bodyReadTimeout);
    await for (final chunk in request.timeout(_bodyReadTimeout)) {
      sink.add(chunk);
      if (sink.length > maxBodyBytes) return null;
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('sync request body read timed out');
      }
    }
    return sink.takeBytes();
  }

  Future<void> _respondJson(
      HttpRequest request, int status, Map<String, dynamic> body) async {
    final payload = utf8.encode(jsonEncode(body));
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..contentLength = payload.length;
    if (status == 413) {
      request.response
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..persistentConnection = false;
      final socket = await request.response.detachSocket(writeHeaders: true);
      socket.add(payload);
      await socket.flush();
      await socket.close();
      return;
    }
    if (status == 503) {
      request.response.persistentConnection = false;
    }
    request.response.add(payload);
    await request.response.close();
  }

  Future<void> stop() async {
    final closed = <HttpServer>{};
    for (final s in _servers) {
      if (closed.add(s)) await s.close(force: true);
    }
    final primary = _server;
    if (primary != null && closed.add(primary)) {
      await primary.close(force: true);
    }
    _servers = const [];
    _server = null;
    _bindAddress = null;
  }
}
