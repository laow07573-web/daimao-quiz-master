import 'package:flutter/material.dart';

import '../../models/question.dart';
import '../../models/question_image.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../../utils/text_direction_helper.dart';
import '../kit/mj_kit.dart';
import '../kit/mj_rich_question_text.dart';

/// 答题页 · 题干卡（纯展示，无副作用）
///
/// 从 quiz_screen 抽出：顶部元信息带（题型标签 + 作答统计 + FSRS 下次复习）
/// + 发丝分隔 + 题干正文。
class QuizQuestionCard extends StatelessWidget {
  const QuizQuestionCard({
    super.key,
    required this.question,
    required this.attempts,
    required this.accuracyPercent,
    this.nextReviewLabel,
  });

  final Question question;

  /// 历史作答次数（0 表示首次）
  final int attempts;

  /// 历史正确率（0~100）
  final int accuracyPercent;

  /// 下次复习文案（如「今天」「3 天后」），null 时不显示
  final String? nextReviewLabel;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final hasStats = attempts > 0;
    final meta = hasStats
        ? '作答$attempts次  正确率$accuracyPercent%'
            '${nextReviewLabel != null ? ' · 下次复习：$nextReviewLabel' : ''}'
        : null;

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MJTag(question.typeLabel, tone: MJTagTone.accent),
              // P3-③：不用 Spacer + Flexible 把元信息挤到 1 行——空间不够时
              // 允许换到第二行，而不是直接截断成省略号。
              if (meta != null) ...[
                const SizedBox(width: MaoSpace.sm),
                Expanded(
                  child: Text(meta,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style:
                          MaoType.microStyle.copyWith(color: ac.textTertiary)),
                ),
              ],
            ],
          ),
          const SizedBox(height: MaoSpace.sm),
          Container(height: MaoLine.width, color: ac.border),
          const SizedBox(height: MaoSpace.sm),
          // v12 配图：图片是题目的一部分，随占位符位置内联在题干里
          // 撑满宽度确保阿拉伯语/希伯来语等 RTL 题干正确右对齐
          SizedBox(
            width: double.infinity,
            child: MjRichQuestionText(
              text: question.title,
              images: question.images,
              style: MaoType.h3Style
                  .copyWith(height: 1.65, color: ac.textPrimary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 选项行（单选 / 多选 / 背题高亮共用）
///
/// Linear 式小方块选择器：未选中显示字母、选中显示勾；
/// [state] 用于答后着色（正确/错误/中性）。
class QuizOptionRow extends StatefulWidget {
  const QuizOptionRow({
    super.key,
    required this.label,
    required this.text,
    required this.selected,
    required this.onTap,
    this.state = QuizOptionState.neutral,
    this.trailing,
    this.images = const [],
  });

  /// 选项字母（A/B/C…）
  final String label;
  final String text;
  final bool selected;

  /// 作答后的判定着色
  final QuizOptionState state;
  final VoidCallback? onTap;
  final Widget? trailing;

  /// 题目配图（选项文本里含 `{{img:N}}` 时内联显示）
  final List<QuestionImage> images;

  @override
  State<QuizOptionRow> createState() => _QuizOptionRowState();
}

class _QuizOptionRowState extends State<QuizOptionRow>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  int _wrongShakeTick = 0;
  AnimationController? _correctPulseCtrl;
  Animation<double>? _correctPulseScale;

  Animation<double> _ensureCorrectPulse() {
    final existing = _correctPulseScale;
    if (existing != null) return existing;
    final ctrl = _correctPulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    final anim = _correctPulseScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: 1.012)
            .chain(CurveTween(curve: MaoMotion.mechanical)),
        weight: 38,
      ),
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.012, end: 1.0)
            .chain(CurveTween(curve: MaoMotion.fluidOut)),
        weight: 62,
      ),
    ]).animate(ctrl);
    return anim;
  }

  @override
  void didUpdateWidget(covariant QuizOptionRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != QuizOptionState.wrong &&
        widget.state == QuizOptionState.wrong) {
      _wrongShakeTick++;
    } else if (oldWidget.state != QuizOptionState.correct &&
        widget.state == QuizOptionState.correct) {
      if (!MaoMotion.reduced(context)) {
        _ensureCorrectPulse();
        _correctPulseCtrl!.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _correctPulseCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final interactive = widget.onTap != null;

    // 答后状态优先决定配色；未判定时用选中态
    Color bg;
    Color bd;
    Color fg;
    bool? stampCheck;
    Color? edgeColor;
    switch (widget.state) {
      case QuizOptionState.correct:
        bg = ac.successSoft;
        bd = ac.success;
        fg = ac.success;
        stampCheck = true;
        edgeColor = ac.success;
      case QuizOptionState.wrong:
        bg = ac.dangerSoft;
        bd = ac.danger;
        fg = ac.danger;
        stampCheck = false;
        edgeColor = ac.danger;
      case QuizOptionState.answered:
        bg = ac.surfaceAlt;
        bd = ac.border;
        fg = ac.textTertiary;
      case QuizOptionState.neutral:
        bg = widget.selected ? ac.accentSoft : ac.surface;
        bd = widget.selected
            ? ac.accent
            : (_hovered && interactive ? ac.textPrimary : ac.border);
        fg = widget.selected ? ac.accent : ac.textPrimary;
        stampCheck = widget.selected ? true : null;
        if (_hovered && interactive && !widget.selected) {
          edgeColor = ac.textPrimary;
        }
    }

    final containerDur = MaoMotion.effective(
      context,
      widget.state == QuizOptionState.neutral
          ? MaoMotion.hover
          : const Duration(milliseconds: 200),
    );

    final rowContent = MaoShake(
          shakeKey: _wrongShakeTick > 0 ? _wrongShakeTick : null,
          child: MaoPressScale(
            enabled: interactive,
            scale: 0.975,
            child: MouseRegion(
              cursor: interactive
                  ? SystemMouseCursors.click
                  : SystemMouseCursors.basic,
              onEnter: interactive ? (_) => setState(() => _hovered = true) : null,
              onExit: interactive ? (_) => setState(() => _hovered = false) : null,
              child: AnimatedContainer(
                duration: containerDur,
                curve: MaoMotion.fluidOut,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: ac.isTelemetry
                    ? BorderRadius.circular(14)
                    : MaoRadius.controlBorder,
                // 描边恒 1px：粗细随选中变化会让盒子在点击瞬间缩放 0.4px（视觉#5），
                // 选中/判定的权重交给 soft 底色与徽标（对齐 MJChip 的做法）
                border: Border.all(color: bd, width: MaoLine.width),
              ),
              child: ClipRRect(
                borderRadius: ac.isTelemetry
                    ? BorderRadius.circular(14)
                    : BorderRadius.zero,
                child: Stack(
                fit: StackFit.passthrough,
                children: [
                  Material(
                    color: Colors.transparent,
                    borderRadius: ac.isTelemetry
                        ? BorderRadius.circular(14)
                        : MaoRadius.controlBorder,
                    clipBehavior: ac.isTelemetry ? Clip.antiAlias : Clip.none,
                    child: InkWell(
                      onTap: widget.onTap,
                      borderRadius: ac.isTelemetry
                          ? BorderRadius.circular(14)
                          : MaoRadius.controlBorder,
                      splashColor: ac.accent.withOpacity(0.06),
                      highlightColor: ac.accent.withOpacity(0.03),
                      hoverColor: Colors.transparent,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: MaoSpace.sm, vertical: MaoSpace.sm + 1),
                        child: Directionality(
                          textDirection: detectTextDirection(widget.text),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Container(
                                width: 22,
                                height: 22,
                                decoration: BoxDecoration(
                                  color: stampCheck != null
                                      ? bd
                                      : Colors.transparent,
                                  borderRadius: ac.isTelemetry
                                      ? BorderRadius.circular(6)
                                      : MaoRadius.chipBorder,
                                  border: Border.all(color: bd, width: 1.2),
                                ),
                                child: Center(
                                  child: stampCheck != null
                                      // 批改勾/叉以路径一笔绘出，前景取语义 onAccent
                                      ? MaoStampMark(
                                          isCheck: stampCheck,
                                          color: ac.onAccent,
                                          size: 13,
                                        )
                                      : FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Text(widget.label,
                                              style: MaoType.number(
                                                      MaoType.micro,
                                                      weight: FontWeight.w600)
                                                  .copyWith(
                                                      color: ac.textTertiary)),
                                        ),
                                ),
                              ),
                            ),
                            const SizedBox(width: MaoSpace.sm),
                            Expanded(
                              child: MjRichQuestionText(
                                  text: widget.text,
                                  images: widget.images,
                                  style: MaoType.bodyStyle
                                      .copyWith(height: 1.45, color: fg)),
                            ),
                            if (widget.trailing != null) widget.trailing!,
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 左侧 2~3px 批改/聚焦导引条（不占布局宽，零抖动）
                  if (edgeColor != null)
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: widget.state == QuizOptionState.neutral ? 2 : 3,
                      child: IgnorePointer(
                        child: MaoInkLine(
                          axis: Axis.vertical,
                          thickness:
                              widget.state == QuizOptionState.neutral ? 2 : 3,
                          color: edgeColor,
                          alignment: Alignment.topCenter,
                          duration: MaoMotion.stateChange,
                        ),
                      ),
                    ),
                ],
              ),
              ),
            ),
          ),
        ),
        );
    final pulse = _correctPulseScale;
    return Padding(
      padding: const EdgeInsets.only(bottom: MaoSpace.xs - 2),
      child: pulse != null
          ? ScaleTransition(scale: pulse, child: rowContent)
          : rowContent,
    );
  }
}

