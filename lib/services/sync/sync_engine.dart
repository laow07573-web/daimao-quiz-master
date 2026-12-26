import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../debug_log_service.dart';
import '../device_service.dart';
import 'sync_discovery.dart';
import 'sync_code.dart';
import 'sync_error.dart';
import 'sync_models.dart';
import 'sync_pair_payload.dart';
import 'sync_repository.dart';
import 'sync_server.dart';

export 'sync_error.dart' show SyncErrorCode, SyncFailureException;

/// 局域网同步引擎：编排发现、传输与合并。
///
/// - 自动同步：开启后广播信标；发现新对端（收到其信标）自动触发同步
/// - 手动同步：设置页「立即同步」对已发现设备逐一同步
/// - 合并入口统一走 [SyncRepository]（按 uid upsert、批注按设备隔离）
/// - 同步完成后回调 [onSyncApplied]（刷新 AppState 题库/统计）
class SyncEngine extends ChangeNotifier {
  SyncEngine._()
      : _discovery = SyncDiscovery(),
        _server = SyncServer(),
        _repository = SyncRepository(),
        _clock = DateTime.now,
        _isAndroid = _platformIsAndroid,
        _clientFactory = _newHttpClient;

  /// 纯注入构造（**仅测试用**）：只替换依赖、时钟与平台判据，
  /// 编排逻辑一行未改（默认值即生产行为）。
  ///
  /// 为什么需要它：`start()` 会真绑 UDP 组播/广播端口并扫描全网段、临时码
  /// 有效期是 10 分钟、自动同步冷却 120 秒、组播锁要 Android 通道——这些在
  /// 单测里原本都驱动不了，于是「发现驱动自动同步 / 冷却 / verifyCode 接线 /
  /// 组播锁 / 64MB 上限」长期没有回归网（t9 的 10 项 skip 同源）。
  @visibleForTesting
  SyncEngine.forTest({
    SyncDiscovery? discovery,
    SyncServer? server,
    SyncRepository? repository,
    http.Client Function()? clientFactory,
    DateTime Function()? clock,
    bool Function()? isAndroid,
  })  : _discovery = discovery ?? SyncDiscovery(),
        _server = server ?? SyncServer(),
        _repository = repository ?? SyncRepository(),
        _clock = clock ?? DateTime.now,
        _isAndroid = isAndroid ?? _platformIsAndroid,
        _clientFactory = clientFactory ?? _newHttpClient;

  static final SyncEngine instance = SyncEngine._();

  static bool _platformIsAndroid() => Platform.isAndroid;

  /// 局域网同步专用 HTTP 客户端：
  /// 1. 强制 `findProxy = DIRECT`，彻底绕过手机/电脑开启的 Clash / v2ray 等系统代理，
  ///    防止局域网私网 IP 被代理劫持导致 30 秒超时；
  /// 2. TCP 建连超时收紧到 6 秒，撞到死 IP 时快速暴露错误或切下一候选 IP。
  static http.Client _newHttpClient() {
    final io = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..findProxy = (_) => 'DIRECT';
    return IOClient(io);
  }

  final SyncDiscovery _discovery;
  final SyncServer _server;
  final SyncRepository _repository;

  /// 时钟注入点（默认 `DateTime.now`）：临时码有效期与自动同步冷却都读它，
  /// 单测因此不必真的等 10 分钟 / 120 秒。默认值下行为与从前逐字一致。
  final DateTime Function() _clock;

  /// 平台判据注入点（默认 `Platform.isAndroid`）：组播锁通道由它把关。
  final bool Function() _isAndroid;

  /// HTTP 客户端工厂（默认 `http.Client()`）：[start] 需要「关旧建新」，
  /// 测试注入固定实例即可用假传输层驱动整条编排。
  final http.Client Function() _clientFactory;

  /// HTTP 客户端：**不能是 final 常量**——[stop] 里会 close()，
  /// 若 [start] 不重建，stop→start 之后所有请求都会抛
  /// "Client is already closed"（P1-5 顺手修的 P2）。
  http.Client? _httpClient;

  http.Client get _client => _httpClient ??= _clientFactory();

  /// 服务端认证闸门（P1-5）：配对白名单 + 同网段 + 失败限流
  final SyncAuthGate _authGate = SyncAuthGate();

  /// 本机信标的一次性对端标识（进程内稳定；**不是** device_id）
  String _beaconToken = '';

  /// 自动同步的每设备冷却（避免两端互相发现时反复全量同步）
  static const Duration autoSyncCooldown = Duration(seconds: 120);
  static const Duration challengeTimeout = Duration(seconds: 8);
  static const Duration exchangeTimeout = Duration(seconds: 30);

  /// Android 组播/广播锁通道（Wi-Fi 默认丢广播包，持锁才能收到对端信标）
  static const MethodChannel _androidSyncChannel =
      MethodChannel('com.flashcard.app/sync');

  bool _started = false;
  bool _autoSync = false;
  bool _syncing = false;
  DateTime? _lastSyncAt;
  String _statusMessage = '';
  SyncErrorCode? _lastErrorCode;
  final Map<String, DateTime> _lastAutoSyncAt = {};

  /// 最近一次扫码或手动填写的对端直连地址（UDP 被校园网/AP 隔离拦截时的可靠兜底）
  String? _directIp;
  int? _directPort;
  String _directName = '';

