/// PDF 版面分析（纯几何）：文本分行、图区空隙检测、像素换算、图文交织与图归属。
///
/// 坐标系是 PDF 点、y 向上（top > bottom，原点在左下）；渲染像素则是 y 向下，
/// 两者的换算集中在 [pdfBoxToPixels] / [pixelsToPdfBox]。
/// 矩形用记录类型传递、与 pdfrx 解耦，便于单测。
library;

import 'dart:math' as math;

/// PDF 点坐标矩形（y 向上）
typedef PdfBox = ({double left, double top, double right, double bottom});

double boxWidth(PdfBox b) => b.right - b.left;

double boxHeight(PdfBox b) => b.top - b.bottom;

PdfBox mergeBox(PdfBox a, PdfBox b) => (
      left: math.min(a.left, b.left),
      top: math.max(a.top, b.top),
      right: math.max(a.right, b.right),
      bottom: math.min(a.bottom, b.bottom),
    );

/// 垂直重叠量（无重叠为负）
double vOverlap(PdfBox a, PdfBox b) =>
    math.min(a.top, b.top) - math.max(a.bottom, b.bottom);

/// 文本片段（pdfrx PdfPageTextFragment 的最小抽象）
class PdfTextItem {
  const PdfTextItem(this.text, this.bounds);
  final String text;
  final PdfBox bounds;
}

/// 文本行：行内片段已按左右合并，[bounds] 为行包围盒
class PdfTextLine {
  const PdfTextLine(this.text, this.bounds);
  final String text;
  final PdfBox bounds;
  double get height => bounds.top - bounds.bottom;
}

/// 文本行及其组成片段（供栅格图区检测精确清除文字墨迹）。
class PdfTextLineWithItems {
  const PdfTextLineWithItems(this.line, this.items);
  final PdfTextLine line;
  final List<PdfTextItem> items;
}

/// 片段合并成带原始片段列表的行：自上而下、行内自左到右。
List<PdfTextLineWithItems> groupTextLinesWithItems(List<PdfTextItem> items,
    {double wordGap = 1.5}) {
  if (items.isEmpty) return const [];
  final nonBlank = [
    for (final it in items)
      if (it.text.trim().isNotEmpty) it,
  ];
  if (nonBlank.isEmpty) return const [];
  final sorted = nonBlank
    ..sort((x, y) {
      final c = y.bounds.top.compareTo(x.bounds.top); // 页首在前
      return c != 0 ? c : x.bounds.left.compareTo(y.bounds.left);
    });

  final groups = <List<PdfTextItem>>[];
  final groupBoxes = <PdfBox>[];
  for (final it in sorted) {
    int? targetIdx;
    for (var gi = 0; gi < groups.length; gi++) {
      final box = groupBoxes[gi];
      final ov = vOverlap(box, it.bounds);
      if (ov >= 0.5 * boxHeight(it.bounds) ||
          (groups[gi].length == 1 && ov >= 0.5 * boxHeight(box))) {
        targetIdx = gi;
        break;
      }
    }
    if (targetIdx != null) {
      groups[targetIdx].add(it);
      groupBoxes[targetIdx] = mergeBox(groupBoxes[targetIdx], it.bounds);
    } else {
      groups.add([it]);
      groupBoxes.add(it.bounds);
    }
  }

  final result = <PdfTextLineWithItems>[];
  for (final g in groups) {
    final rowItems = [...g]
      ..sort((x, y) => x.bounds.left.compareTo(y.bounds.left));
    var box = rowItems.first.bounds;
    final buf = StringBuffer();
    double? prevRight;
    for (final it in rowItems) {
      if (prevRight != null && it.bounds.left - prevRight > wordGap) {
        buf.write(' ');
      }
      // 片段文本自带的换行/首尾空白是抽取噪声，压平它
      buf.write(it.text.trim());
      prevRight = it.bounds.right;
      box = mergeBox(box, it.bounds);
    }
    // 空白行丢弃：空行会把图区空隙切碎，归属判定跟着失真
    final trimmed = buf.toString().trim();
    if (trimmed.isEmpty) continue;
    result.add(PdfTextLineWithItems(PdfTextLine(trimmed, box), rowItems));
  }
  result.sort((x, y) => y.line.bounds.top.compareTo(x.line.bounds.top));
  return result;
}

/// 片段合并成行：自上而下、行内自左到右。
/// 同一行判定按垂直重叠（不同字号混排也稳），行内水平空隙 ≥ [wordGap] 补空格。
List<PdfTextLine> groupTextLines(List<PdfTextItem> items,
    {double wordGap = 1.5}) =>
    [
      for (final lw in groupTextLinesWithItems(items, wordGap: wordGap)) lw.line,
    ];

