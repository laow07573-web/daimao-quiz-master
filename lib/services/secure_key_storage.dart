import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'debug_log_service.dart';

/// 安全存储的最小接口。
///
/// 只为**可测性**存在：`FlutterSecureStorage` 的 `read`/`write` 带一串平台
/// 选项参数（`AndroidOptions` 等，来自 platform_interface 包），在测试里做替身
/// 会被这些与本模块无关的参数绑住；抽成两个方法后，单测注入替身不需要任何
/// 插件依赖。默认实现就是真实插件，生产行为与从前逐字一致。
abstract class SecureKeyStore {
  Future<String?> read(String key);

  Future<void> write(String key, String value);
}

/// 生产实现：直达 FlutterSecureStorage（Android Keystore 加密）。
class _PluginSecureKeyStore implements SecureKeyStore {
  const _PluginSecureKeyStore();

  static const FlutterSecureStorage _plugin = FlutterSecureStorage();

  @override
  Future<String?> read(String key) => _plugin.read(key: key);

  @override
  Future<void> write(String key, String value) => value.isEmpty
      ? _plugin.delete(key: key)
      : _plugin.write(key: key, value: value);
}

/// 安全存储封装（v1.0.2 七项改进）
///
/// - Android：FlutterSecureStorage（Keystore 加密），API Key 不再是
///   SQLite 里的混淆密文
/// - 其他平台（含 Windows 测试环境）：返回 null / 忽略写入，
///   调用方回退到 KeyCrypto + settings 表的旧路径
/// - DB 中仍保留 KeyCrypto 加密副本（updateSettings 双写），
///   保证「导出数据库备份 → 换机导入」后 API Key 仍可随备份恢复
class SecureKeyStorage {
  SecureKeyStorage._();

  /// 平台判据：只有 Android 走 Keystore。
  ///
  /// **默认值即生产行为**（`Platform.isAndroid`）；`@visibleForTesting` 注入点
  /// 让单测能在宿主（非 Android）上驱动 Android 分支——那才是生产实际走的那条。
  @visibleForTesting
  static bool Function() isAndroid = () => Platform.isAndroid;

  /// Windows 非测试运行时也启用安全存储（DPAPI / Credential Manager）。
  /// `flutter test` 环境下保持 false，避免无桌面凭据管理器时触发插件通道。
  @visibleForTesting
  static bool Function() isWindowsRuntime = () =>
      Platform.isWindows && !Platform.environment.containsKey('FLUTTER_TEST');

  static bool get isSupported => isAndroid() || isWindowsRuntime();

  /// 存储实现（默认 = 真实插件，见 [_PluginSecureKeyStore]）。
  /// `@visibleForTesting` 注入点：单测可换内存替身，无需插件/真机。
  @visibleForTesting
  static SecureKeyStore storage = const _PluginSecureKeyStore();

  static const _apiKeyKey = 'api_key';
  static const _deepseekOfficialKeyKey = 'deepseek_official_key';
  static const _visionApiKeyKey = 'vision_api_key';

  /// 失败信息只保留「错误类型 / 错误码」。
  ///
  /// 平台侧异常文本可能把写入的值（API Key）一起带出来，而调试日志是
  /// **可导出、可分享**的（见 [DebugLogService.exportToString]），
  /// 所以绝不原样插值异常对象（t9 发现、t15 修）。
  static String _describeError(Object error) => error is PlatformException
      ? 'PlatformException(${error.code})'
      : error.runtimeType.toString();

  /// 读取 API Key；非受支持平台或读取失败返回 null（调用方走 DB 回退）
  static Future<String?> readApiKey() => _readKey(_apiKeyKey);

  /// 写入 API Key；返回是否已安全落盘（true 时调用方可删除 DB 旧密文）
  static Future<bool> writeApiKey(String value) =>
      _writeKey(_apiKeyKey, value);

  /// 读取 DeepSeek 官方 OCR Key；非受支持平台或读取失败返回 null
  static Future<String?> readDeepseekOfficialKey() =>
      _readKey(_deepseekOfficialKeyKey);

  /// 写入 DeepSeek 官方 OCR Key；返回是否已安全落盘
  static Future<bool> writeDeepseekOfficialKey(String value) =>
      _writeKey(_deepseekOfficialKeyKey, value);

  /// 读取独立视觉模型 API Key；非受支持平台或读取失败返回 null
  static Future<String?> readVisionApiKey() => _readKey(_visionApiKeyKey);

  /// 写入独立视觉模型 API Key；返回是否已安全落盘
  static Future<bool> writeVisionApiKey(String value) =>
      _writeKey(_visionApiKeyKey, value);

  static Future<String?> _readKey(String key) async {
    if (!isSupported) return null;
    try {
      final value = await storage.read(key);
      return (value == null || value.isEmpty) ? null : value;
    } catch (e) {
      DebugLogService.instance
          .log('SECURE', '安全存储读取失败，回退 DB: ${_describeError(e)}');
      return null;
    }
  }

  static Future<bool> _writeKey(String key, String value) async {
    if (!isSupported) return false;
    try {
      await storage.write(key, value);
      return true;
    } catch (e) {
      DebugLogService.instance
          .log('SECURE', '安全存储写入失败: ${_describeError(e)}');
      return false;
    }
  }
}
