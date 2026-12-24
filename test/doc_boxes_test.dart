import 'dart:ui';

import 'package:flashcard_app/utils/doc_boxes.dart';
import 'package:flashcard_app/utils/pdf_layout.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一页 600x800 的样例页，y 向上（top > bottom）
const double _pw = 600;
const double _ph = 800;

PdfTextLine _line(String text, double left, double top, double right,
        double bottom) =>
    PdfTextLine(text, (left: left, top: top, right: right, bottom: bottom));

bool _isQuestionStart(String line) =>
    line.startsWith('1.') || line.startsWith('2.');

void main() {
  group('pdfBoxToNormalized', () {
    test('PDF 点 y 向上 → 归一化 y 向下', () {
      final r = pdfBoxToNormalized(
        (left: 50, top: 800, right: 550, bottom: 700),
        _pw,
        _ph,
      );
      expect(r.left, closeTo(50 / 600, 1e-9));
      expect(r.top, closeTo(0.0, 1e-9));
      expect(r.right, closeTo(550 / 600, 1e-9));
      expect(r.bottom, closeTo(100 / 800, 1e-9));
      // 归一化后 top 必须小于 bottom（y 向下）
      expect(r.top, lessThan(r.bottom));
    });

    test('页尺寸非法时不产生 NaN', () {
      final r = pdfBoxToNormalized(
        (left: 0, top: 0, right: 0, bottom: 0),
        0,
        0,
      );
      expect(r.left.isNaN, isFalse);
      expect(r.top.isNaN, isFalse);
      expect(r.right.isNaN, isFalse);
      expect(r.bottom.isNaN, isFalse);
      expect(r.left, 0.0);
      expect(r.right, 0.0);
    });
  });

  group('classifyLine', () {
    test('答案 / 解析 各自归类', () {
      expect(classifyLine('答案：A'), DocBoxKind.answer);
      expect(classifyLine('参考答案'), DocBoxKind.answer);
      expect(classifyLine('解析：因为所以'), DocBoxKind.analysis);
      expect(classifyLine('【解析】因为所以'), DocBoxKind.analysis);
      expect(classifyLine('A. 选项'), isNull);
      expect(classifyLine('   '), isNull);
    });
  });

  group('buildPageBoxes', () {
    final lines = [
      _line('1. 题干一', 50, 800, 550, 760),
      _line('A. 选项', 50, 750, 300, 730),
      _line('答案：A', 50, 720, 200, 705),
      _line('2. 题干二', 50, 690, 550, 650),
    ];

    test('按题号切块，答案额外成框', () {
      final boxes = buildPageBoxes(
        page: 1,
        lines: lines,
        pageWidth: _pw,
        pageHeight: _ph,
        isQuestionStart: _isQuestionStart,
      );
      expect(boxes.length, 3);
      expect(boxes.map((b) => b.kind).toList(), [
        DocBoxKind.question,
        DocBoxKind.answer,
        DocBoxKind.question,
      ]);
      expect(boxes[0].text, '1. 题干一\nA. 选项\n答案：A');
      // 题目框包住整块：从最上面一行到最下面一行
      expect(boxes[0].rect.top, closeTo(0.0, 1e-9));
      expect(boxes[0].rect.bottom, closeTo((800 - 705) / 800, 1e-9));
      // 答案框只有那一行
      expect(boxes[1].text, '答案：A');
    });

    test('questionIndex 从 firstQuestionIndex 起顺延', () {
      final boxes = buildPageBoxes(
        page: 3,
        lines: lines,
        pageWidth: _pw,
        pageHeight: _ph,
        isQuestionStart: _isQuestionStart,
        idPrefix: 'p3',
        firstQuestionIndex: 5,
      );
      expect(boxes[0].questionIndex, 5);
      expect(boxes[1].questionIndex, 5);
      expect(boxes[2].questionIndex, 6);
      expect(boxes[0].id, 'p3-3-q0');
      expect(boxes[0].page, 3);
    });

    test('空页返回空列表', () {
      final boxes = buildPageBoxes(
        page: 1,
        lines: const [],
        pageWidth: _pw,
        pageHeight: _ph,
        isQuestionStart: _isQuestionStart,
      );
      expect(boxes, isEmpty);
    });
  });

  group('吸附', () {
    test('snapValue 只在阈值内吸附，且取最近', () {
      expect(snapValue(0.104, [0.1], 0.01), 0.1);
      expect(snapValue(0.12, [0.1], 0.01), 0.12);
      expect(snapValue(0.48, [0.5, 0.47], 0.02), 0.47);
    });

    test('只有一条边在阈值内也能吸（保持尺寸）', () {
      final r = snapRect(
        const Rect.fromLTRB(0.099, 0.3, 0.499, 0.6),
        xs: const [0.1],
        threshold: 0.01,
      );
      expect(r.left, closeTo(0.1, 1e-9));
      expect(r.width, closeTo(0.4, 1e-9));
      expect(r.top, closeTo(0.3, 1e-9));
    });

    test('右边吸附时左边跟着走，尺寸不变', () {
      final r = snapRect(
        const Rect.fromLTRB(0.2, 0.3, 0.503, 0.6),
        xs: const [0.5],
        threshold: 0.01,
      );
      expect(r.right, closeTo(0.5, 1e-9));
      expect(r.width, closeTo(0.303, 1e-9));
    });

    test('没有候选就不动', () {
      const src = Rect.fromLTRB(0.2, 0.3, 0.4, 0.5);
      final r = snapRect(src, xs: const [0.9], ys: const [0.05], threshold: 0.01);
      expect(r, src);
    });

    test('snapTargets 含页边与其它框的四边', () {
      final t = snapTargets([
        const DocBox(
          id: 'a',
          page: 1,
          rect: Rect.fromLTRB(0.2, 0.3, 0.4, 0.5),
          kind: DocBoxKind.question,
        ),
      ]);
      expect(t.xs, containsAll(<double>[0.0, 1.0, 0.2, 0.4]));
      expect(t.ys, containsAll(<double>[0.0, 1.0, 0.3, 0.5]));

      final noEdges = snapTargets([], includePageEdges: false);
      expect(noEdges.xs, isEmpty);
      expect(noEdges.ys, isEmpty);
    });
  });

  group('移动与缩放', () {
    test('moveRect 夹在页内', () {
      final atLeft = moveRect(
        const Rect.fromLTRB(0.0, 0.0, 0.3, 0.3),
        const Offset(-0.2, -0.2),
      );
      expect(atLeft.left, 0.0);
      expect(atLeft.top, 0.0);
      expect(atLeft.width, closeTo(0.3, 1e-9));

      final atRight = moveRect(
        const Rect.fromLTRB(0.7, 0.7, 1.0, 1.0),
        const Offset(0.5, 0.5),
      );
      expect(atRight.right, 1.0);
      expect(atRight.bottom, 1.0);

      final free = moveRect(
        const Rect.fromLTRB(0.2, 0.2, 0.5, 0.5),
        const Offset(0.1, 0.05),
      );
      expect(free.left, closeTo(0.3, 1e-9));
      expect(free.top, closeTo(0.25, 1e-9));
    });

    test('resizeRect 对角固定', () {
      const src = Rect.fromLTRB(0.2, 0.2, 0.6, 0.6);

      final tl = resizeRect(src, DocBoxCorner.topLeft, const Offset(-0.1, -0.1));
      expect(tl.left, closeTo(0.1, 1e-9));
      expect(tl.top, closeTo(0.1, 1e-9));
      expect(tl.right, closeTo(0.6, 1e-9));
      expect(tl.bottom, closeTo(0.6, 1e-9));

      final br =
          resizeRect(src, DocBoxCorner.bottomRight, const Offset(0.2, 0.2));
      expect(br.right, closeTo(0.8, 1e-9));
      expect(br.bottom, closeTo(0.8, 1e-9));
      expect(br.left, closeTo(0.2, 1e-9));

      final tr =
          resizeRect(src, DocBoxCorner.topRight, const Offset(0.1, -0.1));
      expect(tr.right, closeTo(0.7, 1e-9));
      expect(tr.top, closeTo(0.1, 1e-9));
      expect(tr.left, closeTo(0.2, 1e-9));
      expect(tr.bottom, closeTo(0.6, 1e-9));
    });

    test('resizeRect 不小于 minSize，也不越出页面', () {
      final tiny = resizeRect(
        const Rect.fromLTRB(0.2, 0.2, 0.25, 0.25),
        DocBoxCorner.topLeft,
        const Offset(0.5, 0.5),
      );
      expect(tiny.width, closeTo(0.03, 1e-9));
      expect(tiny.height, closeTo(0.03, 1e-9));

      final out = resizeRect(
        const Rect.fromLTRB(0.0, 0.0, 0.4, 0.4),
        DocBoxCorner.topLeft,
        const Offset(-0.5, -0.5),
      );
      expect(out.left, 0.0);
      expect(out.top, 0.0);
    });

    test('rectFromDrag 自动正向化', () {
      final r = rectFromDrag(const Offset(0.6, 0.6), const Offset(0.2, 0.3));
      expect(r.left, closeTo(0.2, 1e-9));
      expect(r.top, closeTo(0.3, 1e-9));
      expect(r.right, closeTo(0.6, 1e-9));
      expect(r.bottom, closeTo(0.6, 1e-9));
    });
  });

  group('DocBox', () {
    test('copyWith 只改指定字段', () {
      const box = DocBox(
        id: 'x',
        page: 2,
        rect: Rect.fromLTRB(0.1, 0.1, 0.2, 0.2),
        kind: DocBoxKind.manual,
        text: '原文',
        questionIndex: 7,
      );
      final moved = box.copyWith(rect: const Rect.fromLTRB(0.3, 0.3, 0.4, 0.4));
      expect(moved.id, 'x');
      expect(moved.page, 2);
      expect(moved.kind, DocBoxKind.manual);
      expect(moved.text, '原文');
      expect(moved.questionIndex, 7);
      expect(moved.rect.left, closeTo(0.3, 1e-9));
    });

    test('每种类型都有中文标签', () {
      expect(DocBoxKind.question.label, '题目');
      expect(DocBoxKind.option.label, '选项');
      expect(DocBoxKind.answer.label, '答案');
      expect(DocBoxKind.analysis.label, '解析');
      expect(DocBoxKind.manual.label, '手绘');
    });
  });
}
