import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;
import 'package:pdfrx/pdfrx.dart';

import '../models/question_image.dart';
import '../utils/math_symbol_normalizer.dart';
import '../utils/pdf_figure_detector.dart';
import '../utils/pdf_layout.dart';
import 'ai_service.dart';

/// 导入前的轻量 PDF 探测结果（零渲染，仅读页数与前几页文字层）。
class PdfProbeInfo {
  const PdfProbeInfo({
    required this.pageCount,
    required this.likelyScanned,
    required this.hasFormulaWarning,
    this.warningHint,
  });

  final int pageCount;
  final bool likelyScanned;
  final bool hasFormulaWarning;
  final String? warningHint;
}

/// PDF 抽取失败（[message] 可直接展示给用户）。
/// [scanned] = 判定为扫描件/图片字（无文字层）——这不是损坏，
/// 调用方可据此改走「视觉切题」通道而不是直接报错。
class PdfExtractException implements Exception {
  PdfExtractException(this.message, {this.scanned = false});
  final String message;
  final bool scanned;
  @override
  String toString() => message;
}

/// 抽取结果：可直接喂 AI 结构化的纯文本（图片以 `{{img:N}}` 占位符内嵌）
/// + 文档级图片池（全局槽位 → 图）。题内槽位重编在导入物化时做。
class PdfExtractResult {
  const PdfExtractResult({
    required this.rawText,
    required this.imagePool,
    required this.pageCount,
    required this.charCount,
    this.hasMathLayoutWarning = false,
    this.mathWarningReason,
  });

  final String rawText;

  /// 全局槽位（文档内 0 起）→ 图
  final Map<int, QuestionImage> imagePool;

  final int pageCount;
  final int charCount;

  /// 检测到较多 PUA 公式碎片、豆腐块缺字、残缺等式或行内公式图。
  final bool hasMathLayoutWarning;

  /// 面向用户的质量警告说明（null 表示未检测到异常）。
  final String? mathWarningReason;
}

/// PDF 题库抽取：文本行按阅读序交织图区占位符，图区光栅化压缩进图片池。
///
/// 全本地、不依赖 AI：切题/题型仍走既有 AI 结构化链路，占位符随文本流过。
/// 图区检测走「行间空隙 + 取样有无墨迹」，位图/矢量/线图统一光栅化，
/// 避开「抽 PDF 嵌入图对象」在 Dart 生态没有成熟方案的问题。
class PdfImportService {
  /// 压缩上限：长边 ≤ [_maxImageEdge]、单张 ≤ [_maxImageBytes]
  /// （同时是局域网同步 64MB 单次快照的体积保护）
  static const int _maxImageEdge = 1280;
  static const int _maxImageBytes = 512 * 1024;

  /// 扫描页单页上限（比普通插图宽，理由见 [forEachScannedPage]）
  static const int _maxScanPageBytes = 1200 * 1024;

  /// 扫描页渲染倍率（按 PDF 点计）：2.5 ≈ A4 180dpi。
  /// 早期是 1.5（≈108dpi），会把 400dpi 扫描件的小字丢掉大半，OCR 必糊。
  static const double _scanRenderScale = 2.5;

  /// 扫描页长边上限（配合 [_scanRenderScale]：A4 2.5× = 1488 宽，留足余量）
  static const int _maxScanPageEdge = 2400;

  /// 无文字层判定：整册可抽字符低于此值视为扫描件/图片型 PDF
  static const int _minTextChars = 100;

  /// 扫描件预检页数：先只抽这些页的文字（不渲图），抽不到就判定扫描件。
  ///
  /// 为什么要预检：没有文字层时，`extract()` 会把每一页都当成一个「图区」
  /// 去光栅化+JPEG 编码（见 findGapCandidates 对空行的处理），最后才发现
  /// 没有文字层、把整轮成果丢掉。实测 470 页这一趟白烧了 17 分 40 秒。
  static const int _scanProbePages = 10;