  /// 本机设备码（长码，由 deviceId 派生；同一台设备恒定）
  String _deviceCode = '';

  /// 对端识别码（用户输入或扫码得到）。**为空时不发起任何同步**——
  /// 用户要求「接入端需要输入识别码才可以与目标设备进行自动同步」。
  String _peerCode = '';

  /// 本机临时码（8 位数字，一次性分享用；2026-10-14 P1-5 由 6 位加长）
  String _tempCode = '';
  DateTime? _tempExpiry;

  /// 同步范围：false=整库；true=只同步题库（用户之间分享题库）
  bool _banksOnly = false;

  /// 数据合并落库后回调（主入口用于刷新 AppState）
  void Function()? onSyncApplied;

  bool get started => _started;
  bool get autoSync => _autoSync;
  bool get syncing => _syncing;
  DateTime? get lastSyncAt => _lastSyncAt;
  String get statusMessage => _statusMessage;
  SyncErrorCode? get lastErrorCode => _lastErrorCode;
  List<DiscoveredPeer> get peers => _discovery.peers;
  int get serverPort => _server.port;

  bool get hasDirectPeer =>
      _directIp != null &&
      SyncCode.isAllowedLanIp(_directIp!) &&
      _directPort != null &&
      _directPort! > 0 &&
      _directPort! <= 65535;

  String? get directAddressLabel =>
      hasDirectPeer ? '$_directIp:$_directPort' : null;

  /// 手动设置/清除对端直连地址（支持 `192.168.1.8:51630` 或裸 IP 默认 51630）。
  /// 返回 null 表示成功，否则返回中文错误提示（含错误码）。
  String? setDirectAddress(String raw, {String name = ''}) {
    final text = raw.trim();
    if (text.isEmpty) {
      _directIp = null;
      _directPort = null;
      _directName = '';
      notifyListeners();
      return null;
    }
    final cleaned = text
        .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
        .split('/')
        .first
        .trim();
    final parts = cleaned.split(':');
    final ip = parts.first.trim();
    final port = parts.length > 1
        ? int.tryParse(parts[1].trim())
        : SyncServer.candidatePorts.first;
    if (!SyncCode.isAllowedLanIp(ip) ||
        port == null ||
        port <= 0 ||
        port > 65535) {
      _lastErrorCode = SyncErrorCode.invalidAddress;
      final msg = SyncErrorCode.invalidAddress.format(text);
      _statusMessage = msg;
      notifyListeners();
      return msg;
    }
    _directIp = ip;
    _directPort = port;
    _directName = name.trim().isEmpty ? '$ip:$port' : name.trim();
    _lastErrorCode = null;
    _statusMessage = '已设置直连地址：$_directIp:$_directPort';
    notifyListeners();
    return null;
  }

  /// 本机设备码（展示给对端：可复制、可生成二维码）
  String get deviceCode => _deviceCode;

  /// 对端识别码（空 = 尚未配对，不会自动同步）
  String get peerCode => _peerCode;
  bool get paired => _peerCode.trim().isNotEmpty;

  /// 本机当前临时码与是否仍有效
  String get tempCode => _tempCode;
  DateTime? get tempExpiry => _tempExpiry;
  bool get tempCodeAlive =>
      SyncCode.tempCodeAlive(_tempCode, _tempExpiry, now: _clock());

  /// 同步范围：true=仅题库
  bool get banksOnly => _banksOnly;

