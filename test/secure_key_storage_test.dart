import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/services/debug_log_service.dart';
import 'package:flashcard_app/services/secure_key_storage.dart';

/// P1-8 + t15：`SecureKeyStorage` 的回归网（**全部真跑，无 skip**）。
///
/// 模块契约（读源码可确认）：
/// - Android：走 FlutterSecureStorage（Keystore 加密）；
/// - 其他平台：`readApiKey` 返回 null、`writeApiKey` 静默 no-op，调用方回退
///   KeyCrypto + settings 表的旧路径（Windows 桌面正是这条路径）；
/// - 任何失败都被吞掉（读失败 → null，写失败 → 静默），绝不把插件异常抛给调用方；
/// - 失败日志只记「错误类型 / 错误码」，绝不带密钥值（t15 加固）。
///
/// t9 时 Android 分支被 `Platform.isAndroid` 硬门禁挡住（Windows 宿主恒 false），
/// 只能写成 5 条 skip——而**那恰恰是生产实际走的路径**。t15 加了两个
/// `@visibleForTesting` 注入点（[SecureKeyStorage.isAndroid] /
/// [SecureKeyStorage.storage]）后，这 5 条全部转为真跑（见最后一组）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// flutter_secure_storage 9.2.4 默认平台实现所用的 MethodChannel。
  const pluginChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  /// 假密钥：任何一次泄漏都要在这条串上被抓到。
  const secret = 'sk-live-3f9c-DO-NOT-LEAK-7788';

  /// 注入点的出厂值（= 生产行为），用例结束必须还原。
  late bool Function() defaultIsAndroid;
  late SecureKeyStore defaultStorage;

  late List<MethodCall> pluginCalls;
  late _FakeSecureStore fakeStore;

  setUpAll(() {
    defaultIsAndroid = SecureKeyStorage.isAndroid;
    defaultStorage = SecureKeyStorage.storage;
  });

  /// 安装「记录 + 必抛」的插件替身：触达即留证据，并把异常抛出，
  /// 用来验证宿主路径既不触达通道、也不把通道异常漏给调用方。
  void installExplodingPlugin() {
    pluginCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pluginChannel, (call) async {
      pluginCalls.add(call);
      throw PlatformException(code: 'unexpected_plugin_call');
    });
  }

  /// 安装内存版 Keystore 替身（插件通道级），用来验证**默认 storage**
  /// 确实直达真实插件。
  void installFakeKeystore(Map<String, String> store) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pluginChannel, (call) async {
      final args = (call.arguments as Map?)?.cast<Object?, Object?>() ?? {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return store[key];
        case 'write':
          store[key!] = args['value'] as String? ?? '';
          return null;
        case 'delete':
          store.remove(key);
          return null;
        case 'containsKey':
          return store.containsKey(key);
        default:
          return null;
      }
    });
  }

  setUp(() {
    // 每个用例都从出厂注入值出发
    SecureKeyStorage.isAndroid = defaultIsAndroid;
    SecureKeyStorage.storage = defaultStorage;
    fakeStore = _FakeSecureStore();
    installExplodingPlugin();
    DebugLogService.instance.enable();
    DebugLogService.instance.clear();
  });

  tearDown(() {
    SecureKeyStorage.isAndroid = defaultIsAndroid;
    SecureKeyStorage.storage = defaultStorage;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pluginChannel, null);
    DebugLogService.instance.clear();
    DebugLogService.instance.disable();
  });

  group('注入点默认值 = 生产行为', () {
    test('默认平台判据直接委托 dart:io Platform.isAndroid', () {
      expect(defaultIsAndroid(), Platform.isAndroid,
          reason: '默认值必须就是 Platform.isAndroid（生产路径零行为变化）');
    });

    test('默认 storage 直达真实插件：打开门禁后通道收到 write/read（key=api_key）',
        () async {
      final keystore = <String, String>{};
      installFakeKeystore(keystore);
      SecureKeyStorage.isAndroid = () => true; // 只打开门禁，storage 用出厂默认值

      await SecureKeyStorage.writeApiKey(secret);
      expect(keystore['api_key'], secret,
          reason: '默认 storage 必须把值写进真实插件（键名是 api_key）');
      expect(await SecureKeyStorage.readApiKey(), secret);
    });
  });

  group('宿主（非 Android）路径 —— 桌面/测试环境的实际行为', () {
    test('读取：非 Android 宿主返回 null，调用方回退 DB 密钥', () async {
      expect(await SecureKeyStorage.readApiKey(), isNull);
      expect(await SecureKeyStorage.readApiKey(), isNull,
          reason: '重复读取语义稳定');
      expect(pluginCalls, isEmpty,
          reason: '非 Android 平台绝不能触达 Keystore 通道（Windows 走 DB 回退）');
      expect(fakeStore.readKeys, isEmpty, reason: '门禁在存储调用之前就短路');
    });

    test('写入：非 Android 宿主是显式 no-op，不抛异常、不触达通道', () async {
      await SecureKeyStorage.writeApiKey(secret);
      await SecureKeyStorage.writeApiKey('');
      await SecureKeyStorage.writeApiKey('x' * 4096);
      await SecureKeyStorage.writeApiKey('带中文与 emoji 的密钥 😺');
      expect(pluginCalls, isEmpty,
          reason: '写入门禁同样必须在触达插件之前返回');
      expect(fakeStore.writes, isEmpty);
    });

    test('覆盖写：连续多次写入不改变宿主语义，读回仍为 null', () async {
      await SecureKeyStorage.writeApiKey('first');
      expect(await SecureKeyStorage.readApiKey(), isNull);
      await SecureKeyStorage.writeApiKey('second');
      expect(await SecureKeyStorage.readApiKey(), isNull,
          reason: '桌面端没有安全存储，始终由 DB 副本兜底');
      expect(pluginCalls, isEmpty);
    });

    test('失败路径：插件通道即使被装成「触达即抛异常」，异常也不会漏给调用方', () async {
      // 这一条同时是门禁的回归网：万一日后有人去掉 Platform.isAndroid 判断，
      // 调用会真的打到通道上（pluginCalls 非空）且异常被 try/catch 吞掉，
      // 这里的断言就会红——而不是静默变成「错误平台也去用 Keystore」。
      await expectLater(SecureKeyStorage.readApiKey(), completion(isNull));
      await expectLater(SecureKeyStorage.writeApiKey(secret), completes);
      expect(pluginCalls, isEmpty,
          reason: '异常替身一次都不该被调用（调用即说明门禁被拿掉了）');
    });

    test('并发读写：不抛异常、不触达通道（多入口重复调用是常态）', () async {
      await Future.wait<void>([
        for (var i = 0; i < 20; i++)
          i.isEven
              ? SecureKeyStorage.writeApiKey('$secret-$i')
              : SecureKeyStorage.readApiKey().then((_) {}),
      ]);
      expect(pluginCalls, isEmpty);
    });
  });

  group('密钥值不得出现在日志 / 异常 / toString', () {
    test('所有宿主操作后：调试日志与 toString 输出都不含密钥值', () async {
      await SecureKeyStorage.writeApiKey(secret);
      final read = await SecureKeyStorage.readApiKey();
      expect(read, isNull);

      final dumped = DebugLogService.instance.exportToString();
      expect(dumped, isNot(contains(secret)),
          reason: '调试日志会被用户导出/分享，密钥一旦写入就是事故');
      expect('$SecureKeyStorage', isNot(contains(secret)),
          reason: 'toString（含 Type 的字符串化）不得携带密钥');
    });

    test('失败日志脱敏：平台异常文本里带着密钥时，日志里也不能有它', () async {
      SecureKeyStorage.isAndroid = () => true;
      SecureKeyStorage.storage = fakeStore;
      // 最坏情况：平台把写入的值原样塞进异常消息/详情里
      fakeStore.readError = PlatformException(
        code: 'keystore_failed',
        message: 'operation failed for value=$secret',
        details: secret,
      );
      fakeStore.writeError = PlatformException(
        code: 'keystore_write_failed',
        message: 'cannot store $secret',
      );

      expect(await SecureKeyStorage.readApiKey(), isNull);
      await SecureKeyStorage.writeApiKey(secret);

      final dumped = DebugLogService.instance.exportToString();
      expect(dumped, contains('SECURE'), reason: '失败要被记下来（只是不带值）');
      expect(dumped, contains('PlatformException(keystore_failed)'),
          reason: '错误码要留，便于排查');
      expect(dumped, contains('PlatformException(keystore_write_failed)'));
      expect(dumped, isNot(contains(secret)),
          reason: 't15 加固：日志只记错误类型/错误码，绝不原样插值异常对象');
      expect(dumped, isNot(contains('operation failed for value')));
    });

    test('源码约束：SECURE 日志不得插值密钥变量或异常对象，且不得用 print', () {
      final f = File('lib/services/secure_key_storage.dart');
      expect(f.existsSync(), isTrue,
          reason: '测试需在包根目录运行（找不到 lib/services/secure_key_storage.dart）');
      final src = f.readAsStringSync();

      expect(RegExp(r'\$\{?\s*value\s*\}?').hasMatch(src), isFalse,
          reason: r'日志/异常消息里出现了密钥值的插值（$value / ${value}）：'
              '密钥只允许进 Keystore，不允许进任何文本输出');
      expect(RegExp(r'log\([^)]*\$\{?\s*e\s*\}?').hasMatch(src), isFalse,
          reason: r'日志不得原样插值异常对象（$e）：异常文本可能带密钥');
      expect(src.contains('print('), isFalse, reason: '安全模块不允许 print');
    });
  });

  group('Android 分支（t15 注入点驱动：真跑，不再是 skip）', () {
    setUp(() {
      SecureKeyStorage.isAndroid = () => true; // 打开生产实际走的那条分支
      SecureKeyStorage.storage = fakeStore;
    });

    test('写入 → 读回同一密钥（写入用的是 api_key 这个键名）', () async {
      await SecureKeyStorage.writeApiKey(secret);
      expect(fakeStore.writes, [('api_key', secret)]);
      expect(await SecureKeyStorage.readApiKey(), secret);
      expect(fakeStore.readKeys, ['api_key']);
    });

    test('覆盖写 → 读回最新值（旧值被替换，不是并存）', () async {
      await SecureKeyStorage.writeApiKey('old-key');
      expect(await SecureKeyStorage.readApiKey(), 'old-key');
      await SecureKeyStorage.writeApiKey('new-key');
      expect(await SecureKeyStorage.readApiKey(), 'new-key');
      expect(fakeStore.values.values, hasLength(1),
          reason: '同一 key 只应有一个值');
    });

    test('写入空串 = 清空语义（读回 null，调用方走 DB 回退）', () async {
      // 该模块没有 delete API：清空只能靠写空串，readApiKey 把空值视为未配置。
      await SecureKeyStorage.writeApiKey(secret);
      expect(await SecureKeyStorage.readApiKey(), secret);
      await SecureKeyStorage.writeApiKey('');
      expect(await SecureKeyStorage.readApiKey(), isNull,
          reason: '空值必须等同「未配置」，否则会把空密钥当配置用');
    });

    test('读取失败 → 回退 null（异常与空值两种「读不到」）', () async {
      fakeStore.readError = PlatformException(code: 'keystore_unavailable');
      expect(await SecureKeyStorage.readApiKey(), isNull);

      fakeStore.readError = null;
      fakeStore.values['api_key'] = '';
      expect(await SecureKeyStorage.readApiKey(), isNull,
          reason: '空串读回也要当「没有」处理');
    });

    test('写入失败 → 静默（DB 副本仍在），异常不漏给调用方', () async {
      fakeStore.writeError = PlatformException(code: 'keystore_unavailable');
      await expectLater(SecureKeyStorage.writeApiKey(secret), completes);
      expect(DebugLogService.instance.exportToString(),
          contains('PlatformException(keystore_unavailable)'));
    });
  });
}

/// 内存版安全存储替身（t15 注入点用）：可注入读/写失败，并记录调用参数。
class _FakeSecureStore implements SecureKeyStore {
  final Map<String, String> values = {};
  final List<String> readKeys = [];
  final List<(String, String)> writes = [];
  Object? readError;
  Object? writeError;

  void _maybeThrow(Object? error) {
    if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
  }

  @override
  Future<String?> read(String key) async {
    readKeys.add(key);
    _maybeThrow(readError);
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes.add((key, value));
    _maybeThrow(writeError);
    values[key] = value;
  }
}
