import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models/question.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/image_occlusion.dart';
import '../../utils/math_text_renderer.dart';
import '../kit/mj_kit.dart';
import '../kit/mj_rich_question_text.dart';

/// P3 · 图片遮挡题（Image Occlusion）刷题 & 就地画框组件：
/// - 刷题态：在原图上按归一化坐标绘制矩形遮挡框（首考框/当前框用强调红，其余框用墨灰），
///   点击单个遮罩框揭开露出原图标注；全部揭开或点「全部揭开」后直通 FSRS 四档自评；
/// - 画框编辑态：直接在图片上拖动画出新遮挡框，点击已有框删除，点「完成保存」写库。
class ImageOcclusionPanel extends StatefulWidget {
  const ImageOcclusionPanel({
    super.key,
    required this.question,
    required this.memorizeMode,
    required this.isSettled,
    required this.settledIsCorrect,
    this.settledRating,
    required this.submitting,
    required this.onCommitRating,
    required this.onSaveBoxes,
    this.onCanRateChanged,
    this.nextReviewLabel,
    this.attempts = 0,
    this.accuracyPercent = 0,
  });

  final Question question;
  final bool memorizeMode;
  final bool isSettled;
  final bool settledIsCorrect;
  final int? settledRating;
  final bool submitting;
  final void Function(int rating, bool isCorrect) onCommitRating;
  final Future<void> Function(List<OcclusionBox> boxes) onSaveBoxes;
  final ValueChanged<bool>? onCanRateChanged;
  final String? nextReviewLabel;
  final int attempts;
  final int accuracyPercent;

  @override
  State<ImageOcclusionPanel> createState() => _ImageOcclusionPanelState();
}

class _ImageOcclusionPanelState extends State<ImageOcclusionPanel> {
  late List<OcclusionBox> _boxes;
  final Set<String> _revealedIds = {};
  bool _editing = false;
  Offset? _dragStart;
  Offset? _dragCurrent;
  bool? _lastNotifiedCanRate;

  bool get _canRate =>
      !widget.memorizeMode && !_editing && (_allRevealed || widget.isSettled);