  /// 启动：同步服务端常开（接收他端推送不依赖本机开关），
  /// 信标广播常开（否则双方都关自动同步时互相不可见，手动同步也没法用），
  /// [autoSync] 只控制「发现后是否自动触发同步」
  Future<void> start({required bool autoSync}) async {
    _autoSync = autoSync;
    if (_started) return;
    // stop() 会 close 客户端；这里重建，保证 stop→start 后还能发请求
    _httpClient?.close();
    _httpClient = _clientFactory();
    final deviceId = await DeviceService.instance.deviceId;
    _deviceCode = SyncCode.deviceCodeOf(deviceId);
    // 信标只带一次性标识，绝不带 device_id（P1-5）
    _beaconToken = SyncBeacon.newToken();

    // 闸门先拿到本机设备码与临时码状态，再让服务端接客
    _authGate.deviceCode = _deviceCode;
    _authGate.setTempCode(_tempCode, _tempExpiry);
    _authGate.trustPeerCode(_peerCode);
    await _authGate.warmUpLocalNetworks();

    Future<void> applyIncoming(Map<String, dynamic> snapshot,
        {required bool banksOnly}) async {
      final found = <SyncBankConflict>[];
      final merged = await _repository.importSnapshot(
        snapshot,
        conflictSink: found,
        banksOnly: banksOnly || _banksOnly,
      );
      _collectConflicts(found);
      if (merged > 0) {
        _lastSyncAt = DateTime.now();
        _statusMessage = '已接收并合并对端数据（$merged 项）';
        notifyListeners();
        onSyncApplied?.call();
      }
    }

    _server.onSnapshotReceivedScoped = applyIncoming;
    await _server.start(
      onReceived: (snapshot) => applyIncoming(snapshot, banksOnly: _banksOnly),
      snapshot: ({required bool banksOnly}) =>
          // 服务端同样受本机 _banksOnly 策略约束：本机选择“只同步题库”时，
          // 绝不因对端发送 X-Sync-Scope: full 而泄露本机做题记录、错题本与批注。
          _repository.exportSnapshot(banksOnly: banksOnly || _banksOnly),
    );

    _server.refreshNetworks = () => _authGate.refreshLocalNetworksIfStale();
    _server.onSignatureRejected =
        (sourceIp) => _authGate.recordSignatureFailure(sourceIp);
    _server.onAuthSuccess = (sourceIp) => _authGate.recordAuthSuccess(sourceIp);

    // 0. 双向身份握手：对端先查 /sync/challenge 验证本机确实持有对应识别码，
    //    本机绝不向外泄露识别码本身或任何数据库内容。
    //    涉及短临时数字码（PBKDF2-HMAC-SHA256 10,000 次）时移至后台 Isolate 计算，防阻塞 UI 帧。
    _server.challengeResponder = (clientNonce, {String sourceIp = ''}) async {
      if (!_authGate.allowChallenge(sourceIp)) return null;
      final (_, serverNonce) = SyncCode.newSignatureStamp();
      final codes = _acceptedCodes().toList(growable: false);
      final revoked = _authGate.lastRevokedTempCode;
      bool needsIsolate(String code) {
        final normalized = SyncCode.normalize(code);
        return normalized.length <= 10 && RegExp(r'^\d+$').hasMatch(normalized);
      }
      final useIsolate = codes.any(needsIsolate) ||
          (revoked != null && revoked.isNotEmpty && needsIsolate(revoked));
      if (useIsolate) {
        return await Isolate.run(
          () => _computeChallengeProofs(codes, revoked, clientNonce, serverNonce),
        );
      }
      return _computeChallengeProofs(codes, revoked, clientNonce, serverNonce);
    };

    // 0.5 响应体签名：用本次通过校验的码绑定请求 nonce 签名响应体，防投毒/MITM。
    _server.responseSigner = ({
      required String presentedCode,
      required String requestNonce,
      required List<int> body,
    }) {
      if (requestNonce.isEmpty) return null;
      final normalized = SyncCode.normalize(presentedCode);
      for (final code in _acceptedCodes()) {
        if (SyncCode.normalize(code) == normalized) {
          return SyncCode.signResponse(
            code: code,
            requestNonce: requestNonce,
            body: body,
          );
        }
      }
      return null;
    };

    // ① 识别码门禁：认得的对端码或未过期临时码才放行，并做来源/限流校验
    //    （P1-5：只出示本机自己的设备码不再放行——那是发给别人用的码）
    _server.verifyCode = (presented, {String sourceIp = ''}) {
      final decision = _authGate.authorize(
        presented: presented,
        sourceIp: sourceIp,
      );
      // 若闸门判定临时码已作废，只认「本次出示的码就是本机当前临时码」那一次，
      // 避免误伤本机正在分享的码。全局失败计数触发作废的路径已在闸门移除。
      if (decision.invalidatedTempCode &&
          _tempCode.isNotEmpty &&
          SyncCode.normalize(presented) == SyncCode.normalize(_tempCode)) {
        _server.tempCodeRevoked = true;
        _onTempCodeInvalidated();
      } else if (_authGate.wasTempCodeRevoked(presented)) {
        // 码已经被作废、闸门里已经没有它了：这次拒绝的原因**不是**「码不对」，
        // 而是「本机这个临时码已被限流作废」。必须在对端能看到的地方说清楚
        // （403 + x-sync-temp-code），否则对端只会看到笼统的失败提示（F5）。
        _server.tempCodeRevoked = true;
      }
      if (!decision.ok) {
        DebugLogService.instance
            .log('SYNC', '拒绝来自 $sourceIp 的请求：${decision.reason}');
      }
      return decision.ok;
    };

    // ② 请求签名：body 完整性 + 时间戳 + nonce 防重放（P1-5）
    _server.signatureVerifier = ({
      required String method,
      required String path,
      required String scope,
      required String signature,
      required String timestamp,
      required String nonce,
      required List<int> body,
    }) {
      // 闸门刚放行的那个码就是签名密钥的来源；两个候选都试（设备码/临时码）
      for (final code in _acceptedCodes()) {
        final failure = SyncCode.verifyExchange(
          code: code,
          presentedSignature: signature,
          method: method,
          path: path,
          scope: scope,
          timestamp: timestamp,
          nonce: nonce,
          body: body,
        );
        if (failure == null) {
          if (!_authGate.acceptNonce(nonce)) return 'nonce replayed';
          return null;
        }
      }
      return 'signature mismatch';
    };

    _discovery.onPeerDiscovered = (peer) {
      DebugLogService.instance
          .log('SYNC', '发现设备：${peer.deviceName}（${peer.ip}:${peer.port}）');
      notifyListeners();
      if (_autoSync) unawaited(_autoSyncWith(peer));
    };
    _discovery.onPeersChanged = () => notifyListeners();

    await _discovery.start(
      // 发现层按 beacon.deviceId 去重；这里传的是**一次性对端标识**，
      // 不是真实 device_id（真实 id 既不上线也不用于去重）
      deviceId: _beaconToken,
      beacon: () async => SyncBeacon(
        token: _beaconToken,
        deviceId: deviceId, // 仅内存：用于忽略自己的回环，不进报文
        deviceName: await DeviceService.instance.deviceName,
        port: _server.port,
      ),
      broadcast: true, // 信标常广播（可被发现）；自动同步由 _autoSync 另行控制
    );

    // Android：获取组播/广播锁，否则 Wi-Fi 驱动会丢弃对端广播信标，
    // 表现为「接入局域网但发现不了设备」。失败降级（不阻塞启动）。
    if (_isAndroid()) {
      try {
        await _androidSyncChannel
            .invokeMethod('acquireMulticastLock')
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        DebugLogService.instance.log('SYNC', '组播锁获取失败（发现可能受限）: $e');
      }
    }

    _started = true;
    DebugLogService.instance.log(
        'SYNC', '同步服务已启动：HTTP 端口 ${_server.port}，自动同步=${autoSync ? "开" : "关"}');
    notifyListeners();
  }

