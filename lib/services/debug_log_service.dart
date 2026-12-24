import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

/// 调试日志服务 — 单例，内存中累积，可导出为文件。
/// v1.0.2 设计审查修复：环形缓冲 500 条上限（此前无限追加，
/// 长时间开启内存持续增长；导出文件含作答内容，分享前请知悉）
class DebugLogService {
  DebugLogService._();
  static final DebugLogService _instance = DebugLogService._();
  static DebugLogService get instance => _instance;

  /// 环形缓冲上限：保留最近 500 条，超出丢弃最旧
  static const int _maxEntries = 500;

  final List<_LogEntry> _entries = [];
  bool _enabled = false;

  bool get enabled => _enabled;

  void enable() {
    _enabled = true;
    _log('DEBUG', '日志服务已启用');
  }

  void disable() => _enabled = false;

  void logRawResponse(String endpoint, int statusCode, int byteLength) {
    if (!_enabled) return;
    _log('PIPE:RAW',
        'endpoint=${sanitizeEndpoint(endpoint)}  status=$statusCode  bytes=$byteLength');
  }

  /// 清理端点 URL，仅保留 scheme/host/port/path，剔除 userInfo / query / fragment
  static String sanitizeEndpoint(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) {
      return '[invalid-endpoint]';
    }
    return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}${uri.path}';
  }

  /// 仅保留文件名，隐藏用户目录/用户名
  static String sanitizePath(String path) =>
      path.split(RegExp(r'[\\/]')).last;

  @visibleForTesting
  static String redactForTest(String line) => _redact(line);

  void logUtf8Decode(int rawBytes, int decodedChars, String preview) {
    if (!_enabled) return;
    final safePreview =
        preview.length > 120 ? '${preview.substring(0, 120)}…' : preview;
    _log('PIPE:UTF8',
        'rawBytes=$rawBytes  decodedChars=$decodedChars  preview=$safePreview');
  }

  void logSanitize(int beforeLen, int afterLen, int removedCount) {
    if (!_enabled) return;
    _log('PIPE:SANITIZE',
        'before=$beforeLen chars  after=$afterLen chars  removed=$removedCount zero-width chars');
  }

  void logAnswerSubmit({
    required String userAnswer,
    required String correctAnswer,
    required bool isCorrect,
    required String questionType,
    required String questionTitle,
  }) {
    if (!_enabled) return;
    final shortTitle =
        questionTitle.length > 60 ? '${questionTitle.substring(0, 60)}…' : questionTitle;
    _log('PIPE:ANSWER',
        'type=$questionType  userAnswer="$userAnswer"  correctAnswer="$correctAnswer"  isCorrect=$isCorrect  title=$shortTitle');
  }

  void logResultFeedback(String correctDisplay, String userDisplay) {
    if (!_enabled) return;
    _log('PIPE:FEEDBACK',
        'correctDisplay="$correctDisplay"  userDisplay="$userDisplay"');
  }

  void log(String tag, String message) {
    if (!_enabled) return;
    _log(tag, message);
  }

  Future<File> exportToFile() async {
    final dir = await getApplicationDocumentsDirectory();
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final file = File('${dir.path}/debug_log_$timestamp.txt');

    final buffer = StringBuffer();
    buffer.writeln('=== 猫卷 调试日志 ===');
    buffer.writeln('导出时间: ${DateTime.now().toIso8601String()}');
    buffer.writeln('条目数: ${_entries.length}');
    // v1.0.2 七项改进：导出脱敏（作答内容与 AI 响应原文已隐藏）
    buffer.writeln('已脱敏：作答内容与 AI 响应已隐藏');
    buffer.writeln('');

    for (final entry in _entries) {
      buffer.writeln(_redact(entry.toString()));
    }

    await file.writeAsString(buffer.toString(), encoding: utf8);
    _log('DEBUG', '日志已导出到: ${sanitizePath(file.path)}');
    return file;
  }

  String exportToString() {
    final buffer = StringBuffer();
    buffer.writeln('=== 猫卷 调试日志 ===');
    buffer.writeln('导出时间: ${DateTime.now().toIso8601String()}');
    buffer.writeln('条目数: ${_entries.length}');
    // v1.0.2 七项改进：导出脱敏（作答内容与 AI 响应原文已隐藏）
    buffer.writeln('已脱敏：作答内容与 AI 响应已隐藏');
    buffer.writeln('');

    for (final entry in _entries) {
      buffer.writeln(_redact(entry.toString()));
    }
    return buffer.toString();
  }

  /// v1.0.2 七项改进：导出脱敏——隐藏作答内容、AI 响应原文、本地路径与凭据/密钥片段
  static String _redact(String line) {
    return line
        .replaceAll(
            RegExp(r'userAnswer=".*?"(?=\s+correctAnswer=|$)', dotAll: true),
            'userAnswer="***"')
        .replaceAll(
            RegExp(r'correctAnswer=".*?"(?=\s+isCorrect=|$)', dotAll: true),
            'correctAnswer="***"')
        .replaceAll(RegExp(r'userDisplay=".*"$', dotAll: true),
            'userDisplay="***"')
        .replaceAll(
            RegExp(r'correctDisplay=".*?"(?=\s+userDisplay=|$)', dotAll: true),
            'correctDisplay="***"')
        .replaceAll(RegExp(r'preview=.*', dotAll: true), 'preview=***')
        .replaceAll(RegExp(r'Bearer\s+\S+', caseSensitive: false), 'Bearer ***')
        .replaceAll(
            RegExp(r'(Authorization:\s*(?:Bearer\s+)?)\S+',
                caseSensitive: false),
            r'$1***')
        .replaceAll(
            RegExp(r'(X-Sync-(?:Code|Sig|Resp-Sig):\s*)\S+',
                caseSensitive: false),
            r'$1***')
        .replaceAllMapped(
            RegExp(r'(https?://)[^/\s@]+@', caseSensitive: false),
            (m) => '${m.group(1)}***@')
        .replaceAllMapped(
            RegExp(
                r'([?&](?:api_?key|token|access_token|secret|key|password|auth)=)[^&\s"'
                "'"
                r'<>]+',
                caseSensitive: false),
            (m) => '${m.group(1)}***')
        .replaceAll(
            RegExp(
                r'(?:sk-or-v1-|sk-ant-|sk-proj-|sk-|gsk_|AIza|ghp_|xox[baprs]-)[A-Za-z0-9_\-]{8,}'),
            '***')
        .replaceAll(
            RegExp(r'[A-Za-z]:\\Users\\[^\\\s"'
                "'"
                r']+',
                caseSensitive: false),
            '<USER_DIR>')
        .replaceAll(
            RegExp(r'/(?:Users|home)/[^/\s"'
                "'"
                r']+'),
            '<USER_DIR>');
  }

  void clear() {
    _entries.clear();
    _log('DEBUG', '日志已清空');
  }

  void _log(String tag, String message) {
    _entries.add(_LogEntry(DateTime.now(), tag, message));
    // v1.0.2 设计审查修复：环形缓冲，超出上限丢弃最旧条目
    if (_entries.length > _maxEntries) {
      _entries.removeRange(0, _entries.length - _maxEntries);
    }
  }
}

class _LogEntry {
  final DateTime time;
  final String tag;
  final String message;

  _LogEntry(this.time, this.tag, this.message);

  @override
  String toString() {
    final ts = time.toIso8601String().substring(11, 23);
    return '[$ts] [$tag] $message';
  }
}