/// 行间空隙候选（含页顶/页底空隙）。带宽取满页宽——图可能只占部分宽度，
/// 实际范围由调用方渲染取样后裁紧。
class PdfGap {
  const PdfGap(this.bounds, {this.above, this.below});
  final PdfBox bounds;

  /// 空隙上方最近行（页顶空隙为 null）
  final PdfTextLine? above;

  /// 空隙下方最近行（页底空隙为 null）
  final PdfTextLine? below;
  double get height => bounds.top - bounds.bottom;
}

/// 空隙高度阈值 = max([minGap], [gapFactor] × 行高中位数)。
/// 图所在带必然显著高于普通行距，普通换行/段距不会误报。
double figureGapThreshold(List<PdfTextLine> lines,
    {double minGap = 24, double gapFactor = 1.8}) {
  if (lines.isEmpty) return minGap;
  final heights = lines.map((l) => l.height).toList()..sort();
  return math.max(minGap, gapFactor * heights[heights.length ~/ 2]);
}

List<PdfGap> findGapCandidates({
  required List<PdfTextLine> lines,
  required PdfBox page,
  double minGap = 24,
  double gapFactor = 1.8,
}) {
  // 整页无文字：整页作候选（整页图/扫描页）
  if (lines.isEmpty) return [PdfGap(page)];
  final threshold =
      figureGapThreshold(lines, minGap: minGap, gapFactor: gapFactor);
  final gaps = <PdfGap>[];

  final topH = page.top - lines.first.bounds.top;
  if (topH >= threshold) {
    gaps.add(PdfGap(
      (left: page.left, top: page.top, right: page.right, bottom: lines.first.bounds.top),
      below: lines.first,
    ));
  }
  for (var i = 0; i + 1 < lines.length; i++) {
    final a = lines[i], b = lines[i + 1];
    final h = a.bounds.bottom - b.bounds.top;
    if (h >= threshold) {
      gaps.add(PdfGap(
        (left: page.left, top: a.bounds.bottom, right: page.right, bottom: b.bounds.top),
        above: a,
        below: b,
      ));
    }
  }
  final bottomH = lines.last.bounds.bottom - page.bottom;
  if (bottomH >= threshold) {
    gaps.add(PdfGap(
      (left: page.left, top: lines.last.bounds.bottom, right: page.right, bottom: page.bottom),
      above: lines.last,
    ));
  }
  return gaps;
}

/// PDF 点（y 向上）→ 渲染像素（y 向下）
({int x, int y, int width, int height}) pdfBoxToPixels(
  PdfBox box,
  PdfBox page, {
  required int fullWidth,
  required int fullHeight,
}) {
  final pw = boxWidth(page);
  final ph = boxHeight(page);
  if (pw <= 0 || ph <= 0 || fullWidth <= 0 || fullHeight <= 0) {
    return (x: 0, y: 0, width: 0, height: 0);
  }
  final sx = fullWidth / pw;
  final sy = fullHeight / ph;
  final x0 = ((box.left - page.left) * sx).floor();
  final y0 = ((page.top - box.top) * sy).floor(); // y 翻转
  final x1 = ((box.right - page.left) * sx).ceil();
  final y1 = ((page.top - box.bottom) * sy).ceil();
  return (
    x: x0,
    y: y0,
    width: math.max(0, x1 - x0),
    height: math.max(0, y1 - y0),
  );
}

/// 渲染像素矩形 → PDF 点（取样裁紧后的图区回写）
PdfBox pixelsToPdfBox(
  int x,
  int y,
  int w,
  int h,
  PdfBox page, {
  required int fullWidth,
  required int fullHeight,
}) {
  if (fullWidth <= 0 || fullHeight <= 0) {
    return (left: page.left, top: page.top, right: page.left, bottom: page.top);
  }
  final sx = boxWidth(page) / fullWidth;
  final sy = boxHeight(page) / fullHeight;
  return (
    left: page.left + x * sx,
    top: page.top - y * sy,
    right: page.left + (x + w) * sx,
    bottom: page.top - (y + h) * sy,
  );
}

/// 版面流元素：文字段或图区（按阅读序输出）
sealed class PdfFlowItem {
  const PdfFlowItem();
}

class PdfFlowTextItem extends PdfFlowItem {
  const PdfFlowTextItem(this.line);
  final PdfTextLine line;
}

class PdfFlowFigureItem extends PdfFlowItem {
  const PdfFlowFigureItem(this.bounds, {this.attachToNext = false});
  final PdfBox bounds;

  /// 前置图（「上图所示」）：占位符挂到下一文本行之前
  final bool attachToNext;
}

final RegExp _explicitAboveFigurePattern =
    RegExp(r'上图|前图|上两图|上面.*图');
