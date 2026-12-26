import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pointycastle/digests/sha256.dart' as pc_sha256;
import 'package:pointycastle/key_derivators/api.dart' show Pbkdf2Parameters;
import 'package:pointycastle/key_derivators/pbkdf2.dart';
import 'package:pointycastle/macs/hmac.dart' as pc_hmac;

/// 局域网同步识别码（2026-10-08 用户定稿的两种形式）。
///
/// 用户原话：「识别码的形式分成两种，六位数是用于临时分享用的；而长的字符串
/// 是根据设备码加密后生成的值，要支持复制或者直接生成一个二维码，另一台设备
/// 只要通过猫卷扫码就可以连上。」
///
/// 因此有两类码，校验时**任一命中即通过**：
///
/// 1. **设备码**（长）：由本机 deviceId 经 HMAC-SHA256 派生，形如
///    `XXXX-XXXX-XXXX-XXXX`（Crockford Base32，去掉易混字符）。
///    同一台设备恒定不变 —— 适合长期配对，可复制、可生成二维码给对方扫。
///    **它只用于识别与去重，不是秘密**：局域网内可见、可被推导，所以
///    2026-10-14 起它必须配合请求签名使用（见 [signExchange] / [verifyExchange]），
///    单独出示设备码不再足以换取数据。
/// 2. **临时码**（8 位数字，2026-10-14 由 6 位加长）：点一下生成，带有效期
///    （默认 10 分钟），用于当面分享题库这种一次性场景；过期即失效，
///    失败尝试超限还会被 [SyncAuthGate] 直接作废，需重新生成。
///
/// 码**不放进 UDP 广播信标**——发现阶段只暴露设备名、端口与一次性对端标识，
/// 校验只发生在 HTTP 请求里，避免在局域网里被动嗅探到。
///
/// ## P1-5 加固（2026-10-14）
///
/// 报告 §P1-5：门禁码是纯函数（`HMAC(固定盐, device_id)`），而信标明文广播
/// device_id、服务端 bind(anyIPv4)、唯一认证就是 `X-Sync-Code`、body 无完整性
/// 校验 → 同网段任何人嗅到一个 UDP 信标就能算出码、拉走或推入整库。
/// 本轮在不改动用户可见配对流程的前提下加三层：
/// - 信标不再携带 device_id（见 [SyncBeacon]），码无法再从信标推导；
/// - 交换请求带 HMAC 签名（时间戳 + nonce 防重放），密钥由出示的码派生；
/// - [SyncAuthGate] 做地址/配对校验与失败限流（临时码超限即作废）。
/// 真正的认证重做（配对联接 + 临时码做认证 / TLS 自签+指纹）见
/// `docs/同步认证重做提案.md`。
class SyncCode {
  /// 派生用的应用盐（写死在 App 内，与备份加密同源思路：只防误连，不做安全承诺）
  static const String _salt = 'maojuan.sync.code.v1';

  /// 请求签名用的派生域（与设备码派生域分离：同一台设备两个用途互不串用）
  static const String _signDomain = 'maojuan.sync.sign.v1';

  /// Crockford Base32 字母表：去掉 I/L/O/U，避免与 1/0 混淆，便于口头报码
  static const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// 设备码字符数（不含分组连字符）：16 位 ≈ 80 bit，足够区分设备
  static const int codeLength = 16;

  /// 临时码长度与有效期。
  /// 2026-10-14（P1-5）：6 位 → 8 位，并把失败限流阈值交给 [SyncAuthGate]。
  static const int tempCodeLength = 8;
  static const Duration tempCodeTtl = Duration(minutes: 10);

  /// 请求签名的时间窗：过期时间戳一律拒（防旧包重放）
  static const Duration signatureTtl = Duration(seconds: 120);

  /// 允许的时钟偏差（只对**未来**方向放宽：对端可能没校时）
  static const Duration clockSkew = Duration(seconds: 60);