  void _notifyCanRate({bool postFrame = false}) {
    final cb = widget.onCanRateChanged;
    if (cb == null) return;
    final next = _canRate;
    if (_lastNotifiedCanRate == next) return;
    _lastNotifiedCanRate = next;
    if (postFrame) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) cb(next);
      });
    } else {
      cb(next);
    }
  }

  @override
  void initState() {
    super.initState();
    _syncFromWidget();
    _notifyCanRate(postFrame: true);
  }

  @override
  void didUpdateWidget(covariant ImageOcclusionPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.question.id != widget.question.id ||
        oldWidget.question.occlusionJson != widget.question.occlusionJson ||
        oldWidget.memorizeMode != widget.memorizeMode) {
      _syncFromWidget();
    } else if (!oldWidget.isSettled && widget.isSettled) {
      _revealAll();
    }
    _notifyCanRate(postFrame: true);
  }

  void _syncFromWidget() {
    _lastNotifiedCanRate = null;
    _boxes = List.of(widget.question.occlusionBoxes);
    _revealedIds.clear();
    _editing = false;
    _dragStart = null;
    _dragCurrent = null;
    if (widget.memorizeMode || widget.isSettled) {
      _revealAll();
    }
  }

  bool get _allRevealed =>
      _boxes.isEmpty || _revealedIds.length >= _boxes.length;

  void _revealAll() {
    for (final b in _boxes) {
      _revealedIds.add(b.id);
    }
  }

  void _toggleReveal(String id) {
    setState(() {
      if (_revealedIds.contains(id)) {
        _revealedIds.remove(id);
      } else {
        _revealedIds.add(id);
      }
    });
    _notifyCanRate();
  }

  Future<void> _finishEditing() async {
    setState(() => _editing = false);
    _notifyCanRate();
    await widget.onSaveBoxes(_boxes);
  }

  void _addBoxFromDrag(Size size) {
    if (_dragStart == null || _dragCurrent == null) return;
    if (size.width <= 0 || size.height <= 0) return;
    final left = math.min(_dragStart!.dx, _dragCurrent!.dx).clamp(0.0, size.width);
    final top = math.min(_dragStart!.dy, _dragCurrent!.dy).clamp(0.0, size.height);
    final right = math.max(_dragStart!.dx, _dragCurrent!.dx).clamp(0.0, size.width);
    final bottom = math.max(_dragStart!.dy, _dragCurrent!.dy).clamp(0.0, size.height);
    final w = (right - left) / size.width;
    final h = (bottom - top) / size.height;
    if (w >= 0.04 && h >= 0.03) {
      setState(() {
        _boxes = [
          ..._boxes,
          OcclusionBox(
            id: 'occ_${DateTime.now().microsecondsSinceEpoch}',
            x: left / size.width,
            y: top / size.height,
            w: w,
            h: h,
          ),
        ];
      });
    }
    setState(() {
      _dragStart = null;
      _dragCurrent = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final hasImage = widget.question.images.isNotEmpty;
    final cleanTitle = widget.question.title
        .replaceAll(RegExp(r'\{\{img:\d+\}\}'), '')
        .trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MJSurface(
          padding: const EdgeInsets.all(MaoSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const MJTag('图遮', tone: MJTagTone.accent),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(
                    child: Text(
                      _editing
                          ? '在图上拖拽添加遮罩，点框可删除'
                          : '已揭开 ${_revealedIds.length}/${_boxes.length}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style:
                          MaoType.microStyle.copyWith(color: ac.textSecondary),
                    ),
                  ),
                  if (hasImage && !widget.memorizeMode) ...[
                    if (!_editing && _boxes.isNotEmpty)
                      TextButton(
                        onPressed: () {
                          setState(() {
                            if (_allRevealed) {
                              _revealedIds.clear();
                            } else {
                              _revealAll();
                            }
                          });
                          _notifyCanRate();
                        },
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: Size.zero,
                        ),
                        child: Text(
                          _allRevealed ? '重新遮住' : '全部揭开',
                          style: MaoType.microStyle.copyWith(color: ac.info),
                        ),
                      ),
                    TextButton(
                      onPressed: () {
                        if (_editing) {
                          _finishEditing();
                        } else {
                          setState(() => _editing = true);
                          _notifyCanRate();
                        }
                      },
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: Size.zero,
                      ),
                      child: Text(
                        _editing ? '完成保存' : '编辑遮罩',
                        style: MaoType.microStyle.copyWith(
                          color: _editing ? ac.accent : ac.textSecondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (cleanTitle.isNotEmpty) ...[
                const SizedBox(height: MaoSpace.xs + 2),
                MathTextRenderer.buildText(
                  cleanTitle,
                  style: MaoType.h3Style
                      .copyWith(color: ac.textPrimary, height: 1.5),
                ),
              ],
              const SizedBox(height: MaoSpace.sm),
              if (!hasImage)
                Container(
                  padding: const EdgeInsets.all(MaoSpace.lg),
                  color: ac.surfaceAlt,
                  child: Column(
                    children: [
                      Icon(Icons.image_not_supported_outlined,
                          size: 28, color: ac.textTertiary),
                      const SizedBox(height: MaoSpace.xs),
                      Text(
                        '本题尚未附带配图，请点击右上角「编辑」添加配图后画遮罩框。',
                        textAlign: TextAlign.center,
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary),
                      ),
                    ],
                  ),
                )
              else
                _buildOccludedImage(ac),
              if (widget.question.correctAnswer.trim().isNotEmpty &&
                  (_allRevealed || widget.memorizeMode)) ...[
                const SizedBox(height: MaoSpace.sm),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(MaoSpace.sm),
                  color: ac.infoSoft,
                  child: MjRichQuestionText(
                    text: '参考标注：${widget.question.correctAnswer}',
                    images: const [],
                    style: MaoType.bodyStyle
                        .copyWith(color: ac.info, fontWeight: FontWeight.w500),
                  ),
                ),
              ],
            ],
          ),
        ),

        if (!widget.memorizeMode && !_editing) ...[
          const SizedBox(height: MaoSpace.sm),
          if (!_allRevealed && !widget.isSettled)
            MJButton(
              label: '全部揭开并评分',
              icon: Icons.visibility_outlined,
              expand: true,
              onPressed: () {
                setState(_revealAll);
                _notifyCanRate();
              },
            )
          else
            MJSurface(
              padding: const EdgeInsets.all(MaoSpace.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.isSettled
                        ? '已写入 FSRS（可点下方档位改判）'
                        : '看清原图标注了吗？选一档写入 FSRS',
                    style: MaoType.microStyle.copyWith(color: ac.textSecondary),
                  ),
                  const SizedBox(height: MaoSpace.xs),
                  Row(
                    children: [
                      _OccRateBtn(
                        label: widget.isSettled && widget.settledRating == 1
                            ? '✓ 忘了'
                            : '忘了',
                        sub: '重学',
                        color: ac.danger,
                        softColor: ac.dangerSoft,
                        selected: widget.isSettled && widget.settledRating == 1,
                        disabled: widget.submitting ||
                            (widget.isSettled && widget.settledRating == 1),
                        onTap: () => widget.onCommitRating(1, false),
                      ),
                      const SizedBox(width: MaoSpace.xxs + 2),
                      _OccRateBtn(
                        label: widget.isSettled && widget.settledRating == 2
                            ? '✓ 模糊'
                            : '模糊',
                        sub: '短期复查',
                        color: ac.warning,
                        softColor: ac.warningSoft,
                        selected: widget.isSettled && widget.settledRating == 2,
                        disabled: widget.submitting ||
                            (widget.isSettled && widget.settledRating == 2),
                        onTap: () => widget.onCommitRating(2, false),
                      ),
                      const SizedBox(width: MaoSpace.xxs + 2),
                      _OccRateBtn(
                        label: widget.isSettled && widget.settledRating == 3
                            ? '✓ 记得'
                            : '记得',
                        sub: '算答对',
                        color: ac.success,
                        softColor: ac.successSoft,
                        selected: widget.isSettled && widget.settledRating == 3,
                        disabled: widget.submitting ||
                            (widget.isSettled && widget.settledRating == 3),
                        onTap: () => widget.onCommitRating(3, true),
                      ),
                      const SizedBox(width: MaoSpace.xxs + 2),
                      _OccRateBtn(
                        label: widget.isSettled && widget.settledRating == 4
                            ? '✓ 秒答'
                            : '秒答',
                        sub: '拉长间隔',
                        color: ac.info,
                        softColor: ac.infoSoft,
                        selected: widget.isSettled && widget.settledRating == 4,
                        disabled: widget.submitting ||
                            (widget.isSettled && widget.settledRating == 4),
                        onTap: () => widget.onCommitRating(4, true),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildOccludedImage(AppThemeColors ac) {
    final img = widget.question.images.first;
    return LayoutBuilder(
      builder: (context, constraints) {
        final aspect = (img.width > 0 && img.height > 0)
            ? (img.width / img.height).clamp(0.4, 3.0)
            : 16 / 10;
        final maxW = constraints.maxWidth;
        final maxH = math.min(420.0, maxW / aspect);
        // 精确计算等比贴合后的实际图幅尺寸，避免宽屏/高图被 BoxFit.contain 留白导致
        // 遮罩归一化坐标在桌面端与移动端之间发生漂移。
        final imgW = math.min(maxW, maxH * aspect);
        final imgH = imgW / aspect;
        final boxSize = Size(imgW, imgH);

        return Container(
          width: maxW,
          height: maxH,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: ac.surfaceAlt,
            border: Border.all(
              color: _editing ? ac.accent : ac.border,
              width: MaoLine.width,
            ),
          ),
          child: SizedBox(
            width: imgW,
            height: imgH,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: _editing
                  ? (d) => setState(() {
                        _dragStart = d.localPosition;
                        _dragCurrent = d.localPosition;
                      })
                  : null,
              onPanUpdate: _editing
                  ? (d) => setState(() => _dragCurrent = d.localPosition)
                  : null,
              onPanEnd: _editing ? (_) => _addBoxFromDrag(boxSize) : null,
              onPanCancel: _editing
                  ? () => setState(() {
                        _dragStart = null;
                        _dragCurrent = null;
                      })
                  : null,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.memory(
                    img.content,
                    fit: BoxFit.fill,
                    gaplessPlayback: true,
                    errorBuilder: (_, __, ___) => Center(
                      child: Padding(
                        padding: const EdgeInsets.all(MaoSpace.md),
                        child: Text(
                          '图片解码失败',
                          style: MaoType.captionStyle
                              .copyWith(color: ac.textSecondary),
                        ),
                      ),
                    ),
                  ),
                  for (var i = 0; i < _boxes.length; i++)
                    _buildSingleMask(ac, _boxes[i], i, boxSize),
                  if (_editing && _dragStart != null && _dragCurrent != null)
                    Builder(builder: (context) {
                      final left = math
                          .min(_dragStart!.dx, _dragCurrent!.dx)
                          .clamp(0.0, imgW);
                      final top = math
                          .min(_dragStart!.dy, _dragCurrent!.dy)
                          .clamp(0.0, imgH);
                      final right = math
                          .max(_dragStart!.dx, _dragCurrent!.dx)
                          .clamp(0.0, imgW);
                      final bottom = math
                          .max(_dragStart!.dy, _dragCurrent!.dy)
                          .clamp(0.0, imgH);
                      return Positioned(
                        left: left,
                        top: top,
                        width: right - left,
                        height: bottom - top,
                        child: IgnorePointer(
                          child: Container(
                            decoration: BoxDecoration(
                              color: ac.accent.withOpacity(0.28),
                              border: Border.all(color: ac.accent, width: 1.5),
                            ),
                          ),
                        ),
                      );
                    }),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSingleMask(
    AppThemeColors ac,
    OcclusionBox box,
    int index,
    Size canvasSize,
  ) {
    final revealed = !_editing && _revealedIds.contains(box.id);
    final isPrimary = index == 0;
    // 未揭开时必须使用深暗/强调纯实底，绝不用 ac.textPrimary（深色模式下会变白底融进白图），
    // 且严禁在未揭开状态下直接把答案 box.label 印在遮罩上！
    const secondaryMaskFill = Color(0xFF1F242D);
    const secondaryMaskBorder = Color(0xFF475569);
    final fillColor = _editing
        ? ac.accent.withOpacity(0.55)
        : (revealed
            ? ac.info.withOpacity(0.08)
            : (isPrimary ? ac.accent : secondaryMaskFill));
    final borderColor = _editing
        ? ac.accent
        : (revealed
            ? ac.info.withOpacity(0.75)
            : (isPrimary ? ac.onAccent.withOpacity(0.9) : secondaryMaskBorder));

    return Positioned(
      left: box.x * canvasSize.width,
      top: box.y * canvasSize.height,
      width: box.w * canvasSize.width,
      height: box.h * canvasSize.height,
      child: GestureDetector(
        onTap: () {
          if (_editing) {
            setState(() => _boxes = _boxes.where((b) => b.id != box.id).toList());
          } else {
            _toggleReveal(box.id);
          }
        },
        child: AnimatedContainer(
          duration: MaoMotion.effective(context, MaoMotion.inkWipe),
          curve: MaoMotion.inkCurve,
          decoration: BoxDecoration(
            color: fillColor,
            border: Border.all(color: borderColor, width: 1.5),
          ),
          alignment: Alignment.center,
          child: _editing
              ? FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Icon(Icons.close_sharp, size: 14, color: ac.onAccent),
                )
              : revealed
                  ? null
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Padding(
                        padding: const EdgeInsets.all(1),
                        child: Text(
                          '${index + 1}',
                          style: MaoType.number(MaoType.micro,
                                  weight: FontWeight.w700)
                              .copyWith(
                                  color: isPrimary ? ac.onAccent : Colors.white),
                        ),
                      ),
                    ),
        ),
      ),
    );
  }
}

class _OccRateBtn extends StatelessWidget {
  const _OccRateBtn({
    required this.label,
    required this.sub,
    required this.color,
    required this.softColor,
    this.selected = false,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final String sub;
  final Color color;
  final Color softColor;
  final bool selected;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Expanded(
      child: MaoPressScale(
        enabled: !disabled,
        scale: 0.96,
        child: Material(
          color: selected ? color : softColor,
          child: InkWell(
            onTap: disabled ? null : onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: MaoSpace.xs + 2),
              decoration: BoxDecoration(
                border: Border.all(
                  color: selected ? color : color.withOpacity(0.55),
                  width: 1,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: MaoType.h3Style.copyWith(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: selected ? ac.onAccent : color,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.microStyle.copyWith(
                      fontSize: 9.5,
                      color: selected
                          ? ac.onAccent.withOpacity(0.85)
                          : ac.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}