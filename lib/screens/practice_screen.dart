import '../utils/design_tokens.dart';
import '../services/theme_service.dart';
import '../widgets/kit/mj_kit.dart';
import 'package:flutter/material.dart';
import '../models/question.dart';
import '../utils/math_text_renderer.dart';
import '../utils/option_shuffler.dart';
import '../widgets/quiz/shuffle_mapping_note.dart';
import '../utils/responsive.dart';
import '../widgets/ai_response_widget.dart';
import '../widgets/answer_sheet_widget.dart';
import 'quiz_screen.dart';

enum PracticeTiming { timed, untimed }

/// 练习模式入口：选择时间模式（v1.0.2 统一重构：选择后进入统一答题页）
class PracticeEntryScreen extends StatelessWidget {
  const PracticeEntryScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('选择练习模式')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.timer, size: 64, color: ac.accent),
            const SizedBox(height: 16),
            const Text('练习模式',
                style: TextStyle(
                    fontSize: MaoType.h1, fontWeight: FontWeight.bold)),
            const SizedBox(height: 32),
            ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: _card(
                    context,
                    ac,
                    Icons.hourglass_empty,
                    '不限时练习',
                    '不设截止时间，正计时',
                    '自由作答，随时手动提交',
                    () => _start(context, PracticeTiming.untimed, 0))),
            const SizedBox(height: 16),
            ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: _card(context, ac, Icons.timer, '限时练习', '倒计时自动交卷',
                    '模拟考试压力，设定时长', () => _pickMinutes(context))),
          ]),
        ),
      ),
    );
  }

  Widget _card(BuildContext ctx, AppThemeColors ac, IconData icon, String title,
      String desc, String hint, VoidCallback onTap) {
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(MaoRadius.control),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Row(children: [
            Icon(icon, size: 36, color: ac.accent),
            const SizedBox(width: 16),
            Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text(title,
                      style: TextStyle(
                          fontSize: MaoType.h2,
                          fontWeight: FontWeight.w600,
                          color: ac.textPrimary)),
                  const SizedBox(height: 4),
                  Text(desc,
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textSecondary)),
                  Text(hint,
                      style: TextStyle(
                          fontSize: MaoType.caption, color: ac.textTertiary)),
                ])),
            Icon(Icons.chevron_right, color: ac.textTertiary),
          ]),
        ),
      ),
    );
  }

  void _pickMinutes(BuildContext context) {
    showMaoBottomSheet(
      context: context,
      // 平板适配：弹窗限宽居中
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('设定练习时长（分钟）',
                style:
                    TextStyle(fontSize: MaoType.h2, fontWeight: FontWeight.bold)),
            const SizedBox(height: 20),
            Wrap(spacing: 12, runSpacing: 12, children: [
              ...[15, 30, 45, 60, 90, 120].map((m) => ChoiceChip(
                  label: Text('$m 分钟'),
                  selected: false,
                  onSelected: (_) {
                    Navigator.pop(ctx);
                    _start(context, PracticeTiming.timed, m);
                  })),
              ChoiceChip(
                  label: const Text('自定义'),
                  selected: false,
                  onSelected: (_) {
                    Navigator.pop(ctx);
                    _showCustomInput(context);
                  }),
            ]),
          ]),
        ),
      ),
    );
  }

  void _showCustomInput(BuildContext context) {
    showMaoDialog<int>(
      context: context,
      builder: (_) => const _CustomMinutesDialog(),
    ).then((min) {
      if (min != null && context.mounted) {
        _start(context, PracticeTiming.timed, min);
      }
    });
  }

  /// v1.0.2 统一重构：进入统一答题页（练习模式）
  void _start(BuildContext context, PracticeTiming timing, int minutes) {
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => QuizScreen(
          quizMode: QuizMode.practice,
          practiceTiming: timing,
          practiceDurationMinutes: minutes,
        ),
      ),
    );
  }
}

/// 练习结果页（v1.0.2 统一重构保留）：正确率大数字 + 复盘答题卡 + 错题回顾折叠卡
class PracticeResultScreen extends StatefulWidget {
  final int correct, wrong, blank, total, elapsedSeconds, durationMinutes;
  final String accuracy;
  final PracticeTiming timing;
  final List<Map<String, dynamic>> wrongList;
  final List<Question> questions;
  final Map<int, String> answers;

  /// v1.0.2 七项改进：复盘答题卡状态（已答 + 判定结果）
  final List<PracticeAnswerState> answerStates;