  /// 自动同步开关切换（设置页）：只改「发现后是否自动同步」，
  /// 信标广播始终开启（关闭时仍可被发现与手动同步）
  Future<void> applyAutoSync(bool enabled) async {
    if (_autoSync == enabled) return;
    _autoSync = enabled;
    if (_started && enabled) {
      // 开启后立即与已发现的设备同步一次（不等下个信标周期）
      for (final peer in _discovery.peers) {
        unawaited(_autoSyncWith(peer));
      }
    }
    notifyListeners();
  }

  /// 保存对端识别码（用户手动输入或扫码得到）。空串 = 解除配对。
  ///
  /// 归一化后存储：去掉连字符/空格、统一大写，并宽容 O→0、I/L→1 的抄写误差。
  /// 数字（临时码）保持原样。
  ///
  /// P1-5：把该码登记进认证闸门的「配对白名单」——只有用户已经配过的对端
  /// 才被允许连上本机服务端；解除配对时同步撤销。
  void applyPeerCode(String raw) {
    final normalized = SyncCode.normalize(raw);
    if (_peerCode == normalized) return;
    final previous = _peerCode;
    _peerCode = normalized;
    if (previous.isNotEmpty) _authGate.untrustPeerCode(previous);
    if (normalized.isNotEmpty) _authGate.trustPeerCode(normalized);
    _statusMessage = normalized.isEmpty
        ? '已解除配对，将不再自动同步'
        : '已保存对端识别码（${normalized.length} 位）';
    DebugLogService.instance
        .log('SYNC', normalized.isEmpty ? '解除配对' : '已保存对端识别码');
    notifyListeners();
  }

  /// 本机可能被用来签名的码（服务端校验对端签名时逐个尝试）。
  /// 允许签名与响应回签的候选码：本机设备码、未过期临时码，以及已配对的 [_peerCode]。
  Iterable<String> _acceptedCodes() sync* {
    if (_deviceCode.isNotEmpty) yield _deviceCode;
    if (tempCodeAlive && _tempCode.isNotEmpty) yield _tempCode;
    if (_peerCode.isNotEmpty) yield _peerCode;
  }

  /// 临时码因失败次数超限被作废（P1-5 限流）：清掉并如实告诉用户
  void _onTempCodeInvalidated() {
    if (_tempCode.isEmpty && _tempExpiry == null) return;
    _tempCode = '';
    _tempExpiry = null;
    _authGate.setTempCode('', null);
    _statusMessage = '临时码因连续认证失败已作废，请重新生成';
    DebugLogService.instance.log('SYNC', '临时码因失败次数超限已作废');
    notifyListeners();
  }

  /// 本次同步被 403 且对端声明「出示的码已作废」，但那不是本机当前临时码
  /// —— 说明失效的是**对端**的临时码。此时绝不能清本机状态（否则等于替
  /// 对端背锅、把本机正在分享的码一起作废），只如实提示用户去让对方重生成。
  void _onPeerTempCodeInvalidated() {
    _statusMessage = '对端临时码已作废，请让其重新生成';
    DebugLogService.instance.log('SYNC', '对端临时码已作废（本机状态未改动）');
    notifyListeners();
  }

  /// 本次向对端出示的码是否就是本机当前临时码（决定 403 后该由谁重生成）
  bool get _presentedOwnTempCode =>
      _tempCode.isNotEmpty &&
      SyncCode.normalize(_peerCode) == SyncCode.normalize(_tempCode);

  /// 生成 8 位临时码（当面分享题库这种一次性场景），默认 10 分钟有效。
  /// 2026-10-14（P1-5）：长度由 6 位提到 8 位。
  void generateTempCode() {
    _tempCode = SyncCode.generateTempCode();
    _tempExpiry = _clock().add(SyncCode.tempCodeTtl);
    _authGate.setTempCode(_tempCode, _tempExpiry);
    notifyListeners();
  }

  /// 立即作废本机临时码（分享完毕即可关闭）
  void clearTempCode() {
    if (_tempCode.isEmpty && _tempExpiry == null) return;
    _tempCode = '';
    _tempExpiry = null;
    _authGate.invalidateTempCode();
    notifyListeners();
  }

