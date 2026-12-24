import 'dart:async';
import 'dart:io';

/// 局域网同步标准化错误码：UI 与调试日志统一展示 `[SYNC-E0x]`，
/// 看到错误码即可一眼判断故障落在配对、网络、握手、鉴权还是传输哪一层。
enum SyncErrorCode {
  /// E01: 尚未配对识别码
  notPaired('SYNC-E01', '未配对识别码', '请先扫码或输入对端识别码后再同步'),

  /// E02: 局域网内未发现设备且无直连地址
  noPeerFound('SYNC-E02', '未发现局域网设备', '确认两端连同一 Wi-Fi 且对端在前台，或手动填对端 IP:端口'),

  /// E03: 目标地址不在允许的局域网私网范围或端口无效
  invalidAddress('SYNC-E03', '对端地址无效', '仅支持局域网私网 IPv4 与有效端口，请重新扫码或核对 IP'),

  /// E04: TCP 连接或身份握手超时
  connectTimeout('SYNC-E04', '连接/握手超时', '请检查：1) 两端是否同一 Wi-Fi；2) Windows 防火墙是否放行猫卷；3) 手机/电脑是否开了代理或 VPN；4) 校园网是否开启 AP 隔离'),

  /// E05: 连接被拒绝（端口未监听）
  connectionRefused('SYNC-E05', '连接被拒绝', '请确认两端在同一 Wi-Fi 且对端猫卷处于前台运行状态，或重新扫码刷新端口'),

  /// E06: 网络不可达（不同网段 / 无路由）
  networkUnreachable('SYNC-E06', '网络不可达', '两端可能不在同一子网，或流量被 VPN / 热点隔离拦截'),

  /// E07: 挑战-响应身份握手未通过（码不匹配）
  challengeFailed('SYNC-E07', '配对身份校验失败', '识别码与对端不匹配，或连到了非目标设备，请重新配对'),

  /// E08: 临时码因失败次数过多已被作废
  tempCodeRevoked('SYNC-E08', '临时码已作废', '连续校验失败已触发保护，请在分享端重新生成临时码'),

  /// E09: 对端返回 403 拒绝请求（识别码 / 签名 / 时间偏差 / 跨网段）
  forbidden('SYNC-E09', '对端拒绝访问(403)', '请核对双方识别码、系统时间是否准确，且处于同一局域网'),

  /// E10: 服务端响应签名校验失败
  badResponseSignature('SYNC-E10', '响应签名异常', '对端返回数据校验未通过，已拒绝写入本地数据库'),

  /// E11: 同步数据超过 64MB 单次上限
  payloadTooLarge('SYNC-E11', '同步数据超限', '单次同步超过 64MB（通常因配图过多），请减少同步范围'),

  /// E12: 对端返回非 200 状态码或响应 JSON 损坏
  remoteHttpError('SYNC-E12', '对端服务异常', '对端返回异常状态或损坏数据，请重启对端猫卷后重试'),

  /// E13: 其他传输/本地启动异常
  unknown('SYNC-E13', '同步异常', '请导出调试日志并附带本错误码反馈排查');

  final String code;
  final String title;
  final String hint;

  const SyncErrorCode(this.code, this.title, this.hint);

  String format([String? detail]) {
    final extra = (detail == null || detail.trim().isEmpty)
        ? ''
        : '（${detail.trim()}）';
    return '[$code] $title$extra：$hint';
  }
}

/// 携带标准化 [SyncErrorCode] 的同步异常。
class SyncFailureException implements Exception {
  final SyncErrorCode errorCode;
  final String? detail;

  const SyncFailureException(this.errorCode, [this.detail]);

  String get userMessage => errorCode.format(detail);

  @override
  String toString() => userMessage;
}

/// 局域网网卡筛选与优先级评分：排除虚拟网卡 / VPN / APIPA，优先真实 Wi-Fi / 有线网卡。
class SyncNetworkSelector {
  static final RegExp _virtualNamePattern = RegExp(
    r'vethernet|wsl|hyper-?v|vmware|vmnet|virtualbox|vbox|docker|podman|'
    r'clash|mihomo|meta|sing-?box|v2ray|tun\d*|tap\d*|utun\d*|wg\d*|'
    r'tailscale|zerotier|hamachi|radmin|nordlynx|openvpn|wireguard|'
    r'bluetooth|蓝牙|npcap|loopback|teredo|isatap|dummy|rmnet|ccmni|pdp',
    caseSensitive: false,
  );

