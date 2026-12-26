import 'sync_code.dart';

/// 同步配对二维码的载荷编解码（纯函数，无平台依赖）。
///
/// 用户要求：「长的字符串是根据设备码加密后生成的值，要支持复制或者直接生成
/// 一个二维码，另一台设备只要通过猫卷扫码就可以连上。」
///
/// 二维码只放**识别码 + 设备展示信息 + 当前地址**，不放任何学习数据：
///
/// ```text
/// maojuan-sync:1?code=ABCDEFGH12345678&name=小米15&ip=192.168.1.7&port=51630
/// ```
///
/// - `code` 必需：对端据此通过识别码门禁
/// - `name` 可选：扫码后给用户看一眼「连的是谁」
/// - `ip`/`port` 可选：带上就能扫完立即同步，不必等 UDP 发现（地址会随
///   DHCP 变化，所以它只是加速项，发现机制仍然是主力）
class SyncPairPayload {
  /// 协议前缀（避免扫到别的应用的二维码就乱连）
  static const String scheme = 'maojuan-sync';

  /// 载荷版本：将来改字段时用它做兼容判断
  static const int version = 1;

  final String code;
  final String deviceName;
  final String? ip;
  final List<String> extraIps;
  final int? port;

  const SyncPairPayload({
    required this.code,
    this.deviceName = '',
    this.ip,
    this.extraIps = const [],
    this.port,
  });

  /// 全部候选局域网 IP（主 IP 在前，去重且仅保留合法私网地址）
  List<String> get allIps {
    final out = <String>[];
    if (ip != null && SyncCode.isAllowedLanIp(ip!)) {
      out.add(ip!);
    }
    for (final e in extraIps) {
      if (SyncCode.isAllowedLanIp(e) && !out.contains(e)) {
        out.add(e);
      }
    }
    return out;
  }

  /// 是否带可用地址（带则扫码后可立即发起同步；仅允许合法局域网 IPv4 与有效端口）
  bool get hasAddress =>
      allIps.isNotEmpty &&
      port != null &&
      port! > 0 &&
      port! <= 65535;

  String encode() {
    final extras = extraIps
        .where((e) => e.isNotEmpty && e != ip && SyncCode.isAllowedLanIp(e))
        .toList();
    final params = <String, String>{
      'code': code,
      if (deviceName.isNotEmpty) 'name': deviceName,
      if (ip != null && ip!.isNotEmpty) 'ip': ip!,
      if (extras.isNotEmpty) 'ips': extras.join(','),
      if (port != null && port! > 0 && port! <= 65535) 'port': '$port',
    };
    final query = params.entries
        .map((e) =>
            '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    return '$scheme:$version?$query';
  }

  /// 解析扫码结果；不是本应用的配对码、缺少 code 或携带非法/公网地址时返回 null。
  static SyncPairPayload? decode(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    // 允许直接扫到裸识别码（用户手抄或用系统相机识别后粘贴）
    if (!text.startsWith('$scheme:')) {
      final bare = _normalizeBare(text);
      return bare == null ? null : SyncPairPayload(code: bare);
    }
    try {
      final rest = text.substring('$scheme:'.length);
      final qIndex = rest.indexOf('?');
      if (qIndex < 0) return null;
      final v = int.tryParse(rest.substring(0, qIndex));
      // 版本不认识就拒绝，避免误读未来格式
      if (v == null || v > version) return null;
      final params = Uri.splitQueryString(rest.substring(qIndex + 1));
      final code = (params['code'] ?? '').trim();
      if (code.isEmpty) return null;
      final rawPort = (params['port'] ?? '').trim();
      final port = rawPort.isEmpty ? null : int.tryParse(rawPort);
      if (rawPort.isNotEmpty && (port == null || port <= 0 || port > 65535)) {
        return null;
      }
      final ip = (params['ip'] ?? '').trim();
      if (ip.isNotEmpty && !SyncCode.isAllowedLanIp(ip)) {
        // 拒绝公网 IP、外部域名或 URI 注入串（防止扫码即外泄数据库 / SSRF）
        return null;
      }
      final rawExtras = (params['ips'] ?? '').trim();
      final extraIps = <String>[];
      const maxExtraIps = 6;
      const maxTotalSegments = 16;
      if (rawExtras.isNotEmpty) {
        final segments = rawExtras.split(',');
        if (segments.length > maxTotalSegments) return null;
        for (final seg in segments) {
          final cand = seg.trim();
          if (cand.isEmpty) continue;
          if (!SyncCode.isAllowedLanIp(cand)) return null;
          if (extraIps.length < maxExtraIps &&
              cand != ip &&
              !extraIps.contains(cand)) {
            extraIps.add(cand);
          }
        }
      }
      return SyncPairPayload(
        code: code,
        deviceName: (params['name'] ?? '').trim(),
        ip: ip.isEmpty ? null : ip,
        extraIps: extraIps,
        port: port,
      );
    } catch (_) {
      return null;
    }
  }

  /// 裸码（不含协议前缀）的宽松识别：临时码位数或 [SyncCode] 长码字符集。
  ///
  /// 2026-10-14（t4 余波收口）：临时码位数**引用 [SyncCode.tempCodeLength]
  /// 单一来源**，不再写死 6 —— t4 把临时码从 6 位改成 8 位后，这里曾漏改，
  /// 导致「不带 `maojuan-sync:1?` 前缀的裸 8 位码」解不出来（扫码宽松识别
  /// 路径退化）。以后改位数只需改 [SyncCode.tempCodeLength]。
  static String? _normalizeBare(String text) {
    final compact = text.replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase();
    if (compact.length == SyncCode.tempCodeLength &&
        int.tryParse(compact) != null) {
      return compact;
    }
    if (compact.length == SyncCode.codeLength &&
        RegExp(r'^[0-9A-HJKMNP-TV-Z]+$').hasMatch(compact)) {
      return compact;
    }
    return null;
  }
}