  /// 切换同步范围：true = 只同步题库（用户之间分享题库），false = 整库。
  void applyBanksOnly(bool banksOnly) {
    if (_banksOnly == banksOnly) return;
    _banksOnly = banksOnly;
    notifyListeners();
  }

  // ── 同名题库冲突（2026-10-09 用户要求「若不一样则提示是否覆盖或者增添」）──

  final List<SyncBankConflict> _pendingConflicts = [];

  /// 最近一次冲突决策的落地结果（含无法重挂的学习记录条数）。
  ///
  /// 冲突处理 UI（[SyncConflictBanner] 的 SnackBar）在决策后立即读它，
  /// 把 [SyncBankConflictOutcome.droppedRecordMessage] 一并显示给用户：
  /// 覆盖成功但有记录留不住时，用户必须在界面上看得见（P0-2 收口）。
  SyncBankConflictOutcome? _lastConflictOutcome;

  /// 最近一次冲突决策结果；从未决策过时为 null。
  SyncBankConflictOutcome? get lastConflictOutcome => _lastConflictOutcome;

  /// 待用户决策的同名题库冲突。挂在内存里即可：冲突本身带着对端数据，
  /// 而且下次同步会再次发现（对端快照每次都带它的题库）。
  List<SyncBankConflict> get pendingConflicts =>
      List.unmodifiable(_pendingConflicts);

  bool get hasPendingConflicts => _pendingConflicts.isNotEmpty;

  void _collectConflicts(List<SyncBankConflict> found) {
    if (found.isEmpty) return;
    for (final c in found) {
      final dup = _pendingConflicts
          .any((e) => e.name == c.name && e.peerBankUid == c.peerBankUid);
      if (!dup) _pendingConflicts.add(c);
    }
    _statusMessage = '有 ${_pendingConflicts.length} 个同名题库待处理';
    notifyListeners();
  }

  /// 用户在首页决定：覆盖（用对端整套替换）或 增添（只并对方多出来的题）。
  /// 返回受影响的题目数。
  ///
  /// P0-2 收口：覆盖会把本机学习记录按题目指纹重挂到新题上；三类损失由
  /// [SyncBankConflictOutcome] 给出，这里并进 [statusMessage] 与
  /// [lastConflictOutcome]，让冲突处理 UI 在覆盖成功的提示里如实告诉用户：
  /// - `droppedRecords`：对端没有这道题 → 记录无法重挂；
  /// - `mergedRecords`：本机有同内容重复题 → 两份记录合并到同一唯一键；
  /// - `clearedTables`：AI 解析缓存这类刻意不重挂、随覆盖清空的表。
  /// 三者都没有时保持原有文案，不给用户多余提示。
  Future<int> resolveConflict(SyncBankConflict conflict,
      {required bool overwrite}) async {
    final outcome = await _repository.resolveBankConflictDetailed(conflict,
        overwrite: overwrite);
    _lastConflictOutcome = outcome;
    final affected = outcome.affectedQuestions;
    _pendingConflicts.removeWhere((e) =>
        e.name == conflict.name && e.peerBankUid == conflict.peerBankUid);
    final base = overwrite
        ? '已覆盖「${conflict.name}」（$affected 题）'
        : '已增添「${conflict.name}」（$affected 题）';
    // 文案顺序刻意是「已完成」在前、「未能保留/被清空」在后：覆盖本身是
    // 成功操作，不能让用户误以为失败。空串（无任何损失）时不追加内容。
    final loss = outcome.lossSummary;
    _statusMessage = loss.isEmpty ? base : '$base；$loss';
    notifyListeners();
    onSyncApplied?.call();
    return affected;
  }

  /// 暂不处理：从待办里移除，本机数据保持不动。
  void dismissConflict(SyncBankConflict conflict) {
    _pendingConflicts.removeWhere((e) =>
        e.name == conflict.name && e.peerBankUid == conflict.peerBankUid);
    notifyListeners();
  }

  /// 本机在局域网里的全部候选 IPv4（排除 WSL/VMware/VPN/APIPA，按真实 Wi-Fi/以太网优先排序）
  Future<List<String>> localIpv4Candidates() async {
    try {
      final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      final entries = <({String name, String ip})>[];
      for (final ni in interfaces) {
        for (final addr in ni.addresses) {
          if (!addr.isLoopback) {
            entries.add((name: ni.name, ip: addr.address));
          }
        }
      }
      return SyncNetworkSelector.rankCandidates(entries, maxCount: 4);
    } catch (e) {
      DebugLogService.instance.log('SYNC', '取本机 IP 失败: $e');
      return const [];
    }
  }

  /// 本机在局域网里的首选 IPv4 地址（生成配对二维码时带上，对方扫完可立即同步）
  Future<String?> localIpv4() async {
    final list = await localIpv4Candidates();
    return list.isEmpty ? null : list.first;
  }

  /// 生成配对载荷：识别码 + 设备名 + 当前全部优先局域网地址（含主 IP 与备用候选 IP）。
  /// 切网后生成二维码前会自动确保服务端已监听当前真实网卡。
  Future<SyncPairPayload> buildPairPayload() async {
    await _server.ensureBoundToCurrentLan();
    final candidates = await localIpv4Candidates();
    return SyncPairPayload(
      code: _deviceCode,
      deviceName: await DeviceService.instance.deviceName,
      ip: candidates.isEmpty ? null : candidates.first,
      extraIps: candidates.length > 1 ? candidates.sublist(1) : const [],
      port: _server.port > 0 ? _server.port : null,
    );
  }