  static final RegExp _answerSectionPattern = RegExp(
    r'^\s*(?:【(?:参考|正确)?答案】|【解析】|(?:参考|正确)?答案(?:\s*[：:;；]|\s|$)|解析(?:\s*[：:;；]|\s|$)|解答\s*[：:;；]|(?:解|答)\s*[：:;；]|(?:解|答)$)',
  );
  static final RegExp _inlineAnswerPattern = RegExp(
    r'(?:【(?:参考|正确)?答案】|【解析】|(?:参考|正确)?答案\s*[：:]|解析\s*[：:]|解答\s*[：:]|\b(?:解|答)\s*[：:])',
  );

  /// 轻量探测 PDF（零渲染，只读页数与前 5 页文字层）：供导入页显示页数、扫描件判断与公式乱码提示。
  static Future<PdfProbeInfo> probe(String filePath) async {
    final PdfDocument doc;
    try {
      doc = await PdfDocument.openFile(filePath);
    } catch (_) {
      throw PdfExtractException('无法打开 PDF 文件（可能已加密或已损坏）');
    }
    try {
      final total = doc.pages.length;
      if (total == 0) {
        return const PdfProbeInfo(
          pageCount: 0,
          likelyScanned: false,
          hasFormulaWarning: false,
        );
      }
      final sampleCount = math.min(5, total);
      final buf = StringBuffer();
      var chars = 0;
      for (var i = 0; i < sampleCount; i++) {
        try {
          final text = await doc.pages[i].loadText();
          final lines = groupTextLines([
            for (final f in text.fragments)
              PdfTextItem(
                f.text,
                (
                  left: f.bounds.left,
                  top: f.bounds.top,
                  right: f.bounds.right,
                  bottom: f.bounds.bottom,
                ),
              ),
          ]);
          for (final l in lines) {
            final t = l.text.trim();
            if (t.isNotEmpty) {
              chars += t.length;
              buf.writeln(t);
            }
          }
        } catch (_) {}
      }
      // 前 5 页恰是图片封面/空白页时，跨册再抽样 5 页，防止误判为扫描件
      if (chars < 20 && total > sampleCount) {
        final step = math.max(1, (total - sampleCount) ~/ 5);
        for (var i = sampleCount; i < total; i += step) {
          try {
            final text = await doc.pages[i].loadText();
            final lines = groupTextLines([
              for (final f in text.fragments)
                PdfTextItem(
                  f.text,
                  (
                    left: f.bounds.left,
                    top: f.bounds.top,
                    right: f.bounds.right,
                    bottom: f.bounds.bottom,
                  ),
                ),
            ]);
            for (final l in lines) {
              final t = l.text.trim();
              if (t.isNotEmpty) {
                chars += t.length;
                buf.writeln(t);
              }
            }
          } catch (_) {}
        }
      }
      final likelyScanned = chars < math.min(_minTextChars, sampleCount * 20);
      if (likelyScanned) {
        return PdfProbeInfo(
          pageCount: total,
          likelyScanned: true,
          hasFormulaWarning: false,
        );
      }
      final quality = MathSymbolNormalizer.analyzeDocumentQuality(buf.toString());
      return PdfProbeInfo(
        pageCount: total,
        likelyScanned: false,
        hasFormulaWarning: quality.hasWarning,
        warningHint: quality.warningReason,
      );
    } finally {
      await doc.dispose();
    }
  }

