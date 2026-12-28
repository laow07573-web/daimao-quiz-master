import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import 'ai_service.dart' show AIParseCancellationToken;
import 'api_endpoint.dart';
import 'debug_log_service.dart';

/// 统一的云端文件解析 / OCR 异常（面向用户的可恢复错误文案）。
class OnlineFileParseException implements Exception {
  final String message;
  OnlineFileParseException(this.message);

  @override
  String toString() => 'OnlineFileParseException: $message';
}

/// F6 统一多通道在线文件解析 / OCR 服务。
///
/// 支持四条通道：
/// - [OnlineOcrProvider.deepseek]：`POST https://api.deepseek.com/v1/tools/ocr`
///   （瞬时识别不留存文件，multipart 仅允许 `purpose` 与 `file` 两字段且 `purpose` 在前）
/// - [OnlineOcrProvider.moonshot]：Kimi `POST /v1/files` (`file-extract`)
///   → 轮询 `GET /v1/files/{id}` → `GET /v1/files/{id}/content` → `DELETE`
/// - [OnlineOcrProvider.zhipu]：智谱 BigModel 免费 Lite 异步解析
///   `POST /files/parser/create` → 轮询 `GET /files/parser/result/{taskId}/text`
/// - [OnlineOcrProvider.custom]：自定义 OpenAI `file-extract` 兼容通道
class OnlineFileParseService {
  static const _uploadTimeout = Duration(seconds: 120);
  static const _uploadBodyTimeout = Duration(seconds: 30);
  static const _deepseekResponseTimeout = Duration(seconds: 210);
  static const _pollTimeout = Duration(seconds: 30);
  static const _downloadTimeout = Duration(seconds: 120);
  static const _deleteTimeout = Duration(seconds: 15);
  static const _testTimeout = Duration(seconds: 15);
  static const _maxConsecutiveTransientErrors = 10;
  static const _maxResponseBytes = 32 * 1024 * 1024;

  final OnlineOcrProvider provider;
  final String apiKey;
  final String customBaseUrl;
  final Duration pollInterval;
  final Duration maxPollDuration;
  final http.Client _client;
  final bool _ownsClient;

