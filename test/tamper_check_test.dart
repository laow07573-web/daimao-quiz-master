import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/services/tamper_check.dart';

/// P1-8 + t15：`TamperCheck` 的回归网（**全部真跑，无 skip**）。
///
/// 模块契约（读源码可确认）：
/// - `officialHash` 是编译期硬编码的正式签名指纹（16 位 Base64），
///   比 SharedPreferences 锁存更抗「清除应用数据」绕过；
/// - `verify()`：debug 放行（开发便利）→ Android 走 MethodChannel
///   `com.flashcard.app/tamper` 取签名指纹比对 → 其他平台无签名概念放行；
/// - 通道异常 / 返回 null / 比对不一致一律拒绝（v1.0.2 fail-closed 修复，
///   此前所有异常路径都放行，防篡改形同虚设）。
///
/// t9 时「比对分支」在宿主上不可达：`verify()` 首句 `if (kDebugMode) return true`
/// 在 flutter test（只有 debug/JIT，没有 --release/--profile）下必然短路，
/// 而宿主也不是 Android（第二道门同样关着），所以那 5 条只能 skip——等于
/// **真正的防篡改比对从来没有测试**。t15 加了 [TamperCheck.isDebugBuild] 与
/// [TamperCheck.isAndroid] 两个 `@visibleForTesting` 注入点后全部转为真跑。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 原生侧通道（android/.../MainActivity.java 的 TAMPER_CHANNEL）。
  const tamperChannel = MethodChannel('com.flashcard.app/tamper');

  /// 注入点的出厂值（= 生产行为），用例结束必须还原。
  late bool Function() defaultIsDebugBuild;
  late bool Function() defaultIsAndroid;

  late List<MethodCall> nativeCalls;

  setUpAll(() {
    defaultIsDebugBuild = TamperCheck.isDebugBuild;
    defaultIsAndroid = TamperCheck.isAndroid;
  });

  /// 安装原生通道替身：记录调用，并按 [hash] 作答（null = 原生给的签名信息缺失）。
  void installNativeSignature(String? hash, {bool throwOnCall = false}) {
    nativeCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(tamperChannel, (call) async {
      nativeCalls.add(call);
      if (throwOnCall) {
        throw PlatformException(code: 'channel_failure');
      }
      return hash;
    });
  }

  /// 把注入点摆成「release 版 Android 真机」：两道门都打开，
  /// 于是 verify() 真的去比对原生签名指纹。
  void enterReleaseAndroid() {
    TamperCheck.isDebugBuild = () => false;
    TamperCheck.isAndroid = () => true;
  }

  setUp(() {
    TamperCheck.isDebugBuild = defaultIsDebugBuild;
    TamperCheck.isAndroid = defaultIsAndroid;
    installNativeSignature(TamperCheck.officialHash);
  });

  tearDown(() {
    TamperCheck.isDebugBuild = defaultIsDebugBuild;
    TamperCheck.isAndroid = defaultIsAndroid;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(tamperChannel, null);
  });

  group('注入点默认值 = 生产行为', () {
    test('默认构建判据就是 kDebugMode，默认平台判据就是 Platform.isAndroid', () {
      expect(defaultIsDebugBuild(), kDebugMode,
          reason: '默认值必须就是 kDebugMode（生产路径零行为变化）');
      expect(defaultIsAndroid(), Platform.isAndroid,
          reason: '默认值必须就是 Platform.isAndroid');
    });
  });

  group('签名指纹常量（fail-closed 的锚点）', () {
    test('officialHash 是 16 位 Base64 字符（与 MainActivity 输出格式一致）', () {
      expect(TamperCheck.officialHash, hasLength(16));
      expect(TamperCheck.officialHash, matches(RegExp(r'^[A-Za-z0-9+/]{16}$')),
          reason: '原生侧返回的是 SHA-256 → Base64 → 前 16 位，格式必须一致');
    });

    test('officialHash 被钉死：它与正式证书绑定，改动会让所有装机版拒绝启动', () {
      // 这个常量是「编译期硬编码」的安全锚点：正式包的签名指纹变了却忘记同步
      // 这个常量，所有已安装用户的启动都会被拒（比放行更难排查）。所以把它
      // 钉成测试事实，改动必须是有意为之并同步换证书。
      expect(TamperCheck.officialHash, 'Q6ngoZDOGzAlUFW0',
          reason: '正式证书（猫卷_正式签名.jks / 别名 quiz）的 SHA-256 前 16 位；'
              '换证书时必须同步更新并复核 android/.../MainActivity.java 的输出格式');
    });
  });

  group('宿主可达的放行分支（debug 放行 / 桌面无签名概念）', () {
    test('verify() 在宿主返回 true，且完全不触达原生签名通道', () async {
      final ok = await TamperCheck.verify();
      expect(ok, isTrue,
          reason: 'flutter test 是 debug 构建（kDebugMode 短路）；'
              'Windows 宿主的「桌面无签名概念」分支同样放行');
      expect(nativeCalls, isEmpty,
          reason: '宿主放行路径不得依赖平台通道：既不能因缺原生实现而崩溃，'
              '也不能在 debug 下真去读签名');
    });

    test('release 语义 + 非 Android（桌面）：无签名概念，放行且不触达通道', () async {
      TamperCheck.isDebugBuild = () => false; // 关掉 debug 短路
      expect(await TamperCheck.verify(), isTrue,
          reason: '桌面/其他平台没有签名校验概念，t15 前这条分支同样测不到');
      expect(nativeCalls, isEmpty,
          reason: '不是 Android 就不该去读原生签名');
    });

    test('原生通道被装成「触达即抛异常」时，verify() 仍不把异常漏给调用方', () async {
      installNativeSignature(null, throwOnCall: true);
      await expectLater(TamperCheck.verify(), completion(isA<bool>()));
      expect(nativeCalls, isEmpty, reason: 'debug 短路发生在通道调用之前');
    });

    test('verify() 是幂等的只读检查：多次调用结果一致', () async {
      final results =
          await Future.wait([for (var i = 0; i < 5; i++) TamperCheck.verify()]);
      expect(results.toSet(), {true});
    });
  });

  group('fail-closed 源码约束（异常不得放行）', () {
    test('catch 分支不得放行，且必须存在 false 返回', () {
      final f = File('lib/services/tamper_check.dart');
      expect(f.existsSync(), isTrue,
          reason: '测试需在包根目录运行（找不到 lib/services/tamper_check.dart）');
      final src = f.readAsStringSync();

      expect(RegExp(r'catch[^{]*\{[^}]*return\s+true').hasMatch(src), isFalse,
          reason: '存在「异常就放行」的 catch 分支：v1.0.2 设计审查修复的 fail-closed '
              '被回退了（android/app/build.gradle 里也注明了 profile 包不能靠 debug 短路兜底）');
      expect(RegExp(r'catch[^{]*\{[^}]*return\s+false').hasMatch(src), isTrue,
          reason: '异常路径必须 fail-closed 返回 false');
      expect(src.contains('kDebugMode'), isTrue,
          reason: 'debug 放行是明确设计，不该被无声删除（发布包靠它区分开发/正式）');
    });
  });

  group('Android 比对分支（t15 注入点驱动：真跑，不再是 skip）', () {
    test('指纹与官方一致 → 通过', () async {
      enterReleaseAndroid();
      installNativeSignature(TamperCheck.officialHash);
      expect(await TamperCheck.verify(), isTrue);
      expect(nativeCalls.map((c) => c.method), contains('getSignatureHash'),
          reason: '比对必须真的走原生通道');
    });

    test('指纹不一致（重签名/改包）→ 拒绝', () async {
      enterReleaseAndroid();
      installNativeSignature('AAAAAAAAAAAAAAAA');
      expect(await TamperCheck.verify(), isFalse);
    });

    test('边界：原生未提供签名信息（返回 null）→ 拒绝', () async {
      enterReleaseAndroid();
      installNativeSignature(null);
      expect(await TamperCheck.verify(), isFalse);
    });

    test('边界：指纹为空串 → 拒绝（空指纹≠官方指纹）', () async {
      enterReleaseAndroid();
      installNativeSignature('');
      expect(await TamperCheck.verify(), isFalse);
    });

    test('边界：通道异常 → 拒绝（fail-closed，此前版本会放行）', () async {
      enterReleaseAndroid();
      installNativeSignature(null, throwOnCall: true);
      expect(await TamperCheck.verify(), isFalse);
    });

    test('fail-closed 运行时确认：拒绝时不是「异常上抛」而是返回 false', () async {
      enterReleaseAndroid();
      installNativeSignature(null, throwOnCall: true);
      await expectLater(TamperCheck.verify(), completion(isFalse));
    });
  });
}