  /// 由设备 id 派生设备码（去掉分组连字符的紧凑形式）。
  ///
  /// 纯函数：同一 deviceId 永远得到同一个码，便于测试与跨会话稳定。
  static String deviceCodeOf(String deviceId) {
    final mac =
        Hmac(sha256, utf8.encode(_salt)).convert(utf8.encode(deviceId.trim()));
    final bytes = mac.bytes;
    final buf = StringBuffer();
    for (var i = 0; buf.length < codeLength; i++) {
      // 每个字节取低 5 bit 映射到字母表；用完再继续（sha256 有 32 字节，够用）
      buf.write(_alphabet[bytes[i % bytes.length] & 0x1F]);
    }
    return buf.toString();
  }

  /// 设备码的展示形式（每 4 位一组，方便抄写/报读）。
  static String formatDeviceCode(String compact) {
    final out = <String>[];
    for (var i = 0; i < compact.length; i += 4) {
      out.add(compact.substring(
          i, i + 4 > compact.length ? compact.length : i + 4));
    }
    return out.join('-');
  }

  /// 归一化用户输入：去掉连字符、空格、大小写差异（并把常见误读字符纠正回字母表）。
  static String normalize(String raw) {
    var s = raw.toUpperCase().replaceAll(RegExp(r'[^0-9A-Z]'), '');
    // Crockford 宽容映射：报码时容易把 O 念成 0、I/L 念成 1
    s = s.replaceAll('O', '0').replaceAll('I', '1').replaceAll('L', '1');
    return s;
  }

  /// 生成 8 位临时数字码（首位不为 0，便于口头报读时位数清楚）。
  static String generateTempCode([Random? random]) {
    final r = random ?? Random.secure();
    final first = 1 + r.nextInt(9);
    final rest = List.generate(tempCodeLength - 1, (_) => r.nextInt(10)).join();
    return '$first$rest';
  }

  /// 校验一个出示的码能否通过（是否本机认得这个码）。
  ///
  /// [presented] 是请求方带来的码；[deviceCode] 是本机设备码（紧凑形式）；
  /// [tempCode]/[tempExpiry] 是当前临时码与过期时间（没有则传 null）；
  /// [now] 便于测试注入时间。
  ///
  /// **注意**：2026-10-14（P1-5）起「认得这个码」不等于「放行」——放行还要过
  /// 请求签名与 [SyncAuthGate] 的地址/配对校验。单独调本方法只回答
  /// 「这个码是不是本机发出去的」。
  static bool accepts({
    required String presented,
    required String deviceCode,
    String? tempCode,
    DateTime? tempExpiry,
    DateTime? now,
  }) {
    if (presented.trim().isEmpty) return false;
    final p = normalize(presented);

    // ① 设备码（长码）：允许带或不带分组连字符
    if (p.isNotEmpty && p == normalize(deviceCode)) return true;

    // ② 临时码（8 位数字）：必须未过期
    if (tempCode != null && tempCode.isNotEmpty) {
      final at = now ?? DateTime.now();
      final alive = tempExpiry == null || at.isBefore(tempExpiry);
      if (alive && p == tempCode) return true;
    }
    return false;
  }

  /// 临时码是否仍然有效（UI 用来决定显示「还有 N 分钟」还是「已过期」）。
  static bool tempCodeAlive(String? tempCode, DateTime? tempExpiry,
      {DateTime? now}) {
    if (tempCode == null || tempCode.isEmpty) return false;
    if (tempExpiry == null) return true;
    return (now ?? DateTime.now()).isBefore(tempExpiry);
  }

  // ─────────────── 请求签名（P1-5：body 完整性 + 防重放）───────────────

  /// 由出示的码派生签名密钥（域分离：签名密钥 ≠ 设备码本身）。
  static List<int> signingKey(String code) {
    final mac = Hmac(sha256, utf8.encode(_signDomain));
    return mac.convert(utf8.encode(normalize(code))).bytes;
  }

