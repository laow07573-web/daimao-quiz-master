/// 导入「文档视图」的框选几何：文本行 → 题目框、拖拽/缩放/吸附的纯计算。
///
/// 坐标系约定（与渲染解耦，便于单测）：
/// - 输入是 [PdfTextLine]（PDF 点、y 向上，见 pdf_layout.dart）；
/// - 输出 [DocBox.rect] 一律**归一化到 0..1**（左上原点、y 向下），
///   这样换任何渲染倍率、任何屏幕宽度都不用重算。
library;

import 'dart:math' as math;
import 'dart:ui';

import 'pdf_layout.dart';

/// 框的类型。文档视图里用不同描边色区分。
enum DocBoxKind { question, option, answer, analysis, manual }

extension DocBoxKindLabel on DocBoxKind {
  String get label => switch (this) {
        DocBoxKind.question => '题目',
        DocBoxKind.option => '选项',
        DocBoxKind.answer => '答案',
        DocBoxKind.analysis => '解析',
        DocBoxKind.manual => '手绘',
      };
}

/// 文档上的一个框。[rect] 为归一化坐标（0..1）。
class DocBox {
  const DocBox({
    required this.id,
    required this.page,
    required this.rect,
    required this.kind,
    this.text = '',
    this.questionIndex,
  });

  final String id;

  /// 页码，1 起
  final int page;
  final Rect rect;
  final DocBoxKind kind;
  final String text;

  /// 关联的题目下标（列表视图里那份数据的 index）；null = 未关联
  final int? questionIndex;

  DocBox copyWith({
    String? id,
    int? page,
    Rect? rect,
    DocBoxKind? kind,
    String? text,
    int? questionIndex,
  }) =>
      DocBox(
        id: id ?? this.id,
        page: page ?? this.page,
        rect: rect ?? this.rect,
        kind: kind ?? this.kind,
        text: text ?? this.text,
        questionIndex: questionIndex ?? this.questionIndex,
      );

  @override
  String toString() =>
      'DocBox($id p$page ${kind.name} ${rect.left.toStringAsFixed(3)},'
      '${rect.top.toStringAsFixed(3)} ${rect.width.toStringAsFixed(3)}x'
      '${rect.height.toStringAsFixed(3)})';
}

/// PDF 点坐标（y 向上）→ 归一化（y 向下）
Rect pdfBoxToNormalized(PdfBox b, double pageWidth, double pageHeight) {
  final w = pageWidth <= 0 ? 1.0 : pageWidth;
  final h = pageHeight <= 0 ? 1.0 : pageHeight;
  return Rect.fromLTRB(
    (b.left / w).clamp(0.0, 1.0),
    (1 - b.top / h).clamp(0.0, 1.0),
    (b.right / w).clamp(0.0, 1.0),
    (1 - b.bottom / h).clamp(0.0, 1.0),
  );
}

/// 判断一行是不是「答案/解析」这类附属行，用于切出独立小框。
DocBoxKind? classifyLine(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  if (t.startsWith('答案') || t.startsWith('参考答案')) return DocBoxKind.answer;
  if (t.startsWith('解析') || t.startsWith('【解析】')) {
    return DocBoxKind.analysis;
  }
  return null;
}

/// 把一页文本行切成「题目框」。
///
/// 规则：遇到 [isQuestionStart] 命中的行就开新框；未命中则并入当前框。
/// 第一个题号之前的内容（页眉、页脚、上一题续文）并入第一个框，不另建。
/// 答案/解析行会**同时**被切出一个独立小框（挂在题目框内），方便单独挪。
List<DocBox> buildPageBoxes({
  required int page,
  required List<PdfTextLine> lines,
  required double pageWidth,
  required double pageHeight,
  required bool Function(String line) isQuestionStart,
  String idPrefix = 'auto',
  int? firstQuestionIndex,
}) {
  if (lines.isEmpty) return const [];

  final result = <DocBox>[];
  final buffer = <PdfTextLine>[];
  var order = 0;

  void flush() {
    if (buffer.isEmpty) return;
    PdfBox box = buffer.first.bounds;
    for (final l in buffer) {
      box = mergeBox(box, l.bounds);
    }
    result.add(DocBox(
      id: '$idPrefix-$page-q$order',
      page: page,
      rect: pdfBoxToNormalized(box, pageWidth, pageHeight),
      kind: DocBoxKind.question,
      text: buffer.map((e) => e.text).join('\n'),
      questionIndex:
          firstQuestionIndex == null ? null : firstQuestionIndex + order,
    ));
    // 附属行：答案 / 解析各自成框（不参与合并）；同题同类多行加后缀保证 ID 唯一
    final kindCounts = <DocBoxKind, int>{};
    for (final l in buffer) {
      final kind = classifyLine(l.text);
      if (kind == null) continue;
      final sub = kindCounts[kind] ?? 0;
      kindCounts[kind] = sub + 1;
      final id = sub == 0
          ? '$idPrefix-$page-${kind.name}$order'
          : '$idPrefix-$page-${kind.name}$order-$sub';
      result.add(DocBox(
        id: id,
        page: page,
        rect: pdfBoxToNormalized(l.bounds, pageWidth, pageHeight),
        kind: kind,
        text: l.text,
        questionIndex:
            firstQuestionIndex == null ? null : firstQuestionIndex + order,
      ));
    }
    order++;
    buffer.clear();
  }

  for (final l in lines) {
    if (isQuestionStart(l.text)) flush();
    buffer.add(l);
  }
  flush();
  return result;
}

