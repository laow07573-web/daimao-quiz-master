/// 导入「文档视图」的框选画布：PDF 页图 + 可拖动/缩放/吸附的彩色框。
///
/// 坐标为归一化 0..1（见 `lib/utils/doc_boxes.dart`），所以换渲染倍率或屏幕宽度
/// 都不用重算框位置。框的**真值**由父级持有（[boxes] + [onBoxesChanged]），本组件
/// 只负责渲染与手势；自动框在首次打开某页时按页文字层生成一次。
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../kit/mj_kit.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../services/ai_service.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/doc_boxes.dart';
import '../../utils/pdf_layout.dart';

/// 各类型框的描边色（框是标注，不参与浅色三档明度约束）
const Map<DocBoxKind, Color> _kindColors = {
  DocBoxKind.question: Color(0xFF5B5BD6),
  DocBoxKind.answer: Color(0xFF2E9E6B),
  DocBoxKind.analysis: Color(0xFFC77D2E),
  DocBoxKind.option: Color(0xFF3C7DD9),
  DocBoxKind.manual: Color(0xFF8A8A93),
};

class DocCanvas extends StatefulWidget {
  const DocCanvas({
    super.key,
    required this.pdfPath,
    required this.boxes,
    required this.onBoxesChanged,
  });

  /// 源 PDF 路径；null 时显示空态（模板/JSON 导入没有文档画面）
  final String? pdfPath;

  /// 全部页的框（含其它页）；本组件只画当前页的
  final List<DocBox> boxes;
  final ValueChanged<List<DocBox>> onBoxesChanged;

  @override
  State<DocCanvas> createState() => _DocCanvasState();
}

class _DocCanvasState extends State<DocCanvas> {
  PdfDocument? _doc;
  int _page = 1;
  ui.Image? _image;
  bool _loading = true;
  String? _error;

  String? _selectedId;
  Rect? _draftRect;
  Offset? _dragStart;

  /// 已经尝试过生成自动框的页（避免重复合并）
  final Set<int> _autoBuilt = {};

  @override
  void initState() {
    super.initState();
    _openDocument();
  }

  int _loadToken = 0;