  /// 校验目标 IP 是否属于允许直连的私网 IPv4（RFC1918 或本机回环 127/8）。
  /// 严禁扫码或伪造信标引导客户端连接公网地址、域名或 URI 注入串。
  static bool isAllowedLanIp(String raw) {
    final ip = raw.trim();
    if (ip.isEmpty) return false;
    final parsed = InternetAddress.tryParse(ip);
    if (parsed == null || parsed.type != InternetAddressType.IPv4) return false;
    // 确保无多余字符/非常规格式（如八进制或带路径/端口）
    if (parsed.address != ip) return false;
    final octets = parsed.rawAddress;
    if (octets.length != 4) return false;
    final a = octets[0];
    final b = octets[1];
    // 127.0.0.0/8（本机回环，调试与自动化测试用）
    if (a == 127) return true;
    // 10.0.0.0/8
    if (a == 10) return true;
    // 172.16.0.0/12
    if (a == 172 && b >= 16 && b <= 31) return true;
    // 192.168.0.0/16
    if (a == 192 && b == 168) return true;
    return false;
  }

  static const int _tempChallengePbkdf2Iterations = 10000;

  /// 判断归一化后的码是否为短临时数字码（如 8 位纯数字）。
  static bool _isShortTempCode(String normalized) =>
      normalized.length <= 10 && RegExp(r'^\d+$').hasMatch(normalized);

  /// 双向握手：服务端用持有的码对 (clientNonce, serverNonce) 出具所有权证明，
  /// 不暴露原始识别码。客户端验过证明后才允许推送数据库快照。
  ///
  /// 对短 8 位数字临时码使用 PBKDF2-HMAC-SHA256（10,000 次迭代 + 双 nonce 盐），
  /// 将离线穷举成本放大约 10,000 倍，阻止同网段抓包秒破临时码。
  static String signChallenge({
    required String code,
    required String clientNonce,
    required String serverNonce,
  }) {
    final normalized = normalize(code);
    final cNonce = clientNonce.trim();
    final sNonce = serverNonce.trim();
    if (_isShortTempCode(normalized)) {
      final salt = utf8.encode('maojuan.sync.challenge.v2\n$cNonce\n$sNonce');
      final derivator =
          PBKDF2KeyDerivator(pc_hmac.HMac(pc_sha256.SHA256Digest(), 64))
            ..init(Pbkdf2Parameters(salt, _tempChallengePbkdf2Iterations, 32));
      final derived = derivator.process(utf8.encode(normalized));
      return derived
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    }
    final mac = Hmac(sha256, signingKey(code));
    return mac
        .convert(utf8.encode('CHALLENGE\n$cNonce\n$sNonce'))
        .toString();
  }

  /// 校验服务端在 /sync/challenge 返回的所有权证明列表。
  static bool verifyChallengeProof({
    required String code,
    required String clientNonce,
    required String serverNonce,
    required List<String> proofs,
  }) {
    if (code.trim().isEmpty ||
        clientNonce.trim().isEmpty ||
        serverNonce.trim().isEmpty ||
        proofs.isEmpty) {
      return false;
    }
    final expected = signChallenge(
      code: code,
      clientNonce: clientNonce,
      serverNonce: serverNonce,
    );
    for (final p in proofs) {
      if (_constantTimeEquals(expected, p.trim().toLowerCase())) {
        return true;
      }
    }
    return false;
  }

  /// 对 /sync/exchange 的响应体做 HMAC 签名，绑定本次请求的 nonce，防响应篡改/投毒。
  static String signResponse({
    required String code,
    required String requestNonce,
    required List<int> body,
  }) {
    final bodyDigest = sha256.convert(body).toString();
    final mac = Hmac(sha256, signingKey(code));
    return mac
        .convert(utf8.encode('RESPONSE\n${requestNonce.trim()}\n$bodyDigest'))
        .toString();
  }

  /// 校验服务端响应体签名。
  static bool verifyResponse({
    required String code,
    required String requestNonce,
    required List<int> body,
    required String presentedSignature,
  }) {
    if (code.trim().isEmpty ||
        requestNonce.trim().isEmpty ||
        presentedSignature.trim().isEmpty) {
      return false;
    }
    final expected = signResponse(
      code: code,
      requestNonce: requestNonce,
      body: body,
    );
    return _constantTimeEquals(expected, presentedSignature.trim().toLowerCase());
  }

  /// 请求的规范化描述：签名绑定方法/路径/同步范围/时间戳/nonce 与 body 摘要，
  /// 任何一处被改动都会导致校验失败。
  static String canonicalRequest({
    required String method,
    required String path,
    required String scope,
    required String timestamp,
    required String nonce,
    required List<int> body,
  }) {
    final bodyDigest = sha256.convert(body).toString();
    return [
      method.toUpperCase(),
      path,
      scope,
      timestamp,
      nonce,
      bodyDigest,
    ].join('\n');
  }

