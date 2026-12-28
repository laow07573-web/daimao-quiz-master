/// 单页低分栅格驱动的 PDF 图区检测器（纯 Dart，与 pdfrx 解耦，便于单测）。
///
/// 解决理工科 PDF（电工电路图 / 力学受力图 / 几何图）三大经典缺陷：
/// 1. 矢量图内漂浮标注（如 `U`, `V2`, `Z`, `V1`, `V`, `W`）被当成正文行把图横切碎，
///    同时混进题干变成 `UV2ZV1VWZZ` 乱字；
/// 2. 上下紧贴正文笔画下探的 1–2px 抗锯齿粘边蹭进公式图；
/// 3. 同页行内嵌有公式图片/矢量符号却无行间大空隙时漏掉混排警告。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'pdf_layout.dart';

/// 单页栅格图区检测输出。
class PdfRasterDetectionResult {
  const PdfRasterDetectionResult({
    required this.proseLines,
    required this.figures,
    required this.droppedDiagramLabels,
    required this.inlineGraphicLineCount,
  });

  /// 已剔除图内漂浮标注后的干净正文行。
  final List<PdfTextLine> proseLines;

  /// 完整裁紧的图区包围盒（PDF 点坐标，y 向上）。
  final List<PdfBox> figures;

  /// 确认位于图形墨迹内部并被剔除的漂浮标注行。
  final List<PdfTextLine> droppedDiagramLabels;

  /// 检测到行内片段间/行尾存在非文字公式图形墨迹的正文行数。
  final int inlineGraphicLineCount;
}

final RegExp _optionLinePattern =
    RegExp(r'^\s*(?:[（\(][A-Ha-h][）\)]|[A-Ha-h][\.、．\)）])(?:\s|$)');
final RegExp _proseLeadPattern = RegExp(
  r'^(?:【(?:参考|正确)?答案】|【解析】|(?:参考|正确)?答案(?:\s*[：:;；]|\s|$)|解析(?:\s*[：:;；]|\s|$)|解答\s*[：:;；]|(?:解|答)\s*[：:;；]|(?:解|答)$|所以|因|因此|故|已知|求|问|证明|综上|注|图\s*\d|表\s*\d|例\s*\d)[：:；;，,\s]?',
);
final RegExp _standaloneAnswerPattern = RegExp(
  r'^(?:对|错|正确|错误|是|否|true|false|√|×|[A-H](?:\s*[,，、/]\s*[A-H])*)$',
  caseSensitive: false,
);
final RegExp _cjkPunctPattern = RegExp(r'[。？！，；：、]');
final RegExp _cjkCharPattern = RegExp(r'[\u4e00-\u9fff]');

/// 判断一行是否可能是矢量图内的漂浮短标注（仅作候选，最终必须经纯图形墨迹邻域校验）。
bool isCandidateDiagramLabel(
  PdfTextLine line,
  PdfBox pageBox, {
  required bool Function(String) startsNewQuestion,
}) {
  final text = line.text.trim();
  if (text.isEmpty) return false;
  if (startsNewQuestion(text)) return false;
  if (_optionLinePattern.hasMatch(text)) return false;
  if (_proseLeadPattern.hasMatch(text)) return false;
  if (_standaloneAnswerPattern.hasMatch(text)) return false;
  if (text.contains('=')) return false; // 避免误删短等式答案如 I = 5A
  if (_cjkPunctPattern.hasMatch(text)) return false;
  if (_cjkCharPattern.allMatches(text).length > 2) return false;

  final compact = text.replaceAll(RegExp(r'\s+'), '');
  if (compact.length > 16) return false;
  final pw = boxWidth(pageBox);
  if (pw > 0 && boxWidth(line.bounds) > 0.62 * pw) return false;

  final tokens = text.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
  for (final tok in tokens) {
    if (tok.length > 7) return false;
  }
  return true;
}

