import 'package:flashcard_app/services/pen_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 模拟原生侧通过 MethodChannel 推一条消息进来。
Future<void> sendFromNative(String method, Object? args) async {
  final data = const StandardMethodCodec().encodeMethodCall(MethodCall(method, args));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(PenChannel.channel.name, data, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PenChannel.reset();
    PenChannel.install();
  });

  tearDown(PenChannel.reset);

  test('没有样本时 latest 返回 null', () {
    expect(PenChannel.latest(), isNull);
    expect(PenChannel.lastPressure, isNull);
    expect(PenChannel.sampleCount, 0);
  });

  test('收到原生推来的笔压后能读到', () async {
    await sendFromNative('pressure', 0.42);
    expect(PenChannel.latest(), 0.42);
    expect(PenChannel.lastPressure, 0.42);
    expect(PenChannel.sampleCount, 1);
  });

  test('压力 0 也算有效读数（笔尖刚接触板面）', () async {
    await sendFromNative('pressure', 0);
    // 若把 0 当“没有数据”，落笔那一下就会退化成 1.0，笔迹忽粗。
    expect(PenChannel.latest(), 0.0);
    expect(PenChannel.lastPressure, 0.0);
  });

  test('连续样本取最新值并累计计数', () async {
    await sendFromNative('pressure', 0.1);
    await sendFromNative('pressure', 0.9);
    expect(PenChannel.latest(), 0.9);
    expect(PenChannel.sampleCount, 2);
  });

  test('非数字参数与其他方法名都被忽略', () async {
    await sendFromNative('pressure', 'high');
    await sendFromNative('tilt', 0.5);
    expect(PenChannel.latest(), isNull);
    expect(PenChannel.sampleCount, 0);
  });

  test('超过 maxAgeMs 没新样本就返回 null', () async {
    await sendFromNative('pressure', 0.5);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(PenChannel.latest(maxAgeMs: 5), isNull);
    // 放宽窗口又能读到，说明只是“过期”而不是“被清掉”。
    expect(PenChannel.latest(), 0.5);
  });
}
