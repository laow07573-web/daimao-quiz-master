import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'ai_service.dart' show AIParseCancellationToken;
import 'debug_log_service.dart';

/// F6 在线文件解析：使用 DeepSeek 官方文件 API（file-extract）把 PDF/DOCX
/// 转成可供 AI 切题的纯文本。避免依赖本地 PDF 解析库，对扫描件效果更好。
///
/// 流程：
///   1. 上传文件 → POST https://api.deepseek.com/files  (purpose = file-extract)
///   2. 轮询状态 → GET  https://api.deepseek.com/files/{id}  直到 status = "success"
///   3. 取内容   → GET  https://api.deepseek.com/files/{id}/content
///   4. 删除文件 → DELETE https://api.deepseek.com/files/{id}  (finally 必执行，用完即删)
class DeepSeekFileService {
  static const _base = 'https://api.deepseek.com';
  static const _maxPollSeconds = 300; // 5 分钟超时
  static const _pollTimeout = Duration(seconds: 30);
  static const _downloadTimeout = Duration(seconds: 120);

  final String apiKey;
  final http.Client _client;
  final bool _ownsClient;

  DeepSeekFileService(this.apiKey, {http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  Map<String, String> get _headers => {
        'Authorization': 'Bearer $apiKey',
        'Accept': 'application/json',
      };

  /// 上传文件并等待提取完成，返回提取的纯文本内容。
  /// [onStatus] 供调用方更新进度；[cancelToken] 支持用户随时取消。
  /// 抛出 [DeepSeekFileException] 表示可恢复的业务错误。
  Future<String> extractText(
    File file, {
    void Function(String)? onStatus,
    AIParseCancellationToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw DeepSeekFileException('已取消在线解析');
    }
    final fileName = file.path.split(RegExp(r'[\\/]')).last;
    DebugLogService.instance
        .log('ONLINE_OCR', 'upload start: $fileName size=${file.lengthSync()}');

    // ── 1. 上传 ──────────────────────────────────────────────────────────────
    onStatus?.call('上传文件...');
    final uploadReq =
        http.MultipartRequest('POST', Uri.parse('$_base/files'));
    uploadReq.headers.addAll(_headers);
    uploadReq.fields['purpose'] = 'file-extract';
    uploadReq.files
        .add(await http.MultipartFile.fromPath('file', file.path));
    final uploadResp = await _client.send(uploadReq).timeout(
        const Duration(seconds: 120),
        onTimeout: () => throw DeepSeekFileException('上传超时'));
    final uploadRaw = await uploadResp.stream.bytesToString().timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw DeepSeekFileException('读取上传响应超时，请检查网络后重试'),
        );
    Map? uploadBody;
    try {
      final decoded = jsonDecode(uploadRaw);
      if (decoded is Map) uploadBody = decoded;
    } catch (_) {}
    if (uploadResp.statusCode != 200) {
      final err = uploadBody?['error'];
      final msg = err is Map
          ? (err['message'] ?? uploadResp.statusCode)
          : (err ?? uploadResp.statusCode);
      DebugLogService.instance.log('ONLINE_OCR', 'upload failed: $msg');
      throw DeepSeekFileException('上传失败：$msg');
    }
    final fileId = uploadBody?['id'] as String? ?? '';
    if (fileId.isEmpty) throw DeepSeekFileException('上传响应缺少文件 ID');
    final encodedId = Uri.encodeComponent(fileId);
    DebugLogService.instance.log('ONLINE_OCR', 'uploaded: id=$fileId');

    // 步骤 2–3 无论成功、失败、超时或取消，finally 都必须尝试清理远端文件
    try {
      // ── 2. 轮询状态 ────────────────────────────────────────────────────────
      onStatus?.call('等待 DeepSeek 解析...');
      final deadline =
          DateTime.now().add(const Duration(seconds: _maxPollSeconds));
      String status = '';
      var consecutiveTransientErrors = 0;
      while (DateTime.now().isBefore(deadline)) {
        if (cancelToken?.isCancelled == true) {
          throw DeepSeekFileException('已取消在线解析');
        }
        await Future<void>.delayed(const Duration(seconds: 3));
        if (cancelToken?.isCancelled == true) {
          throw DeepSeekFileException('已取消在线解析');
        }
        http.Response pollResp;
        try {
          pollResp = await _client
              .get(Uri.parse('$_base/files/$encodedId'), headers: _headers)
              .timeout(_pollTimeout);
        } catch (e) {
          consecutiveTransientErrors++;
          DebugLogService.instance
              .log('ONLINE_OCR', 'poll transient error: $e');
          if (consecutiveTransientErrors >= 10) {
            throw DeepSeekFileException('网络异常：轮询 DeepSeek 解析状态连续失败');
          }
          continue;
        }
        final code = pollResp.statusCode;
        if (code == 401 || code == 402 || code == 403 || code == 404) {
          throw DeepSeekFileException('DeepSeek 文件服务认证或接口错误（HTTP $code）');
        }
        if (code != 200) {
          consecutiveTransientErrors++;
          if (consecutiveTransientErrors >= 10) {
            throw DeepSeekFileException('DeepSeek 文件服务持续异常（HTTP $code）');
          }
          continue;
        }
        Map? data;
        try {
          final decoded = jsonDecode(pollResp.body);
          if (decoded is Map) data = decoded;
        } catch (_) {}
        if (data == null) {
          consecutiveTransientErrors++;
          if (consecutiveTransientErrors >= 10) {
            throw DeepSeekFileException('DeepSeek 文件服务返回了无效响应（连续 10 次）');
          }
          continue;
        }
        consecutiveTransientErrors = 0;
        status = (data['status'] as String? ?? '').toLowerCase();
        DebugLogService.instance
            .log('ONLINE_OCR', 'poll: id=$fileId status=$status');
        if (status == 'success') break;
        if (status == 'failed' || status == 'error') {
          throw DeepSeekFileException('DeepSeek 解析文件失败（status=$status）');
        }
      }
      if (status != 'success') {
        throw DeepSeekFileException('等待 DeepSeek 解析超时（$_maxPollSeconds 秒）');
      }
      if (cancelToken?.isCancelled == true) {
        throw DeepSeekFileException('已取消在线解析');
      }

      // ── 3. 取内容 ──────────────────────────────────────────────────────────
      onStatus?.call('提取文本内容...');
      final contentResp = await _client
          .get(Uri.parse('$_base/files/$encodedId/content'), headers: _headers)
          .timeout(_downloadTimeout,
              onTimeout: () => throw DeepSeekFileException('下载提取结果超时'));
      if (contentResp.statusCode != 200) {
        throw DeepSeekFileException(
            '获取文件内容失败（${contentResp.statusCode}）');
      }
      // 官方返回的是纯文本（Markdown 格式）
      final text = utf8.decode(contentResp.bodyBytes, allowMalformed: true);
      DebugLogService.instance.log('ONLINE_OCR',
          'content ok: id=$fileId chars=${text.length}');
      return text;
    } finally {
      // ── 4. 删除远端文件 ────────────────────────────────────────────────────
      await _deleteFile(encodedId);
    }
  }

  Future<void> _deleteFile(String encodedId) async {
    try {
      await _client
          .delete(Uri.parse('$_base/files/$encodedId'), headers: _headers)
          .timeout(const Duration(seconds: 15));
      DebugLogService.instance.log('ONLINE_OCR', 'deleted: id=$encodedId');
    } catch (e) {
      DebugLogService.instance.log('ONLINE_OCR', 'delete error (ignored): $e');
    }
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}

class DeepSeekFileException implements Exception {
  final String message;
  DeepSeekFileException(this.message);
  @override
  String toString() => 'DeepSeekFileException: $message';
}
