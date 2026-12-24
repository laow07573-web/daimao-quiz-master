import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:flashcard_app/services/sync/sync_discovery.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';

/// 局域网同步失败时的**可用性**回归：
/// 状态栏不能把 `ClientException with SocketException: Connection refused
/// (OS Error: ..., errno = 111)` 原样丢给用户（真实反馈，见 2026-10-26 的
/// 真机 debug log），要翻成「对方没有响应 / 超时 / 不可达」这类能动作的提示；
/// 同时网络类失败要丢弃可能失效的发现记录，避免 10s TTL 内反复撞死地址。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('同步失败提示（describeSyncError）', () {
    test('连接被拒绝：指向「对端在前台 + 同一 Wi-Fi」', () {
      // 与真机日志同形的异常（ClientException 包着 SocketException）
      final e = http.ClientException(
        'Connection refused (OS Error: Connection refused, errno = 111), '
        'address = 172.25.35.82, port = 41448',
      );
      final msg = SyncEngine.describeSyncError(e);
      expect(msg, contains('连接被拒绝'));
      expect(msg, contains('前台'));
      expect(msg, contains('同一 Wi-Fi'));
      // 不能把原始异常直接甩出来
      expect(msg.contains('errno = 111'), isFalse);
    });

    test('超时：给出防火墙与同一 Wi-Fi 的排查方向', () {
      final msg = SyncEngine.describeSyncError(
        TimeoutException('Future not completed', const Duration(seconds: 30)),
      );
      expect(msg, contains('超时'));
      expect(msg, contains('防火墙'));
    });

    test('网络不可达：提示不同网段 / VPN', () {
      final msg = SyncEngine.describeSyncError(
        const SocketException('Network is unreachable'),
      );
      expect(msg, contains('网络不可达'));
      expect(msg, contains('VPN'));
    });

    test('非网络错误保持原样（截断到 60 字）', () {
      final msg = SyncEngine.describeSyncError(Exception('对端返回 500'));
      expect(msg, contains('对端返回 500'));
    });

    test('looksLikeNetworkFailure 只认网络类异常', () {
      expect(
        SyncEngine.looksLikeNetworkFailure(
          http.ClientException('SocketException: Connection refused'),
        ),
        isTrue,
      );
      expect(
        SyncEngine.looksLikeNetworkFailure(TimeoutException('x')),
        isTrue,
      );
      expect(
        SyncEngine.looksLikeNetworkFailure(Exception('识别码或签名未通过')),
        isFalse,
      );
    });
  });

  group('丢弃失效对端（forgetPeer）', () {
    test('丢弃后 peers 为空；同一信标再来会重新发现', () {
      final discovery = SyncDiscovery();
      var changed = 0;
      discovery.onPeersChanged = () => changed++;
      final beacon =
          SyncBeacon(token: SyncBeacon.newToken(), deviceName: '平板', port: 51631);

      discovery.handleDatagram(
        Uint8List.fromList(utf8.encode(beacon.encode())),
        InternetAddress('192.168.1.9'),
      );
      expect(discovery.peers.length, 1);
      expect(changed, 1);

      discovery.forgetPeer(discovery.peers.first.deviceId);
      expect(discovery.peers, isEmpty);
      expect(changed, 2, reason: '丢弃要通知 UI 刷新设备列表');

      // 对端下一次信标（每 3s 一次）会把它重新加回来
      discovery.handleDatagram(
        Uint8List.fromList(utf8.encode(beacon.encode())),
        InternetAddress('192.168.1.9'),
      );
      expect(discovery.peers.length, 1);
    });

    test('丢弃不存在的 id 不触发通知', () {
      final discovery = SyncDiscovery();
      var changed = 0;
      discovery.onPeersChanged = () => changed++;
      discovery.forgetPeer('not-here');
      expect(changed, 0);
    });
  });
}
