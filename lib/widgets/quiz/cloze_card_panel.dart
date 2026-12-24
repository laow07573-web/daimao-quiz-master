import 'package:flutter/material.dart';

import '../../models/question.dart';
import '../../services/theme_service.dart';
import '../../utils/cloze_parser.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../kit/mj_kit.dart';
import '../kit/mj_rich_question_text.dart';

/// P2 · Cloze 挖空遮罩闪卡组件：
/// - 瑞士印刷质感：未揭露空以墨色方块遮罩，点击单空以利落过渡揭开钴蓝答案；
/// - 一键「全部揭露 / 重新遮住」，揭露后底部直接展示 FSRS 四档自评（忘了/模糊/记得/秒答），
///   零打字、1 秒完成记忆反馈；
/// - 背题模式下默认全部揭露。
class ClozeCardPanel extends StatefulWidget {
  const ClozeCardPanel({
    super.key,
    required this.question,
    required this.memorizeMode,
    required this.isSettled,
    required this.settledIsCorrect,
    this.settledRating,
    required this.submitting,
    required this.onCommitRating,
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
  final ValueChanged<bool>? onCanRateChanged;
  final String? nextReviewLabel;
  final int attempts;
  final int accuracyPercent;

  @override
  State<ClozeCardPanel> createState() => _ClozeCardPanelState();
}

class _ClozeCardPanelState extends State<ClozeCardPanel> {
  late List<ClozeSegment> _segments;
  final Set<int> _revealed = {};
  bool? _lastNotifiedCanRate;

  bool get _canRate =>
      !widget.memorizeMode && (_allRevealed || widget.isSettled);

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
    _initSegments();
    _notifyCanRate(postFrame: true);
  }

  @override
  void didUpdateWidget(covariant ClozeCardPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.question.id != widget.question.id ||
        oldWidget.question.title != widget.question.title ||
        oldWidget.memorizeMode != widget.memorizeMode) {
      _initSegments();
    } else if (!oldWidget.isSettled && widget.isSettled) {
      _revealAll();
    }
    _notifyCanRate(postFrame: true);
  }

  void _initSegments() {
    _lastNotifiedCanRate = null;
    _segments = ClozeParser.parse(widget.question.title);
    _revealed.clear();
    if (widget.memorizeMode || widget.isSettled) {
      _revealAll();
    }
  }

  int get _blankCount => _segments.where((s) => s.isBlank).length;

  bool get _allRevealed =>
      _blankCount == 0 || _revealed.length >= _blankCount;

  void _revealAll() {
    for (final s in _segments) {
      if (s.isBlank) _revealed.add(s.index);
    }
  }

  void _toggleBlank(int idx) {
    setState(() {
      if (_revealed.contains(idx)) {
        _revealed.remove(idx);
      } else {
        _revealed.add(idx);
      }
    });
    _notifyCanRate();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final hasStats = widget.attempts > 0;
    final meta = hasStats
        ? '作答${widget.attempts}次  正确率${widget.accuracyPercent}%'
            '${widget.nextReviewLabel != null ? ' · 下次复习：${widget.nextReviewLabel}' : ''}'
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 挖空闪卡题面
        MJSurface(
          padding: const EdgeInsets.all(MaoSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  const MJTag('挖空', tone: MJTagTone.accent),
                  const SizedBox(width: MaoSpace.xs),
                  Text(
                    '已揭露 ${_revealed.length}/$_blankCount',
                    style: MaoType.microStyle.copyWith(color: ac.textSecondary),
                  ),
                  if (meta != null) ...[
                    const SizedBox(width: MaoSpace.sm),
                    Expanded(
                      child: Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style:
                            MaoType.microStyle.copyWith(color: ac.textTertiary),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  if (!widget.memorizeMode && _blankCount > 0)
                    TextButton(
                      onPressed: () {
                        setState(() {
                          if (_allRevealed) {
                            _revealed.clear();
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
                        _allRevealed ? '重新遮住' : '全部揭露',
                        style: MaoType.microStyle.copyWith(
                          color: ac.info,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: MaoSpace.sm),
              Container(height: MaoLine.width, color: ac.border),
              const SizedBox(height: MaoSpace.md),
              _buildClozeText(ac),
            ],
          ),
        ),

        // 非背题模式：操作与 FSRS 四档自评栏
        if (!widget.memorizeMode) ...[
          const SizedBox(height: MaoSpace.sm),
          if (!_allRevealed && !widget.isSettled)
            MJButton(
              label: '揭露全部遮罩并评分',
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
                  Row(
                    children: [
                      if (widget.isSettled) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          color: widget.settledIsCorrect
                              ? ac.success
                              : ac.danger,
                          child: Text(
                            widget.settledIsCorrect ? '已掌握' : '待巩固',
                            style: MaoType.microStyle.copyWith(
                              color: ac.onAccent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: MaoSpace.xs),
                      ],
                      Expanded(
                        child: Text(
                          widget.isSettled
                              ? '已写入 FSRS（可点下方档位改判）'
                              : '回忆得怎么样？点选档位进入 FSRS 记忆曲线',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: MaoType.microStyle
                              .copyWith(color: ac.textSecondary),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: MaoSpace.xs),
                  Row(
                    children: [
                      _ClozeRateBtn(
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
                      _ClozeRateBtn(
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
                      _ClozeRateBtn(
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
                      _ClozeRateBtn(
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

  Widget _buildClozeText(AppThemeColors ac) {
    final baseStyle = MaoType.h3Style.copyWith(
      height: 1.85,
      color: ac.textPrimary,
      fontWeight: FontWeight.w500,
    );
    if (_blankCount == 0) {
      return MjRichQuestionText(
        text: widget.question.title,
        images: widget.question.images,
        style: baseStyle,
      );
    }

    final spans = <InlineSpan>[];
    for (final seg in _segments) {
      if (!seg.isBlank) {
        spans.addAll(MathTextRenderer.buildInlineSpans(seg.text, baseStyle));
      } else {
        final shown = _revealed.contains(seg.index);
        spans.add(WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: _ClozeBlankChip(
              index: seg.index,
              answer: seg.text,
              hint: seg.hint,
              revealed: shown,
              onTap: widget.memorizeMode
                  ? null
                  : () => _toggleBlank(seg.index),
            ),
          ),
        ));
      }
    }

    return Text.rich(TextSpan(style: baseStyle, children: spans));
  }
}

class _ClozeBlankChip extends StatelessWidget {
  const _ClozeBlankChip({
    required this.index,
    required this.answer,
    required this.hint,
    required this.revealed,
    required this.onTap,
  });

  final int index;
  final String answer;
  final String? hint;
  final bool revealed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final label = revealed
        ? answer
        : (hint != null ? ' ${index + 1} · $hint ' : '  ${index + 1}  ');

    return MaoPressScale(
      enabled: onTap != null,
      scale: 0.96,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: MaoMotion.effective(context, MaoMotion.inkWipe),
          curve: MaoMotion.inkCurve,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: revealed ? ac.infoSoft : ac.textPrimary,
            border: Border.all(
              color: revealed ? ac.info : ac.textPrimary,
              width: MaoLine.width,
            ),
          ),
          child: MathTextRenderer.buildText(
            label,
            style: MaoType.h3Style.copyWith(
              fontSize: 14.5,
              height: 1.35,
              fontWeight: FontWeight.w600,
              color: revealed ? ac.info : ac.background,
            ),
          ),
        ),
      ),
    );
  }
}

class _ClozeRateBtn extends StatelessWidget {
  const _ClozeRateBtn({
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