  /// 扫码配对：保存识别码与直连地址；若二维码带地址则依次快速尝试候选 IP 立即同步，
  /// 避免 Windows 多网卡时因单个虚拟 IP 死等 30 秒。
  Future<bool> pairFromScan(SyncPairPayload payload) async {
    applyPeerCode(payload.code);
    if (!payload.hasAddress) {
      // 没带地址：等 UDP 发现后自动同步（已配对即会触发）
      _statusMessage = '已配对，等对端被发现后自动同步';
      notifyListeners();
      return true;
    }
    final ips = payload.allIps;
    final port = payload.port!;
    final peerName =
        payload.deviceName.isEmpty ? ips.first : payload.deviceName;
    // 先记住首个直连地址作为兜底，后续任一候选 IP 连通后再更新为可用 IP
    _directIp = ips.first;
    _directPort = port;
    _directName = peerName;
    for (final ip in ips) {
      final peer = DiscoveredPeer(
        deviceId: 'scan:$ip:$port',
        deviceName: peerName,
        ip: ip,
        port: port,
        lastSeen: DateTime.now(),
      );
      final ok = await syncWith(peer, source: '扫码');
      if (ok) {
        _directIp = ip;
        _directPort = port;
        _directName = peerName;
        return true;
      }
      // 只有网络不可达/超时/拒绝时才继续试下一个候选 IP；身份码错/403 无需重试
      if (_lastErrorCode != SyncErrorCode.connectTimeout &&
          _lastErrorCode != SyncErrorCode.connectionRefused &&
          _lastErrorCode != SyncErrorCode.networkUnreachable) {
        break;
      }
    }
    return false;
  }

  Future<void> _autoSyncWith(DiscoveredPeer peer) async {
    if (_syncing) return;
    // 未配对（没输入对端识别码）时绝不自动同步
    if (!paired) return;
    final now = _clock();
    final last = _lastAutoSyncAt[peer.deviceId];
    if (last != null && now.difference(last) < autoSyncCooldown) {
      return; // 冷却期内，等下次发现事件
    }
    _lastAutoSyncAt[peer.deviceId] = now;
    await syncWith(peer, source: '自动');
  }

  /// 手动「立即同步」：对已发现设备 + 已记住的直连地址（若有）逐一同步。
  /// 返回 (尝试数, 成功数)
  Future<(int, int)> manualSync() async {
    await _server.ensureBoundToCurrentLan();
    // 未配对时明确提示错误码，而不是静默什么都不做
    if (!paired) {
      _lastErrorCode = SyncErrorCode.notPaired;
      _statusMessage = SyncErrorCode.notPaired.format();
      notifyListeners();
      return (0, 0);
    }
    final targets = List<DiscoveredPeer>.from(_discovery.peers);
    if (hasDirectPeer) {
      final alreadyIncluded = targets.any(
        (p) => p.ip == _directIp && p.port == _directPort,
      );
      if (!alreadyIncluded) {
        targets.add(DiscoveredPeer(
          deviceId: 'direct:$_directIp:$_directPort',
          deviceName: _directName.isEmpty ? '$_directIp:$_directPort' : _directName,
          ip: _directIp!,
          port: _directPort!,
          lastSeen: DateTime.now(),
        ));
      }
    }
    if (targets.isEmpty) {
      _lastErrorCode = SyncErrorCode.noPeerFound;
      _statusMessage = SyncErrorCode.noPeerFound.format();
      notifyListeners();
      return (0, 0);
    }
    var ok = 0;
    for (final peer in targets) {
      final success = await syncWith(peer, source: '手动');
      if (success) ok++;
    }
    return (targets.length, ok);
  }