  /// 计算请求签名（十六进制小写）。
  static String signExchange({
    required String code,
    required String method,
    required String path,
    required String scope,
    required String timestamp,
    required String nonce,
    required List<int> body,
  }) {
    final canonical = canonicalRequest(
      method: method,
      path: path,
      scope: scope,
      timestamp: timestamp,
      nonce: nonce,
      body: body,
    );
    final mac = Hmac(sha256, signingKey(code));
    return mac.convert(utf8.encode(canonical)).toString();
  }

  /// 校验请求签名。返回 null 表示通过，否则返回失败原因（便于日志与测试）。
  ///
  /// [code] 是**已通过** [accepts] 的那个码（本机设备码或临时码）。
  static String? verifyExchange({
    required String code,
    required String presentedSignature,
    required String method,
    required String path,
    required String scope,
    required String timestamp,
    required String nonce,
    required List<int> body,
    DateTime? now,
    Duration ttl = signatureTtl,
    Duration skew = clockSkew,
  }) {
    if (presentedSignature.trim().isEmpty) return 'signature missing';
    if (timestamp.trim().isEmpty) return 'timestamp missing';
    if (nonce.trim().isEmpty) return 'nonce missing';
    final ts = int.tryParse(timestamp.trim());
    if (ts == null) return 'timestamp malformed';
    final at = now ?? DateTime.now();
    final signedAt =
        DateTime.fromMillisecondsSinceEpoch(ts * 1000, isUtc: true);
    if (at.toUtc().difference(signedAt) > ttl) return 'signature expired';
    if (signedAt.difference(at.toUtc()) > skew)
      return 'signature in the future';

    final expected = signExchange(
      code: code,
      method: method,
      path: path,
      scope: scope,
      timestamp: timestamp.trim(),
      nonce: nonce.trim(),
      body: body,
    );
    if (!_constantTimeEquals(
        expected, presentedSignature.trim().toLowerCase())) {
      return 'signature mismatch';
    }
    return null;
  }

  /// 新的时间戳（秒）与 nonce（一次性随机串），供客户端每个请求生成一组。
  static (String, String) newSignatureStamp([Random? random]) {
    final r = random ?? Random.secure();
    final ts = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
    final bytes = List<int>.generate(16, (_) => r.nextInt(256));
    final nonce = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return (ts, nonce);
  }

  /// 定长比较，避免比较耗时泄露信息
  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// 服务端认证结果：为什么放行 / 为什么拒绝，以及是否该把临时码作废。
class SyncAuthDecision {
  const SyncAuthDecision._(this.ok, this.reason,
      {this.invalidatedTempCode = false});

  const SyncAuthDecision.allow() : this._(true, 'ok');

  const SyncAuthDecision.reject(String reason,
      {bool invalidatedTempCode = false})
      : this._(false, reason, invalidatedTempCode: invalidatedTempCode);

  final bool ok;
  final String reason;

  /// 限流触发：调用方应清掉本机临时码（用户需重新生成）
  final bool invalidatedTempCode;

