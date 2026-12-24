import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/services/sync/sync_code.dart';

/// 2026-10-08 用户定稿：识别码分两种形式。
/// - 8 位数字 = 临时分享用（当面给对方，一次性，有有效期；2026-10-14 P1-5 由 6 位加长）
/// - 长字符串 = 由设备码派生，可复制/生成二维码，长期配对用（**只作识别**）
///
/// 这些测试锁住「哪些码能通过、哪些必须被拒」——它是「不把数据同步到
/// 不想同步的设备」这条需求的唯一门禁，必须有回归保护。
/// 2026-10-14 P1-5 起还锁住：请求签名（body 完整性 + 防重放）、
/// 来源/配对校验与失败限流（SyncAuthGate）。
void main() {
  group('设备码派生', () {
    test('同一设备 id 永远派生同一个码（跨会话稳定）', () {
      const id = 'device-abc-123';
      expect(SyncCode.deviceCodeOf(id), SyncCode.deviceCodeOf(id));
    });

    test('不同设备 id 派生不同的码', () {
      expect(SyncCode.deviceCodeOf('dev-a'),
          isNot(SyncCode.deviceCodeOf('dev-b')));
    });

    test('派生结果长度固定且只含字母表字符（无易混的 I/L/O/U）', () {
      final code = SyncCode.deviceCodeOf('device-xyz');
      expect(code.length, SyncCode.codeLength);
      expect(code, matches(RegExp(r'^[0-9A-HJKMNP-TV-Z]+$')));
    });

    test('首尾空白不影响派生（设备名/id 可能带空格）', () {
      expect(SyncCode.deviceCodeOf(' dev-a '), SyncCode.deviceCodeOf('dev-a'));
    });

    test('展示形式每 4 位一组', () {
      expect(
          SyncCode.formatDeviceCode('ABCDEFGHIJKLMNOP'), 'ABCD-EFGH-IJKL-MNOP');
    });
  });

  group('临时码生成', () {
    test('是 8 位数字且首位不为 0（P1-5 由 6 位加长）', () {
      expect(SyncCode.tempCodeLength, greaterThanOrEqualTo(8));
      for (var i = 0; i < 50; i++) {
        final code = SyncCode.generateTempCode(Random(i));
        expect(code.length, SyncCode.tempCodeLength);
        expect(code, matches(RegExp(r'^[1-9][0-9]+$')));
      }
    });

    test('有效期默认 10 分钟', () {
      expect(SyncCode.tempCodeTtl, const Duration(minutes: 10));
    });
  });

  group('校验 accepts', () {
    const deviceId = 'unit-test-device';
    final deviceCode = SyncCode.deviceCodeOf(deviceId);
    final later = DateTime(2026, 10, 8, 12, 0);

    test('设备码通过——带分组连字符也通过（用户抄写时会带连字符）', () {
      expect(
          SyncCode.accepts(
              presented: deviceCode, deviceCode: deviceCode, now: later),
          isTrue);
      expect(
          SyncCode.accepts(
              presented: SyncCode.formatDeviceCode(deviceCode),
              deviceCode: deviceCode,
              now: later),
          isTrue);
    });

    test('大小写与易混字符宽容（小写、把 0 抄成 O 都能通过）', () {
      expect(
          SyncCode.accepts(
              presented: deviceCode.toLowerCase(),
              deviceCode: deviceCode,
              now: later),
          isTrue);
      final withO = deviceCode.replaceAll('0', 'O');
      expect(
          SyncCode.accepts(
              presented: withO, deviceCode: deviceCode, now: later),
          isTrue);
    });

    test('临时码在有效期内通过', () {
      expect(
          SyncCode.accepts(
              presented: '123456',
              deviceCode: deviceCode,
              tempCode: '123456',
              tempExpiry: later.add(const Duration(minutes: 5)),
              now: later),
          isTrue);
    });

    test('临时码过期后被拒（一次性场景不能长留后门）', () {
      expect(
          SyncCode.accepts(
              presented: '123456',
              deviceCode: deviceCode,
              tempCode: '123456',
              tempExpiry: later.subtract(const Duration(seconds: 1)),
              now: later),
          isFalse);
    });

    test('别的设备的码被拒', () {
      expect(
          SyncCode.accepts(
              presented: SyncCode.deviceCodeOf('someone-else'),
              deviceCode: deviceCode,
              tempCode: '123456',
              tempExpiry: later.add(const Duration(minutes: 5)),
              now: later),
          isFalse);
    });

    test('空码被拒（没带识别码的陌生请求一律拒绝）', () {
      expect(
          SyncCode.accepts(presented: '', deviceCode: deviceCode, now: later),
          isFalse);
      expect(
          SyncCode.accepts(
              presented: '   ', deviceCode: deviceCode, now: later),
          isFalse);
    });

    test('没有临时码时，6 位数字不会被误接受', () {
      expect(
          SyncCode.accepts(
              presented: '123456', deviceCode: deviceCode, now: later),
          isFalse);
    });
  });

  group('临时码存活判断（UI 用）', () {
    final now = DateTime(2026, 10, 8, 12, 0);
    test('未生成时为 false；未过期 true；过期 false', () {
      expect(SyncCode.tempCodeAlive(null, null, now: now), isFalse);
      expect(
          SyncCode.tempCodeAlive(
              '12345678', now.add(const Duration(minutes: 1)),
              now: now),
          isTrue);
      expect(
          SyncCode.tempCodeAlive(
              '12345678', now.subtract(const Duration(minutes: 1)),
              now: now),
          isFalse);
    });
  });

  // ══════════ P1-5：请求签名（body 完整性 + 防重放）══════════

  group('请求签名', () {
    const code = 'ABCDEFGH12345678';
    const method = 'POST';
    const path = '/sync/exchange';
    const scope = 'full';
    final ts = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
    const nonce = 'aabbccdd00112233';
    final body = utf8.encode('{"device_id":"peer","banks":[]}');

    String sign({List<int>? withBody, String? withCode, String? withTs}) =>
        SyncCode.signExchange(
          code: withCode ?? code,
          method: method,
          path: path,
          scope: scope,
          timestamp: withTs ?? ts,
          nonce: nonce,
          body: withBody ?? body,
        );

    String? verify({
      required String signature,
      List<int>? withBody,
      String? withCode,
      String? withTs,
      String? withPath,
      DateTime? now,
    }) =>
        SyncCode.verifyExchange(
          code: withCode ?? code,
          presentedSignature: signature,
          method: method,
          path: withPath ?? path,
          scope: scope,
          timestamp: withTs ?? ts,
          nonce: nonce,
          body: withBody ?? body,
          now: now,
        );

    test('正确的签名通过', () {
      expect(verify(signature: sign()), isNull);
    });

    test('body 被改动（哪怕一个字节）即失败——这就是 P1-5 要的完整性', () {
      final tampered = utf8.encode('{"device_id":"peer","banks":[{"x":1}]}');
      expect(
          verify(signature: sign(), withBody: tampered), 'signature mismatch');
    });

    test('换码/换路径/换范围签名都失效（签名绑定码与请求语义）', () {
      expect(verify(signature: sign(), withCode: 'OTHERCODE1234567'),
          'signature mismatch');
      expect(verify(signature: sign(), withPath: '/sync/info'),
          'signature mismatch');
    });

    test('时间戳过期或来自未来都拒绝（防旧包重放）', () {
      final oldTs =
          '${DateTime.now().subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/ 1000}';
      final oldSig = sign(withTs: oldTs);
      expect(verify(signature: oldSig, withTs: oldTs), 'signature expired');

      final futureTs =
          '${DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch ~/ 1000}';
      expect(verify(signature: sign(withTs: futureTs), withTs: futureTs),
          'signature in the future');
    });

    test('缺签名/时间戳/nonce 一律拒绝', () {
      expect(verify(signature: ''), 'signature missing');
      expect(
          SyncCode.verifyExchange(
            code: code,
            presentedSignature: sign(),
            method: method,
            path: path,
            scope: scope,
            timestamp: '',
            nonce: nonce,
            body: body,
          ),
          'timestamp missing');
      expect(
          SyncCode.verifyExchange(
            code: code,
            presentedSignature: sign(),
            method: method,
            path: path,
            scope: scope,
            timestamp: ts,
            nonce: '',
            body: body,
          ),
          'nonce missing');
    });

    test('每次生成的时间戳+nonce 都不同（防重放的基本前提）', () {
      final a = SyncCode.newSignatureStamp();
      final b = SyncCode.newSignatureStamp();
      expect(a.$2, isNot(b.$2));
      expect(a.$2.length, 32);
    });
  });

  // ══════════ 跨端一致性：设备码配对（t26 复现）══════════
  //
  // 真实两端的分工是这样的：
  //   A（发起方，用 B 的**设备码**配对）→ 请求头/签名出示的都是 B 的码；
  //   B（接收方）→ 收到的 `X-Sync-Code` 正是 **B 自己的设备码**。
  // 所以接收端必须接受「对方出示的正是本机设备码」这一情形，否则设备码配对
  // 的端到端交换永远 403（t4 引入的跨端不一致）。
  group('跨端一致性：接收端收到自己的设备码', () {
    const deviceB = 'device-b-cross';
    final codeB = SyncCode.deviceCodeOf(deviceB);
    const deviceA = 'device-a-cross';
    final codeA = SyncCode.deviceCodeOf(deviceA);

    SyncAuthGate receiverGate({String? tempCode, DateTime? expiry}) {
      SyncAuthGate.overrideLocalPrefixesForTest({'192.168.1'});
      // B 这台设备的闸门：本机码是 codeB，白名单里是配对时录入的 A 的码
      final gate = SyncAuthGate()
        ..deviceCode = codeB
        ..trustPeerCode(codeA);
      if (tempCode != null) gate.setTempCode(tempCode, expiry);
      return gate;
    }

    tearDown(() => SyncAuthGate.overrideLocalPrefixesForTest(null));

    test('复现：A 用 B 的设备码发起交换 → 当前被拒（own device code presented）', () {
      final gate = receiverGate();
      final decision =
          gate.authorize(presented: codeB, sourceIp: '192.168.1.30');
      expect(decision.ok, isTrue,
          reason: '设备码配对必须能端到端通：接收端收到的就是自己的设备码，'
              '拒了它等于扫码/识别码配对不可用（t4 跨端不一致）');
    });

    test('对照：临时码分享路径一直被放行（证明复现不是环境问题）', () {
      final at = DateTime(2026, 10, 14, 12, 0);
      final gate = receiverGate(
          tempCode: '12345678', expiry: at.add(const Duration(minutes: 5)));
      expect(
          gate
              .authorize(
                  presented: '12345678', sourceIp: '192.168.1.30', now: at)
              .ok,
          isTrue);
    });

    test('安全性不倒退：陌生码仍拒、非本网段仍拒、限流仍生效', () {
      final gate = receiverGate();
      // 陌生码（既不是本机码、也不是白名单对端码、也不是临时码）
      expect(
          gate
              .authorize(presented: 'STRANGER1234567', sourceIp: '192.168.1.30')
              .ok,
          isFalse);
      // 本机码但从非本网段来
      expect(gate.authorize(presented: codeB, sourceIp: '203.0.113.9').ok,
          isFalse);
    });
  });

  // ══════════ P1-5：认证闸门（配对白名单 + 来源地址 + 失败限流）══════════

  group('认证闸门 SyncAuthGate', () {
    const myDevice = 'gate-device';
    final myCode = SyncCode.deviceCodeOf(myDevice);
    const peerCode = 'PEERCODEABCDEFGH';

    SyncAuthGate buildGate({String? tempCode, DateTime? expiry}) {
      SyncAuthGate.overrideLocalPrefixesForTest({'192.168.1'});
      final gate = SyncAuthGate()
        ..deviceCode = myCode
        ..trustPeerCode(peerCode);
      if (tempCode != null) gate.setTempCode(tempCode, expiry);
      return gate;
    }

    tearDown(() => SyncAuthGate.overrideLocalPrefixesForTest(null));

    test('已配对的对端码从本网段来 → 放行', () {
      final gate = buildGate();
      expect(gate.authorize(presented: peerCode, sourceIp: '192.168.1.20').ok,
          isTrue);
    });

    test('未配对的码被拒（陌生人拿不到数据）', () {
      final gate = buildGate();
      final decision = gate.authorize(
          presented: 'SOMEONEELSE12345', sourceIp: '192.168.1.30');
      expect(decision.ok, isFalse);
      expect(decision.reason, 'code mismatch');
    });

    // 2026-10-14（t26）：这条断言原本锁「拒本机自己的设备码」，但那个前提是错的
    // —— 发起方出示的是**对端**码，所以接收方收到的正是自己的设备码，拒掉它等于
    // 设备码配对永远 403。此处改为锁真正要守的两条边界：不在局域网内要拒；
    // 放行时地址必须能绑定（同网段）。详见下面「跨端一致性」组。
    test('本机设备码只对本机局域网内的来源放行（t26 修正原断言前提）', () {
      // 非本网段来源：仍一律拒
      final outside =
          buildGate().authorize(presented: myCode, sourceIp: '203.0.113.9');
      expect(outside.ok, isFalse);
      expect(outside.reason, 'source not on local network');

      // 同网段来源：放行（设备码配对的正常形态）
      final inside =
          buildGate().authorize(presented: myCode, sourceIp: '192.168.1.30');
      expect(inside.ok, isTrue);
    });

    test('非本机网段的来源被拒（不再无条件 accept 任意地址）', () {
      final gate = buildGate();
      final decision =
          gate.authorize(presented: peerCode, sourceIp: '203.0.113.9');
      expect(decision.ok, isFalse);
      expect(decision.reason, 'source not on local network');
    });

    test('回环来源放行（同机调试/单测场景）', () {
      final gate = buildGate();
      expect(gate.authorize(presented: peerCode, sourceIp: '127.0.0.1').ok,
          isTrue);
    });

    test('未过期的临时码放行，过期后拒绝', () {
      final at = DateTime(2026, 10, 14, 12, 0);
      final gate = buildGate(
          tempCode: '12345678', expiry: at.add(const Duration(minutes: 5)));
      expect(
          gate
              .authorize(
                  presented: '12345678', sourceIp: '192.168.1.20', now: at)
              .ok,
          isTrue);
      expect(
          gate
              .authorize(
                  presented: '12345678',
                  sourceIp: '192.168.1.20',
                  now: at.add(const Duration(minutes: 6)))
              .ok,
          isFalse);
    });

    test('同一来源连续失败达到上限后一律拒绝（限流）', () {
      final gate = buildGate();
      for (var i = 0; i < gate.maxFailures; i++) {
        expect(
            gate
                .authorize(presented: 'WRONGCODE$i', sourceIp: '192.168.1.50')
                .ok,
            isFalse);
      }
      final blocked =
          gate.authorize(presented: peerCode, sourceIp: '192.168.1.50');
      expect(blocked.ok, isFalse);
      expect(blocked.reason, 'too many failures');
      // 别的来源不受影响（不误伤已配对设备）
      expect(gate.authorize(presented: peerCode, sourceIp: '192.168.1.51').ok,
          isTrue);
    });

    test('陌生码失败只限流来源，不全局作废本机临时码（防同网段 DoS）', () {
      final at = DateTime(2026, 10, 14, 12, 0);
      final gate = buildGate(
          tempCode: '12345678', expiry: at.add(const Duration(minutes: 5)));
      SyncAuthDecision? last;
      for (var i = 0; i < gate.maxFailures; i++) {
        last = gate.authorize(
            presented: 'BADCODE000$i', sourceIp: '192.168.2.$i', now: at);
      }
      expect(last!.invalidatedTempCode, isFalse);
      expect(gate.tempCode, '12345678', reason: '临时码仍可正常分享');
      // 正常对端拿正确临时码仍能放行
      expect(
          gate
              .authorize(
                  presented: '12345678', sourceIp: '192.168.1.20', now: at)
              .ok,
          isTrue);
    });

    test('已配对码的地址可随 DHCP 变化重新绑定', () {
      final gate = buildGate();
      expect(gate.authorize(presented: peerCode, sourceIp: '192.168.1.20').ok,
          isTrue);
      expect(gate.trustedPeers[SyncCode.normalize(peerCode)], '192.168.1.20');
      expect(gate.authorize(presented: peerCode, sourceIp: '192.168.1.77').ok,
          isTrue);
      expect(gate.trustedPeers[SyncCode.normalize(peerCode)], '192.168.1.77');
    });

    test('nonce 只能用一次（重放被拒）', () {
      final gate = buildGate();
      final at = DateTime(2026, 10, 14, 12, 0);
      expect(gate.acceptNonce('nonce-1', now: at), isTrue);
      expect(gate.acceptNonce('nonce-1', now: at), isFalse);
      expect(gate.acceptNonce('nonce-2', now: at), isTrue);
    });
  });
}