  /// 与单个对端同步：推送本机快照 → 对端合并并回传其快照 → 本机合并。
  /// 返回是否成功
  Future<bool> syncWith(DiscoveredPeer peer, {String source = '手动'}) async {
    if (_syncing) return false;
    // 识别码是硬门禁：没配对就不发请求
    if (!paired) {
      _lastErrorCode = SyncErrorCode.notPaired;
      _statusMessage = SyncErrorCode.notPaired.format();
      notifyListeners();
      return false;
    }
    _syncing = true;
    _lastErrorCode = null;
    _statusMessage = '正在与 ${peer.deviceName}（${peer.ip}:${peer.port}）同步...';
    notifyListeners();
    var statusAlreadyExplained = false;
    try {
      if (!SyncCode.isAllowedLanIp(peer.ip) ||
          peer.port <= 0 ||
          peer.port > 65535) {
        throw SyncFailureException(
          SyncErrorCode.invalidAddress,
          '${peer.ip}:${peer.port}',
        );
      }

      // ① 推送任何数据前，先做无凭证挑战-响应握手验证对端身份（使用较短握手超时 8s）
      final (_, challengeNonce) = SyncCode.newSignatureStamp();
      final challengeUri = Uri(
        scheme: 'http',
        host: peer.ip,
        port: peer.port,
        path: '/sync/challenge',
        queryParameters: {'nonce': challengeNonce},
      );
      final challengeReq = http.Request('GET', challengeUri);
      final challengeResp = await _sendBounded(
        challengeReq,
        maxBytes: 64 * 1024,
        timeout: challengeTimeout,
      );
      if (challengeResp.statusCode == 403) {
        throw const SyncFailureException(
          SyncErrorCode.forbidden,
          '握手阶段被对端拒绝(403)',
        );
      }
      if (challengeResp.statusCode != 200) {
        throw SyncFailureException(
          SyncErrorCode.remoteHttpError,
          '握手 HTTP ${challengeResp.statusCode}',
        );
      }
      final dynamic challengeJson =
          jsonDecode(utf8.decode(challengeResp.bodyBytes));
      final serverNonce = challengeJson is Map
          ? (challengeJson['server_nonce'] as String? ?? '')
          : '';
      final rawProofs = challengeJson is Map ? challengeJson['proofs'] : null;
      final proofs = rawProofs is List
          ? rawProofs.whereType<String>().toList()
          : const <String>[];
      final rawRevoked =
          challengeJson is Map ? challengeJson['revoked_proofs'] : null;
      final revokedProofs = rawRevoked is List
          ? rawRevoked.whereType<String>().toList()
          : const <String>[];
      if (!SyncCode.verifyChallengeProof(
        code: _peerCode,
        clientNonce: challengeNonce,
        serverNonce: serverNonce,
        proofs: proofs,
      )) {
        // 若对端出示了该码对应的吊销 HMAC 证明，走 F5 明确告知用户「谁的临时码已作废」
        if (SyncCode.verifyChallengeProof(
          code: _peerCode,
          clientNonce: challengeNonce,
          serverNonce: serverNonce,
          proofs: revokedProofs,
        )) {
          _lastErrorCode = SyncErrorCode.tempCodeRevoked;
          if (_presentedOwnTempCode) {
            _onTempCodeInvalidated();
          } else {
            _onPeerTempCodeInvalidated();
          }
          _statusMessage = '[${SyncErrorCode.tempCodeRevoked.code}] $_statusMessage';
          statusAlreadyExplained = true;
          throw const SyncFailureException(SyncErrorCode.tempCodeRevoked);
        }
        throw const SyncFailureException(SyncErrorCode.challengeFailed);
      }

      // ② 对端已自证身份，才导出并发送本机快照
      final mySnapshot =
          await _repository.exportSnapshot(banksOnly: _banksOnly);
      final payload = utf8.encode(jsonEncode(mySnapshot));
      if (payload.length > SyncServer.maxBodyBytes) {
        throw SyncFailureException(
          SyncErrorCode.payloadTooLarge,
          '${(payload.length / 1048576).toStringAsFixed(1)}MB',
        );
      }
      final uri = Uri(
        scheme: 'http',
        host: peer.ip,
        port: peer.port,
        path: '/sync/exchange',
      );
      final (response, reqNonce) = await _sendSigned(
        method: 'POST',
        uri: uri,
        scope: _banksOnly ? 'banks' : 'full',
        payload: payload,
      );
      if (response.statusCode == 403) {
        if (response.headers['x-sync-temp-code'] == 'invalidated') {
          _lastErrorCode = SyncErrorCode.tempCodeRevoked;
          if (_presentedOwnTempCode) {
            _onTempCodeInvalidated();
          } else {
            _onPeerTempCodeInvalidated();
          }
          _statusMessage = '[${SyncErrorCode.tempCodeRevoked.code}] $_statusMessage';
          statusAlreadyExplained = true;
          throw const SyncFailureException(SyncErrorCode.tempCodeRevoked);
        }
        throw const SyncFailureException(
          SyncErrorCode.forbidden,
          '识别码或请求签名未通过校验',
        );
      }
      if (response.statusCode != 200) {
        throw SyncFailureException(
          SyncErrorCode.remoteHttpError,
          '交换 HTTP ${response.statusCode}',
        );
      }
      // ③ 校验服务端响应体签名，防止未认证响应或中途篡改投毒本地数据库
      final respSig =
          response.headers[SyncServer.responseSignatureHeader] ?? '';
      if (!SyncCode.verifyResponse(
        code: _peerCode,
        requestNonce: reqNonce,
        body: response.bodyBytes,
        presentedSignature: respSig,
      )) {
        throw const SyncFailureException(SyncErrorCode.badResponseSignature);
      }
      final dynamic parsed = jsonDecode(utf8.decode(response.bodyBytes));
      if (parsed is Map<String, dynamic>) {
        final found = <SyncBankConflict>[];
        final merged = await _repository.importSnapshot(
          parsed,
          conflictSink: found,
          banksOnly: _banksOnly,
        );
        _collectConflicts(found);
        if (merged > 0) onSyncApplied?.call();
      }
      // 同步成功后顺手记住这个可用地址，下次哪怕 UDP 被拦也能直接连上
      _directIp = peer.ip;
      _directPort = peer.port;
      _directName = peer.deviceName;
      _lastSyncAt = DateTime.now();
      _lastErrorCode = null;
      _statusMessage = '$source同步完成：${peer.deviceName}';
      DebugLogService.instance
          .log('SYNC', '与 ${peer.deviceName}(${peer.ip}:${peer.port}) 同步成功');
      return true;
    } catch (e) {
      final errCode = SyncNetworkSelector.classify(e);
      _lastErrorCode = errCode;
      if (!statusAlreadyExplained) {
        _statusMessage =
            '同步失败：${peer.deviceName}（${peer.ip}:${peer.port}）${describeSyncError(e)}';
      }
      DebugLogService.instance.log(
        'SYNC',
        '[${errCode.code}] 与 ${peer.deviceName}(${peer.ip}:${peer.port}) 同步失败: $e',
      );
      if (looksLikeNetworkFailure(e)) _discovery.forgetPeer(peer.deviceId);
      return false;
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }

  /// 发一个带 HMAC 签名的请求（P1-5）。
  ///
  /// 签名覆盖 `method|path|scope|timestamp|nonce|sha256(body)`，密钥由本机
  /// 出示给对端的码（[_peerCode]）派生。对端校验失败即 403，不会合并任何数据。
  Future<(http.Response, String)> _sendSigned({
    required String method,
    required Uri uri,
    required String scope,
    required List<int> payload,
  }) async {
    final (ts, nonce) = SyncCode.newSignatureStamp();
    final signature = SyncCode.signExchange(
      code: _peerCode,
      method: method,
      path: uri.path,
      scope: scope,
      timestamp: ts,
      nonce: nonce,
      body: payload,
    );
    final headers = <String, String>{
      SyncServer.codeHeader: _peerCode,
      SyncServer.scopeHeader: scope,
      SyncServer.signatureHeader: signature,
      SyncServer.timestampHeader: ts,
      SyncServer.nonceHeader: nonce,
    };
    if (method == 'GET') {
      final req = http.Request('GET', uri)..headers.addAll(headers);
      final resp = await _sendBounded(req, maxBytes: SyncServer.maxBodyBytes);
      return (resp, nonce);
    }
    headers['Content-Type'] = 'application/json; charset=utf-8';
    final req = http.Request('POST', uri)
      ..headers.addAll(headers)
      ..bodyBytes = payload;
    final response = await _sendBounded(req, maxBytes: SyncServer.maxBodyBytes);
    return (response, nonce);
  }

  /// 流式有界读取对端 HTTP 响应，防止恶意对端返回超大 body 耗尽内存。
  Future<http.Response> _sendBounded(
    http.Request req, {
    required int maxBytes,
    Duration timeout = exchangeTimeout,
  }) async {
    final streamed = await _client.send(req).timeout(timeout);
    final contentLength = streamed.contentLength;
    if (contentLength != null && contentLength > maxBytes) {
      final sub = streamed.stream.listen((_) {}, onError: (_) {});
      await sub.cancel();
      throw SyncFailureException(
        SyncErrorCode.payloadTooLarge,
        '对端响应超 ${(maxBytes / 1048576).toStringAsFixed(1)}MB 上限',
      );
    }
    final builder = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(timeout);
    await for (final chunk in streamed.stream.timeout(timeout)) {
      if (builder.length + chunk.length > maxBytes) {
        throw const SyncFailureException(
          SyncErrorCode.payloadTooLarge,
          '对端响应体积超限，已中止接收',
        );
      }
      builder.add(chunk);
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('sync response read timed out');
      }
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      headers: streamed.headers,
      request: req,
      isRedirect: streamed.isRedirect,
      persistentConnection: streamed.persistentConnection,
      reasonPhrase: streamed.reasonPhrase,
    );
  }