  static Future<PdfExtractResult> extract(
    String filePath, {
    int startPage = 0,
    int? endPage,
    bool Function()? isCancelled,
  }) async {
    final PdfDocument doc;
    try {
      doc = await PdfDocument.openFile(filePath);
    } catch (_) {
      throw PdfExtractException('无法打开 PDF 文件（可能已加密或已损坏）');
    }
    try {
      if (doc.pages.isEmpty) {
        throw PdfExtractException('PDF 没有任何页面');
      }

      final totalPages = doc.pages.length;
      final fromPage = startPage.clamp(0, totalPages);
      final toPage = (endPage ?? totalPages).clamp(fromPage, totalPages);
      if (toPage <= fromPage) {
        throw PdfExtractException('所选页范围无效，请检查起始页与结束页');
      }

      // 扫描件预检（只抽文字、不渲图）：按选定页数缩放门槛，避免小页范围（1~2 页）图多字少误判扫描件
      var probeChars = 0;
      final rangeLen = toPage - fromPage;
      final effectiveMinChars =
          math.min(_minTextChars, math.max(15, rangeLen * 25));
      final firstN = math.min(_scanProbePages, rangeLen);
      for (var i = fromPage; i < fromPage + firstN; i++) {
        if (isCancelled?.call() == true) {
          throw PdfExtractException('已取消导入');
        }
        probeChars += await _pageTextChars(doc.pages[i]);
      }
      if (probeChars < effectiveMinChars && rangeLen > firstN) {
        final step = math.max(1, rangeLen ~/ _scanProbePages);
        for (var i = fromPage + firstN; i < toPage; i += step) {
          if (isCancelled?.call() == true) {
            throw PdfExtractException('已取消导入');
          }
          probeChars += await _pageTextChars(doc.pages[i]);
        }
      }
      if (probeChars < effectiveMinChars) {
        throw PdfExtractException(
            '该 PDF 没有文字层（扫描件/图片型），文字是画在图片里的。',
            scanned: true);
      }

      final out = StringBuffer();
      final pool = <int, QuestionImage>{};
      var slot = 0;
      var charCount = 0;
      var seenQuestions = 0; // 已见顶层题号行数（图归属期望题序用）
      var inAnswerSection = false;
      var totalInlineGraphicLines = 0;

      for (var pi = fromPage; pi < toPage; pi++) {
        if (isCancelled?.call() == true) {
          throw PdfExtractException('已取消导入');
        }
        final page = doc.pages[pi];
        final pageBox = (
          left: 0.0,
          top: page.height,
          right: page.width,
          bottom: 0.0,
        );

        final textItems = <PdfTextItem>[];
        try {
          final text = await page.loadText();
          for (final f in text.fragments) {
            textItems.add(PdfTextItem(
              f.text,
              (
                left: f.bounds.left,
                top: f.bounds.top,
                right: f.bounds.right,
                bottom: f.bounds.bottom,
              ),
            ));
          }
        } catch (_) {
          // 整页取不出文字：留空，按整页候选处理
        }

        // 单页一次低分整页渲染 → 纯图形墨迹过滤图内漂浮标注 + 完整图区裁切 + 行内公式墨迹统计
        final maxDim =
            math.max(1.0, math.max(boxWidth(pageBox), boxHeight(pageBox)));
        final scale = math.min(0.6, 1600.0 / maxDim);
        final fullWidth = math.max(1, (boxWidth(pageBox) * scale).round());
        final fullHeight = math.max(1, (boxHeight(pageBox) * scale).round());
        final rendered = await page.render(
          x: 0,
          y: 0,
          width: fullWidth,
          height: fullHeight,
          fullWidth: fullWidth.toDouble(),
          fullHeight: fullHeight.toDouble(),
        );

        List<PdfTextLine> lines;
        List<PdfBox> figures;
        if (rendered != null) {
          final img.Image raster;
          try {
            raster = _decode(rendered);
          } finally {
            rendered.dispose();
          }
          final det = detectPdfFiguresFromRaster(
            pageRaster: raster,
            textItems: textItems,
            pageBox: pageBox,
            startsNewQuestion: AIService.isQuestionStart,
          );
          lines = det.proseLines;
          figures = det.figures;
          totalInlineGraphicLines += det.inlineGraphicLineCount;
        } else {
          lines = groupTextLines(textItems);
          figures = const [];
        }

        for (final l in lines) {
          charCount += l.text.trim().length;
        }

        // 图文交织 + 图归属（「下图所示」原位 / 显式「上图所示」挂到下一题号后）
        final flow = assemblePageFlow(
          lines: lines,
          figures: figures,
          startsNewQuestion: AIService.isQuestionStart,
        );

        for (final item in flow) {
          if (item is PdfFlowTextItem) {
            final t = item.line.text;
            out.writeln(t);
            final isSubStepInAns = inAnswerSection &&
                RegExp(r'^\s*(?:[（\(]\s*\d+\s*[）\)]|\d+[\)）])').hasMatch(t);
            if (!isSubStepInAns && AIService.isQuestionStart(t)) {
              seenQuestions++;
              inAnswerSection = _inlineAnswerPattern.hasMatch(t);
            } else if (_answerSectionPattern.hasMatch(t)) {
              inAnswerSection = true;
            }
          } else if (item is PdfFlowFigureItem) {
            // 期望题序：占位符都落在归属题号行之后，统一属当前题（seen-1）；
            // 若仍处于解答段（含小步 (2) 前的插图），保留 :ans 标记
            final ordinal = math.max(0, seenQuestions - 1);
            final isAnsFig = inAnswerSection;
            final image = await _renderFigure(
              page,
              item.bounds,
              pageBox: pageBox,
              slot: slot,
              expectedQuestion: ordinal,
              isAnswerFigure: isAnsFig,
            );
            if (image == null) continue;
            pool[slot] = image;
            out.writeln('{{img:${slot++}}}');
          }
        }
        out.writeln(); // 页间空行，防跨页两行粘连
      }

      if (charCount < effectiveMinChars) {
        // 扫描件/图片字：不是损坏，标记 scanned 让调用方改走视觉切题通道
        throw PdfExtractException(
            '该 PDF 没有文字层（扫描件/图片型），文字是画在图片里的。',
            scanned: true);
      }
      final rawJoined = out.toString();
      final quality = MathSymbolNormalizer.analyzeDocumentQuality(
        rawJoined,
        inlineGraphicLines: totalInlineGraphicLines,
      );
      final normalized = MathSymbolNormalizer.normalize(rawJoined);
      return PdfExtractResult(
        rawText: normalized,
        imagePool: pool,
        pageCount: rangeLen,
        charCount: charCount,
        hasMathLayoutWarning: quality.hasWarning,
        mathWarningReason: quality.warningReason,
      );
    } finally {
      await doc.dispose();
    }
  }

