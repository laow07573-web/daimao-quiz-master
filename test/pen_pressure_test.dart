import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/services/pen_pressure_windows.dart';

void main() {
  group('Wintab 压力归一化', () {
    test('满量程边界', () {
      expect(WintabPressure.normalizePressure(0, 1023), 0.0);
      expect(WintabPressure.normalizePressure(1023, 1023), 1.0);
      expect(WintabPressure.normalizePressure(8191, 8191), 1.0);
    });

    test('中间值等比缩放', () {
      expect(
        WintabPressure.normalizePressure(512, 1023),
        closeTo(0.5005, 0.001),
      );
      // 各家驱动满量程不同（Wacom 1023 / Huion 8191 …），同一原始值换算结果不同
      expect(
        WintabPressure.normalizePressure(512, 8191),
        closeTo(0.0625, 0.0001),
      );
    });

    test('越界与非法满量程被夹住', () {
      expect(WintabPressure.normalizePressure(5000, 1023), 1.0);
      expect(WintabPressure.normalizePressure(-10, 1023), 0.0);
      expect(WintabPressure.normalizePressure(100, 0), 0.0);
      expect(WintabPressure.normalizePressure(100, -1), 0.0);
    });
  });

  group('Wintab 探测', () {
    test('无驱动/无设备时静默返回 null，不抛异常', () {
      // 本机通常没有 wintab32.dll；即便有驱动但没有数位板也应为 null。
      // 断言的重点是「不抛异常」，允许有硬件时返回实例。
      final instance = WintabPressure.instance;
      expect(() => WintabPressure.instance, returnsNormally);
      expect(WintabPressure.status, isNotEmpty);
      if (!Platform.isWindows) {
        expect(instance, isNull);
        expect(WintabPressure.status, contains('非 Windows'));
      }
    });

    test('单例多次访问返回同一对象', () {
      expect(
        identical(WintabPressure.instance, WintabPressure.instance),
        isTrue,
      );
    });

    test('没有新数据时 latest 返回 null', () {
      final instance = WintabPressure.instance;
      if (instance == null) return; // 没有数位板，跳过
      // 测试进程内没有笔在动，超过 1 毫秒的窗口就该判定为过期
      expect(instance.latest(maxAgeMs: 1), isNull);
    });
  });
}
