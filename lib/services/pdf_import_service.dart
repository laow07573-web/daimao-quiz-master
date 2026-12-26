import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;
import 'package:pdfrx/pdfrx.dart';

import '../models/question_image.dart';
import '../utils/math_symbol_normalizer.dart';
import '../utils/pdf_layout.dart';
import 'ai_service.dart';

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
  });

  final String rawText;

  /// 全局槽位（文档内 0 起）→ 图
  final Map<int, QuestionImage> imagePool;

  final int pageCount;
  final int charCount;

  /// 检测到较多 Windows Symbol / MT Extra 私用区公式碎片（如高数/线代矩阵 PPT PDF）。
  final bool hasMathLayoutWarning;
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

  static Future<PdfExtractResult> extract(String filePath) async {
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

      // 扫描件预检（只抽文字、不渲图）：前 [_scanProbePages] 页抽不到文字就
      // 直接判定扫描件并抛 scanned，避免对整册白跑一遍「找图区 → 光栅化 →
      // 编码」再丢弃。前几页恰是扫描封面/彩页的情况，再均匀抽样一轮兜底。
      var probeChars = 0;
      final firstN = math.min(_scanProbePages, doc.pages.length);
      for (var i = 0; i < firstN; i++) {
        probeChars += await _pageTextChars(doc.pages[i]);
      }
      if (probeChars < _minTextChars && doc.pages.length > firstN) {
        final step = math.max(1, doc.pages.length ~/ _scanProbePages);
        for (var i = firstN; i < doc.pages.length; i += step) {
          probeChars += await _pageTextChars(doc.pages[i]);
        }
      }
      if (probeChars < _minTextChars) {
        throw PdfExtractException(
            '该 PDF 没有文字层（扫描件/图片型），文字是画在图片里的。',
            scanned: true);
      }

      final out = StringBuffer();
      final pool = <int, QuestionImage>{};
      var slot = 0;
      var charCount = 0;
      var seenQuestions = 0; // 已见题号行数（图归属期望题序用）

      for (final page in doc.pages) {
        final pageBox = (
          left: 0.0,
          top: page.height,
          right: page.width,
          bottom: 0.0,
        );

        var lines = <PdfTextLine>[];
        try {
          final text = await page.loadText();
          lines = groupTextLines([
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
        } catch (_) {
          lines = const []; // 整页取不出文字：按整页候选处理
        }
        for (final l in lines) {
          charCount += l.text.trim().length;
        }

        // 行间空隙 → 取样判图 → 裁紧到墨迹范围
        // （不做相邻合并：被页脚/页码切开的整页图会各归各块，
        //  拆开显示好过猜错合并——两块通常同属一题，归属不受影响）
        final gaps = findGapCandidates(lines: lines, page: pageBox);
        final figures = <PdfBox>[];
        for (final gap in gaps) {
          final fig = await _detectFigure(page, gap.bounds, pageBox: pageBox);
          if (fig != null) figures.add(fig);
        }

        // 图文交织 + 图归属（「下图所示」原位 / 「上图所示」挂到下一题号前）
        final flow = assemblePageFlow(
          lines: lines,
          figures: figures,
          startsNewQuestion: AIService.isQuestionStart,
        );

        for (final item in flow) {
          if (item is PdfFlowTextItem) {
            out.writeln(item.line.text);
            if (AIService.isQuestionStart(item.line.text)) seenQuestions++;
          } else if (item is PdfFlowFigureItem) {
            // 期望题序：占位符都落在归属题号行之后，统一属当前题（seen-1）
            final ordinal = math.max(0, seenQuestions - 1);
            final image = await _renderFigure(
              page,
              item.bounds,
              pageBox: pageBox,
              slot: slot,
              expectedQuestion: ordinal,
            );
            if (image == null) continue;
            pool[slot] = image;
            out.writeln('{{img:${slot++}}}');
          }
        }
        out.writeln(); // 页间空行，防跨页两行粘连
      }

      if (charCount < _minTextChars) {
        // 扫描件/图片字：不是损坏，标记 scanned 让调用方改走视觉切题通道
        throw PdfExtractException(
            '该 PDF 没有文字层（扫描件/图片型），文字是画在图片里的。',
            scanned: true);
      }
      final rawJoined = out.toString();
      final puaReport = MathSymbolNormalizer.analyzePua(rawJoined);
      final normalized = MathSymbolNormalizer.normalize(rawJoined);
      return PdfExtractResult(
        rawText: normalized,
        imagePool: pool,
        pageCount: doc.pages.length,
        charCount: charCount,
        hasMathLayoutWarning: puaReport.hasHeavyMathLayout,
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

  /// 图区取样：低分辨率渲染空隙带，找墨迹包围盒（裁紧），过滤无图/线状噪声。
  /// 找不到真图返回 null。
  static Future<PdfBox?> _detectFigure(
    PdfPage page,
    PdfBox gap, {
    required PdfBox pageBox,
  }) async {
    if (boxHeight(gap) < 12) return null;
    final maxDim = math.max(1.0, math.max(boxWidth(pageBox), boxHeight(pageBox)));
    final scale = math.min(0.6, 1600.0 / maxDim);
    final fullWidth = math.max(1, (boxWidth(pageBox) * scale).round());
    final fullHeight = math.max(1, (boxHeight(pageBox) * scale).round());
    final px = _clampPx(
        pdfBoxToPixels(gap, pageBox, fullWidth: fullWidth, fullHeight: fullHeight),
        fullWidth,
        fullHeight);
    final rendered = await page.render(
      x: px.x,
      y: px.y,
      width: px.width,
      height: px.height,
      fullWidth: fullWidth.toDouble(),
      fullHeight: fullHeight.toDouble(),
    );
    if (rendered == null) return null;
    final img.Image im;
    try {
      im = _decode(rendered);
    } finally {
      rendered.dispose();
    }

    var minX = im.width, minY = im.height, maxX = -1, maxY = -1, ink = 0;
    for (var y = 0; y < im.height; y++) {
      for (var x = 0; x < im.width; x++) {
        final p = im.getPixel(x, y);
        if (p.r < 242 || p.g < 242 || p.b < 242) {
          ink++;
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
    }
    if (ink < 30 || maxX < 0) return null;

    // 内部墨迹校验：行间缝隙里只有文字边缘的抗锯齿辉光时，
    // 墨迹全贴在带边——要求去掉 4px 边框后仍有实墨，才认作图
    var innerInk = 0;
    for (var y = 4; y < im.height - 4; y++) {
      for (var x = 4; x < im.width - 4; x++) {
        final p = im.getPixel(x, y);
        if (p.r < 242 || p.g < 242 || p.b < 242) innerInk++;
      }
    }
    if (innerInk < 20) return null;

    // 墨迹包围盒（带 1px 松弛）回写 PDF 点
    final box = pixelsToPdfBox(
      px.x + minX - 1,
      px.y + minY - 1,
      maxX - minX + 3,
      maxY - minY + 3,
      pageBox,
      fullWidth: fullWidth,
      fullHeight: fullHeight,
    );
    final tight = (
      left: math.max(pageBox.left, box.left),
      top: math.min(gap.top, box.top),
      right: math.min(pageBox.right, box.right),
      bottom: math.max(gap.bottom, box.bottom),
    );
    // 最小尺寸过滤：横线/装订线等噪声不入图
    if (boxWidth(tight) < 24 || boxHeight(tight) < 16) return null;
    return tight;
  }

  /// 图区成品：2 倍分辨率光栅化 + JPEG 压缩（位图/矢量/线图一视同仁）
  static Future<QuestionImage?> _renderFigure(
    PdfPage page,
    PdfBox fig, {
    required PdfBox pageBox,
    required int slot,
    required int expectedQuestion,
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
      // anchor：页码:y 中心:期望题序（丢 token 抢修按期望题序补挂）
      anchor:
          '${page.pageNumber}:${((fig.top + fig.bottom) / 2).toStringAsFixed(1)}:$expectedQuestion',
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