  /// 把同步失败翻成带标准错误码 `[SYNC-E0x]` 的**可操作**中文（状态栏用；日志仍保留原始异常）。
  @visibleForTesting
  static String describeSyncError(Object e) {
    if (e is SyncFailureException) {
      return e.userMessage;
    }
    final code = SyncNetworkSelector.classify(e);
    if (code == SyncErrorCode.unknown) {
      return code.format(_brief(e));
    }
    return code.format();
  }

  /// 是否属于「对端地址可能已失效」的网络类失败（决定要不要丢弃发现记录）。
  @visibleForTesting
  static bool looksLikeNetworkFailure(Object e) {
    if (e is SocketException || e is TimeoutException) return true;
    final s = '$e';
    return s.contains('SocketException') ||
        s.contains('ClientException') ||
        s.contains('TimeoutException') ||
        s.contains('Connection refused');
  }

  static String _brief(Object e) {
    final s = '$e';
    final first = s.split('\n').first;
    return first.length > 60 ? '${first.substring(0, 60)}...' : first;
  }

  Future<void> stop() async {
    if (_isAndroid()) {
      try {
        await _androidSyncChannel
            .invokeMethod('releaseMulticastLock')
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    await _discovery.stop();
    await _server.stop();
    // 关闭并置空：下次 start() 会重建（否则 stop→start 后必现
    // "Client is already closed"）
    _httpClient?.close();
    _httpClient = null;
    _beaconToken = '';
    _started = false;
  }
}

/// 计算 `/sync/challenge` 响应证明（纯函数，可在 [Isolate.run] 中安全执行）。
Map<String, dynamic> _computeChallengeProofs(
  List<String> codes,
  String? revoked,
  String clientNonce,
  String serverNonce,
) {
  final proofs = <String>[
    for (final code in codes)
      SyncCode.signChallenge(
        code: code,
        clientNonce: clientNonce,
        serverNonce: serverNonce,
      ),
  ];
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
}
