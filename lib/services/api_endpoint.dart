import 'dart:convert';
import 'dart:io';

/// API 地址归一化 + 连通性诊断（v1.28）
///
/// 用户常直接粘贴服务商给的「基址」，写法五花八门：
///   https://api.deepseek.com
///   https://api.deepseek.com/v1
///   https://api.deepseek.com/v1/chat/completions
///   https://dashscope.aliyuncs.com/compatible-mode/v1
///   https://xxx.com/api/v1
/// 本工具统一解析为可用的 `/chat/completions` 端点，
/// 从而兼容官方 API 与绝大多数第三方（OpenAI 兼容协议）订阅。
class ApiEndpoint {
  const ApiEndpoint._();

  /// 兜底端点（与 AppSettings.defaultApiEndpoint 保持一致）
  static const String fallback =
      'https://api.deepseek.com/v1/chat/completions';

  /// 归一化为 chat/completions 端点。
  ///
  /// 规则（按序匹配，命中即停）：
  /// 1. 空 → 兜底端点
  /// 2. 已以 `/chat/completions` 结尾 → 原样
  /// 3. 以 `/completions` 结尾 → 替换为 `/chat/completions`
  /// 4. 以版本段结尾（`/v1`、`/v2`、`/v1beta`…）或 `/openai` /
  ///    `/compatible-mode` 结尾 → 追加 `/chat/completions`
  /// 5. 其他非空路径 → 追加 `/v1/chat/completions`（OpenAI 兼容惯例）
  ///
  /// 无 scheme 时补 `https://`；尾部斜杠会被去掉。
  static Uri resolve(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return Uri.parse(fallback);
    if (!s.contains('://')) s = 'https://$s';
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    final uri = Uri.tryParse(s);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        (uri.scheme == 'http' && !_isLoopbackHost(uri.host)) ||
        _isBlockedMetadataOrLinkLocalHost(uri.host)) {
      return Uri.parse(fallback);
    }

    final path = uri.path;
    final lower = path.toLowerCase();