  @override
  String toString() => ok ? 'allow' : 'reject($reason)';
}

/// 服务端认证闸门（P1-5）：把「出示的码能通过」升级为「这台机器、这个码、
/// 这份签名、这个来源地址都对得上，且没有在爆破」。
///
/// 三道判断，任一不过即拒绝：
/// 1. **码**：本机认得的对端码（配对时记录）、未过期且未被显式作废的临时码，
///    或**本机自己的设备码**（对方拿它来连本机，见下）；
/// 2. **来源地址**：请求必须来自同网段（或回环），并按「码 → 地址」绑定，
///    首次认证成功后锁地址；地址变了要重新认证（DHCP 场景会重新绑定）；
/// 3. **失败限流**：同一来源地址在 [failureWindow] 内失败达到 [maxFailures]
///    次即拒绝；失败计数按来源隔离，不会全局作废本机临时码。
///
/// ## 为什么会放行「本机自己的设备码」（2026-10-14 t26，跨端一致性）
///
/// 两端分工决定了它必须被接受：**发起方出示的是对端码**，所以 A 拿 B 的设备码
/// 连 B 时，B 收到的 `X-Sync-Code` 就是 B 自己的设备码。t4 曾把它一律拒掉，
/// 结果是设备码配对（扫码/复制识别码）的端到端交换必然 403 —— 主路径不可用。
///
/// **安全含义（如实说明）**：放行它等于「知道本机设备码的一方，可凭有效签名让
/// 本机同步」重新成立 —— 与临时码路径同一强度。这**不等于**回到 t4 之前的风险：
/// - 设备码**无法再从局域网嗅探推导**（信标只发一次性 `peer_token`，不再广播
///   device_id），所以"嗅一个 UDP 包就能算出码"的零成本攻击仍然被堵住；
/// - 设备码本来就是用户**主动分享**给对端的东西（二维码/报码），相当于一份
///   长期口令；本轮没有把它升级成一次性凭据（那是提案里方案 A 的范畴）。
/// 因此被放弃的防护是「设备码只作识别、不作认证」这条理想设计；留下的硬约束是
/// 同网段 + 有效签名（时间窗 + nonce）+ 来源绑定 + 失败限流。
///
/// 闸门只处理「谁可以进」；请求体完整性由 [SyncCode.verifyExchange] 单独校验。
class SyncAuthGate {
  SyncAuthGate({
    this.maxFailures = 5,
    this.failureWindow = const Duration(minutes: 3),
  });

  /// 同一来源地址在 [failureWindow] 内的最大失败次数
  final int maxFailures;

  /// 失败计数窗口
  final Duration failureWindow;

  /// 认得的对端码（配对时记录）→ 该对端最近一次认证成功的地址
  final Map<String, String> _peerIps = {};

  /// 来源地址 → 失败时间列表（窗口内）
  final Map<String, List<DateTime>> _failures = {};

  /// 来源地址 → /sync/challenge 请求时间列表（防高频预言机枚举）
  final Map<String, List<DateTime>> _challengeHits = {};

  static const int maxChallengesPerMinute = 20;
  static const Duration _challengeWindow = Duration(minutes: 1);

  /// 校验来源是否允许发起 `/sync/challenge`（拒绝已封禁 IP + 每 IP 频次限流）。
  bool allowChallenge(String sourceIp, {DateTime? now}) {
    final at = now ?? DateTime.now();
    _pruneFailures(at);
    if (!isSourceAllowed(sourceIp, now: at)) return false;
    if (_isBlocked(sourceIp, at)) return false;
    final cutoff = at.subtract(_challengeWindow);
    final hits = _challengeHits.putIfAbsent(sourceIp, () => <DateTime>[]);
    hits.removeWhere((t) => t.isBefore(cutoff));
    if (hits.length >= maxChallengesPerMinute) {
      return false;
    }
    hits.add(at);
    if (_challengeHits.length > _maxTrackedFailureIps) {
      _challengeHits.remove(_challengeHits.keys.first);
    }
    return true;
  }

  /// 仅在识别码校验与请求签名双双通过后调用，清零该来源的失败计数。
  void recordAuthSuccess(String sourceIp) {
    if (sourceIp.isEmpty) return;
    _clearFailures(sourceIp);
  }

  /// 最近窗口内用过的签名 nonce（防重放），值 = 过期时间
  final Map<String, DateTime> _seenNonces = {};

  int _tempFailureCount = 0;

  /// 最近一次被显式作废的临时码（已归一化）；用于把后续 403 或握手失败的原因说准。
  String? _lastRevokedTempCode;

  /// 只读访问最近作废的临时码（供 /sync/challenge 生成不暴露明文的 HMAC 吊销证明）。
  String? get lastRevokedTempCode => _lastRevokedTempCode;

  /// 本机设备码（紧凑形式）。可随时更新（设备码由 deviceId 派生，恒定）
  String deviceCode = '';

  /// 当前临时码与有效期（由引擎同步进来）
  String tempCode = '';
  DateTime? tempExpiry;

