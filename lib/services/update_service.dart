import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../utils/app_constants.dart';
import 'database_service.dart';
import 'debug_log_service.dart';

/// 线上更新元数据。
class AppUpdateInfo {
  const AppUpdateInfo({
    required this.version,
    required this.tag,
    required this.publishedAt,
    required this.title,
    required this.notes,
    required this.releasePageUrl,
    required this.websiteUrl,
    required this.downloads,
  });

  final String version;
  final String tag;
  final String publishedAt;
  final String title;
  final List<String> notes;
  final String releasePageUrl;
  final String websiteUrl;
  final Map<String, String> downloads;

  static const String defaultWebsiteUrl = 'https://maojuan.pages.dev/';
  static const String defaultReleaseBase =
      'https://github.com/laow07573-web/daimao-quiz-master/releases/tag/';

  factory AppUpdateInfo.fromVersionJson(Map<String, dynamic> map) {
    final rawVersion = (map['version']?.toString() ?? '').trim();
    final cleanVer = rawVersion.replaceFirst(RegExp(r'^[vV]'), '');
    final rawTag = (map['tag']?.toString() ?? 'v$cleanVer').trim();
    final tag = RegExp(r'^[vV]?[0-9]+\.[0-9]+\.[0-9]+(?:[+-][0-9A-Za-z._-]+)?$')
            .hasMatch(rawTag)
        ? rawTag
        : 'v$cleanVer';
    final publishedAt = (map['publishedAt']?.toString() ?? '').trim();
    final title = (map['title']?.toString() ?? '猫卷 $tag').trim();
    final rawNotes = map['notes'];
    final notes = <String>[];
    if (rawNotes is List) {
      for (final item in rawNotes) {
        final s = item.toString().trim();
        if (s.isNotEmpty) notes.add(s);
      }
    } else if (rawNotes is String && rawNotes.trim().isNotEmpty) {
      notes.addAll(_parseBodyToNotes(rawNotes));
    }
    final rawDl = map['downloads'];
    final downloads = <String, String>{};
    if (rawDl is Map) {
      for (final entry in rawDl.entries) {
        final val = entry.value?.toString().trim() ?? '';
        if (val.isNotEmpty && UpdateService.isTrustedUpdateUrl(val)) {
          downloads[entry.key.toString()] = val;
        }
      }
    }
    final relUrl = (map['releasePageUrl'] as String? ?? '').trim();
    final webUrl = (map['websiteUrl'] as String? ?? '').trim();
    return AppUpdateInfo(
      version: cleanVer,
      tag: tag,
      publishedAt: publishedAt,
      title: title,
      notes: notes,
      releasePageUrl: UpdateService.isTrustedUpdateUrl(relUrl)
          ? relUrl
          : '$defaultReleaseBase$tag',
      websiteUrl: UpdateService.isTrustedUpdateUrl(webUrl)
          ? webUrl
          : defaultWebsiteUrl,
      downloads: downloads,
    );
  }

