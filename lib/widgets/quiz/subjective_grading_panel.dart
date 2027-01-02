import 'dart:io';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../../utils/subjective_grader.dart';
import '../../utils/text_direction_helper.dart';
import '../ai_response_widget.dart';
import '../kit/mj_kit.dart';

/// 主观题（名解 / 简答 / 问答）三层渐进评分面板（P1）：
///   1. 0ms 本地采分点拆解 + 关键词命中高亮（蓝中红漏）；
///   2. 1 秒可视化采分点勾选 + FSRS 四档自评按钮（忘了/模糊/记得/秒答，含推荐高亮）；
///   3. 可选流式 / 后台异步 AI 精批（首行定分，不阻塞切下一题）。
class SubjectiveGradingPanel extends StatefulWidget {
  const SubjectiveGradingPanel({
    super.key,
    required this.questionId,
    required this.typeLabel,
    required this.referenceAnswer,
    required this.userAnswer,
    required this.evalResult,
    required this.aiGrade,
    required this.aiConfigured,
    required this.submitting,
    required this.isSettled,
    required this.settledIsCorrect,
    this.settledRating,
    this.initialChecked,
    this.onCheckedChanged,
    this.multimodalContext,
    this.onRetryMultimodal,
    this.onOpenNoteWithAnswer,
    required this.onCommitRating,
    required this.onRequestAiGrade,
    required this.onApplyAiScore,
  });

  final int? questionId;
  final String typeLabel;
  final String referenceAnswer;
  final String userAnswer;
  final SubjectiveEvalResult evalResult;
  final SubjectiveAiGradeState? aiGrade;
  final bool aiConfigured;
  final bool submitting;

  /// 是否已确认评分写入记录（true = 已定分态，仍可一键改判或查 AI 精批）
  final bool isSettled;
  final bool settledIsCorrect;

  /// 已提交的 FSRS 档位（1..4）；已选档位锁定防重复点击，切选其他档位幂等改判
  final int? settledRating;

  /// 上一次在本轮内勾选过的采分点快照（返回上一题时用于恢复勾选态）
  final List<bool>? initialChecked;

  /// 用户切换采分点勾选或全选/全取消时回调，供外层按题暂存
  final ValueChanged<List<bool>>? onCheckedChanged;

  /// 可选：当前题已提交的多模态草稿/拍照作答上下文
  final MultimodalAnswerContext? multimodalContext;

  /// 可选：重新触发多模态判分
  final VoidCallback? onRetryMultimodal;

  /// 可选：打开侧滑笔记本并默认附带当前作答图与识别文本
  final VoidCallback? onOpenNoteWithAnswer;

  /// 提交 FSRS 四档评分（rating: 1=忘了, 2=模糊, 3=记得, 4=秒答；isCorrect: rating >= 3）
  final void Function(int rating, bool isCorrect) onCommitRating;

  /// 发起 AI 精批（[background] 为 true 时同时自动以当前推荐档定分并切下一题，后台继续批）
  final void Function({required bool background}) onRequestAiGrade;

  /// 一键按 AI 首行定分更新本次评分
  final void Function(int rating, bool passed) onApplyAiScore;

  @override
  State<SubjectiveGradingPanel> createState() => _SubjectiveGradingPanelState();
}

class _SubjectiveGradingPanelState extends State<SubjectiveGradingPanel> {
  late List<bool> _checked;

  @override
  void initState() {
    super.initState();
    _syncChecks();
  }