final RegExp _answerLeadLinePattern = RegExp(
  r'^(?:【(?:参考|正确)?答案】|【解析】|(?:参考|正确)?答案(?:\s*[：:;；]|\s|$)|解析(?:\s*[：:;；]|\s|$)|解答\s*[：:;；]|(?:解|答)\s*[：:;；]|(?:解|答)$|所以|因此|故|由图|代入|证明|综上|如图所示)',
);

/// 自上而下把文本行与图区交织成阅读流，并做图归属：
///
/// - 图落在题干与选项之间等位置 → 留在原位（「下图所示」版式）；
/// - 下一题明确提及「上图/前图」且图离它不比离上一行远 → 前置图（挂到该行之后以落入该题块）；
/// - 下一题未明确提及「上图/前图」时：
///   - 若上方处于解答/结论段（含多行解答）→ 绝不偷挂给下一题；
///   - 若为页顶图（`above == null`）→ 仅在紧贴下一题（`gapBelow <= 48pt`）时才视为前置图，防跨页偷图；
///   - 否则要求明显贴近下一题（`gapBelow * 1.4 <= gapAbove`）才视为前置图。
List<PdfFlowItem> assemblePageFlow({
  required List<PdfTextLine> lines,
  required List<PdfBox> figures,
  required bool Function(String lineText) startsNewQuestion,
}) {
  // 预扫描多行解答段状态，避免第 2+ 行答案下的公式图被下一题偷走
  final sortedLines = [...lines]
    ..sort((a, b) => b.bounds.top.compareTo(a.bounds.top));
  final lineInAnswer = <PdfTextLine, bool>{};
  var inAns = false;
  for (final l in sortedLines) {
    final t = l.text.trim();
    final isSubStep = inAns && RegExp(r'^\s*[（\(]\s*\d+\s*[）\)]').hasMatch(t);
    if (!isSubStep && startsNewQuestion(t)) {
      inAns = false;
    } else if (_answerLeadLinePattern.hasMatch(t)) {
      inAns = true;
    }
    lineInAnswer[l] = inAns;
  }

  final attachTo = <PdfBox, PdfTextLine>{}; // 前置图 → 归属行
  final attachBoxes = <PdfBox>{};

  for (final fig in figures) {
    PdfTextLine? above;
    PdfTextLine? below;
    for (final l in sortedLines) {
      if (l.bounds.bottom >= fig.top) {
        if (above == null || l.bounds.bottom < above.bounds.bottom) above = l;
      } else if (l.bounds.top <= fig.bottom) {
        if (below == null || l.bounds.top > below.bounds.top) below = l;
      }
    }
    final gapAbove =
        above == null ? double.infinity : above.bounds.bottom - fig.top;
    final gapBelow =
        below == null ? double.infinity : fig.bottom - below.bounds.top;
    if (below != null && startsNewQuestion(below.text)) {
      final explicitAbove = _explicitAboveFigurePattern.hasMatch(below.text);
      final aboveIsAnswer =
          above != null && (lineInAnswer[above] == true || _answerLeadLinePattern.hasMatch(above.text.trim()));
      final shouldAttach = explicitAbove
          ? gapBelow <= gapAbove
          : (above == null
              ? gapBelow <= 48.0
              : (!aboveIsAnswer && gapBelow * 1.4 <= gapAbove));
      if (shouldAttach) {
        attachTo[fig] = below;
        attachBoxes.add(fig);
      }
    }
  }

  // 阅读序合并：前置图不占原位，改挂到归属行之后（以落进该题的文本块）
  final entries = <({double topY, PdfTextLine? line, PdfBox? fig})>[
    for (final l in lines) (topY: l.bounds.top, line: l, fig: null),
    for (final f in figures)
      if (!attachBoxes.contains(f)) (topY: f.top, line: null, fig: f),
  ]..sort((x, y) => y.topY.compareTo(x.topY));

  final out = <PdfFlowItem>[];
  final pendingByLine = <PdfTextLine, List<PdfBox>>{};
  attachTo.forEach((fig, line) => (pendingByLine[line] ??= []).add(fig));

  for (final e in entries) {
    final line = e.line;
    if (line != null) {
      out.add(PdfFlowTextItem(line));
      final pending = pendingByLine.remove(line);
      if (pending != null) {
        // 前置图（「上图所示」）紧跟题号行之后：占位符因此落进该题的
        // 文本块内——放在行前会随切块落进上一题
        pending.sort((x, y) => y.top.compareTo(x.top));
        for (final f in pending) {
          out.add(PdfFlowFigureItem(f, attachToNext: true));
        }
      }
    } else {
      out.add(PdfFlowFigureItem(e.fig!));
    }
  }
  // 兜底：归属行未出现（理论上不会），按原位收尾
  for (final fs in pendingByLine.values) {
    for (final f in fs) {
      out.add(PdfFlowFigureItem(f, attachToNext: true));
    }
  }
  return out;
}