/// 采样页面四边像素估算背景色（量化到 16 档取众数），兼容浅灰/浅蓝 PPT 背景与偏黄扫描底纸。
({int r, int g, int b}) _estimateBackgroundColor(img.Image raster) {
  final w = raster.width;
  final h = raster.height;
  final px = raster.getPixel(0, 0);
  final buckets = <int, ({int count, int rSum, int gSum, int bSum})>{};

  void sample(int x, int y) {
    raster.getPixel(x, y, px);
    final qr = (px.r.round() >> 4) & 0xF;
    final qg = (px.g.round() >> 4) & 0xF;
    final qb = (px.b.round() >> 4) & 0xF;
    final key = (qr << 8) | (qg << 4) | qb;
    final prev = buckets[key];
    buckets[key] = (
      count: (prev?.count ?? 0) + 1,
      rSum: (prev?.rSum ?? 0) + px.r.round(),
      gSum: (prev?.gSum ?? 0) + px.g.round(),
      bSum: (prev?.bSum ?? 0) + px.b.round(),
    );
  }

  final stepX = math.max(1, w ~/ 40);
  final stepY = math.max(1, h ~/ 40);
  for (var x = 0; x < w; x += stepX) {
    sample(x, 0);
    sample(x, h - 1);
  }
  for (var y = 0; y < h; y += stepY) {
    sample(0, y);
    sample(w - 1, y);
  }

  var best = (count: 0, rSum: 255, gSum: 255, bSum: 255);
  for (final v in buckets.values) {
    if (v.count > best.count) best = v;
  }
  if (best.count == 0) return (r: 255, g: 255, b: 255);
  return (
    r: (best.rSum / best.count).round(),
    g: (best.gSum / best.count).round(),
    b: (best.bSum / best.count).round(),
  );
}