  factory AppUpdateInfo.fromGitHubRelease(Map<String, dynamic> map) {
    final tag = (map['tag_name'] as String? ?? '').trim();
    final cleanVer = tag.replaceFirst(RegExp(r'^[vV]'), '');
    final name = (map['name'] as String? ?? '猫卷 $tag').trim();
    final rawDate = (map['published_at'] as String? ?? '').trim();
    final publishedAt = rawDate.length >= 10 ? rawDate.substring(0, 10) : rawDate;
    final body = (map['body'] as String? ?? '').trim();
    final htmlUrl = (map['html_url'] as String? ?? '').trim();
    final downloads = <String, String>{};
    final assets = map['assets'];
    if (assets is List) {
      for (final asset in assets) {
        if (asset is! Map) continue;
        final fileName = (asset['name'] as String? ?? '').toLowerCase();
        final url = (asset['browser_download_url'] as String? ?? '').trim();
        if (!UpdateService.isTrustedUpdateUrl(url)) continue;
        if (fileName.contains('android-arm64') && fileName.endsWith('.apk')) {
          downloads['androidArm64'] = url;
        } else if (fileName.contains('android-universal') &&
            fileName.endsWith('.apk')) {
          downloads['androidUniversal'] = url;
        } else if (fileName.contains('windows-setup') &&
            fileName.endsWith('.exe')) {
          downloads['windowsSetup'] = url;
        } else if (fileName.contains('windows-portable') &&
            fileName.endsWith('.zip')) {
          downloads['windowsPortable'] = url;
        }
      }
    }
    return AppUpdateInfo(
      version: cleanVer,
      tag: tag.isNotEmpty ? tag : 'v$cleanVer',
      publishedAt: publishedAt,
      title: name,
      notes: _parseBodyToNotes(body),
      releasePageUrl: UpdateService.isTrustedUpdateUrl(htmlUrl)
          ? htmlUrl
          : '$defaultReleaseBase$tag',
      websiteUrl: defaultWebsiteUrl,
      downloads: downloads,
    );
  }

  static List<String> _parseBodyToNotes(String body) {
    final out = <String>[];
    for (final rawLine in body.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('### 下载') || line.startsWith('### 校验值')) break;
      if (line.startsWith('```') || line.startsWith('|')) continue;
      if (line.startsWith('## ')) continue;
      if (line.startsWith('### ')) {
        out.add('【${line.substring(4).trim()}】');
        continue;
      }
      final cleaned = line
          .replaceFirst(RegExp(r'^[-*•]\s+'), '')
          .replaceAll('**', '')
          .replaceAll('`', '')
          .trim();
      if (cleaned.isNotEmpty) out.add(cleaned);
      if (out.length >= 24) break;
    }
    return out;
  }

  /// 选择当前平台推荐的直链下载地址（未命中或域名未通过校验时回落官网）。
  String preferredDownloadUrl({bool? isAndroid, bool? isWindows}) {
    final useAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    final useWindows = isWindows ?? (!kIsWeb && Platform.isWindows);
    String? candidate;
    if (useAndroid) {
      candidate = downloads['androidArm64'] ?? downloads['androidUniversal'];
    } else if (useWindows) {
      candidate = downloads['windowsSetup'] ?? downloads['windowsPortable'];
    }
    if (candidate != null && UpdateService.isTrustedUpdateUrl(candidate)) {
      return candidate;
    }
    if (UpdateService.isTrustedUpdateUrl(websiteUrl)) return websiteUrl;
    return defaultWebsiteUrl;
  }
}

enum UpdateCheckStatus { available, ignored, upToDate, error }

class UpdateCheckResult {
  const UpdateCheckResult({
    required this.status,
    required this.currentVersion,
    this.info,
    this.errorMessage,
    this.wasIgnored = false,
  });

  final UpdateCheckStatus status;
  final String currentVersion;
  final AppUpdateInfo? info;
  final String? errorMessage;
  final bool wasIgnored;
}

/// 应用内版本检测服务（纯 Dart + 原生安全 HTTPS 跳转，无额外第三方插件依赖）。
class UpdateService {
  UpdateService({
    http.Client? client,
    String? currentVersion,
    Future<String?> Function()? readIgnoredVersion,
    Future<void> Function(String version)? writeIgnoredVersion,
    Future<void> Function()? deleteIgnoredVersion,
    Duration requestTimeout = const Duration(seconds: 6),
  })  : _client = client,
        _currentVersionOverride = currentVersion,
        _readIgnored = readIgnoredVersion,
        _writeIgnored = writeIgnoredVersion,
        _deleteIgnored = deleteIgnoredVersion,
        _timeout = requestTimeout;

  static final UpdateService instance = UpdateService();

  static const String ignoredVersionKey = 'ignored_update_version';
  static const MethodChannel _androidBrowserChannel =
      MethodChannel('com.flashcard.app/browser');
  static const MethodChannel _windowsWindowChannel =
      MethodChannel('flashcard/window');