  /// 单页可抽字符数（取不到文字按 0 计，不抛）
  static Future<int> _pageTextChars(PdfPage page) async {
    try {
      final text = await page.loadText();
      var n = 0;
      for (final f in text.fragments) {
        n += f.text.trim().length;
      }
      return n;
    } catch (_) {
      return 0;
    }
  }

  /// 扫描版 PDF → 逐页整页光栅化（JPEG），**流式**交给调用方。
  ///
  /// 不再返回 `List<Uint8List>`：整册驻留会撑爆内存（实测 470 页 / 363MB
  /// 的扫描件，PSS 峰值到 810MB）。[onPage] 逐页回调，处理完即可丢弃，
  /// 峰值内存只剩 1~2 页。
  ///
  /// [startPage]/[endPage] 为 0 起的左闭右开区间，供「只导某几页」使用。
  ///
  /// [parallel] > 1 时渲染仍逐页串行（pdfrx 单文档并发渲染不安全、也省内存），
  /// 只让 [onPage] 里的慢活（AI 视觉切题）重叠执行：队列满 [parallel] 时
  /// 等最早那一页做完再继续渲染，峰值只多占 [parallel] 张页图。
  /// 注意 [onPage] 因此可能并发执行，调用方要自己按 index 归位。
  static Future<void> forEachScannedPage(
    String filePath, {
    required FutureOr<void> Function(int index, int total, Uint8List jpeg) onPage,
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
    int startPage = 0,
    int? endPage,
    int parallel = 1,
  }) async {
    final PdfDocument doc;
    try {
      doc = await PdfDocument.openFile(filePath);
    } catch (_) {
      throw PdfExtractException('无法打开 PDF 文件（可能已加密或已损坏）');
    }
    final pending = <Future<void>>[];
    try {
      final total = doc.pages.length;
      final from = startPage.clamp(0, total);
      final to = (endPage ?? total).clamp(from, total);
      final count = to - from;
      final lane = math.max(1, parallel);
      var done = 0;
      Future<void> run(int index, Uint8List jpeg) async {
        try {
          await onPage(index, count, jpeg);
        } finally {
          done++;
          onProgress?.call(done, count);
        }
      }

      for (var i = from; i < to; i++) {
        if (isCancelled?.call() == true) break;
        final page = doc.pages[i];
        // 先把渲染倍率限制到 _maxScanPageEdge 内，避免超大扫描页（如 A0/400dpi）
        // 在原生端先分配上百 MB 像素再缩放导致 OOM。
        final maxDim = math.max(1.0, math.max(page.width, page.height));
        final effectiveScale =
            math.min(_scanRenderScale, _maxScanPageEdge / maxDim);
        final fullWidth = math.max(1, (page.width * effectiveScale).round());
        final fullHeight = math.max(1, (page.height * effectiveScale).round());
        final rendered = await page.render(
          x: 0,
          y: 0,
          width: fullWidth,
          height: fullHeight,
          fullWidth: fullWidth.toDouble(),
          fullHeight: fullHeight.toDouble(),
        );
        if (rendered != null) {
          final img.Image raw;
          try {
            raw = _decode(rendered);
          } finally {
            rendered.dispose();
          }
          if (isCancelled?.call() == true) break;
          final enc = _encodeJpeg(raw,
              maxBytes: _maxScanPageBytes, maxEdge: _maxScanPageEdge);
          if (enc.bytes.isNotEmpty) {
            if (lane <= 1) {
              await run(i - from, enc.bytes);
            } else {
              // 立即挂接 error handler，避免前序任务抛错时在途任务变成 unhandled async error
              Object? taskErr;
              StackTrace? taskSt;
              final task = run(i - from, enc.bytes).catchError((Object e, StackTrace st) {
                taskErr = e;
                taskSt = st;
              });
              pending.add(task.then((_) {
                if (taskErr != null) {
                  Error.throwWithStackTrace(taskErr!, taskSt ?? StackTrace.current);
                }
              }));
              if (pending.length >= lane) {
                await pending.removeAt(0);
              }
            }
            continue;
          }
        }
        // 渲染/编码失败也算这一页处理完，否则进度会永远差一页
        done++;
        onProgress?.call(done, count);
      }
      if (pending.isNotEmpty) {
        await Future.wait(pending);
      }
    } finally {
      // 异常或取消提前跳出时，吞掉在途任务的未捕获异常，防止 zone 崩溃
      if (pending.isNotEmpty) {
        await Future.wait(pending.map((f) => f.catchError((_) {})));
      }
      await doc.dispose();
    }
  }