  OnlineFileParseService({
    required this.provider,
    required this.apiKey,
    this.customBaseUrl = '',
    http.Client? client,
    this.pollInterval = const Duration(seconds: 3),
    this.maxPollDuration = const Duration(seconds: 300),
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null;

  Map<String, String> get _headers => {
        'Authorization': 'Bearer ${apiKey.trim()}',
        'Accept': 'application/json',
        'User-Agent': ApiEndpoint.userAgent,
      };

  /// 归一化自定义兼容通道基址，并校验安全性（HTTPS 或本机回环）。
  static Uri normalizeCustomBaseUrl(String raw) {
    var s = raw.trim();
    if (s.isEmpty || !ApiEndpoint.isSafeEndpoint(s)) {
      throw OnlineFileParseException(
        '自定义在线解析地址不安全或格式无效（仅支持 HTTPS 或本机回环地址）',
      );
    }
    if (!s.contains('://')) s = 'https://$s';
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) {
      throw OnlineFileParseException(
        '自定义在线解析地址不安全或格式无效（仅支持 HTTPS 或本机回环地址）',
      );
    }
    var path = uri.path;
    final lower = path.toLowerCase();
    if (lower.endsWith('/chat/completions')) {
      path = path.substring(0, path.length - '/chat/completions'.length);
    } else if (lower.endsWith('/files')) {
      path = path.substring(0, path.length - '/files'.length);
    }
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path.isEmpty) {
      path = '/v1';
    }
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: path,
    );
  }

  /// 将各服务商 HTTP 错误码翻译为清晰中文排障文案（不泄露 Key）。
  static String formatHttpError(
    String providerLabel,
    int status,
    String rawBody, {
    String? secretKey,
  }) {
    final detail = _extractErrorDetail(rawBody, secretKey: secretKey);
    final detailSuffix = detail == null ? '' : '（$detail）';
    return switch (status) {
      400 => '$providerLabel 请求参数被拒（HTTP 400）$detailSuffix',
      401 => '$providerLabel API Key 无效或已过期（HTTP 401）$detailSuffix',
      402 => '$providerLabel 账户余额不足或未开通（HTTP 402）$detailSuffix',
      403 => '$providerLabel 无权访问该接口（HTTP 403）$detailSuffix',
      404 => '$providerLabel 接口地址不存在（HTTP 404），请检查地址或通道设置$detailSuffix',
      408 => '$providerLabel 上传或请求超时（HTTP 408），请检查网络后重试$detailSuffix',
      413 => '$providerLabel 文件体积超出服务端限制（HTTP 413）$detailSuffix',
      429 => '$providerLabel 请求过于频繁或触发限流（HTTP 429），请稍后重试$detailSuffix',
      550 ||
      520 ||
      522 ||
      524 =>
        '网关与源站连接中断（HTTP $status），可能因文件过大、格式不兼容或上游波动；建议重试或切换通道$detailSuffix',
      _ when status >= 500 =>
        '$providerLabel 服务端异常（HTTP $status），请稍后重试或切换通道$detailSuffix',
      _ => '$providerLabel 请求失败（HTTP $status）$detailSuffix',
    };
  }

  static String? _extractErrorDetail(String rawBody, {String? secretKey}) {
    final trimmed = rawBody.trim();
    if (trimmed.isEmpty) return null;
    String? candidate;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map) {
          candidate = (err['message'] ?? err['msg'] ?? err['code'])?.toString();
        } else if (err != null) {
          candidate = err.toString();
        } else {
          candidate = (decoded['message'] ?? decoded['msg'])?.toString();
        }
      }
    } catch (_) {
      // 忽略 HTML 错误页，避免弹窗刷屏
      if (!trimmed.startsWith('<')) {
        candidate = trimmed;
      }
    }
    if (candidate == null) return null;
    var cleaned = candidate.replaceAll(RegExp(r'\s+'), ' ').trim();
    final secret = secretKey?.trim() ?? '';
    if (secret.length >= 6) {
      cleaned = cleaned.replaceAll(secret, '[REDACTED]');
    }
    if (cleaned.isEmpty) return null;
    return cleaned.length > 160 ? '${cleaned.substring(0, 160)}…' : cleaned;
  }

  /// 上传文档/图片并提取纯文本或 Markdown。
  Future<String> extractText(
    File file, {
    void Function(String)? onStatus,
    AIParseCancellationToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    if (apiKey.trim().isEmpty) {
      throw OnlineFileParseException('${provider.label} 未配置 API Key');
    }
    if (!file.existsSync()) {
      throw OnlineFileParseException('待解析文件不存在');
    }
    final sizeBytes = file.lengthSync();
    if (sizeBytes <= 0) {
      throw OnlineFileParseException('待解析文件为空');
    }
    final maxBytes = provider.maxFileSizeBytes;
    if (sizeBytes > maxBytes) {
      final sizeMb = (sizeBytes / (1024 * 1024)).toStringAsFixed(1);
      final maxMb = (maxBytes / (1024 * 1024)).toStringAsFixed(0);
      throw OnlineFileParseException(
        '文件大小 ${sizeMb}MB 超过 ${provider.label} 上限（${maxMb}MB），请压缩拆分或切换通道',
      );
    }

    final fileName = file.path.split(RegExp(r'[\\/]')).last;
    DebugLogService.instance.log(
      'ONLINE_OCR',
      'start: provider=${provider.name} file=$fileName size=$sizeBytes',
    );

    return switch (provider) {
      OnlineOcrProvider.deepseek => _extractViaDeepSeekOcr(
          file,
          onStatus: onStatus,
          cancelToken: cancelToken,
        ),
      OnlineOcrProvider.moonshot => _extractViaOpenAiFiles(
          Uri.parse(provider.defaultBaseUrl),
          file,
          onStatus: onStatus,
          cancelToken: cancelToken,
        ),
      OnlineOcrProvider.custom => _extractViaOpenAiFiles(
          normalizeCustomBaseUrl(customBaseUrl),
          file,
          onStatus: onStatus,
          cancelToken: cancelToken,
        ),
      OnlineOcrProvider.zhipu => _extractViaZhipuParser(
          file,
          onStatus: onStatus,
          cancelToken: cancelToken,
        ),
    };
  }

  /// 轻量连通性校验（不上传文件，不消耗文档解析费用）。
  Future<(bool, String)> testConnection() async {
    if (apiKey.trim().isEmpty) {
      return (false, '请先填写 API Key');
    }
    final Uri uri;
    try {
      uri = switch (provider) {
        OnlineOcrProvider.deepseek =>
          Uri.parse('https://api.deepseek.com/models'),
        OnlineOcrProvider.moonshot =>
          Uri.parse('https://api.moonshot.cn/v1/files?limit=1'),
        OnlineOcrProvider.zhipu =>
          Uri.parse('https://open.bigmodel.cn/api/paas/v4/models'),
        OnlineOcrProvider.custom =>
          _appendPath(normalizeCustomBaseUrl(customBaseUrl), '/files'),
      };
    } on OnlineFileParseException catch (e) {
      return (false, e.message);
    }

    try {
      final (code, body) = await _sendTextRequest(
        'GET',
        uri,
        timeout: _testTimeout,
        timeoutMessage: '${provider.label} 连接测试超时，请检查网络',
      );
      if (code == 200) {
        return (true, '${provider.label} 连接正常，密钥有效');
      }
      return (
        false,
        formatHttpError(provider.label, code, body, secretKey: apiKey),
      );
    } on OnlineFileParseException catch (e) {
      return (false, e.message);
    } on TimeoutException {
      return (false, '${provider.label} 连接测试超时，请检查网络');
    } catch (e) {
      return (false, '${provider.label} 连接测试失败：${e.runtimeType}');
    }
  }

  // ── 通道 1：DeepSeek 官方瞬时 OCR ──────────────────────────────────────────

  Future<String> _extractViaDeepSeekOcr(
    File file, {
    void Function(String)? onStatus,
    AIParseCancellationToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    onStatus?.call('上传至 DeepSeek OCR 并识别...');

    final req = http.MultipartRequest(
      'POST',
      Uri.parse('https://api.deepseek.com/v1/tools/ocr'),
    )..followRedirects = false;
    req.headers.addAll(_headers);
    // 官方要求：仅允许 purpose 和 file 两个字段，且 purpose 必须在 file 之前
    req.fields['purpose'] = 'text_recognition';
    req.files.add(await http.MultipartFile.fromPath('file', file.path));

    final streamed = await _awaitWithCancel(
      _client.send(req).timeout(
            _uploadTimeout,
            onTimeout: () => throw OnlineFileParseException('上传至 DeepSeek OCR 超时'),
          ),
      cancelToken,
    );
    _rejectRedirect(streamed);
    // 识别期间 DeepSeek 会持续流式输出空白/换行保活，最后才输出 JSON
    final raw = await _readStreamUtf8(
      streamed,
      timeout: _deepseekResponseTimeout,
      cancelToken: cancelToken,
      timeoutMessage: '等待 DeepSeek OCR 识别超时（${_deepseekResponseTimeout.inSeconds} 秒）',
    );
    if (streamed.statusCode != 200) {
      DebugLogService.instance
          .log('ONLINE_OCR', 'deepseek ocr http=${streamed.statusCode}');
      throw OnlineFileParseException(
        formatHttpError(provider.label, streamed.statusCode, raw,
            secretKey: apiKey),
      );
    }

    final decoded = _tryDecodeMap(raw.trim());
    if (decoded == null) {
      throw OnlineFileParseException('DeepSeek OCR 返回了无效的 JSON 响应');
    }

    final pagesRaw = decoded['pages'];
    String extracted = '';
    if (pagesRaw is List) {
      final pageItems = <Map<String, dynamic>>[];
      for (final item in pagesRaw) {
        if (item is Map) {
          pageItems.add(Map<String, dynamic>.from(item));
        }
      }
      pageItems.sort((a, b) {
        final ai = (a['index'] as num?)?.toInt() ?? 0;
        final bi = (b['index'] as num?)?.toInt() ?? 0;
        return ai.compareTo(bi);
      });
      extracted = pageItems
          .map((p) => (p['text'] as String? ?? '').trim())
          .where((t) => t.isNotEmpty)
          .join('\n\n');
    }
    if (extracted.isEmpty) {
      final fallback = decoded['text'] ?? decoded['content'];
      if (fallback is String) {
        extracted = fallback.trim();
      }
    }
    if (extracted.isEmpty) {
      throw OnlineFileParseException('DeepSeek OCR 未识别到有效文本');
    }
    DebugLogService.instance
        .log('ONLINE_OCR', 'deepseek ocr ok: chars=${extracted.length}');
    return extracted;
  }

  // ── 通道 2 & 4：Kimi / 自定义 OpenAI file-extract 协议 ────────────────────

  Future<String> _extractViaOpenAiFiles(
    Uri baseUri,
    File file, {
    void Function(String)? onStatus,
    AIParseCancellationToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    onStatus?.call('上传文件...');

    final uploadReq =
        http.MultipartRequest('POST', _appendPath(baseUri, '/files'))
          ..followRedirects = false;
    uploadReq.headers.addAll(_headers);
    uploadReq.fields['purpose'] = 'file-extract';
    uploadReq.files.add(await http.MultipartFile.fromPath('file', file.path));

    final uploadStreamed = await _awaitWithCancel(
      _client.send(uploadReq).timeout(
            _uploadTimeout,
            onTimeout: () => throw OnlineFileParseException('上传文件超时'),
          ),
      cancelToken,
    );
    _rejectRedirect(uploadStreamed);
    final uploadRaw = await _readStreamUtf8(
      uploadStreamed,
      timeout: _uploadBodyTimeout,
      cancelToken: cancelToken,
      timeoutMessage: '读取上传响应超时，请检查网络后重试',
    );
    if (uploadStreamed.statusCode != 200 && uploadStreamed.statusCode != 201) {
      DebugLogService.instance.log(
        'ONLINE_OCR',
        'upload failed: provider=${provider.name} http=${uploadStreamed.statusCode}',
      );
      throw OnlineFileParseException(
        formatHttpError(provider.label, uploadStreamed.statusCode, uploadRaw,
            secretKey: apiKey),
      );
    }

    final uploadBody = _tryDecodeMap(uploadRaw);
    final fileId = (uploadBody?['id'] as String? ?? '').trim();
    if (fileId.isEmpty) {
      throw OnlineFileParseException('${provider.label} 上传响应缺少文件 ID');
    }
    final encodedId = Uri.encodeComponent(fileId);
    var status = (uploadBody?['status'] as String? ?? '').toLowerCase().trim();
    DebugLogService.instance.log(
      'ONLINE_OCR',
      'uploaded: provider=${provider.name} id=$fileId status=$status',
    );

    try {
      // 仅在尚未就绪时轮询（若返回空状态且服务端立即可提取则直接拉取或等待）
      const readyStatuses = {
        'ok',
        'ready',
        'processed',
        'success',
        'succeeded',
        'completed',
      };
      const failedStatuses = {'failed', 'error'};
      if (failedStatuses.contains(status)) {
        final details =
            uploadBody?['status_details'] ?? uploadBody?['message'] ?? status;
        throw OnlineFileParseException(
          '${provider.label} 解析文件失败（$details）',
        );
      }
      if (!readyStatuses.contains(status)) {
        onStatus?.call('等待 ${provider.label} 解析...');
        final deadline = DateTime.now().add(maxPollDuration);
        var transientErrors = 0;
        while (DateTime.now().isBefore(deadline)) {
          await _delayWithCancel(pollInterval, cancelToken);
          int code;
          String pollBody;
          try {
            (code, pollBody) = await _sendTextRequest(
              'GET',
              _appendPath(baseUri, '/files/$encodedId'),
              timeout: _pollTimeout,
              timeoutMessage: '轮询 ${provider.label} 解析状态超时',
              cancelToken: cancelToken,
            );
          } on OnlineFileParseException {
            rethrow;
          } catch (e) {
            transientErrors++;
            DebugLogService.instance
                .log('ONLINE_OCR', 'poll transient error: ${e.runtimeType}');
            if (transientErrors >= _maxConsecutiveTransientErrors) {
              throw OnlineFileParseException(
                '网络异常：轮询 ${provider.label} 解析状态连续失败',
              );
            }
            continue;
          }
          if (code == 400 ||
              code == 401 ||
              code == 402 ||
              code == 403 ||
              code == 404) {
            throw OnlineFileParseException(
              formatHttpError(provider.label, code, pollBody,
                  secretKey: apiKey),
            );
          }
          if (code != 200) {
            transientErrors++;
            if (transientErrors >= _maxConsecutiveTransientErrors) {
              throw OnlineFileParseException(
                formatHttpError(provider.label, code, pollBody,
                    secretKey: apiKey),
              );
            }
            continue;
          }
          final data = _tryDecodeMap(pollBody);
          if (data == null) {
            transientErrors++;
            if (transientErrors >= _maxConsecutiveTransientErrors) {
              throw OnlineFileParseException(
                '${provider.label} 返回了无效的轮询响应（连续 $_maxConsecutiveTransientErrors 次）',
              );
            }
            continue;
          }
          transientErrors = 0;
          status = (data['status'] as String? ?? '').toLowerCase().trim();
          DebugLogService.instance.log(
            'ONLINE_OCR',
            'poll: provider=${provider.name} id=$fileId status=$status',
          );
          if (readyStatuses.contains(status)) break;
          if (failedStatuses.contains(status)) {
            final details = data['status_details'] ?? data['message'] ?? status;
            throw OnlineFileParseException(
              '${provider.label} 解析文件失败（$details）',
            );
          }
          // 某些兼容接口不返回 status 字段，轮询成功即尝试拉取 content
          if (status.isEmpty) {
            status = 'ok';
            break;
          }
        }
        if (!readyStatuses.contains(status)) {
          throw OnlineFileParseException(
            '等待 ${provider.label} 解析超时（${maxPollDuration.inSeconds} 秒）',
          );
        }
      }

      _throwIfCancelled(cancelToken);
      onStatus?.call('提取文本内容...');
      final (contentCode, contentRaw) = await _sendTextRequest(
        'GET',
        _appendPath(baseUri, '/files/$encodedId/content'),
        timeout: _downloadTimeout,
        timeoutMessage: '下载提取结果超时',
        cancelToken: cancelToken,
      );
      if (contentCode != 200) {
        throw OnlineFileParseException(
          formatHttpError(provider.label, contentCode, contentRaw,
              secretKey: apiKey),
        );
      }

      // 兼容 JSON 包装（{"content": "..."}）与纯文本/Markdown 两种响应格式
      String text = contentRaw;
      final contentMap = _tryDecodeMap(contentRaw.trim());
      if (contentMap != null && contentMap['content'] is String) {
        text = contentMap['content'] as String;
      }
      DebugLogService.instance.log(
        'ONLINE_OCR',
        'content ok: provider=${provider.name} id=$fileId chars=${text.length}',
      );
      return text;
    } finally {
      await _deleteRemoteFile(baseUri, encodedId, cancelToken: cancelToken);
    }
  }

  Future<void> _deleteRemoteFile(
    Uri baseUri,
    String encodedId, {
    AIParseCancellationToken? cancelToken,
  }) async {
    try {
      final timeout = cancelToken?.isCancelled == true
          ? const Duration(seconds: 3)
          : _deleteTimeout;
      final req =
          http.Request('DELETE', _appendPath(baseUri, '/files/$encodedId'))
            ..followRedirects = false;
      req.headers.addAll(_headers);
      final streamed = await _client.send(req).timeout(timeout);
      unawaited(streamed.stream.drain<void>().catchError((_) {}));
      DebugLogService.instance.log(
        'ONLINE_OCR',
        'deleted: provider=${provider.name} id=$encodedId',
      );
    } catch (e) {
      DebugLogService.instance
          .log('ONLINE_OCR', 'delete error (ignored): ${e.runtimeType}');
    }
  }

  // ── 通道 3：智谱 BigModel 异步文件解析（Lite 免费版） ──────────────────────

  Future<String> _extractViaZhipuParser(
    File file, {
    void Function(String)? onStatus,
    AIParseCancellationToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    onStatus?.call('上传至智谱文件解析...');

    final baseUri = Uri.parse(provider.defaultBaseUrl);
    final req = http.MultipartRequest(
      'POST',
      _appendPath(baseUri, '/files/parser/create'),
    )..followRedirects = false;
    req.headers.addAll(_headers);
    req.fields['tool_type'] = 'lite';
    final fileType = _inferFileType(file.path);
    if (fileType != null) {
      req.fields['file_type'] = fileType;
    }
    req.files.add(await http.MultipartFile.fromPath('file', file.path));

    final createStreamed = await _awaitWithCancel(
      _client.send(req).timeout(
            _uploadTimeout,
            onTimeout: () => throw OnlineFileParseException('上传至智谱解析服务超时'),
          ),
      cancelToken,
    );
    _rejectRedirect(createStreamed);
    final createRaw = await _readStreamUtf8(
      createStreamed,
      timeout: _uploadBodyTimeout,
      cancelToken: cancelToken,
      timeoutMessage: '读取智谱创建任务响应超时，请检查网络后重试',
    );
    if (createStreamed.statusCode != 200) {
      throw OnlineFileParseException(
        formatHttpError(provider.label, createStreamed.statusCode, createRaw,
            secretKey: apiKey),
      );
    }
    final createBody = _tryDecodeMap(createRaw);
    if (createBody == null || createBody['success'] == false) {
      final msg = createBody?['message']?.toString() ?? '创建任务失败';
      throw OnlineFileParseException('智谱解析任务创建失败：$msg');
    }
    final taskId =
        (createBody['task_id'] ?? createBody['taskId'] ?? '').toString().trim();
    if (taskId.isEmpty) {
      throw OnlineFileParseException('智谱解析响应缺少 task_id');
    }
    final encodedTaskId = Uri.encodeComponent(taskId);
    DebugLogService.instance
        .log('ONLINE_OCR', 'zhipu created: taskId=$taskId');

    onStatus?.call('等待智谱解析...');
    final deadline = DateTime.now().add(maxPollDuration);
    var transientErrors = 0;
    while (DateTime.now().isBefore(deadline)) {
      await _delayWithCancel(pollInterval, cancelToken);
      int code;
      String pollBody;
      try {
        (code, pollBody) = await _sendTextRequest(
          'GET',
          _appendPath(baseUri, '/files/parser/result/$encodedTaskId/text'),
          timeout: _pollTimeout,
          timeoutMessage: '轮询智谱解析状态超时',
          cancelToken: cancelToken,
        );
      } on OnlineFileParseException {
        rethrow;
      } catch (e) {
        transientErrors++;
        DebugLogService.instance
            .log('ONLINE_OCR', 'zhipu poll transient error: ${e.runtimeType}');
        if (transientErrors >= _maxConsecutiveTransientErrors) {
          throw OnlineFileParseException('网络异常：轮询智谱解析状态连续失败');
        }
        continue;
      }
      if (code == 400 ||
          code == 401 ||
          code == 402 ||
          code == 403 ||
          code == 404) {
        throw OnlineFileParseException(
          formatHttpError(provider.label, code, pollBody, secretKey: apiKey),
        );
      }
      if (code != 200) {
        transientErrors++;
        if (transientErrors >= _maxConsecutiveTransientErrors) {
          throw OnlineFileParseException(
            formatHttpError(provider.label, code, pollBody, secretKey: apiKey),
          );
        }
        continue;
      }
      final data = _tryDecodeMap(pollBody);
      if (data == null) {
        transientErrors++;
        if (transientErrors >= _maxConsecutiveTransientErrors) {
          throw OnlineFileParseException(
            '智谱解析返回了无效响应（连续 $_maxConsecutiveTransientErrors 次）',
          );
        }
        continue;
      }
      transientErrors = 0;
      final status = (data['status'] as String? ?? '').toLowerCase().trim();
      DebugLogService.instance
          .log('ONLINE_OCR', 'zhipu poll: taskId=$taskId status=$status');
      if (status == 'succeeded' || status == 'success') {
        final content = data['content'];
        final text = content is String ? content : '';
        DebugLogService.instance.log(
          'ONLINE_OCR',
          'zhipu ok: taskId=$taskId chars=${text.length}',
        );
        return text;
      }
      if (status == 'failed' || status == 'error') {
        final msg = data['message']?.toString() ?? status;
        throw OnlineFileParseException('智谱解析失败：$msg');
      }
      // 智谱 HTTP 200 返回 {"success": false, "message": "..."} 或 {"error": ...} 时立即快失败
      if (data['success'] == false ||
          (status.isEmpty && data['error'] != null)) {
        final errDetail =
            _extractErrorDetail(pollBody, secretKey: apiKey) ?? '解析失败';
        throw OnlineFileParseException('智谱解析失败：$errDetail');
      }
    }
    throw OnlineFileParseException(
      '等待智谱解析超时（${maxPollDuration.inSeconds} 秒）',
    );
  }

  // ── 工具方法 ───────────────────────────────────────────────────────────────

  static Uri _appendPath(Uri base, String suffix) {
    var basePath = base.path;
    while (basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    final normalizedSuffix = suffix.startsWith('/') ? suffix : '/$suffix';
    return base.replace(path: '$basePath$normalizedSuffix');
  }

  static String? _inferFileType(String filePath) {
    final dot = filePath.lastIndexOf('.');
    if (dot < 0 || dot == filePath.length - 1) return null;
    final ext = filePath.substring(dot + 1).toUpperCase();
    return switch (ext) {
      'PDF' ||
      'DOC' ||
      'DOCX' ||
      'XLS' ||
      'XLSX' ||
      'PPT' ||
      'PPTX' ||
      'PNG' ||
      'JPG' ||
      'JPEG' ||
      'CSV' ||
      'TXT' ||
      'MD' =>
        ext,
      _ => null,
    };
  }

  static Map<String, dynamic>? _tryDecodeMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return null;
  }

  static void _rejectRedirect(http.BaseResponse resp) {
    final code = resp.statusCode;
    if (code >= 300 && code < 400) {
      if (resp is http.StreamedResponse) {
        unawaited(resp.stream.drain<void>().catchError((_) {}));
      }
      throw OnlineFileParseException(
        '安全拦截：服务端返回重定向（HTTP $code），已中止请求',
      );
    }
  }

  Future<(int, String)> _sendTextRequest(
    String method,
    Uri uri, {
    required Duration timeout,
    required String timeoutMessage,
    AIParseCancellationToken? cancelToken,
  }) async {
    final req = http.Request(method, uri)..followRedirects = false;
    req.headers.addAll(_headers);
    final streamed = await _awaitWithCancel(
      _client.send(req).timeout(
            timeout,
            onTimeout: () => throw OnlineFileParseException(timeoutMessage),
          ),
      cancelToken,
    );
    _rejectRedirect(streamed);
    final body = await _readStreamUtf8(
      streamed,
      timeout: timeout,
      timeoutMessage: timeoutMessage,
      cancelToken: cancelToken,
    );
    return (streamed.statusCode, body);
  }

  static void _throwIfCancelled(AIParseCancellationToken? token) {
    if (token?.isCancelled == true) {
      throw OnlineFileParseException('已取消在线解析');
    }
  }

  Future<T> _awaitWithCancel<T>(
    Future<T> future,
    AIParseCancellationToken? cancelToken,
  ) {
    if (cancelToken == null) return future;
    if (cancelToken.isCancelled) {
      // 挂接完成/错误回调并排空晚到的 StreamedResponse，防止 unhandled error 与 socket 泄露
      unawaited(future.then((value) {
        if (value is http.StreamedResponse) {
          unawaited(value.stream.drain<void>().catchError((_) {}));
        }
      }, onError: (_) {}));
      return Future.error(OnlineFileParseException('已取消在线解析'));
    }
    final completer = Completer<T>();
    cancelToken.whenCancelled.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(OnlineFileParseException('已取消在线解析'));
      }
    });
    future.then((value) {
      if (!completer.isCompleted) {
        completer.complete(value);
      } else if (value is http.StreamedResponse) {
        unawaited(value.stream.drain<void>().catchError((_) {}));
      }
    }, onError: (Object err, StackTrace st) {
      if (!completer.isCompleted) completer.completeError(err, st);
    });
    return completer.future;
  }

  Future<void> _delayWithCancel(
    Duration duration,
    AIParseCancellationToken? cancelToken,
  ) async {
    _throwIfCancelled(cancelToken);
    if (cancelToken == null) {
      await Future<void>.delayed(duration);
      return;
    }
    await Future.any<void>([
      Future<void>.delayed(duration),
      cancelToken.whenCancelled,
    ]);
    _throwIfCancelled(cancelToken);
  }

  Future<String> _readStreamUtf8(
    http.StreamedResponse response, {
    required Duration timeout,
    required String timeoutMessage,
    AIParseCancellationToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    StreamSubscription<List<int>>? sub;
    Timer? timer;
    var finished = false;
    var totalBytes = 0;

    void finishError(Object err) {
      if (finished) return;
      finished = true;
      timer?.cancel();
      final s = sub;
      sub = null;
      s?.cancel();
      builder.clear();
      if (!completer.isCompleted) completer.completeError(err);
    }

    timer = Timer(timeout, () {
      finishError(OnlineFileParseException(timeoutMessage));
    });

    cancelToken?.whenCancelled.then((_) {
      finishError(OnlineFileParseException('已取消在线解析'));
    });

    sub = response.stream.listen(
      (chunk) {
        if (finished) return;
        totalBytes += chunk.length;
        if (totalBytes > _maxResponseBytes) {
          finishError(
            OnlineFileParseException('服务端返回数据超出 32MB 上限'),
          );
          return;
        }
        builder.add(chunk);
      },
      onDone: () {
        if (finished) return;
        finished = true;
        timer?.cancel();
        sub = null;
        final data = builder.takeBytes();
        if (!completer.isCompleted) completer.complete(data);
      },
      onError: (Object err) {
        finishError(err);
      },
      cancelOnError: true,
    );

    final bytes = await completer.future;
    return utf8.decode(bytes, allowMalformed: true);
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}
