import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

import 'package:flashcard_app/services/backup_crypto.dart';

/// 备份口令编码改为 UTF-8 之后，**老备份仍然打得开**的回归测试。
///
/// 背景：[BackupCrypto.deriveKey] 现在按 UTF-8 取口令字节；1.29.0 及更早取的是
/// `password.codeUnits`（UTF-16 码元）。纯 ASCII 口令两种派生完全相同，但中文
/// 等多字节口令会派生出完全不同的密钥——只换派生方式而不保留旧路径的话，
/// 用户升级后就再也解不开自己以前的加密备份了。
///
/// 这里刻意**在测试里重新实现一遍旧版算法**（不复用生产代码里的 legacy 分支），
/// 造出「旧版本生成的容器」再交给现在的 [BackupCrypto.decrypt] 解，
/// 这样才有证明力。
void main() {
  const saltLen = 16;
  const nonceLen = 12;
  const tagLen = 16;

  /// 旧版（≤1.29.0）密钥派生：口令按 UTF-16 码元取字节。
  Uint8List legacyKey(String password, Uint8List salt, int iterations) {
    final derivator = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    return derivator.process(Uint8List.fromList(password.codeUnits));
  }

  /// 旧版 encrypt：盐与 nonce 固定（可复现），其余与当时实现一致。
  Uint8List legacyEncrypt(List<int> plain, String password) {
    final iterations =
        BackupCrypto.iterationsByCode[BackupCrypto.defaultIterCode]!;
    final salt =
        Uint8List.fromList(List<int>.generate(saltLen, (i) => 0x10 + i));
    final nonce =
        Uint8List.fromList(List<int>.generate(nonceLen, (i) => 0x20 + i));
    final key = legacyKey(password, salt, iterations);

    final data = Uint8List.fromList(plain);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(true,
          AEADParameters(KeyParameter(key), tagLen * 8, nonce, Uint8List(0)));
    final out = Uint8List(cipher.getOutputSize(data.length));
    final len1 = cipher.processBytes(data, 0, data.length, out, 0);
    final len2 = cipher.doFinal(out, len1);

    final result = Uint8List(BackupCrypto.headerLength + len1 + len2);
    result.setRange(0, BackupCrypto.magic.length, BackupCrypto.magic);
    result[5] = BackupCrypto.formatVersion;
    result[6] = BackupCrypto.defaultIterCode;
    result.setRange(7, 7 + saltLen, salt);
    result.setRange(7 + saltLen, BackupCrypto.headerLength, nonce);
    result.setRange(BackupCrypto.headerLength,
        BackupCrypto.headerLength + len1 + len2, out);
    return result;
  }

  group('旧版（codeUnits 派生）的加密备份仍可解开', () {
    test('非 ASCII 口令：旧容器 → 新 decrypt 成功', () {
      const pwd = '猫卷备份口令2026'; // 含中文：codeUnits 与 UTF-8 不同
      final plain = List<int>.generate(1024, (i) => i % 256);
      final sealed = legacyEncrypt(plain, pwd);

      expect(BackupCrypto.looksEncrypted(sealed), isTrue);
      final back = BackupCrypto.decrypt(sealed, pwd);
      expect(back, isNotNull, reason: '老备份（codeUnits 派生）必须仍能打开');
      expect(back, equals(plain));
    });

    test('纯 ASCII 口令：两种派生等价，旧容器同样可解', () {
      final sealed = legacyEncrypt(List<int>.filled(64, 7), 'pw123456');
      final back = BackupCrypto.decrypt(sealed, 'pw123456');
      expect(back, isNotNull);
      expect(back, equals(List<int>.filled(64, 7)));
    });

    test('旧容器 + 错误口令仍返回 null（兼容路径不放松校验）', () {
      final sealed = legacyEncrypt(List<int>.filled(64, 7), '猫卷口令');
      expect(BackupCrypto.decrypt(sealed, '猫卷口令x'), isNull);
      expect(BackupCrypto.decrypt(sealed, 'wrong-pass'), isNull);
    });
  });

  group('新导出走 UTF-8 派生', () {
    test('非 ASCII 口令：新加密 → 新 decrypt 往返一致', () {
      const pwd = '猫卷备份口令2026';
      final plain = List<int>.generate(300, (i) => (i * 7) % 256);
      final sealed = BackupCrypto.encrypt(plain, pwd);
      expect(BackupCrypto.decrypt(sealed, pwd), equals(plain));
    });

    test('非 ASCII 口令下新旧派生确实不同（证明这次改动真的生效）', () {
      final salt = Uint8List.fromList(List<int>.filled(16, 1));
      expect(BackupCrypto.deriveKey('猫卷', salt, 1000),
          isNot(equals(BackupCrypto.deriveKeyLegacy('猫卷', salt, 1000))));
    });

    test('纯 ASCII 口令下新旧派生完全一致（老备份不必多试一次的根据）', () {
      final salt = Uint8List.fromList(List<int>.filled(16, 2));
      expect(BackupCrypto.deriveKey('pw123456', salt, 1000),
          equals(BackupCrypto.deriveKeyLegacy('pw123456', salt, 1000)));
    });
  });
}