  /// 若本场开启了选项乱序，保存各题的展示↔原始置换映射。
  final Map<int, OptionShuffleMap> optionShuffles;

  const PracticeResultScreen(
      {super.key,
      required this.correct,
      required this.wrong,
      required this.blank,
      required this.total,
      required this.accuracy,
      required this.elapsedSeconds,
      required this.timing,
      required this.durationMinutes,
      required this.wrongList,
      required this.questions,
      required this.answers,
      this.answerStates = const [],
      this.optionShuffles = const {}});

  @override
  State<PracticeResultScreen> createState() => _PracticeResultScreenState();
}

class _PracticeResultScreenState extends State<PracticeResultScreen> {
  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _tileKeys = {};

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  String _fmt(int s) {
    final m = s ~/ 60;
    return '$m分${s % 60}秒';
  }

  /// v1.0.2 七项改进：答题卡点格子滚动定位到对应错题卡
  void _jumpTo(int index) {
    final key = _tileKeys[index];
    if (key?.currentContext != null) {
      Scrollable.ensureVisible(
        key!.currentContext!,
        // 滚动落位归动效令牌（原 350ms 散落字面量）
        duration: MaoMotion.effective(context, MaoMotion.slow),
        curve: MaoMotion.standard,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      appBar: AppBar(
          title: const Text('练习结果'),
          leading: IconButton(
              icon: const Icon(Icons.home),
              onPressed: () => Navigator.popUntil(context, (r) => r.isFirst))),
      // 平板适配：内容限宽居中（手机无影响）
      body: ResponsivePage(
        child: ListView(
            controller: _scrollController,
            padding: const EdgeInsets.all(20),
            children: [
              MJSurface(
                accentEdge: true,
                padding: const EdgeInsets.all(MaoSpace.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MaoNumber(widget.accuracy,
                        size: 44,
                        weight: FontWeight.w700,
                        suffix: '%',
                        color: ac.accent),
                    const SizedBox(height: MaoSpace.xs),
                    Text(
                        '正确${widget.correct} · 错误${widget.wrong} · 未答${widget.blank}',
                        style: MaoType.h3Style.copyWith(
                            fontWeight: FontWeight.w600,
                            color: ac.textPrimary)),
                    const SizedBox(height: MaoSpace.xxs),
                    Text(
                        widget.timing == PracticeTiming.timed
                            ? '限时${widget.durationMinutes}分钟 · 实际${_fmt(widget.elapsedSeconds)}'
                            : '不限时 · 用时${_fmt(widget.elapsedSeconds)}',
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary)),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              // v1.0.2 七项改进：复盘答题卡（答对绿/答错红/未答灰，点格子定位错题）
              if (widget.answerStates.isNotEmpty) ...[
                Card(
                  child: AnswerSheetWidget(
                    answers: widget.answerStates,
                    currentIndex: -1,
                    showResult: true,
                    onJumpTo: _jumpTo,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (widget.wrongList.isNotEmpty) ...[
                Text('错题回顾 (${widget.wrongList.length}题)',
                    style: const TextStyle(
                        fontSize: MaoType.h2, fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                ...widget.wrongList.map((w) {
                  final q = w['q'] as Question, ua = w['ua'] as String;
                  final idx = (w['idx'] as int?) ?? -1;
                  final shuffle = idx >= 0 ? widget.optionShuffles[idx] : null;
                  final isChoice = q.questionType == 'single_choice' ||
                      q.questionType == 'multi_choice';
                  final isMulti = q.questionType == 'multi_choice';
                  final displayUa = (shuffle != null && isChoice)
                      ? shuffle.originalAnswerToDisplay(ua, isMulti: isMulti)
                      : ua;
                  final displayCa = (shuffle != null && isChoice)
                      ? shuffle.originalAnswerToDisplay(q.correctAnswer,
                          isMulti: isMulti)
                      : q.correctAnswer;
                  return Card(
                      key: idx >= 0 ? (_tileKeys[idx] ??= GlobalKey()) : null,
                      child: ExpansionTile(
                        leading: CircleAvatar(
                            backgroundColor: ac.danger.withOpacity(0.15),
                            radius: 16,
                            child:
                                Icon(Icons.close, color: ac.danger, size: 16)),
                        title: MathTextRenderer.buildText(
                          q.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: MaoType.body,
                            color: ac.textPrimary,
                          ),
                        ),
                        subtitle: MathTextRenderer.buildText(
                          '你的答案: $displayUa  →  正确答案: $displayCa',
                          style: TextStyle(
                            fontSize: MaoType.caption,
                            color: ac.textSecondary,
                          ),
                        ),
                        children: [
                          Padding(
                              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Divider(),
                                    const Text('题目解析',
                                        style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: MaoType.body)),
                                    if (shuffle != null &&
                                        shuffle.isShuffled) ...[
                                      const SizedBox(height: 6),
                                      ShuffleMappingNote(
                                        hint: shuffle.mappingHint(),
                                      ),
                                    ],
                                    const SizedBox(height: 4),
                                    (q.analysis?.trim().isNotEmpty ?? false)
                                        ? AiResponseWidget(
                                            text: q.analysis!.trim(),
                                            fontSize: MaoType.body,
                                            color: ac.textSecondary,
                                          )
                                        : Text('暂无解析',
                                            style: TextStyle(
                                                fontSize: MaoType.body,
                                                color: ac.textSecondary,
                                                height: 1.5))
                                  ]))
                        ],
                      ));
                })
              ],
              if (widget.wrong == 0 &&
                  widget.correct > 0 &&
                  widget.blank == 0) ...[
                // 全对彩蛋：只有「全部作答且全对」才出现。
                // 修复：此前判定是 wrongList.isEmpty——交白卷（正确0·未答N）错题
                // 列表同样为空，于是也被判成「全部正确！」。以 UI 列表判定还会被
                // 调用方传参不一致带偏，这里改用计数（wrong/blank/correct）作准。
                const SizedBox(height: 40),
                TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 0, end: 1),
                  duration: MaoMotion.effective(context, MaoMotion.slow),
                  curve: MaoMotion.emphasized,
                  builder: (context, t, child) => Opacity(
                    opacity: t.clamp(0.0, 1.0),
                    // 0.92 起缩放（原 0.86）：0.9–0.97 才是"落定"的体感区间，
                    // 0.86 会读成"弹出来"，与这套精密语言不符
                    child:
                        Transform.scale(scale: 0.92 + 0.08 * t, child: child),
                  ),
                  child: Column(children: [
                    Icon(Icons.celebration, size: 64, color: ac.accent),
                    const SizedBox(height: 12),
                    const Text('全部正确！',
                        style: TextStyle(
                            fontSize: MaoType.h1, fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center),
                  ]),
                ),
              ] else if (widget.correct == 0 && widget.wrong == 0) ...[
                // 交白卷彩蛋（原版遗留）：一张图 + 一句「您是完全不写是吗？」
                //
                // 资源一直在 assets/blank_submit.jpg（原版解出，520×502），文案在
                // reference/strings_reference.txt 里，但重写版从来没引用过它——
                // 用户反馈「交白卷的彩蛋去哪了」，这里把它接回来。
                const SizedBox(height: 28),
                TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 0, end: 1),
                  duration: MaoMotion.effective(context, MaoMotion.slow),
                  curve: MaoMotion.emphasized,
                  builder: (context, t, child) => Opacity(
                    opacity: t.clamp(0.0, 1.0),
                    child: Transform.scale(scale: 0.9 + 0.1 * t, child: child),
                  ),
                  child: Column(children: [
                    ClipRRect(
                      borderRadius: MaoRadius.controlBorder,
                      child: Image.asset(
                        'assets/blank_submit.jpg',
                        width: 220,
                        fit: BoxFit.contain,
                        // 图缺失时不要让整页炸掉：彩蛋降级为纯文案
                        errorBuilder: (context, error, stack) =>
                            const SizedBox.shrink(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Text('您是完全不写是吗？',
                        style: TextStyle(
                            fontSize: MaoType.h1, fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center),
                  ]),
                ),
                const SizedBox(height: 8),
                Text('下次试着先做几道，成绩会更有参考价值',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary),
                    textAlign: TextAlign.center),
              ],
            ]),
      ),
    );
  }
}

class _CustomMinutesDialog extends StatefulWidget {
  const _CustomMinutesDialog();

  @override
  State<_CustomMinutesDialog> createState() => _CustomMinutesDialogState();
}

class _CustomMinutesDialogState extends State<_CustomMinutesDialog> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('自定义时长'),
      content: TextField(
        controller: _ctrl,
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(
          hintText: '输入分钟数（1~1440）',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final min = int.tryParse(_ctrl.text.trim());
            if (min != null && min > 0) {
              Navigator.pop(context, min.clamp(1, 1440));
            }
          },
          child: const Text('开始'),
        ),
      ],
    );
  }
}