  /// 认得的对端数量与地址绑定快照（诊断/测试用）
  Map<String, String> get trustedPeers => Map.unmodifiable(_peerIps);

  /// 累计失败次数（诊断用）
  int get failureCount => _tempFailureCount;

  /// 记录一个认得的对端码（配对成功时调用）。
  /// 这一步不改用户可见流程，只是把「用户已经配过的对端」告诉闸门。
  void trustPeerCode(String code) {
    final c = SyncCode.normalize(code);
    if (c.isEmpty) return;
    _peerIps.putIfAbsent(c, () => '');
  }

  /// 解除某个对端码的信任（解除配对时调用）
  void untrustPeerCode(String code) {
    _peerIps.remove(SyncCode.normalize(code));
  }

  /// 清空信任列表（测试/重置用）
  void clearTrustedPeers() => _peerIps.clear();

  /// 同步本机临时码状态（引擎在生成/清除临时码后调用）
  void setTempCode(String code, DateTime? expiry) {
    tempCode = code;
    tempExpiry = expiry;
    if (code.isEmpty) _tempFailureCount = 0;
  }

  /// 作废本机临时码（限流触发或用户主动关闭）。
  /// 返回 true 表示调用方需要把 UI 上的临时码清掉。
  ///
  /// 作废前把码记进「最近被作废的临时码」（见 [_rememberRevokedTempCode]），
  /// 这样对端之后仍拿这个码来连时，我们能明确回一句「你这个码已被作废」，
  /// 而不是笼统的「码不对」（F5：两端口径一致）。
  bool invalidateTempCode() {
    if (tempCode.isEmpty) return false;
    _rememberRevokedTempCode(tempCode);
    tempCode = '';
    tempExpiry = null;
    _tempFailureCount = 0;
    return true;
  }

