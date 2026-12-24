import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/sync/sync_pair_payload.dart';

/// 2026-10-08 用户要求：「长的字符串……要支持复制或者直接生成一个二维码，
/// 另一台设备只要通过猫卷扫码就可以连上。」
///
/// 二维码载荷是配对入口，解析错了会连到错误设备或直接连不上，所以锁住：
/// 编码/解码往返一致、拒绝非本应用二维码、容忍裸码、版本不认识的拒绝。
void main() {
  const code = 'ABCDEFGH12345678';

  group('编码与往返', () {
    test('带设备名与地址的载荷可原样还原', () {
      const p = SyncPairPayload(
        code: code,
        deviceName: '小米15',
        ip: '192.168.1.7',
        port: 51630,
      );
      final decoded = SyncPairPayload.decode(p.encode());
      expect(decoded, isNotNull);
      expect(decoded!.code, code);
      expect(decoded.deviceName, '小米15');
      expect(decoded.ip, '192.168.1.7');
      expect(decoded.port, 51630);
      expect(decoded.hasAddress, isTrue);
    });

    test('设备名含空格/中文也能往返（走 URL 编码）', () {
      const p = SyncPairPayload(code: code, deviceName: '我的 平板 A');
      final decoded = SyncPairPayload.decode(p.encode())!;
      expect(decoded.deviceName, '我的 平板 A');
    });

    test('只有识别码时也能编码，且 hasAddress 为 false', () {
      const p = SyncPairPayload(code: code);
      final raw = p.encode();
      expect(raw, contains('code=$code'));
      final decoded = SyncPairPayload.decode(raw)!;
      expect(decoded.code, code);
      expect(decoded.hasAddress, isFalse);
    });

    test('端口缺失/非法时 hasAddress 为 false（不能让扫码方连到空地址）', () {
      const p = SyncPairPayload(code: code, ip: '192.168.1.7');
      expect(p.hasAddress, isFalse);
      expect(SyncPairPayload.decode(p.encode())!.hasAddress, isFalse);
    });
  });

  group('解码的拒绝与容忍', () {
    test('别的应用的二维码一律拒绝（避免乱连）', () {
      expect(SyncPairPayload.decode('https://example.com/x'), isNull);
      expect(SyncPairPayload.decode('weixin://abc'), isNull);
      expect(SyncPairPayload.decode(''), isNull);
      expect(SyncPairPayload.decode('   '), isNull);
    });

    test('缺 code 的载荷拒绝', () {
      expect(
          SyncPairPayload.decode('${SyncPairPayload.scheme}:1?name=x'), isNull);
      expect(
          SyncPairPayload.decode('${SyncPairPayload.scheme}:1?code='), isNull);
    });

    test('未来版本号拒绝（不猜未知格式）', () {
      expect(SyncPairPayload.decode('${SyncPairPayload.scheme}:2?code=$code'),
          isNull);
    });

    test('容忍裸识别码：临时码与 16 位长码都能直接填', () {
      final temp = SyncPairPayload.decode('12345678');
      expect(temp, isNotNull);
      expect(temp!.code, '12345678');

      final long = SyncPairPayload.decode(code);
      expect(long, isNotNull);
      expect(long!.code, code);

      // 带连字符抄写形式也认
      final grouped = SyncPairPayload.decode(SyncCode.formatDeviceCode(code));
      expect(grouped, isNotNull);
      expect(grouped!.code, code);
    });

    // 2026-10-14（t4 余波收口）：临时码位数必须跟 SyncCode.tempCodeLength 走。
    // 曾写死 6 —— t4 把临时码改成 8 位后，裸 8 位码解不出来（扫码宽松路径退化）。
    test('裸临时码按 SyncCode.tempCodeLength 识别（不再写死 6 位）', () {
      expect(SyncCode.tempCodeLength, 8, reason: '当前临时码是 8 位');
      final bare = SyncPairPayload.decode('12345678');
      expect(bare, isNotNull, reason: '裸 8 位临时码必须能解出来');
      expect(bare!.code, '12345678');

      // 带空格/连字符抄写也认（compact 后位数不变）
      final spaced = SyncPairPayload.decode('1234 5678');
      expect(spaced, isNotNull);
      expect(spaced!.code, '12345678');
    });

    test('位数不对的裸码仍一律拒绝（短码 / 超长码）', () {
      final digits = '12345678';
      for (final bad in <String>[
        '1234567', // 比临时码短一位
        digits + '9', // 比临时码长一位
        '12345', // 明显太短（曾按 6 位识别时的历史值）
        '123456789012345', // 15 位：既不是临时码也不是长码
        '12345678901234567', // 17 位：比长码多一位
      ]) {
        expect(SyncPairPayload.decode(bad), isNull,
            reason: '长度不符合单一来源常量的裸码必须拒绝：$bad');
      }
    });

    test('带前缀的正常路径与二维码路径不受影响（8 位码照常往返）', () {
      const p = SyncPairPayload(
        code: '87654321',
        deviceName: '平板',
        ip: '192.168.1.9',
        port: 51630,
      );
      final decoded = SyncPairPayload.decode(p.encode());
      expect(decoded, isNotNull);
      expect(decoded!.code, '87654321');
      expect(decoded.deviceName, '平板');
      expect(decoded.ip, '192.168.1.9');
      expect(decoded.port, 51630);
      // 手抄带连字符的 8 位码同样认
      expect(SyncPairPayload.decode('8765-4321')!.code, '87654321');
    });

    test('既不是临时码位数也不是长码字符集的裸文本拒绝', () {
      expect(SyncPairPayload.decode('hello world'), isNull);
      expect(SyncPairPayload.decode('1234567'), isNull);
    });
  });

  test('scheme 前缀与载荷格式稳定（改动会破坏已发出的二维码）', () {
    expect(SyncPairPayload.scheme, 'maojuan-sync');
    expect(SyncPairPayload.version, 1);
    const p = SyncPairPayload(code: code);
    expect(p.encode(), 'maojuan-sync:1?code=$code');
  });
}