/// 选项的作答状态
enum QuizOptionState { neutral, correct, wrong, answered }

/// 「查看 AI 解析」入口卡（答对后默认折叠时显示）。
///
/// 精密暗色：发丝描边面板 + 强调色文案，取代旧版带色块的大按钮。
class QuizViewAnalysisCard extends StatelessWidget {
  const QuizViewAnalysisCard({
    super.key,
    required this.onTap,
    this.exampleOnly = false,
  });

  final VoidCallback onTap;

  /// 无 Key 且题目自带解析时为 true：展开的是「示例解析」而非 AI 解析，
  /// 标题照此写明，免得用户以为点了会调 AI（与展开后的面板标题保持同一口径）。
  final bool exampleOnly;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(vertical: MaoSpace.sm + 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.lightbulb_outline, color: ac.accent, size: 17),
          const SizedBox(width: MaoSpace.xs),
          Text(exampleOnly ? '查看示例解析' : '查看AI解析',
              style: MaoType.h3Style
                  .copyWith(fontWeight: FontWeight.w600, color: ac.accent)),
        ],
      ),
    );
  }
}

/// 作答结果反馈：正确答案（绿）+ 你的答案（对绿错红）。
class QuizResultFeedback extends StatelessWidget {
  const QuizResultFeedback({
    super.key,
    required this.correctAnswer,
    required this.userAnswer,
    required this.isCorrect,
  });