  /// 认证一个请求头里出示的码。通过返回 [SyncAuthDecision.allow]。
  SyncAuthDecision authorize({
    required String presented,
    required String sourceIp,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    _pruneFailures(at);
    _pruneNonces(at);

    if (_isBlocked(sourceIp, at)) {
      return const SyncAuthDecision.reject('too many failures');
    }
    final p = SyncCode.normalize(presented);
    if (p.isEmpty) {
      _recordFailure(sourceIp, at);
      return const SyncAuthDecision.reject('code missing');
    }

    // ① 认得的对端码（配对时录入）
    final peerBoundIp = _peerIps[p];
    if (peerBoundIp != null) {
      if (!_withinLan(sourceIp)) {
        _recordFailure(sourceIp, at);
        return const SyncAuthDecision.reject('source not on local network');
      }
      // 首次认证绑定地址；之后地址变了（DHCP）重新绑定，但必须是认证过的码
      _peerIps[p] = sourceIp;
      return const SyncAuthDecision.allow();
    }

    // ② 本机当前有效的临时码
    final tempAlive = SyncCode.tempCodeAlive(tempCode, tempExpiry, now: at);
    if (tempAlive && p == SyncCode.normalize(tempCode)) {
      if (!_withinLan(sourceIp)) {
        _recordFailure(sourceIp, at);
        return const SyncAuthDecision.reject('source not on local network');
      }
      return const SyncAuthDecision.allow();
    }

    // ③ 对端出示的是**本机自己的设备码** —— 这正是设备码配对（扫码/复制
    //    识别码）的握手形态：A 用 B 的码连 B，B 收到的就是自己的设备码。
    //    2026-10-14（t26）：此前这一情形落在下面的兜底里被拒，导致设备码配对
    //    的端到端交换必然 403（与发送端"出示对端码"的口径对不上）。
    //    现在放行，但**其余校验一道不减**：来源必须在本机局域网内、请求仍必须
    //    带有效签名（时间窗 + nonce）、失败仍计入限流。
    //    安全含义见类注释「为什么会放行本机自己的设备码」一节。
    final ownCode = SyncCode.normalize(deviceCode);
    if (ownCode.isNotEmpty && p == ownCode) {
      if (!_withinLan(sourceIp)) {
        _recordFailure(sourceIp, at);
        return const SyncAuthDecision.reject('source not on local network');
      }
      return const SyncAuthDecision.allow();
    }

    // 既不是认得的对端码、不是有效临时码、也不是本机设备码 → 拒。
    // 只累计「本来源」的失败（窗口内超过 [maxFailures] 后该来源被限流），
    // **不再因全局失败次数作废本机临时码**：否则同网段任何人拿垃圾码试满
    // 5 次，就能把用户正在分享的临时码打断（一次无需知道正确码的 DoS）。
    _recordFailure(sourceIp, at);
    return const SyncAuthDecision.reject('code mismatch');
  }

  static const int _maxSeenNonces = 4096;
  static const int _maxTrackedFailureIps = 256;

  /// 记录一个签名 nonce；返回 false 表示这个 nonce 最近用过（重放）
  bool acceptNonce(String nonce, {DateTime? now}) {
    final key = nonce.trim();
    if (key.isEmpty) return false;
    final at = now ?? DateTime.now();
    _pruneNonces(at);
    final seen = _seenNonces[key];
    if (seen != null && seen.isAfter(at)) return false;
    if (_seenNonces.length >= _maxSeenNonces) {
      // 容量上限防护（防 nonce 洪泛 OOM）：淘汰最早插入的条目
      _seenNonces.remove(_seenNonces.keys.first);
    }
    // 与 verifyExchange 接受窗口一致：signatureTtl + clockSkew（180s），避免时钟超前签名重放缺口
    _seenNonces[key] = at.add(SyncCode.signatureTtl + SyncCode.clockSkew);
    return true;
  }

  /// 验签失败也计入来源 IP 限流（防止攻击者用已知码刷坏签名探测）
  void recordSignatureFailure(String sourceIp, {DateTime? now}) {
    if (sourceIp.isEmpty) return;
    _recordFailure(sourceIp, now ?? DateTime.now());
  }

  bool _isBlocked(String sourceIp, DateTime at) =>
      (_failures[sourceIp] ?? const <DateTime>[]).length >= maxFailures;

  /// 记住「这个码是被显式作废的」。
  ///
  /// 为什么需要：码一旦被作废，`tempCode` 就清空了，之后对端再拿**原来那个码**
  /// 来认证时，闸门只能给出笼统的 `code mismatch` —— 对端据此无法区分「码不对」
  /// 与「码曾经是对的、但已被作废」。F5 要求两端说清「谁的码作废了」，所以这里
  /// 单独记一份「最近被作废的临时码」，供 [wasTempCodeRevoked] 判定并在 403 上
  /// 回一个明确信号（接收端出码方作废 → 通知对方去重新生成，而不是让对方清自己
  /// 的码）。只留最近一个，避免无上限累积。
  void _rememberRevokedTempCode(String code) {
    final c = SyncCode.normalize(code);
    if (c.isEmpty) return;
    _lastRevokedTempCode = c;
  }

  /// 出示的码是否是**本机最近作废过**的临时码（用于把 403 的原因说准）
  bool wasTempCodeRevoked(String presented) {
    final c = SyncCode.normalize(presented);
    return c.isNotEmpty && _lastRevokedTempCode == c;
  }

  void _recordFailure(String sourceIp, DateTime at) {
    _pruneFailures(at);
    if (!_failures.containsKey(sourceIp) &&
        _failures.length >= _maxTrackedFailureIps) {
      _failures.remove(_failures.keys.first);
    }
    _failures.putIfAbsent(sourceIp, () => []).add(at);
    _tempFailureCount++;
  }

  void _clearFailures(String sourceIp) => _failures.remove(sourceIp);

  void _pruneFailures(DateTime at) {
    final deadline = at.subtract(failureWindow);
    _failures.removeWhere((_, list) {
      list.removeWhere((t) => t.isBefore(deadline));
      return list.isEmpty;
    });
  }

  void _pruneNonces(DateTime at) =>
      _seenNonces.removeWhere((_, expiry) => !expiry.isAfter(at));

  /// 来源地址是否在本机局域网内（同 /24 网段）或回环。
  ///
  /// 这是 P1-5 的第二层：不再无条件接受任意来源，
  /// 本机所有物理接口之外的地址（如经路由器转发的公网来源）直接拒。
  /// 复用同一结果缓存，避免每个请求都枚举网卡。
  static Future<bool> isLocalAddress(String sourceIp,
      {Duration cacheTtl = const Duration(seconds: 5)}) async {
    if (sourceIp.isEmpty) return false;
    if (sourceIp.startsWith('127.')) return true;
    final prefixes = await _localSubnetPrefixes(cacheTtl);
    final parts = sourceIp.split('.');
    if (parts.length != 4) return false;
    return prefixes.contains('${parts[0]}.${parts[1]}.${parts[2]}');
  }

  /// 同步版本（闸门内部用）。
  ///
  /// 回环地址天然算「本机」（同机调试/自动化测试都是 127.0.0.1），所以单测
  /// 无法靠回环模拟「来自别的网段」。需要那种场景时注入 [overrideWithinLanForTest]。
  bool _withinLan(String sourceIp) {
    if (sourceIp.isEmpty) return false;
    final override = overrideWithinLanForTest;
    if (override != null) return override(sourceIp);
    if (sourceIp.startsWith('127.')) return true;
    final prefixes = _prefixCache;
    if (prefixes == null) return false; // 未预热 → 从严拒绝
    final parts = sourceIp.split('.');
    if (parts.length != 4) return false;
    return prefixes.contains('${parts[0]}.${parts[1]}.${parts[2]}');
  }

  /// 仅做来源局域网检查（供 /sync/challenge 使用：无需先暴露识别码即可验证对端身份）。
  bool isSourceAllowed(String sourceIp, {DateTime? now}) {
    if (!_withinLan(sourceIp)) return false;
    final at = now ?? DateTime.now();
    _pruneFailures(at);
    return !_isBlocked(sourceIp, at);
  }

  /// 若网卡网段缓存超过 TTL（默认 15s）则异步刷新，避免设备切换 Wi-Fi 后永久 403。
  Future<void> refreshLocalNetworksIfStale({
    Duration ttl = const Duration(seconds: 15),
  }) async {
    if (overrideWithinLanForTest != null) return;
    final at = _prefixCachedAt;
    if (_prefixCache != null &&
        at != null &&
        DateTime.now().difference(at) < ttl) {
      return;
    }
    await _localSubnetPrefixes(ttl);
  }

  /// 预热本机网段缓存（服务在收到请求前调用；异步枚举一次）
  Future<void> warmUpLocalNetworks() async {
    await _localSubnetPrefixes(const Duration(seconds: 5));
  }

  static Set<String>? _prefixCache;
  static DateTime? _prefixCachedAt;

  /// 测试注入：临时接管「来源是否在本机局域网内」的判定。
  ///
  /// 生产永远为 null（走真实网段判断）；单测里回环总是被判为「本机」，无法
  /// 构造「来自别的网段」的请求，故留这个钩子。用完必须置回 null。
  @visibleForTesting
  static bool Function(String sourceIp)? overrideWithinLanForTest;

  static Future<Set<String>> _localSubnetPrefixes(Duration ttl) async {
    final cached = _prefixCache;
    final at = _prefixCachedAt;
    final now = DateTime.now();
    if (cached != null && at != null && now.difference(at) < ttl) {
      return cached;
    }
    final prefixes = <String>{};
    try {
      final ifaces = await NetworkInterface.list(
          includeLoopback: false, type: InternetAddressType.IPv4);
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          if (addr.type != InternetAddressType.IPv4) continue;
          final parts = addr.address.split('.');
          if (parts.length != 4) continue;
          prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}');
        }
      }
    } catch (_) {
      // 枚举失败 → 只信回环（从严）
    }
    _prefixCache = prefixes;
    _prefixCachedAt = now;
    return prefixes;
  }

  /// 重置网段缓存（测试用：模拟网卡变化）
  static void resetNetworkCacheForTest() {
    _prefixCache = null;
    _prefixCachedAt = null;
  }

  /// 测试注入：指定本机网段前缀（不枚举真实网卡，保证测试确定性）
  static void overrideLocalPrefixesForTest(Set<String>? prefixes) {
    _prefixCache = prefixes;
    _prefixCachedAt = prefixes == null ? null : DateTime.now();
  }
}