/// 基于整页低分栅格图检测正文行、图内漂浮标注、完整图区及行内公式墨迹密度。
PdfRasterDetectionResult detectPdfFiguresFromRaster({
  required img.Image pageRaster,
  required List<PdfTextItem> textItems,
  required PdfBox pageBox,
  required bool Function(String) startsNewQuestion,
}) {
  final w = pageRaster.width;
  final h = pageRaster.height;
  final pw = boxWidth(pageBox);
  final ph = boxHeight(pageBox);
  if (w <= 0 || h <= 0 || pw <= 0 || ph <= 0) {
    final fallbackLines = groupTextLines(textItems);
    return PdfRasterDetectionResult(
      proseLines: fallbackLines,
      figures: const [],
      droppedDiagramLabels: const [],
      inlineGraphicLineCount: 0,
    );
  }

  final sx = w / pw;
  final sy = h / ph;

  final allLines = groupTextLinesWithItems(textItems);
  final confirmedProse = <PdfTextLineWithItems>[];
  final candidates = <PdfTextLineWithItems>[];
  for (final lw in allLines) {
    if (isCandidateDiagramLabel(lw.line, pageBox,
        startsNewQuestion: startsNewQuestion)) {
      candidates.add(lw);
    } else {
      confirmedProse.add(lw);
    }
  }

  // 自适应背景色 + 复用单个 Pixel 对象，消除每页数十万次 PixelUint8 分配
  final bg = _estimateBackgroundColor(pageRaster);
  final px = pageRaster.getPixel(0, 0);
  final ink = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    final rowOffset = y * w;
    for (var x = 0; x < w; x++) {
      pageRaster.getPixel(x, y, px);
      if (px.aNormalized < 0.05) continue;
      final dr = (px.r.round() - bg.r).abs();
      final dg = (px.g.round() - bg.g).abs();
      final db = (px.b.round() - bg.b).abs();
      if (dr > 22 || dg > 22 || db > 22) {
        ink[rowOffset + x] = 1;
      }
    }
  }

  // 纯图形墨迹网格：擦除全部确认正文片段(+1px)与候选标注片段(+2px)
  final graphicInk = Uint8List.fromList(ink);
  void eraseBox(PdfBox box, int pad) {
    final bpx = pdfBoxToPixels(box, pageBox, fullWidth: w, fullHeight: h);
    final x0 = math.max(0, bpx.x - pad);
    final y0 = math.max(0, bpx.y - pad);
    final x1 = math.min(w - 1, bpx.x + bpx.width - 1 + pad);
    final y1 = math.min(h - 1, bpx.y + bpx.height - 1 + pad);
    for (var y = y0; y <= y1; y++) {
      final rowOffset = y * w;
      for (var x = x0; x <= x1; x++) {
        graphicInk[rowOffset + x] = 0;
      }
    }
  }

  final prosePixelBands = <({int left, int right, int top, int bottom})>[];
  for (final lw in confirmedProse) {
    final linePx = pdfBoxToPixels(lw.line.bounds, pageBox,
        fullWidth: w, fullHeight: h);
    prosePixelBands.add((
      left: linePx.x,
      right: linePx.x + linePx.width,
      top: linePx.y,
      bottom: linePx.y + linePx.height,
    ));
    for (final it in lw.items) {
      eraseBox(it.bounds, 1);
    }
  }
  for (final lw in candidates) {
    for (final it in lw.items) {
      eraseBox(it.bounds, 2);
    }
  }

  // 逐个校验候选标注：仅当二维邻域（不跨过水平重叠的确认正文行）内纯图形墨迹 >= 24 时才认定为图内标注
  final padX = math.max(10, (32 * sx).round());
  final padY = math.max(6, (16 * sy).round());
  final droppedLabels = <PdfTextLine>[];
  final keptCandidates = <PdfTextLineWithItems>[];

  for (final lw in candidates) {
    var nearGraphicInk = 0;
    for (final it in lw.items) {
      final ipx = pdfBoxToPixels(it.bounds, pageBox, fullWidth: w, fullHeight: h);
      final cy = ipx.y + ipx.height ~/ 2;
      final x0 = math.max(0, ipx.x - padX);
      final x1 = math.min(w - 1, ipx.x + ipx.width - 1 + padX);
      var y0 = math.max(0, ipx.y - padY);
      var y1 = math.min(h - 1, ipx.y + ipx.height - 1 + padY);
      for (final band in prosePixelBands) {
        if (band.right < x0 || band.left > x1) continue;
        if (band.bottom <= cy && band.bottom > y0) {
          y0 = math.max(y0, band.bottom);
        }
        if (band.top >= cy && band.top - 1 < y1) {
          y1 = math.min(y1, band.top - 1);
        }
      }
      for (var y = y0; y <= y1; y++) {
        final rowOffset = y * w;
        for (var x = x0; x <= x1; x++) {
          nearGraphicInk += graphicInk[rowOffset + x];
        }
      }
      if (nearGraphicInk >= 24) break;
    }
    if (nearGraphicInk >= 24) {
      droppedLabels.add(lw.line);
    } else {
      keptCandidates.add(lw);
    }
  }

  final proseWithItems = [...confirmedProse, ...keptCandidates]
    ..sort((a, b) => b.line.bounds.top.compareTo(a.line.bounds.top));
  final proseLines = [for (final lw in proseWithItems) lw.line];

  // 行内公式/缺字图形密度检测：按 running maxRight 检查片段间水平空隙（>10pt）或行尾紧邻的纯图形墨迹
  var inlineGraphicLineCount = 0;
  for (final lw in proseWithItems) {
    final linePx = pdfBoxToPixels(lw.line.bounds, pageBox,
        fullWidth: w, fullHeight: h);
    final y0 = math.max(0, linePx.y - 2);
    final y1 = math.min(h - 1, linePx.y + linePx.height + 1);
    var rowGraphicInk = 0;

    final sortedItems = lw.items;
    if (sortedItems.isNotEmpty) {
      var maxRight = sortedItems.first.bounds.right;
      for (var i = 1; i < sortedItems.length; i++) {
        final next = sortedItems[i];
        final gapPt = next.bounds.left - maxRight;
        if (gapPt > 10.0) {
          final gapPx = pdfBoxToPixels(
            (
              left: maxRight,
              top: lw.line.bounds.top,
              right: next.bounds.left,
              bottom: lw.line.bounds.bottom,
            ),
            pageBox,
            fullWidth: w,
            fullHeight: h,
          );
          final x0 = math.max(0, gapPx.x);
          final x1 = math.min(w - 1, gapPx.x + gapPx.width - 1);
          for (var y = y0; y <= y1; y++) {
            final rowOffset = y * w;
            for (var x = x0; x <= x1; x++) {
              rowGraphicInk += graphicInk[rowOffset + x];
            }
          }
          if (rowGraphicInk >= 20) break;
        }
        if (next.bounds.right > maxRight) maxRight = next.bounds.right;
      }

      if (rowGraphicInk < 20) {
        final tailLeft = lw.line.bounds.right;
        final tailRight = math.min(pageBox.right, tailLeft + 90.0);
        if (tailRight > tailLeft) {
          final tailPx = pdfBoxToPixels(
            (
              left: tailLeft,
              top: lw.line.bounds.top,
              right: tailRight,
              bottom: lw.line.bounds.bottom,
            ),
            pageBox,
            fullWidth: w,
            fullHeight: h,
          );
          final x0 = math.max(0, tailPx.x);
          final x1 = math.min(w - 1, tailPx.x + tailPx.width - 1);
          for (var y = y0; y <= y1; y++) {
            final rowOffset = y * w;
            for (var x = x0; x <= x1; x++) {
              rowGraphicInk += graphicInk[rowOffset + x];
            }
          }
        }
      }
    }

    if (rowGraphicInk >= 20) {
      inlineGraphicLineCount++;
    }
  }

  // 基于干净正文行找垂直空隙，并在原始 ink（保留图内字母！）上裁切完整图区
  final gaps = findGapCandidates(lines: proseLines, page: pageBox);
  final splitThresholdPx = math.max(16, (28 * sy).round());
  final figures = <PdfBox>[];

  for (final gap in gaps) {
    if (boxHeight(gap.bounds) < 12) continue;
    final gpx = pdfBoxToPixels(gap.bounds, pageBox, fullWidth: w, fullHeight: h);
    final origGy0 = math.max(0, gpx.y);
    final origGy1 = math.min(h - 1, gpx.y + gpx.height - 1);
    var gy0 = origGy0;
    var gy1 = origGy1;
    final gx0 = math.max(0, gpx.x);
    final gx1 = math.min(w - 1, gpx.x + gpx.width - 1);
    if (gy1 <= gy0 || gx1 <= gx0) continue;

    bool rowHasInk(int y) {
      final rowOffset = y * w;
      for (var x = gx0; x <= gx1; x++) {
        if (ink[rowOffset + x] != 0) return true;
      }
      return false;
    }

    // 邻行粘边防误裁（Anti-bleed）：剥离紧贴上下文字行且与主图断开的 1–2px 残影笔画
    if (gap.above != null && gy1 - gy0 > 6) {
      var topEdgeInk = false;
      for (var d = 0; d < 2 && gy0 + d < gy1; d++) {
        if (rowHasInk(gy0 + d)) {
          topEdgeInk = true;
          break;
        }
      }
      if (topEdgeInk) {
        var clearIdx = -1;
        for (var d = 1; d <= 3 && gy0 + d < gy1; d++) {
          if (!rowHasInk(gy0 + d)) {
            clearIdx = gy0 + d;
            break;
          }
        }
        if (clearIdx >= 0) gy0 = clearIdx;
      }
    }
    if (gap.below != null && gy1 - gy0 > 6) {
      var botEdgeInk = false;
      for (var d = 0; d < 2 && gy1 - d > gy0; d++) {
        if (rowHasInk(gy1 - d)) {
          botEdgeInk = true;
          break;
        }
      }
      if (botEdgeInk) {
        var clearIdx = -1;
        for (var d = 1; d <= 3 && gy1 - d > gy0; d++) {
          if (!rowHasInk(gy1 - d)) {
            clearIdx = gy1 - d;
            break;
          }
        }
        if (clearIdx >= 0) gy1 = clearIdx;
      }
    }
    if (gy1 <= gy0) continue;

    // 垂直子带合并/拆分：白缝 < splitThresholdPx 合并为同一张完整图，
    // 只有出现 >= splitThresholdPx 的明显白带时才拆分堆叠的两张独立图。
    final bands = <({int y0, int y1})>[];
    int? bandStart;
    int? lastInkY;
    var emptyRun = 0;
    for (var y = gy0; y <= gy1; y++) {
      if (rowHasInk(y)) {
        bandStart ??= y;
        lastInkY = y;
        emptyRun = 0;
      } else if (bandStart != null) {
        emptyRun++;
        if (emptyRun >= splitThresholdPx) {
          bands.add((y0: bandStart, y1: lastInkY!));
          bandStart = null;
          lastInkY = null;
          emptyRun = 0;
        }
      }
    }
    if (bandStart != null && lastInkY != null) {
      bands.add((y0: bandStart, y1: lastInkY));
    }

    for (final band in bands) {
      var minX = w, minY = h, maxX = -1, maxY = -1, totalInk = 0, innerInk = 0;
      for (var y = band.y0; y <= band.y1; y++) {
        final rowOffset = y * w;
        // 相对原始 gap 边界判内部墨迹，既能挡住贴边残影，也不误伤居中的镂空小图形
        final isInnerY = (gap.above == null || y - origGy0 >= 4) &&
            (gap.below == null || origGy1 - y >= 4);
        for (var x = gx0; x <= gx1; x++) {
          if (ink[rowOffset + x] != 0) {
            totalInk++;
            if (isInnerY && (x - gx0 >= 4 && gx1 - x >= 4)) {
              innerInk++;
            }
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
          }
        }
      }
      if (totalInk < 30 || innerInk < 20 || maxX < 0) continue;

      final box = pixelsToPdfBox(
        minX - 1,
        minY - 1,
        maxX - minX + 3,
        maxY - minY + 3,
        pageBox,
        fullWidth: w,
        fullHeight: h,
      );
      final tight = (
        left: math.max(pageBox.left, box.left),
        top: math.min(gap.bounds.top, box.top),
        right: math.min(pageBox.right, box.right),
        bottom: math.max(gap.bounds.bottom, box.bottom),
      );
      if (boxWidth(tight) < 24 || boxHeight(tight) < 16) continue;
      figures.add(tight);
    }
  }

  figures.sort((a, b) => b.top.compareTo(a.top));
  return PdfRasterDetectionResult(
    proseLines: proseLines,
    figures: figures,
    droppedDiagramLabels: droppedLabels,
    inlineGraphicLineCount: inlineGraphicLineCount,
  );
}