  /// 只读页数（不渲染）：导入前给用户看「共 N 页」与预估用。
  static Future<int> pageCount(String filePath) async {
    final PdfDocument doc;
    try {
      doc = await PdfDocument.openFile(filePath);
    } catch (_) {
      throw PdfExtractException('无法打开 PDF 文件（可能已加密或已损坏）');
    }
    try {
      return doc.pages.length;
    } finally {
      await doc.dispose();
    }
  }

  /// 旧接口（整册驻留内存）。仅为兼容保留，新代码一律用 [forEachScannedPage]。
  @Deprecated('改用 forEachScannedPage 流式处理，避免整册驻留内存')
  static Future<List<Uint8List>> extractScannedPages(
    String filePath, {
    void Function(int done, int total)? onProgress,
  }) async {
    final pages = <Uint8List>[];
    await forEachScannedPage(
      filePath,
      onProgress: onProgress,
      onPage: (i, total, jpeg) async => pages.add(jpeg),
    );
    return pages;
  }

  /// 图区成品：2 倍分辨率光栅化 + JPEG 压缩（位图/矢量/线图一视同仁）
  static Future<QuestionImage?> _renderFigure(
    PdfPage page,
    PdfBox fig, {
    required PdfBox pageBox,
    required int slot,
    required int expectedQuestion,
    bool isAnswerFigure = false,
  }) async {
    final maxDim = math.max(1.0, math.max(boxWidth(pageBox), boxHeight(pageBox)));
    final figMaxDim = math.max(1.0, math.max(boxWidth(fig), boxHeight(fig)));
    final scale = math.min(
      2.0,
      math.min(_maxImageEdge / figMaxDim, (_maxImageEdge * 2.5) / maxDim),
    );
    final fullWidth = math.max(1, (boxWidth(pageBox) * scale).round());
    final fullHeight = math.max(1, (boxHeight(pageBox) * scale).round());
    final px = _clampPx(
        pdfBoxToPixels(fig, pageBox, fullWidth: fullWidth, fullHeight: fullHeight),
        fullWidth,
        fullHeight);
    if (px.width < 4 || px.height < 4) return null;
    final rendered = await page.render(
      x: px.x,
      y: px.y,
      width: px.width,
      height: px.height,
      fullWidth: fullWidth.toDouble(),
      fullHeight: fullHeight.toDouble(),
    );
    if (rendered == null) return null;
    final img.Image raw;
    try {
      raw = _decode(rendered);
    } finally {
      rendered.dispose();
    }

    final enc = _encodeJpeg(raw);
    return QuestionImage(
      position: slot,
      width: enc.width,
      height: enc.height,
      // anchor：页码:y 中心:期望题序[:ans]（丢 token 抢修按期望题序与单调区间安全补挂）
      anchor:
          '${page.pageNumber}:${((fig.top + fig.bottom) / 2).toStringAsFixed(1)}:$expectedQuestion${isAnswerFigure ? ':ans' : ''}',
      content: enc.bytes,
    );
  }