  static const List<String> updateEndpoints = [
    'https://maojuan.pages.dev/version.json',
    'https://laow07573-web.github.io/daimao-quiz-master/version.json',
    'https://api.github.com/repos/laow07573-web/daimao-quiz-master/releases/latest',
  ];

  static const Set<String> _trustedHosts = {
    'maojuan.pages.dev',
    'laow07573-web.github.io',
    'github.com',
  };

  static const String _trustedGithubPrefix =
      '/laow07573-web/daimao-quiz-master/releases/';
  static const String _trustedPagesPrefix = '/daimao-quiz-master/';

  @visibleForTesting
  static bool disableAutoCheckInTests = true;

  static bool get shouldSkipAutoCheck =>
      disableAutoCheckInTests &&
      Platform.environment.containsKey('FLUTTER_TEST');

  final http.Client? _client;
  final String? _currentVersionOverride;
  final Future<String?> Function()? _readIgnored;
  final Future<void> Function(String version)? _writeIgnored;
  final Future<void> Function()? _deleteIgnored;
  final Duration _timeout;

  String get currentVersion => _currentVersionOverride ?? kAppVersion;

  /// 解析语义化版本 `(major, minor, patch)`，兼容 `v2.0.3.25` / `2.0.3+25` / `v2.0.3`。
  static (int major, int minor, int patch)? parseSemver(String raw) {
    final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
    final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(cleaned);
    if (m == null) return null;
    final major = int.tryParse(m.group(1)!);
    final minor = int.tryParse(m.group(2)!);
    final patch = int.tryParse(m.group(3)!);
    if (major == null || minor == null || patch == null) return null;
    return (major, minor, patch);
  }

  /// 标准化为 `major.minor.patch` 字符串（供忽略版本精确比对）。
  static String? normalizeVersion(String raw) {
    final parsed = parseSemver(raw);
    if (parsed == null) return null;
    return '${parsed.$1}.${parsed.$2}.${parsed.$3}';
  }

  /// 判断 [remote] 是否严格高于 [current]。
  static bool isNewerVersion(String remote, String current) {
    final r = parseSemver(remote);
    final c = parseSemver(current);
    if (r == null || c == null) return false;
    if (r.$1 != c.$1) return r.$1 > c.$1;
    if (r.$2 != c.$2) return r.$2 > c.$2;
    return r.$3 > c.$3;
  }