    String newPath;
    if (lower.isEmpty || lower == '/') {
      newPath = '/v1/chat/completions';
    } else if (lower.endsWith('/chat/completions')) {
      newPath = path;
    } else if (lower.endsWith('/completions')) {
      newPath =
          '${path.substring(0, path.length - '/completions'.length)}/chat/completions';
    } else if (_endsWithBaseSegment(lower)) {
      newPath = '$path/chat/completions';
    } else {
      newPath = '$path/v1/chat/completions';
    }
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: newPath,
    );
  }

  static String _normalizeHost(String host) {
    var h = host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']') && h.length >= 2) {
      h = h.substring(1, h.length - 1);
    }
    final pct = h.indexOf('%');
    if (pct >= 0) {
      h = h.substring(0, pct);
    }
    while (h.endsWith('.')) {
      h = h.substring(0, h.length - 1);
    }
    return h;
  }

  static bool _isLoopbackHost(String host) {
    final h = _normalizeHost(host);
    if (h == 'localhost' || h == '::1' || h == '0:0:0:0:0:0:0:1') return true;
    final m = RegExp(r'^127\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(h);
    if (m == null) return false;
    for (var i = 1; i <= 3; i++) {
      final octet = int.tryParse(m.group(i)!);
      if (octet == null || octet > 255) return false;
    }
    return true;
  }

  static bool _isBlockedIpv4Bytes(List<int> b) {
    if (b.length != 4) return false;
    // 0.0.0.0/8 (unspecified)
    if (b[0] == 0) return true;
    // 169.254.0.0/16 (cloud IMDS / link-local)
    if (b[0] == 169 && b[1] == 254) return true;
    // 100.100.100.200 (Alibaba Cloud metadata)
    if (b[0] == 100 && b[1] == 100 && b[2] == 100 && b[3] == 200) return true;
    return false;
  }

  static bool _isBlockedMetadataOrLinkLocalHost(String host) {
    final h = _normalizeHost(host);
    if (h == '0.0.0.0' ||
        h == '::' ||
        h == '0:0:0:0:0:0:0:0' ||
        h == 'metadata.google.internal' ||
        h == 'metadata') {
      return true;
    }
    if (h.startsWith('169.254.') ||
        h.startsWith('fe80:') ||
        h.startsWith('fd00:ec2:')) {
      return true;
    }
    final addr = InternetAddress.tryParse(h);
    if (addr != null) {
      final raw = addr.rawAddress;
      if (addr.type == InternetAddressType.IPv4) {
        return _isBlockedIpv4Bytes(raw);
      }
      if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
        // :: (all zeros)
        if (raw.every((x) => x == 0)) return true;
        // fe80::/10 (IPv6 link-local: fe80..febf)
        if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true;
        // fd00:ec2::254 (AWS IPv6 IMDS)
        if (raw[0] == 0xfd &&
            raw[1] == 0x00 &&
            raw[2] == 0x0e &&
            raw[3] == 0xc2 &&
            raw[14] == 0x02 &&
            raw[15] == 0x54) {
          return true;
        }
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        var isV4Mapped = true;
        for (var i = 0; i < 10; i++) {
          if (raw[i] != 0) {
            isV4Mapped = false;
            break;
          }
        }
        if (isV4Mapped && raw[10] == 0xff && raw[11] == 0xff) {
          return _isBlockedIpv4Bytes(raw.sublist(12, 16));
        }
      }
    }
    return false;
  }

  static bool _isSafeUri(Uri uri) {
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
    if (_isBlockedMetadataOrLinkLocalHost(uri.host)) return false;
    return uri.scheme == 'https' ||
        (uri.scheme == 'http' && _isLoopbackHost(uri.host));
  }

  /// 校验用户配置的端点是否安全（允许 HTTPS，仅回环地址允许 HTTP，禁止内网元数据与 userInfo）。
  static bool isSafeEndpoint(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return true;
    if (!s.contains('://')) s = 'https://$s';
    final uri = Uri.tryParse(s);
    return uri != null && _isSafeUri(uri);
  }

  /// 是否以「基址路径」结尾（版本段 / openai / compatible-mode 等）。
  ///
  /// v1.30：路径中间已经带版本段的也算基址——例如千帆 Token Plan 的
  /// `https://qianfan.baidubce.com/v2/tokenplan/personal`。旧规则只看结尾，
  /// 会把它拼成 `.../personal/v1/chat/completions`，请求直接 404
  /// （真机实测：导入第 1 块即报「AI服务返回错误 (404)」）。
  static bool _endsWithBaseSegment(String lowerPath) {
    if (RegExp(r'/v\d+[a-z]*(/|$)').hasMatch(lowerPath)) return true;
    return lowerPath.endsWith('/openai') ||
        lowerPath.endsWith('/compatible-mode') ||
        lowerPath.endsWith('/openai-compatible');
  }

  static bool _hostMatches(Uri uri, String domain) {
    final host = uri.host.toLowerCase();
    return host == domain || host.endsWith('.$domain');
  }

  /// 是否需要注入 OpenRouter 归因头（仅 HTTPS + 精确匹配域名或子域名）
  static bool isOpenRouter(Uri uri) =>
      uri.scheme == 'https' && _hostMatches(uri, 'openrouter.ai');

  /// opencode Zen/Go 网关（仅 HTTPS + 精确匹配域名或子域名）
  static bool isOpenCode(Uri uri) =>
      uri.scheme == 'https' && _hostMatches(uri, 'opencode.ai');

  /// DeepSeek 官方域名（仅 HTTPS + 精确匹配域名，防向非加密或第三方网关泄露 Key）
  static bool isDeepSeek(Uri uri) =>
      uri.scheme == 'https' && _hostMatches(uri, 'deepseek.com');

  /// 请求用的 User-Agent。
  ///
  /// 注意：部分网关（含 opencode Zen）明确要求使用「自有产品名」而非通用
  /// SDK/HTTP 库名（Dart 默认会发 `Dart/x.y (dart:io)`，可能被拒或限流）。
  static const String userAgent = 'MaoJuanQuiz/1.0';

  /// 供应商专用请求头（v1.28）。
  ///
  /// [sessionId] 为「同一次对话保持稳定」的标识，opencode 用它做路由与
  /// prompt 缓存优化。这里传入本机设备 ID（安装期内稳定），既满足要求
  /// 又能最大化缓存命中。
  static Map<String, String> vendorHeaders(Uri chatUri,
      {required String sessionId}) {
    if (isOpenCode(chatUri)) {
      return {
        'x-opencode-session': sessionId,
        'x-opencode-client': 'maojuan',
        'x-opencode-project': 'global',
        'User-Agent': userAgent,
      };
    }
    if (isOpenRouter(chatUri)) {
      return {
        // OpenRouter 建议携带来源标识（便于统计与限流豁免）
        'HTTP-Referer': 'https://github.com/maojuan-quiz',
        'X-Title': 'MaoJuan Quiz',
        'User-Agent': userAgent,
      };
    }
    return const {'User-Agent': userAgent};
  }

  /// 由 chat 端点推导「模型列表」端点（OpenAI 兼容的 `GET /models`）。
  ///
  /// 例：`https://opencode.ai/zen/go/v1/chat/completions`
  ///   → `https://opencode.ai/zen/go/v1/models`
  ///
  /// 很多第三方网关（含 opencode）都实现了该接口，用它可以让用户
  /// 直接选模型，避免手填错名字导致 400/422。
  static Uri modelsUrl(String rawEndpoint) {
    final chat = resolve(rawEndpoint);
    var p = chat.path;
    const suffix = '/chat/completions';
    if (p.endsWith(suffix)) {
      p = p.substring(0, p.length - suffix.length);
    }
    return chat.replace(path: '$p/models');
  }

  /// 余额查询地址：官方 DeepSeek 用专用接口，其余供应商按通用路径尝试
  ///
  /// 用 [Uri.replace] 只换 path，保留 scheme/host/**port**/userInfo——
  /// 旧实现重新 new Uri 丢了端口，自建/局域网网关（如 192.168.1.10:8000）
  /// 永远查不到余额。
  static Uri balanceUrl(Uri chatUri) =>
      chatUri.replace(path: '/user/balance');

  /// 把 HTTP 状态码翻译成用户能看懂的原因
  static String explainStatus(int status, String body) {
    final detail = _extractErrorMessage(body);
    final suffix = detail == null ? '' : '：$detail';
    switch (status) {
      case 400:
        return '请求被拒（400）$suffix';
      case 401:
        return 'API Key 无效或已过期（401）$suffix';
      case 402:
        return '余额不足或未开通（402）$suffix';
      case 403:
        return '无权限（403）$suffix';
      case 404:
        return '地址不对，接口不存在（404）$suffix';
      case 422:
        return '参数被拒（422），模型名称可能不对$suffix';
      case 429:
        return '请求过于频繁，请稍后重试（429）$suffix';
      default:
        if (status >= 500) return '服务端错误（$status），稍后重试$suffix';
        return '请求失败（$status）$suffix';
    }
  }

  /// 从响应体里提取服务商的错误说明（截断，避免过长）
  static String? _extractErrorMessage(String body) {
    if (body.trim().isEmpty) return null;
    try {
      final data = jsonDecode(body);
      final msg = data is Map
          ? (data['error'] is Map
              ? data['error']['message']
              : (data['message'] ?? data['error']))
          : null;
      if (msg == null) return null;
      var s = msg.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
      if (s.isEmpty) return null;
      if (s.length > 120) s = '${s.substring(0, 120)}…';
      return s;
    } catch (_) {
      var s = body.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (s.isEmpty) return null;
      if (s.length > 120) s = '${s.substring(0, 120)}…';
      return s;
    }
  }
}