  @override
  void didUpdateWidget(DocCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pdfPath != widget.pdfPath) {
      _loadToken++;
      _doc?.dispose();
      _doc = null;
      final oldImage = _image;
      _image = null;
      if (oldImage != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => oldImage.dispose());
      }
      _autoBuilt.clear();
      _page = 1;
      _selectedId = null;
      _openDocument();
    }
  }

  @override
  void dispose() {
    _loadToken++;
    _doc?.dispose();
    _image?.dispose();
    super.dispose();
  }

  Future<void> _openDocument() async {
    final token = ++_loadToken;
    final path = widget.pdfPath;
    if (path == null) {
      setState(() {
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final doc = await PdfDocument.openFile(path);
      if (!mounted || token != _loadToken) {
        doc.dispose();
        return;
      }
      setState(() => _doc = doc);
      await _loadPage(_page.clamp(1, doc.pages.length));
    } catch (e) {
      if (!mounted || token != _loadToken) return;
      setState(() {
        _loading = false;
        _error = '打不开这份 PDF：$e';
      });
    }
  }

  Future<void> _loadPage(int page) async {
    final doc = _doc;
    if (doc == null) return;
    final token = ++_loadToken;
    setState(() {
      _page = page;
      _loading = true;
      _selectedId = null;
      _draftRect = null;
      _dragStart = null;
    });
    try {
      final p = doc.pages[page - 1];
      const fullWidth = 1240.0;
      final fullHeight = fullWidth * (p.height / math.max(1e-6, p.width));
      final rendered =
          await p.render(fullWidth: fullWidth, fullHeight: fullHeight);
      // 竞态守卫：await 期间用户可能已翻页或切换 pdfPath，旧结果立即丢弃。
      if (!mounted || token != _loadToken || _page != page) {
        rendered?.dispose();
        return;
      }
      ui.Image? img;
      if (rendered != null) {
        img = await rendered.createImage();
        rendered.dispose();
      }
      if (!mounted || token != _loadToken || _page != page) {
        img?.dispose();
        return;
      }
      final old = _image;
      setState(() {
        _image = img;
        _loading = false;
      });
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      await _buildAutoBoxes(p, page);
    } catch (e) {
      if (!mounted || token != _loadToken || _page != page) return;
      setState(() {
        _loading = false;
        _error = '这一页渲染失败：$e';
      });
    }
  }

  /// 首次打开某页时用文字层生成自动框（扫描件无文字层 → 不生成，用户手绘）。
  /// [pageNumber] 是发起请求时的页号：await 期间可能已翻页，框要按发起页
  /// 打标签，不能按实时的 _page（否则旧页的框会挂到新页上）。
  Future<void> _buildAutoBoxes(PdfPage page, int pageNumber) async {
    if (!_autoBuilt.add(pageNumber)) return;
    if (widget.boxes.any((b) => b.page == pageNumber)) return;
    try {
      final text = await page.loadText();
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
      final boxes = buildPageBoxes(
        page: pageNumber,
        lines: lines,
        pageWidth: page.width,
        pageHeight: page.height,
        isQuestionStart: AIService.isQuestionStart,
      );
      if (!mounted) return;
      if (_page != pageNumber) {
        // 等待文字层期间翻走了：结果不应用，也别把该页标成「已生成」，
        // 否则回到这一页时永远不会再补自动框
        _autoBuilt.remove(pageNumber);
        return;
      }
      if (boxes.isEmpty) return;
      widget.onBoxesChanged([...widget.boxes, ...boxes]);
    } catch (_) {
      // 文字层取不到就当没有自动框，不打扰用户
    }
  }

  List<DocBox> get _pageBoxes =>
      widget.boxes.where((b) => b.page == _page).toList(growable: false);

  DocBox? get _selected {
    for (final b in widget.boxes) {
      if (b.id == _selectedId) return b;
    }
    return null;
  }

  void _updateBox(DocBox box) {
    widget.onBoxesChanged([
      for (final b in widget.boxes)
        if (b.id == box.id) box else b,
    ]);
  }

  void _removeBox(String id) {
    widget.onBoxesChanged([
      for (final b in widget.boxes)
        if (b.id != id) b,
    ]);
    setState(() => _selectedId = null);
  }

  void _addBox(Rect rect) {
    final id = 'manual-$_page-${DateTime.now().microsecondsSinceEpoch}';
    widget.onBoxesChanged([
      ...widget.boxes,
      DocBox(id: id, page: _page, rect: rect, kind: DocBoxKind.manual),
    ]);
    setState(() => _selectedId = id);
  }

  Future<void> _editText(DocBox box) async {
    final ctl = TextEditingController(text: box.text);
    final ok = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${box.kind.label}框里的文字'),
        content: SizedBox(
          width: 520,
          child: TextField(
            controller: ctl,
            maxLines: 8,
            minLines: 4,
            decoration: const InputDecoration(
              hintText: '只是标注，不改题库里的题目数据',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) _updateBox(box.copyWith(text: ctl.text));
    ctl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    if (widget.pdfPath == null) return _emptyState(ac);
    if (_error != null) return _message(_error!, ac);
    final doc = _doc;
    final img = _image;
    if (doc == null || img == null || _loading) {
      return const Center(child: CircularProgressIndicator());
    }

    final selected = _selected;
    return Column(
      children: [
        _pageBar(doc.pages.length, ac),
        if (selected != null) _selectionBar(selected, ac),
        Expanded(
          child: LayoutBuilder(
            builder: (context, c) {
              final maxW = math.max(120.0, c.maxWidth - MaoSpace.lg * 2);
              final maxH = math.max(120.0, c.maxHeight - MaoSpace.lg * 2);
              final scale = math.min(maxW / img.width, maxH / img.height);
              final size = Size(img.width * scale, img.height * scale);
              return Center(
                child: SizedBox(
                  width: size.width,
                  height: size.height,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: RepaintBoundary(
                          child: RawImage(image: img, fit: BoxFit.fill),
                        ),
                      ),
                      // 空白处拖拽 = 画新框
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onPanStart: (d) {
                            final p = _norm(d.localPosition, size);
                            setState(() {
                              _dragStart = p;
                              _draftRect = Rect.fromPoints(p, p);
                              _selectedId = null;
                            });
                          },
                          onPanUpdate: (d) {
                            final s = _dragStart;
                            if (s == null) return;
                            setState(() => _draftRect =
                                Rect.fromPoints(s, _norm(d.localPosition, size)));
                          },
                          onPanEnd: (_) {
                            final r = _draftRect;
                            setState(() {
                              _draftRect = null;
                              _dragStart = null;
                            });
                            if (r != null && r.width > 0.02 && r.height > 0.01) {
                              _addBox(r);
                            }
                          },
                        ),
                      ),
                      for (final box in _pageBoxes)
                        _boxOverlay(box, size, ac),
                      if (selected != null) ..._handles(selected, size, ac),
                      if (_draftRect != null)
                        Positioned.fromRect(
                          rect: Rect.fromLTRB(
                            _draftRect!.left * size.width,
                            _draftRect!.top * size.height,
                            _draftRect!.right * size.width,
                            _draftRect!.bottom * size.height,
                          ),
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: ac.accent.withOpacity(0.10),
                                border: Border.all(color: ac.accent, width: 1.5),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Offset _norm(Offset local, Size size) => Offset(
        (local.dx / size.width).clamp(0.0, 1.0),
        (local.dy / size.height).clamp(0.0, 1.0),
      );

  Widget _boxOverlay(DocBox box, Size size, AppThemeColors ac) {
    final selected = box.id == _selectedId;
    final color = _kindColors[box.kind] ?? ac.accent;
    return Positioned(
      left: box.rect.left * size.width,
      top: box.rect.top * size.height,
      width: math.max(8.0, box.rect.width * size.width),
      height: math.max(8.0, box.rect.height * size.height),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _selectedId = selected ? null : box.id),
        onDoubleTap: () => _editText(box),
        onLongPress: () => _removeBox(box.id),
        onPanUpdate: (d) {
          final delta =
              Offset(d.delta.dx / size.width, d.delta.dy / size.height);
          final t = snapTargets(widget.boxes
              .where((b) => b.page == _page && b.id != box.id)
              .toList());
          _updateBox(box.copyWith(
            rect: snapRect(moveRect(box.rect.shift(delta), Offset.zero),
                xs: t.xs, ys: t.ys),
          ));
        },
        child: Container(
          decoration: BoxDecoration(
            border: Border.all(color: color, width: selected ? 2 : 1.2),
            color: selected ? color.withOpacity(0.10) : null,
            borderRadius: BorderRadius.circular(3),
          ),
          child: selected
              ? Align(
                  alignment: Alignment.topLeft,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                    color: color,
                    child: Text(
                      box.kind.label,
                      style: const TextStyle(color: Colors.white, fontSize: 10),
                    ),
                  ),
                )
              : null,
        ),
      ),
    );
  }

  /// 选中框四角的缩放手柄（独立手势，避免和整体拖动冲突）
  List<Widget> _handles(DocBox box, Size size, AppThemeColors ac) {
    final color = _kindColors[box.kind] ?? ac.accent;
    final spots = {
      DocBoxCorner.topLeft: Offset(box.rect.left, box.rect.top),
      DocBoxCorner.topRight: Offset(box.rect.right, box.rect.top),
      DocBoxCorner.bottomLeft: Offset(box.rect.left, box.rect.bottom),
      DocBoxCorner.bottomRight: Offset(box.rect.right, box.rect.bottom),
    };
    return [
      for (final e in spots.entries)
        Positioned(
          left: e.value.dx * size.width - 9,
          top: e.value.dy * size.height - 9,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) {
              final delta =
                  Offset(d.delta.dx / size.width, d.delta.dy / size.height);
              _updateBox(
                  box.copyWith(rect: resizeRect(box.rect, e.key, delta)));
            },
            child: Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: ac.surface,
                border: Border.all(color: color, width: 2),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ),
    ];
  }

  Widget _pageBar(int pageCount, AppThemeColors ac) {
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: MaoSpace.md, vertical: MaoSpace.sm),
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '上一页',
                  onPressed: _page > 1 ? () => _loadPage(_page - 1) : null,
                  icon: const Icon(Icons.chevron_left_rounded),
                ),
                Text(
                  '第 $_page / $pageCount 页 · ${_pageBoxes.length} 个框',
                  style: MaoType.bodyStyle.copyWith(color: ac.textSecondary),
                ),
                IconButton(
                  tooltip: '下一页',
                  onPressed:
                      _page < pageCount ? () => _loadPage(_page + 1) : null,
                  icon: const Icon(Icons.chevron_right_rounded),
                ),
              ],
            ),
            Text(
              '空白处拖动=新建框 · 双击=改字 · 长按=删除',
              style: MaoType.captionStyle.copyWith(color: ac.textTertiary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _selectionBar(DocBox box, AppThemeColors ac) {
    return Padding(
      padding: const EdgeInsets.only(bottom: MaoSpace.sm),
      child: Wrap(
        spacing: MaoSpace.sm,
        children: [
          OutlinedButton.icon(
            onPressed: () => _editText(box),
            icon: const Icon(Icons.edit_outlined, size: 16),
            label: const Text('编辑文字'),
          ),
          OutlinedButton.icon(
            onPressed: () => _removeBox(box.id),
            icon: const Icon(Icons.delete_outline_rounded, size: 16),
            label: const Text('删除这个框'),
          ),
        ],
      ),
    );
  }

  Widget _emptyState(AppThemeColors ac) => Center(
        child: Padding(
          padding: const EdgeInsets.all(MaoSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.description_outlined,
                  size: 40, color: ac.textTertiary),
              const SizedBox(height: MaoSpace.sm),
              Text(
                '这份题库没有可勾画的原文\n（模板 / JSON 导入只有文字，没有 PDF 画面）',
                textAlign: TextAlign.center,
                style: MaoType.bodyStyle.copyWith(color: ac.textSecondary),
              ),
            ],
          ),
        ),
      );

  Widget _message(String msg, AppThemeColors ac) => Center(
        child: Padding(
          padding: const EdgeInsets.all(MaoSpace.xl),
          child: Text(
            msg,
            textAlign: TextAlign.center,
            style: MaoType.bodyStyle.copyWith(color: ac.textSecondary),
          ),
        ),
      );
}
