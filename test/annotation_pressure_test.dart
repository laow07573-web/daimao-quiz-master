import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flashcard_app/models/ink_annotation.dart';
import 'package:flashcard_app/widgets/annotation_canvas.dart';
import 'package:flashcard_app/widgets/annotation_controller.dart';

/// v1.29 数位板压感修复：逐点宽度（真实压感 / 速度模拟）与数据兼容
void main() {
  group('真实压感：逐点宽度', () {
    test('宽度随压力增大，落笔后保留', () {
      final c = AnnotationController();
      c.beginStroke(const Offset(0.1, 0.5), 0.15, timeMs: 0);
      c.extendStroke(const Offset(0.2, 0.5), 0.30, timeMs: 16);
      c.extendStroke(const Offset(0.3, 0.5), 0.70, timeMs: 32);
      c.extendStroke(const Offset(0.4, 0.5), 1.00, timeMs: 48);

      final live = c.liveStroke!;
      expect(live.widths, isNotNull);
      expect(live.widths!.length, 4);
      expect(live.widthAt(0), lessThan(live.widthAt(3)));
      // 压力 1.0 → 普通笔基准宽度 3.0（末端点不参与平滑）
      expect(live.widthAt(3), closeTo(3.0, 0.001));

      c.endStroke();
      final s = c.strokes.single;
      expect(s.widths, isNotNull);
      expect(s.widths!.length, s.pointCount);
      expect(s.widthAt(3), greaterThan(s.widthAt(0)));
    });

    test('JSON 往返保留逐点宽度（保留 1 位小数）', () {
      const s = InkStroke(
        pts: [0.1, 0.5, 0.2, 0.5, 0.3, 0.5],
        color: 0xFFE53935,
        width: 3.0,
        widths: [1.47, 2.11, 3.0],
        penType: PenType.normal,
        frame: kFramePage,
      );
      final back = InkStroke.fromJson(
          jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(back.widths, isNotNull);
      expect(back.widths!.length, 3);
      expect(back.widthAt(0), closeTo(1.47, 0.06));
      expect(back.widthAt(2), closeTo(3.0, 0.06));
      expect(back.frame, kFramePage);
    });

    test('存量数据没有 ws → 回退整条统一宽度', () {
      final legacy = InkStroke.fromJson({
        'pts': [0.1, 0.1, 0.2, 0.2],
        'c': 0xFF212121,
        'w': 3.0,
      });
      expect(legacy.widths, isNull);
      expect(legacy.widthAt(0), 3.0);
      expect(legacy.widthAt(1), 3.0);
    });

    test('ws 长度与点数不符 → 忽略，回退统一宽度', () {
      final s = InkStroke.fromJson({
        'pts': [0.1, 0.1, 0.2, 0.2],
        'c': 0xFF212121,
        'w': 2.5,
        'ws': [1.0],
      });
      expect(s.widths, isNull);
      expect(s.widthAt(1), 2.5);
    });

    test('平移 / 换 frame 保留逐点宽度', () {
      const s = InkStroke(
        pts: [0.1, 0.1, 0.2, 0.2],
        color: 0xFF212121,
        width: 3.0,
        widths: [1.0, 2.0],
      );
      expect(s.translate(0.1, 0.1).widths, [1.0, 2.0]);
      expect(s.withFrame(kFramePage).widths, [1.0, 2.0]);
    });
  });

  group('无压感（鼠标 / Windows 引擎）：速度模拟', () {
    test('同一笔内：慢写段比快写段粗', () {
      // 前 4 点慢慢蹭（每 40ms 走 0.01），后 2 点快速划出（每 10ms 走 0.25）
      final pts = <double>[
        0.05, 0.5, 0.06, 0.5, 0.07, 0.5, 0.08, 0.5, 0.33, 0.5, 0.58, 0.5,
      ];
      final times = [0, 40, 80, 120, 130, 140];
      final ws = strokeWidths(
        pts: pts,
        pressures: List.filled(6, 1.0),
        timesMs: times,
        baseWidth: 3.0,
      )!;
      expect(ws[0], greaterThan(ws[5]));
      // 慢段 ≈ 1.155 倍、快段被压到下限 0.82 倍（两端点不参与平滑）
      expect(ws[0], closeTo(3.0 * 1.155, 0.05));
      expect(ws[5], closeTo(3.0 * kAnnoSpeedWidthMin, 0.05));
    });

    test('匀速直线、压力恒定 → 不生成逐点宽度（保持统一宽度）', () {
      final ws = strokeWidths(
        pts: [
          for (int i = 0; i < 6; i++) ...[i * 0.01, 0.5]
        ],
        pressures: List.filled(6, 1.0),
        timesMs: [for (int i = 0; i < 6; i++) i * 40],
        baseWidth: 3.0,
      );
      expect(ws, isNull);
    });

    test('匀速直线、压力恒定且时间相同 → 不生成逐点宽度', () {
      final c = AnnotationController();
      c.beginStroke(const Offset(0.1, 0.1), 1.0, timeMs: 0);
      c.extendStroke(const Offset(0.5, 0.5), 1.0, timeMs: 0);
      expect(c.liveStroke!.widths, isNull);
    });

    test('关闭速度模拟时，恒定压力不产生逐点宽度', () {
      final ws = strokeWidths(
        pts: [
          for (int i = 0; i < 6; i++) ...[i * 0.05, 0.5]
        ],
        pressures: List.filled(6, 1.0),
        timesMs: [for (int i = 0; i < 6; i++) i * 10],
        baseWidth: 3.0,
        simulateVelocity: false,
      );
      expect(ws, isNull);
    });
  });

  group('笔型约束', () {
    test('荧光笔不随压力/速度变宽（保持等宽半透明块）', () {
      final c = AnnotationController()..setPenType(PenType.highlighter);
      c.beginStroke(const Offset(0.1, 0.5), 0.20, timeMs: 0);
      c.extendStroke(const Offset(0.3, 0.5), 0.90, timeMs: 16);
      expect(c.liveStroke!.widths, isNull);
      // 宽度仍按压力均值（0.55）缩放，与修复前一致
      expect(c.liveStroke!.width, closeTo(10.0 * 0.55, 0.001));
    });
  });

  testWidgets('变宽笔迹可正常渲染', (tester) async {
    final c = AnnotationController();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 400,
          child: AnnotationCanvas(controller: c, interactive: true),
        ),
      ),
    ));
    c.beginStroke(const Offset(0.1, 0.5), 0.2, timeMs: 0);
    c.extendStroke(const Offset(0.3, 0.5), 0.9, timeMs: 16);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(c.liveStroke!.widths, isNotNull);
  });
}