  final String correctAnswer;
  final String userAnswer;
  final bool isCorrect;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MathTextRenderer.buildText(
          '正确答案: $correctAnswer',
          style: MaoType.h3Style
              .copyWith(fontWeight: FontWeight.w600, color: ac.success),
        ),
        const SizedBox(height: MaoSpace.xxs),
        // v1.0.2 设计审查修复：答对时「你的答案」不再恒显示错误红色
        MathTextRenderer.buildText(
          '你的答案: $userAnswer',
          style: MaoType.h3Style.copyWith(
              fontWeight: FontWeight.w600,
              color: isCorrect ? ac.success : ac.danger),
        ),
      ],
    );
  }
}

/// 判断题作答按钮（✓ 正确 / ✗ 错误）。
///
/// 精密暗色：发丝描边 + 语义色文字；练习模式下选中项用语义浅底。
class QuizTrueFalseButtons extends StatelessWidget {
  const QuizTrueFalseButtons({
    super.key,
    required this.onTrue,
    required this.onFalse,
    this.practiceSelected,
  });

  final VoidCallback onTrue;
  final VoidCallback onFalse;

  /// 练习模式当前已选项（'对' / '错' / null）
  final String? practiceSelected;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _btn(
            context,
            label: '✓  正确',
            color: AppThemeColors.of(context).success,
            softColor: AppThemeColors.of(context).successSoft,
            selected: practiceSelected == '对',
            onTap: onTrue,
          ),
        ),
        const SizedBox(width: MaoSpace.sm),
        Expanded(
          child: _btn(
            context,
            label: '✗  错误',
            color: AppThemeColors.of(context).danger,
            softColor: AppThemeColors.of(context).dangerSoft,
            selected: practiceSelected == '错',
            onTap: onFalse,
          ),
        ),
      ],
    );
  }

  Widget _btn(
    BuildContext context, {
    required String label,
    required Color color,
    required Color softColor,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final ac = AppThemeColors.of(context);
    final btnRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    return AnimatedContainer(
      duration: MaoMotion.effective(context, MaoMotion.hover),
      curve: MaoMotion.standard,
      decoration: BoxDecoration(
        color: selected ? softColor : ac.surface,
        borderRadius: btnRadius,
        // 描边恒 1px：粗细随选中变化会在点击瞬间产生 0.4px 尺寸跳动，
        // 选中权重由语义浅底 + 语义色文字承担（视觉#5）
        border: Border.all(
          color: selected ? color : ac.border,
          width: MaoLine.width,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: btnRadius,
        clipBehavior: ac.isTelemetry ? Clip.antiAlias : Clip.none,
        child: InkWell(
          onTap: onTap,
          hoverColor: ac.textPrimary.withOpacity(0.045),
          borderRadius: btnRadius,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: MaoSpace.md),
            child: Center(
              child: Text(label,
                  style: MaoType.h3Style
                      .copyWith(fontWeight: FontWeight.w600, color: color)),
            ),
          ),
        ),
      ),
    );
  }
}