  static final RegExp _preferredLanNamePattern = RegExp(
    r'wi-?fi|wlan|en0|en1|eth\d*|以太网|无线|本地连接|lan',
    caseSensitive: false,
  );

  /// 是否为明确的虚拟/隧道/不可用局域网 IP（APIPA 169.254 / Fake-IP 198.18 / CGNAT 100.64）。
  static bool isExcludedIpv4(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return true;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    if (a == null || b == null) return true;
    if (a == 127) return true; // loopback
    if (a == 169 && b == 254) return true; // APIPA link-local
    if (a == 198 && (b == 18 || b == 19)) return true; // Clash/benchmark fake-IP
    if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT / Tailscale
    return false;
  }

  /// 是否为 RFC1918 私网 IPv4（10/8、172.16-31/12、192.168/16）。
  static bool isPrivateIpv4(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    final c = int.tryParse(parts[2]);
    final d = int.tryParse(parts[3]);
    if (a == null || b == null || c == null || d == null) return false;
    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    return false;
  }

  /// 对 `(接口名, IPv4)` 打分，分高优先：真实 Wi-Fi/以太网 > 普通私网 > 虚拟网卡。
  static int scoreInterface(String name, String ip) {
    if (isExcludedIpv4(ip) || !isPrivateIpv4(ip)) return -1000;
    var score = 0;
    final isVirtual = _virtualNamePattern.hasMatch(name);
    if (isVirtual) {
      score -= 100;
    } else if (_preferredLanNamePattern.hasMatch(name)) {
      score += 50;
    }
    if (ip.startsWith('192.168.')) {
      // VirtualBox 默认 192.168.56.x 略降权
      score += ip.startsWith('192.168.56.') ? 5 : 30;
    } else if (ip.startsWith('10.')) {
      score += 20;
    } else if (ip.startsWith('172.')) {
      // Windows WSL / Docker / Hyper-V 极常占用 172.x.x.1
      score += ip.endsWith('.1') ? -10 : 10;
    }
    if (ip.endsWith('.1') && isVirtual) {
      score -= 30;
    }
    return score;
  }

  /// 从已枚举的 `(name, ip)` 列表按优先级排序并返回去重后的候选局域网 IPv4（最多 [maxCount] 个）。
  static List<String> rankCandidates(
    Iterable<({String name, String ip})> entries, {
    int maxCount = 4,
  }) {
    final scored = <({String ip, int score})>[];
    final seen = <String>{};
    for (final e in entries) {
      if (!seen.add(e.ip)) continue;
      final s = scoreInterface(e.name, e.ip);
      if (s <= -500) continue;
      scored.add((ip: e.ip, score: s));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    // 若存在非虚拟网卡候选（score >= 0），剔除明显虚拟网卡（score < 0）避免污染二维码与扫描
    final real = scored.where((e) => e.score >= 0).toList();
    final pick = real.isNotEmpty ? real : scored;
    return pick.take(maxCount).map((e) => e.ip).toList();
  }

  /// 将底层异常归类为标准 [SyncErrorCode]。
  static SyncErrorCode classify(Object e) {
    if (e is SyncFailureException) return e.errorCode;
    final raw = '$e';
    final lower = raw.toLowerCase();
    if (e is TimeoutException ||
        lower.contains('timed out') ||
        lower.contains('timeout')) {
      return SyncErrorCode.connectTimeout;
    }
    if (lower.contains('connection refused') ||
        lower.contains('errno = 111') ||
        lower.contains('errno = 1225') ||
        lower.contains('目标计算机积极拒绝')) {
      return SyncErrorCode.connectionRefused;
    }
    if (e is SocketException ||
        raw.contains('SocketException') ||
        lower.contains('unreachable') ||
        lower.contains('no route') ||
        lower.contains('network is unreachable') ||
        lower.contains('host is down')) {
      return SyncErrorCode.networkUnreachable;
    }
    return SyncErrorCode.unknown;
  }
}