// ---------------------------------------------------------------------------
// 拖拽 / 缩放 / 吸附
// ---------------------------------------------------------------------------

/// 把 [value] 吸附到 [targets] 里最近的一个（距离 ≤ [threshold] 才算）。
double snapValue(double value, Iterable<double> targets, double threshold) {
  var best = value;
  var bestDist = threshold;
  for (final t in targets) {
    final d = (t - value).abs();
    if (d <= bestDist) {
      bestDist = d;
      best = t;
    }
  }
  return best;
}

/// 四条边吸附：左右边吸 [xs]，上下边吸 [ys]。返回吸附后的矩形。
///
/// 只吸附**离得最近的那条边**（各方向一次），避免同时拉两条边把框拽变形。
Rect snapRect(
  Rect rect, {
  List<double> xs = const [],
  List<double> ys = const [],
  double threshold = 0.01,
  bool keepSize = true,
}) {
  var left = rect.left, right = rect.right, top = rect.top, bottom = rect.bottom;

  // 左右边：只有一条边在阈值内时也要能吸（未命中的一边距离记作无穷）
  final snappedLeft = snapValue(rect.left, xs, threshold);
  final snappedRight = snapValue(rect.right, xs, threshold);
  final dLeft = snappedLeft != rect.left
      ? (snappedLeft - rect.left).abs()
      : double.infinity;
  final dRight =
      snappedRight != rect.right ? (snappedRight - rect.right).abs() : double.infinity;
  if (dLeft <= dRight && dLeft.isFinite) {
    final d = snappedLeft - rect.left;
    left = snappedLeft;
    if (keepSize) right += d;
  } else if (dRight.isFinite) {
    final d = snappedRight - rect.right;
    right = snappedRight;
    if (keepSize) left += d;
  }

  // 上下边
  final snappedTop = snapValue(rect.top, ys, threshold);
  final snappedBottom = snapValue(rect.bottom, ys, threshold);
  final dTop =
      snappedTop != rect.top ? (snappedTop - rect.top).abs() : double.infinity;
  final dBottom = snappedBottom != rect.bottom
      ? (snappedBottom - rect.bottom).abs()
      : double.infinity;
  if (dTop <= dBottom && dTop.isFinite) {
    final d = snappedTop - rect.top;
    top = snappedTop;
    if (keepSize) bottom += d;
  } else if (dBottom.isFinite) {
    final d = snappedBottom - rect.bottom;
    bottom = snappedBottom;
    if (keepSize) top += d;
  }

  return Rect.fromLTRB(
    left.clamp(0.0, 1.0),
    top.clamp(0.0, 1.0),
    right.clamp(0.0, 1.0),
    bottom.clamp(0.0, 1.0),
  );
}

/// 吸附候选：页面边缘 + 其它框的边（供 [snapRect] 使用）
({List<double> xs, List<double> ys}) snapTargets(
  List<DocBox> others, {
  bool includePageEdges = true,
}) {
  final xs = <double>[if (includePageEdges) 0.0, if (includePageEdges) 1.0];
  final ys = <double>[if (includePageEdges) 0.0, if (includePageEdges) 1.0];
  for (final b in others) {
    xs
      ..add(b.rect.left)
      ..add(b.rect.right);
    ys
      ..add(b.rect.top)
      ..add(b.rect.bottom);
  }
  return (xs: xs, ys: ys);
}

/// 拖拽移动：整体平移并夹在页面内（不改变大小）。
Rect moveRect(Rect rect, Offset delta) {
  var dx = delta.dx, dy = delta.dy;
  if (rect.left + dx < 0) dx = -rect.left;
  if (rect.right + dx > 1) dx = 1 - rect.right;
  if (rect.top + dy < 0) dy = -rect.top;
  if (rect.bottom + dy > 1) dy = 1 - rect.bottom;
  return rect.shift(Offset(dx, dy));
}

/// 缩放时允许拉伸的角
enum DocBoxCorner { topLeft, topRight, bottomLeft, bottomRight }

/// 角点缩放：拖某个角，对角固定；最小尺寸 [minSize]（归一化）。
Rect resizeRect(
  Rect rect,
  DocBoxCorner corner,
  Offset delta, {
  double minSize = 0.03,
}) {
  var (l, t, r, b) = (rect.left, rect.top, rect.right, rect.bottom);
  switch (corner) {
    case DocBoxCorner.topLeft:
      l = math.min(l + delta.dx, r - minSize);
      t = math.min(t + delta.dy, b - minSize);
    case DocBoxCorner.topRight:
      r = math.max(r + delta.dx, l + minSize);
      t = math.min(t + delta.dy, b - minSize);
    case DocBoxCorner.bottomLeft:
      l = math.min(l + delta.dx, r - minSize);
      b = math.max(b + delta.dy, t + minSize);
    case DocBoxCorner.bottomRight:
      r = math.max(r + delta.dx, l + minSize);
      b = math.max(b + delta.dy, t + minSize);
  }
  return Rect.fromLTRB(
    l.clamp(0.0, 1.0),
    t.clamp(0.0, 1.0),
    r.clamp(0.0, 1.0),
    b.clamp(0.0, 1.0),
  );
}

/// 由两次拖拽点生成的「手绘框」（归一化，自动正向化）
Rect rectFromDrag(Offset start, Offset end) => Rect.fromPoints(start, end);