  /// 严格校验更新/下载链接：仅允许官方域名与受控路径的 HTTPS 地址，
  /// 禁止 userinfo、非 443 端口、反斜杠、空白与非 ASCII 字符。
  static bool isTrustedUpdateUrl(String url) {
    if (url.isEmpty || url.length > 512) return false;
    if (!url.startsWith('https://')) return false;
    if (url.contains('\\')) return false;
    if (RegExp(r'[^\x21-\x7E]').hasMatch(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    if (uri.scheme != 'https') return false;
    if (uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    final host = uri.host.toLowerCase();
    if (!_trustedHosts.contains(host)) return false;
    if (host == 'github.com' && !uri.path.startsWith(_trustedGithubPrefix)) {
      return false;
    }
    if (host == 'laow07573-web.github.io' &&
        !uri.path.startsWith(_trustedPagesPrefix)) {
      return false;
    }
    return true;
  }

  Future<String?> getIgnoredVersion() async {
    try {
      final readFn = _readIgnored;
      final raw = readFn != null
          ? await readFn()
          : await DatabaseService.instance.getSetting(ignoredVersionKey);
      if (raw == null || raw.trim().isEmpty) return null;
      return normalizeVersion(raw) ?? raw.trim();
    } catch (_) {
      return null;
    }
  }

  Future<void> ignoreVersion(String version) async {
    final normalized = normalizeVersion(version) ?? version.trim();
    if (normalized.isEmpty) return;
    final writeFn = _writeIgnored;
    if (writeFn != null) {
      await writeFn(normalized);
      return;
    }
    await DatabaseService.instance.setSetting(ignoredVersionKey, normalized);
  }

  Future<void> clearIgnoredVersion() async {
    final delFn = _deleteIgnored;
    if (delFn != null) {
      await delFn();
      return;
    }
    await DatabaseService.instance.deleteSetting(ignoredVersionKey);
  }

  /// 使用原生通道在系统浏览器打开受信任的 HTTPS 更新地址。
  /// 返回 true 表示已成功唤起浏览器；false 表示当前平台不支持或唤起失败（UI 应降级复制链接）。
  Future<bool> openUpdateUrl(String url) async {
    if (!isTrustedUpdateUrl(url)) return false;
    try {
      if (Platform.isAndroid) {
        final ok = await _androidBrowserChannel.invokeMethod<bool>(
          'openExternalUrl',
          <String, Object>{'url': url},
        );
        return ok ?? false;
      }
      if (Platform.isWindows) {
        final ok = await _windowsWindowChannel.invokeMethod<bool>(
          'openExternalUrl',
          <String, Object>{'url': url},
        );
        return ok ?? false;
      }
    } catch (e) {
      DebugLogService.instance.log('UPDATE', '打开外部链接失败: $e');
    }
    return false;
  }

  /// 依次探测主官网 / GitHub Pages / GitHub Releases API 检查新版本。
  Future<UpdateCheckResult> checkForUpdate({bool manual = false}) async {
    final ownClient = _client == null;
    final client = _client ?? http.Client();
    AppUpdateInfo? fetched;

    try {
      for (final endpoint in updateEndpoints) {
        try {
          final isGithubApi = endpoint.contains('api.github.com');
          final headers = <String, String>{
            'Accept': isGithubApi
                ? 'application/vnd.github+json'
                : 'application/json',
            'User-Agent': 'MaoJuan/$currentVersion',
          };
          final response = await client
              .get(Uri.parse(endpoint), headers: headers)
              .timeout(_timeout);
          if (response.statusCode != 200) {
            continue;
          }
          // 防御重定向降级至非 HTTPS 或非预期主机
          final finalUri = response.request?.url;
          if (finalUri != null && finalUri.scheme != 'https') {
            continue;
          }
          if (response.bodyBytes.length > 512 * 1024) {
            continue;
          }
          final body = utf8.decode(response.bodyBytes, allowMalformed: true);
          final decoded = jsonDecode(body);
          if (decoded is! Map<String, dynamic>) {
            continue;
          }
          final info = isGithubApi
              ? AppUpdateInfo.fromGitHubRelease(decoded)
              : AppUpdateInfo.fromVersionJson(decoded);
          if (parseSemver(info.version) == null) {
            continue;
          }
          fetched = info;
          break;
        } catch (e) {
          DebugLogService.instance.log('UPDATE', '端点 $endpoint 检查失败: $e');
        }
      }
    } finally {
      if (ownClient) client.close();
    }

    if (fetched == null) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: currentVersion,
        errorMessage: '无法连接更新服务器，请检查网络或稍后重试',
      );
    }

    final displayCur = normalizeVersion(currentVersion) != null
        ? 'v${normalizeVersion(currentVersion)}'
        : currentVersion;

    if (!isNewerVersion(fetched.version, currentVersion)) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.upToDate,
        currentVersion: displayCur,
        info: fetched,
      );
    }

    final ignored = await getIgnoredVersion();
    final remoteNorm = normalizeVersion(fetched.version);
    final isIgnored = ignored != null &&
        remoteNorm != null &&
        ignored == remoteNorm;

    if (!manual && isIgnored) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.ignored,
        currentVersion: displayCur,
        info: fetched,
        wasIgnored: true,
      );
    }

    return UpdateCheckResult(
      status: UpdateCheckStatus.available,
      currentVersion: displayCur,
      info: fetched,
      wasIgnored: isIgnored,
    );
  }
}