  static ({int x, int y, int width, int height}) _clampPx(
    ({int x, int y, int width, int height}) px,
    int fullWidth,
    int fullHeight,
  ) {
    final x = math.max(0, math.min(px.x, fullWidth - 2));
    final y = math.max(0, math.min(px.y, fullHeight - 2));
    return (
      x: x,
      y: y,
      width: math.max(1, math.min(px.width, fullWidth - x)),
      height: math.max(1, math.min(px.height, fullHeight - y)),
    );
  }

  /// PDFium 像素（RGBA/BGRA）→ image 包位图
  static img.Image _decode(PdfImage pi) {
    final order = pi.format == ui.PixelFormat.bgra8888
        ? img.ChannelOrder.bgra
        : img.ChannelOrder.rgba;
    return img.Image.fromBytes(
      width: pi.width,
      height: pi.height,
      bytes: pi.pixels.buffer,
      bytesOffset: pi.pixels.offsetInBytes,
      order: order,
    );
  }

  /// JPEG 压缩到上限内：先限长边，超限再逐级缩边（保底 128px 不死磕）
  static ({Uint8List bytes, int width, int height}) _encodeJpeg(img.Image src,
      {int maxBytes = _maxImageBytes, int maxEdge = _maxImageEdge}) {
    var im = src;
    final edge = math.max(im.width, im.height);
    if (edge > maxEdge) {
      final s = maxEdge / edge;
      im = img.copyResize(im,
          width: math.max(1, (im.width * s).round()),
          height: math.max(1, (im.height * s).round()),
          interpolation: img.Interpolation.linear);
    }
    var bytes = Uint8List.fromList(img.encodeJpg(im, quality: 85));
    var w = im.width, h = im.height;
    while (bytes.length > maxBytes && (w > 128 || h > 128)) {
      im = img.copyResize(im,
          width: math.max(1, (w * 0.8).round()),
          height: math.max(1, (h * 0.8).round()),
          interpolation: img.Interpolation.linear);
      w = im.width;
      h = im.height;
      bytes = Uint8List.fromList(img.encodeJpg(im, quality: 75));
    }
    return (bytes: bytes, width: w, height: h);
  }
}