  @override
  void didUpdateWidget(covariant SubjectiveGradingPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.questionId != widget.questionId ||
        oldWidget.userAnswer != widget.userAnswer ||
        oldWidget.evalResult.points.length != widget.evalResult.points.length) {
      _syncChecks();
    }
  }

  void _syncChecks() {
    final saved = widget.initialChecked;
    if (saved != null && saved.length == widget.evalResult.points.length) {
      _checked = List<bool>.from(saved);
    } else {
      _checked = [for (final p in widget.evalResult.points) p.autoHit];
    }
  }

  int get _checkedCount => _checked.where((v) => v).length;

  double get _effectiveRatio {
    if (_checked.isEmpty) return widget.evalResult.coverage;
    final checkRatio = _checkedCount / _checked.length;
    if (widget.evalResult.isOralRecall) return checkRatio;
    // 用户手动调整勾选时，勾选比例占主导（75%），本地词干匹配占 25%
    return (checkRatio * 0.75 + widget.evalResult.coverage * 0.25)
        .clamp(0.0, 1.0);
  }

  int get _recommendedRating {
    if (widget.evalResult.isOralRecall && _checkedCount == 0) {
      return 1;
    }
    return SubjectiveEvalResult.recommendRatingForRatio(_effectiveRatio);
  }

  static String _ratingName(int? rating) => switch (rating) {
        1 => '已选「忘了」',
        2 => '已选「模糊」',
        3 => '已选「记得」',
        4 => '已选「秒答」',
        _ => '已定分',
      };

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final eval = widget.evalResult;
    final rec = _recommendedRating;
    final pct = (_effectiveRatio * 100).round();
    final hasTypedAnswer = widget.userAnswer.trim().isNotEmpty;
    final mm = widget.multimodalContext;
    final hasMultimodal = mm != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── 第 1 层：0ms 本地预评头部 + 采分点勾选清单 ──
        MJSurface(
          padding: const EdgeInsets.all(MaoSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: MaoSpace.xs, vertical: 2),
                    color: widget.isSettled
                        ? (widget.settledIsCorrect ? ac.success : ac.danger)
                        : ac.info,
                    child: Text(
                      widget.isSettled
                          ? (widget.settledIsCorrect ? '已掌握' : '待巩固')
                          : (eval.isOralRecall ? '口述核对' : '本地秒评'),
                      style: MaoType.microStyle.copyWith(
                        color: ac.onAccent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(
                    child: Text(
                      eval.points.isEmpty
                          ? '对照参考答案自评'
                          : '命中 $_checkedCount / ${eval.points.length} 个采分点'
                              '${eval.isOralRecall ? '' : ' · 覆盖约 $pct%'}',
                      style: MaoType.captionStyle.copyWith(
                        color: ac.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (eval.points.isNotEmpty)
                    TextButton(
                      onPressed: () {
                        final allChecked = _checked.every((v) => v);
                        setState(() {
                          for (var i = 0; i < _checked.length; i++) {
                            _checked[i] = !allChecked;
                          }
                        });
                        widget.onCheckedChanged
                            ?.call(List<bool>.unmodifiable(_checked));
                      },
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: Size.zero,
                      ),
                      child: Text(
                        _checked.every((v) => v) ? '全取消' : '全勾中',
                        style: MaoType.microStyle.copyWith(color: ac.info),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              MJProgress(
                value: _effectiveRatio,
                color: rec >= 3
                    ? ac.success
                    : (rec == 2 ? ac.warning : ac.danger),
                height: 2,
              ),
              if (hasMultimodal) ...[
                const SizedBox(height: MaoSpace.sm),
                _buildMultimodalPreviewCard(context, ac, mm),
              ],
              if (hasTypedAnswer) ...[
                const SizedBox(height: MaoSpace.sm),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(MaoSpace.sm),
                  decoration: BoxDecoration(
                    color: ac.surfaceAlt,
                    border: Border.all(color: ac.border, width: MaoLine.width),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('你的作答',
                          style: MaoType.microStyle
                              .copyWith(color: ac.textTertiary)),
                      const SizedBox(height: 3),
                      MathTextRenderer.buildText(
                        widget.userAnswer.trim(),
                        style: MaoType.bodyStyle
                            .copyWith(color: ac.textPrimary, height: 1.5),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: MaoSpace.sm),
              Text(
                eval.points.length > 1
                    ? '标准答案采分点（点选你答到的要点，支持同义表述）'
                    : '参考答案（对照后勾选是否答中）',
                style: MaoType.microStyle.copyWith(color: ac.textSecondary),
              ),
              const SizedBox(height: MaoSpace.xs),
              if (eval.points.isEmpty)
                MathTextRenderer.buildText(
                  widget.referenceAnswer,
                  style: MaoType.bodyStyle
                      .copyWith(color: ac.textPrimary, height: 1.55),
                )
              else
                for (var i = 0; i < eval.points.length; i++)
                  _KeyPointRow(
                    point: eval.points[i],
                    checked: _checked[i],
                    isOral: eval.isOralRecall,
                    onToggle: () {
                      setState(() => _checked[i] = !_checked[i]);
                      widget.onCheckedChanged
                          ?.call(List<bool>.unmodifiable(_checked));
                    },
                  ),
            ],
          ),
        ),

        const SizedBox(height: MaoSpace.sm),

        // ── 第 2 层：FSRS 四档自评按钮（1 秒定分并写入复习计划） ──
        MJSurface(
          padding: const EdgeInsets.all(MaoSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.isSettled
                          ? '已写入 FSRS 复习计划（${_ratingName(widget.settledRating)} · 仅改选其他档位时更新）'
                          : '一键定分写入 FSRS（高亮为推荐档）',
                      style:
                          MaoType.microStyle.copyWith(color: ac.textSecondary),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              Row(
                children: [
                  _RatingButton(
                    label: widget.isSettled && widget.settledRating == 1
                        ? '✓ 忘了'
                        : '忘了',
                    sub: '重学',
                    rating: 1,
                    recommended: widget.isSettled
                        ? widget.settledRating == 1
                        : rec == 1,
                    color: ac.danger,
                    softColor: ac.dangerSoft,
                    disabled: widget.submitting ||
                        (widget.isSettled && widget.settledRating == 1),
                    onTap: () => widget.onCommitRating(1, false),
                  ),
                  const SizedBox(width: MaoSpace.xxs + 2),
                  _RatingButton(
                    label: widget.isSettled && widget.settledRating == 2
                        ? '✓ 模糊'
                        : '模糊',
                    sub: '短期复查',
                    rating: 2,
                    recommended: widget.isSettled
                        ? widget.settledRating == 2
                        : rec == 2,
                    color: ac.warning,
                    softColor: ac.warningSoft,
                    disabled: widget.submitting ||
                        (widget.isSettled && widget.settledRating == 2),
                    onTap: () => widget.onCommitRating(2, false),
                  ),
                  const SizedBox(width: MaoSpace.xxs + 2),
                  _RatingButton(
                    label: widget.isSettled && widget.settledRating == 3
                        ? '✓ 记得'
                        : '记得',
                    sub: '算答对',
                    rating: 3,
                    recommended: widget.isSettled
                        ? widget.settledRating == 3
                        : rec == 3,
                    color: ac.success,
                    softColor: ac.successSoft,
                    disabled: widget.submitting ||
                        (widget.isSettled && widget.settledRating == 3),
                    onTap: () => widget.onCommitRating(3, true),
                  ),
                  const SizedBox(width: MaoSpace.xxs + 2),
                  _RatingButton(
                    label: widget.isSettled && widget.settledRating == 4
                        ? '✓ 秒答'
                        : '秒答',
                    sub: '拉长间隔',
                    rating: 4,
                    recommended: widget.isSettled
                        ? widget.settledRating == 4
                        : rec == 4,
                    color: ac.info,
                    softColor: ac.infoSoft,
                    disabled: widget.submitting ||
                        (widget.isSettled && widget.settledRating == 4),
                    onTap: () => widget.onCommitRating(4, true),
                  ),
                ],
              ),
            ],
          ),
        ),

        // ── 第 3 层：可选 AI 极速流式 / 后台异步精批（有打字作答或多模态作答图时显示） ──
        if (hasTypedAnswer || hasMultimodal) ...[
          const SizedBox(height: MaoSpace.sm),
          _buildAiGradeSection(context, ac),
        ],
      ],
    );
  }

  Widget _buildAiGradeSection(BuildContext context, AppThemeColors ac) {
    final grade = widget.aiGrade;
    if (grade == null) {
      return MJSurface(
        tone: MJTone.alt,
        padding: const EdgeInsets.symmetric(
            horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.auto_awesome_outlined,
                      size: 16, color: ac.info),
                ),
                const SizedBox(width: MaoSpace.xs),
                Expanded(
                  child: Text(
                    widget.aiConfigured
                        ? '拿不准同义表述？可让 AI 采分精批（支持后台批改，不卡切题）'
                        : '配置 API Key 后可启用 AI 采分精批',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary),
                  ),
                ),
              ],
            ),
            const SizedBox(height: MaoSpace.xs),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: MaoSpace.xs,
              runSpacing: MaoSpace.xs,
              children: [
                if (widget.aiConfigured && !widget.isSettled)
                  MJButton(
                    label: '后台批并下一题',
                    kind: MJButtonKind.ghost,
                    dense: true,
                    onPressed: () => widget.onRequestAiGrade(background: true),
                  ),
                MJButton(
                  label: 'AI 精批',
                  kind: MJButtonKind.secondary,
                  dense: true,
                  onPressed: () => widget.onRequestAiGrade(background: false),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final header = grade.header;
    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.sm + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_outlined, size: 16, color: ac.info),
              const SizedBox(width: MaoSpace.xs),
              Text('AI 采分精批',
                  style: MaoType.h3Style
                      .copyWith(fontSize: 13.5, color: ac.textPrimary)),
              const SizedBox(width: MaoSpace.xs),
              if (header != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: MaoSpace.xs, vertical: 2),
                  color: header.passed ? ac.success : ac.danger,
                  child: Text(
                    '${_fmtScore(header.score)}/${_fmtScore(header.maxScore)} · ${header.passed ? '通过' : '待补强'}',
                    style: MaoType.number(MaoType.micro, weight: FontWeight.w600)
                        .copyWith(color: ac.onAccent),
                  ),
                ),
              const Spacer(),
              if (grade.loading)
                const MaoLinearIndeterminate(width: 40, height: 2)
              else if (header != null)
                TextButton(
                  onPressed: () => widget.onApplyAiScore(
                      header.suggestedRating, header.passed),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                  ),
                  child: Text('按此定分',
                      style: MaoType.microStyle.copyWith(
                          color: ac.info, fontWeight: FontWeight.w600)),
                ),
            ],
          ),
          const SizedBox(height: MaoSpace.xs),
          if (grade.error != null) ...[
            Text(grade.error!,
                style: MaoType.captionStyle.copyWith(color: ac.danger)),
            if (widget.onRetryMultimodal != null &&
                widget.multimodalContext != null)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.refresh, size: 14),
                  label: const Text('重试多模态判分'),
                  onPressed: widget.onRetryMultimodal,
                ),
              ),
          ] else if (header != null && header.body.isNotEmpty) ...[
            AiResponseWidget(text: header.body, fontSize: MaoType.body),
            if (grade.loading) ...[
              const SizedBox(height: MaoSpace.xxs),
              const MaoBlinkCursor(),
            ],
          ] else if (grade.rawText.isNotEmpty && header == null) ...[
            AiResponseWidget(text: grade.rawText, fontSize: MaoType.body),
            if (grade.loading) ...[
              const SizedBox(height: MaoSpace.xxs),
              const MaoBlinkCursor(),
            ],
          ] else if (grade.loading)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                    widget.multimodalContext?.stage.isNotEmpty == true
                        ? widget.multimodalContext!.stage
                        : 'AI 正在快速定分',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary)),
                const SizedBox(width: MaoSpace.xs),
                const MaoBlinkCursor(),
              ],
            ),
          if (!grade.loading &&
              widget.onOpenNoteWithAnswer != null &&
              widget.multimodalContext != null) ...[
            const SizedBox(height: MaoSpace.xs),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.note_add_outlined, size: 15),
                label: const Text('记入笔记（附作答图）'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: ac.accent,
                ),
                onPressed: widget.onOpenNoteWithAnswer,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMultimodalPreviewCard(
    BuildContext context,
    AppThemeColors ac,
    MultimodalAnswerContext mm,
  ) {
    final file = File(mm.imagePath);
    final exists = file.existsSync();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(MaoSpace.sm),
      decoration: BoxDecoration(
        color: ac.surfaceAlt,
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.document_scanner_outlined, size: 14, color: ac.info),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  mm.loading && mm.stage.isNotEmpty
                      ? mm.stage
                      : '已提交作答草稿 / 照片（点图放大）',
                  style: MaoType.microStyle.copyWith(color: ac.textSecondary),
                ),
              ),
              if (mm.loading) const MaoLinearIndeterminate(width: 32, height: 2),
            ],
          ),
          if (exists) ...[
            const SizedBox(height: 6),
            GestureDetector(
              onTap: () => showMaoDialog<void>(
                context: context,
                builder: (ctx) => Dialog(
                  backgroundColor: Colors.black,
                  insetPadding: const EdgeInsets.all(12),
                  child: Stack(
                    children: [
                      InteractiveViewer(
                        maxScale: 4,
                        child: Center(child: Image.file(file)),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: IconButton(
                          icon: const Icon(Icons.close, color: Colors.white),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(MaoRadius.small),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 160),
                  child: SizedBox(
                    width: double.infinity,
                    child: Image.file(file, fit: BoxFit.contain),
                  ),
                ),
              ),
            ),
          ],
          if (mm.transcription.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('作答识别：',
                style: MaoType.microStyle.copyWith(
                  color: ac.info,
                  fontWeight: FontWeight.w600,
                )),
            const SizedBox(height: 2),
            MathTextRenderer.buildText(
              mm.transcription.trim(),
              style: MaoType.captionStyle.copyWith(
                color: ac.textPrimary,
                height: 1.5,
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _fmtScore(double v) =>
      v == v.roundToDouble() ? v.round().toString() : v.toStringAsFixed(1);
}

class _KeyPointRow extends StatelessWidget {
  const _KeyPointRow({
    required this.point,
    required this.checked,
    required this.isOral,
    required this.onToggle,
  });

  final SubjectivePoint point;
  final bool checked;
  final bool isOral;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final bd = checked ? ac.success : ac.border;
    final bg = checked ? ac.successSoft.withOpacity(0.55) : ac.surface;

    return Padding(
      padding: const EdgeInsets.only(bottom: MaoSpace.xs - 2),
      child: MaoPressScale(
        scale: 0.985,
        child: InkWell(
          onTap: onToggle,
          child: AnimatedContainer(
            duration: MaoMotion.effective(context, MaoMotion.stateChange),
            curve: MaoMotion.standard,
            padding: const EdgeInsets.symmetric(
                horizontal: MaoSpace.sm, vertical: MaoSpace.xs + 2),
            decoration: BoxDecoration(
              color: bg,
              border: Border.all(color: bd, width: MaoLine.width),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: AnimatedContainer(
                    duration:
                        MaoMotion.effective(context, MaoMotion.stateChange),
                    curve: MaoMotion.mechanical,
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                      color: checked ? ac.success : Colors.transparent,
                      border: Border.all(color: bd, width: 1.2),
                    ),
                    child: checked
                        ? Center(
                            child: MaoStampMark(
                              isCheck: true,
                              color: ac.onAccent,
                              size: 11,
                            ),
                          )
                        : Center(
                            child: Text(
                              '${point.index + 1}',
                              style: MaoType.number(9.5,
                                      weight: FontWeight.w600)
                                  .copyWith(color: ac.textTertiary),
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: MaoSpace.xs + 2),
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final baseStyle = MaoType.bodyStyle.copyWith(
                        color: ac.textPrimary,
                        height: 1.5,
                      );
                      return Text.rich(
                        TextSpan(
                          style: baseStyle,
                          children: _highlightSpans(ac, baseStyle),
                        ),
                        textDirection: detectTextDirection(point.text),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 在采分点原文中把命中的核心词染成钴蓝加粗、漏掉的核心词加淡红底线。
  List<InlineSpan> _highlightSpans(AppThemeColors ac, TextStyle baseStyle) {
    final text = point.text;
    if (isOral || point.keywords.isEmpty || MathTextRenderer.containsMath(text)) {
      return MathTextRenderer.buildInlineSpans(text, baseStyle);
    }

    final hitSet = point.hitKeywords.map((e) => e.toUpperCase()).toSet();
    final spans = <InlineSpan>[];
    var cursor = 0;

    // 找出所有关键词在原文中的不重叠区间（直接在原串正则忽略大小写匹配，
    // 避免 'ﬁ'/'ß' 等字符 toUpperCase() 膨胀后导致下标越界）
    final ranges = <(int, int, bool)>[];
    for (final kw in point.keywords) {
      if (kw.isEmpty) continue;
      final match =
          RegExp(RegExp.escape(kw), caseSensitive: false).firstMatch(text);
      if (match == null) continue;
      final idx = match.start;
      final end = match.end;
      final overlaps = ranges.any((r) => !(end <= r.$1 || idx >= r.$2));
      if (!overlaps) {
        ranges.add((idx, end, hitSet.contains(kw.toUpperCase())));
      }
    }
    ranges.sort((a, b) => a.$1.compareTo(b.$1));

    for (final r in ranges) {
      if (r.$1 > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, r.$1)));
      }
      final seg = text.substring(r.$1, r.$2);
      spans.add(TextSpan(
        text: seg,
        style: r.$3
            ? TextStyle(
                color: ac.info,
                fontWeight: FontWeight.w600,
                backgroundColor: ac.infoSoft,
              )
            : TextStyle(
                decoration: TextDecoration.underline,
                decorationColor: ac.danger.withOpacity(0.7),
                decorationStyle: TextDecorationStyle.dotted,
              ),
      ));
      cursor = r.$2;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return spans.isEmpty ? [TextSpan(text: text)] : spans;
  }
}

class _RatingButton extends StatelessWidget {
  const _RatingButton({
    required this.label,
    required this.sub,
    required this.rating,
    required this.recommended,
    required this.color,
    required this.softColor,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final String sub;
  final int rating;
  final bool recommended;
  final Color color;
  final Color softColor;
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
          color: recommended ? color : softColor,
          child: InkWell(
            onTap: disabled ? null : onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: MaoSpace.xs + 2),
              decoration: BoxDecoration(
                border: Border.all(
                  color: recommended ? color : color.withOpacity(0.45),
                  width: MaoLine.width,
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
                      color: recommended ? ac.onAccent : color,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.microStyle.copyWith(
                      fontSize: 9.5,
                      color: recommended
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