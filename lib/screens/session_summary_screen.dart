import 'dart:io';

import '../utils/design_tokens.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/quiz_session.dart';
import '../services/app_state.dart';
import '../services/database_service.dart';
import '../services/theme_service.dart';
import '../utils/math_text_renderer.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/ai_response_widget.dart';
import '../widgets/quiz/question_note_drawer.dart';
import '../utils/responsive.dart';
import 'quiz_screen.dart';

class SessionSummaryScreen extends StatefulWidget {
  final QuizSession session;
  final int skippedCount;

  const SessionSummaryScreen({
    super.key,
    required this.session,
    this.skippedCount = 0,
  });

  @override
  State<SessionSummaryScreen> createState() => _SessionSummaryScreenState();
}

class _SessionSummaryScreenState extends State<SessionSummaryScreen>
    with SingleTickerProviderStateMixin {
  late QuizSession _session = widget.session;
  String? _summaryText;
  bool _loading = true;
  bool _restarting = false;
  late final AnimationController _entranceCtrl;
  bool _entranceStarted = false;

  @override
  void initState() {
    super.initState();
    _entranceCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 440),
    );
    final appState = context.read<AppState>();
    final hasPendingDeferred = appState.pendingDeferredMultimodalCount > 0;
    if (!appState.settings.isConfigured && !hasPendingDeferred) {
      // 未配置 AI Key 时首帧直接落定，不启 3 条 120Hz 骨架扫光动画也不发请求
      _summaryText = '请先在设置中配置 API Key 后再生成小结。';
      _loading = false;
    } else {
      // 等页面转场动画首帧稳定后再发起网络请求，避免进场帧与网络解析抢占主线程
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _bootstrapSummaryFlow();
      });
    }
  }

  Future<void> _bootstrapSummaryFlow() async {
    final appState = context.read<AppState>();
    try {
      if (appState.pendingDeferredMultimodalCount > 0) {
        final updated = await appState.processDeferredMultimodalGrades(
          _session,
          onProgress: (s) {
            if (mounted) setState(() => _session = s);
          },
        );
        if (!mounted) return;
        setState(() => _session = updated);
      }
      if (!appState.settings.isConfigured) {
        if (mounted) {
          setState(() {
            _summaryText = '请先在设置中配置 API Key 后再生成小结。';
            _loading = false;
          });
        }
        return;
      }
      await _generateSummary();
    } catch (e) {
      if (mounted) {
        setState(() {
          _summaryText = '结算处理遇到异常：$e';
          _loading = false;
        });
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_entranceStarted) {
      _entranceStarted = true;
      if (MaoMotion.reduced(context)) {
        _entranceCtrl.value = 1.0;
      } else {
        MaoHaptics.medium();
        _entranceCtrl.forward();
      }
    }
  }

  @override
  void dispose() {
    _entranceCtrl.dispose();
    super.dispose();
  }

  Future<void> _generateSummary() async {
    final appState = context.read<AppState>();
    final summary = await appState.generateSessionSummary(_session);
    if (mounted) {
      setState(() {
        _summaryText = summary;
        _loading = false;
      });
    }
  }

  Future<void> _openNoteForMultimodal(MultimodalAnswerContext ctx) async {
    final q = ctx.question;
    final qid = q.id;
    if (qid == null) return;
    final appState = context.read<AppState>();
    final existing = await DatabaseService.instance.getQuestionNote(qid);
    final existingMeta = await DatabaseService.instance.getQuestionNoteMeta(qid);
    final bank = appState.banks.where((b) => b.id == q.bankId).firstOrNull;
    if (!mounted) return;
    await showQuestionNoteDrawer(
      context: context,
      question: q,
      initialNote: existing,
      initialStars: existingMeta.stars,
      bankName: bank?.name,
      bankSubject: bank?.subject,
      revealAnswerByDefault: true,
      defaultAnswerImagePath: ctx.imagePath,
      defaultUserAnswer: ctx.displayAnswer,
      defaultGradeSummary: ctx.header?.body ?? ctx.gradeFeedback,
      defaultIsCorrect: ctx.committedIsCorrect ?? ctx.header?.passed,
      onSave: (note, stars) async {
        await appState.saveQuestionNoteWithMeta(qid, note, stars: stars);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final accuracy = session.accuracy;
    final minutes = session.durationSeconds ~/ 60;
    final seconds = session.durationSeconds % 60;
    final ac = AppThemeColors.of(context);

    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        title: const Text('刷题小结'),
        automaticallyImplyLeading: false,
      ),
      // 与 QuizScreen 同宽对齐（920dp）；顶部对齐避免整页垂直居中产生大块空白
      body: ResponsivePage(
        maxWidth: isWideLayout(context) ? 920 : 0,
        alignTop: true,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              // 第 1–2 拍：成绩卡（RepaintBoundary 隔离重绘 + 圆角裁切左侧强调红条）
              RepaintBoundary(
                child: MJSurface(
                  padding: EdgeInsets.zero,
                  child: ClipRRect(
                    borderRadius: ac.isTelemetry
                        ? BorderRadius.circular(20)
                        : BorderRadius.zero,
                    child: Stack(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(MaoSpace.lg + 4,
                              MaoSpace.lg, MaoSpace.lg, MaoSpace.lg),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('本次刷题完成',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.textSecondary)),
                              const SizedBox(height: MaoSpace.xs),
                              // 成绩读数滚动落位（等宽数字，滚动期间宽度不跳）
                              MaoAnimatedNumber(
                                accuracy,
                                size: 44,
                                weight: FontWeight.w700,
                                suffix: '%',
                                decimals: 1,
                                color: ac.accent,
                              ),
                              const SizedBox(height: MaoSpace.xxs),
                              Text('正确率',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.textSecondary)),
                              const SizedBox(height: MaoSpace.md),
                              MJProgress(
                                value: (accuracy / 100).clamp(0.0, 1.0),
                                height: 2,
                                duration: MaoMotion.readout,
                              ),
                            ],
                          ),
                        ),
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: 4,
                          child: MaoInkLine(
                            axis: Axis.vertical,
                            thickness: 4,
                            color: ac.accent,
                            alignment: Alignment.topCenter,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              const SizedBox(height: 16),

              // 第 3 拍：4 个统计小格共享单一进场动画控制器，GPU 合成层过渡零 rebuild
              RepaintBoundary(
                child: Row(
                  children: [
                    Expanded(
                      child: _BeatReveal(
                        controller: _entranceCtrl,
                        index: 0,
                        child: _StatChip(
                          label: '总题量',
                          value: '${session.totalQuestions}',
                          color: ac.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: MaoSpace.xs),
                    Expanded(
                      child: _BeatReveal(
                        controller: _entranceCtrl,
                        index: 1,
                        child: _StatChip(
                          label: '正确',
                          value: '${session.correctCount}',
                          color: ac.success,
                        ),
                      ),
                    ),
                    const SizedBox(width: MaoSpace.xs),
                    Expanded(
                      child: _BeatReveal(
                        controller: _entranceCtrl,
                        index: 2,
                        child: _StatChip(
                          label: '错误',
                          value: '${session.wrongCount}',
                          color: ac.danger,
                        ),
                      ),
                    ),
                    const SizedBox(width: MaoSpace.xs),
                    Expanded(
                      child: _BeatReveal(
                        controller: _entranceCtrl,
                        index: 3,
                        child: _StatChip(
                          label: '用时',
                          value:
                              '$minutes\'${seconds.toString().padLeft(2, '0')}"',
                          color: ac.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 16),

              if (widget.skippedCount > 0) ...[
                MJSurface(
                  tone: MJTone.alt,
                  padding: const EdgeInsets.symmetric(
                    horizontal: MaoSpace.sm + 2,
                    vertical: MaoSpace.xs + 2,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.skip_next_outlined,
                          size: 16, color: ac.textSecondary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '已跳过 ${widget.skippedCount} 题（未计入 FSRS 复习曲线、错题本与正确率）',
                          style: MaoType.captionStyle
                              .copyWith(color: ac.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],

              // 多模态统一判分结果（含缩略图、识别文本、手动改判与记入笔记）
              _MultimodalGradesSummarySection(
                session: _session,
                onSessionUpdated: (s) {
                  if (mounted) setState(() => _session = s);
                },
                onOpenNote: _openNoteForMultimodal,
              ),

              // 主观题后台 AI 精批汇总：内部局部 Selector 订阅，避免牵连整页结算卡重绘
              const _SubjectiveGradesReviewSection(),

              // 第 4 拍：AI 小结（扫光骨架 → 单帧换血落定）
              _BeatReveal(
                controller: _entranceCtrl,
                index: 4,
                child: MJSurface(
                  padding: const EdgeInsets.all(MaoSpace.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.auto_awesome,
                              color: ac.textSecondary, size: 16),
                          const SizedBox(width: MaoSpace.xs),
                          Text('AI 小结',
                              style: MaoType.h3Style.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: ac.textPrimary)),
                        ],
                      ),
                      const SizedBox(height: 12),
                      MJSwitchFade(
                        switchKey: _loading,
                        animateSize: true,
                        duration: MaoMotion.contentSwap,
                        child: _loading
                            ? const RepaintBoundary(
                                key: ValueKey('summary-loading'),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    MJSkeleton(width: double.infinity),
                                    SizedBox(height: MaoSpace.xs),
                                    MJSkeleton(width: double.infinity),
                                    SizedBox(height: MaoSpace.xs),
                                    MJSkeleton(width: 160),
                                  ],
                                ),
                              )
                            : AiResponseWidget(
                                key: const ValueKey('summary-text'),
                                text: _summaryText ?? '生成小结失败',
                                fontSize: MaoType.body,
                                color: ac.textPrimary,
                              ),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 24),

              // 操作按钮：宽屏并排，窄屏上下堆叠
              LayoutBuilder(
                builder: (context, c) {
                  final homeBtn = MJButton(
                    label: '返回首页',
                    expand: true,
                    onPressed: () {
                      Navigator.of(context).popUntil((route) => route.isFirst);
                    },
                  );
                  final againBtn = MJButton(
                    label: '再来一轮',
                    kind: MJButtonKind.secondary,
                    expand: true,
                    onPressed: () async {
                      if (_restarting) return;
                      _restarting = true;
                      try {
                        final appState = context.read<AppState>();
                        final nav = Navigator.of(context);
                        final sessionBankIds = _session.bankIds
                            .split(',')
                            .map((s) => int.tryParse(s.trim()))
                            .whereType<int>()
                            .toList();
                        final started = await appState.startQuiz(
                          bankIds:
                              sessionBankIds.isNotEmpty ? sessionBankIds : null,
                        );
                        if (!started ||
                            appState.currentSession == null ||
                            appState.quizQuestions.isEmpty) {
                          return;
                        }
                        if (!mounted) return;
                        nav.pushReplacement(
                          MaterialPageRoute(builder: (_) => const QuizScreen()),
                        );
                      } finally {
                        _restarting = false;
                      }
                    },
                  );
                  if (c.maxWidth >= 560) {
                    return Row(
                      children: [
                        Expanded(child: againBtn),
                        const SizedBox(width: MaoSpace.sm),
                        Expanded(child: homeBtn),
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      homeBtn,
                      const SizedBox(height: MaoSpace.xs),
                      againBtn,
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 结算页递进落位：复用单一控制器 + GPU 合成层 FadeTransition/SlideTransition，
/// 避免 5 路独立 TweenAnimationBuilder 在 120Hz 屏幕上逐帧重建子树。
class _BeatReveal extends StatelessWidget {
  const _BeatReveal({
    required this.controller,
    required this.index,
    required this.child,
  });

  final Animation<double> controller;
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final start = (index * 0.08).clamp(0.0, 0.45);
    final curve = CurveTween(curve: Interval(start, 1.0, curve: MaoMotion.inkCurve));
    final opacity = controller.drive(curve);
    final pos = controller.drive(
      Tween<Offset>(begin: const Offset(0, 0.08), end: Offset.zero).chain(curve),
    );
    return FadeTransition(
      opacity: opacity,
      child: SlideTransition(
        position: pos,
        child: child,
      ),
    );
  }
}

/// 统计小格：精密面板 + 等宽数字（图标已由标签语义取代，减少视觉噪音）。
class _StatChip extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _StatChip({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      padding: const EdgeInsets.symmetric(
          horizontal: MaoSpace.xs, vertical: MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
          const SizedBox(height: MaoSpace.xxs + 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(value,
                maxLines: 1,
                style: MaoType.number(MaoType.h3, weight: FontWeight.w700)
                    .copyWith(color: color)),
          ),
        ],
      ),
    );
  }
}

/// 本轮主观题 AI 精批结果汇总：局部监听精批状态变化，不触发结算页其余卡片重绘。
class _SubjectiveGradesReviewSection extends StatelessWidget {
  const _SubjectiveGradesReviewSection();

  @override
  Widget build(BuildContext context) {
    return Selector<AppState, (int, int)>(
      selector: (_, s) {
        var total = 0;
        var sig = 0;
        for (final q in s.quizQuestions) {
          final g = s.subjectiveGradeFor(q.id);
          if (g != null) {
            total++;
            sig = Object.hash(sig, g.loading, g.rawText.length, g.error);
          }
        }
        return (total, sig);
      },
      builder: (context, _, __) =>
          _buildContent(context, context.read<AppState>()),
    );
  }

  Widget _buildContent(BuildContext context, AppState appState) {
    final graded = <({int index, String title, SubjectiveAiGradeState state})>[];
    for (var i = 0; i < appState.quizQuestions.length; i++) {
      final q = appState.quizQuestions[i];
      // 跳过已在多模态卡片区渲染的题目，但保留复杂 calc 的后台 AI 精批结果
      if (appState.multimodalContextFor(q.id) != null) continue;
      final g = appState.subjectiveGradeFor(q.id);
      if (g != null) {
        graded.add((index: i + 1, title: q.title, state: g));
      }
    }
    if (graded.isEmpty) return const SizedBox.shrink();

    final ac = AppThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: MJSurface(
        padding: const EdgeInsets.all(MaoSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.fact_check_outlined, size: 16, color: ac.info),
                const SizedBox(width: MaoSpace.xs),
                Text('主观题 AI 精批汇总',
                    style: MaoType.h3Style.copyWith(
                        fontWeight: FontWeight.w600, color: ac.textPrimary)),
                const Spacer(),
                Text('${graded.length} 题',
                    style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
              ],
            ),
            const SizedBox(height: MaoSpace.sm),
            for (var i = 0; i < graded.length; i++) ...[
              if (i > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: MaoSpace.sm),
                  child: Container(height: MaoLine.width, color: ac.border),
                ),
              _buildItem(context, ac, graded[i]),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildItem(
    BuildContext context,
    AppThemeColors ac,
    ({int index, String title, SubjectiveAiGradeState state}) item,
  ) {
    final g = item.state;
    final header = g.header;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: MathTextRenderer.buildText(
                '第 ${item.index} 题 · ${item.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MaoType.captionStyle.copyWith(
                  color: ac.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: MaoSpace.xs),
            if (header != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                color: header.passed ? ac.success : ac.danger,
                child: Text(
                  '${header.score.round()}/${header.maxScore.round()}',
                  style: MaoType.number(MaoType.micro, weight: FontWeight.w600)
                      .copyWith(color: ac.onAccent),
                ),
              )
            else if (g.loading)
              const MaoLinearIndeterminate(width: 32, height: 2),
          ],
        ),
        const SizedBox(height: MaoSpace.xxs + 2),
        if (g.error != null)
          Text(g.error!, style: MaoType.captionStyle.copyWith(color: ac.danger))
        else if (header != null && header.body.isNotEmpty)
          AiResponseWidget(text: header.body, fontSize: MaoType.body)
        else if (g.rawText.isNotEmpty)
          AiResponseWidget(text: g.rawText, fontSize: MaoType.body)
        else
          Text('后台批改中…',
              style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
      ],
    );
  }
}

/// 结算页多模态作答批量判分与手动改判区块
class _MultimodalGradesSummarySection extends StatelessWidget {
  const _MultimodalGradesSummarySection({
    required this.session,
    required this.onSessionUpdated,
    required this.onOpenNote,
  });

  final QuizSession session;
  final ValueChanged<QuizSession> onSessionUpdated;
  final ValueChanged<MultimodalAnswerContext> onOpenNote;

  @override
  Widget build(BuildContext context) {
    final (items, active, done, total) = context.select<
        AppState,
        (List<MultimodalAnswerContext>, bool, int, int)>(
      (s) => (
        s.multimodalSessionContexts,
        s.deferredGradingActive,
        s.deferredGradingDone,
        s.deferredGradingTotal,
      ),
    );
    if (items.isEmpty) return const SizedBox.shrink();
    final appState = context.read<AppState>();

    final ac = AppThemeColors.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: MJSurface(
        padding: const EdgeInsets.all(MaoSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.document_scanner_outlined, size: 16, color: ac.info),
                const SizedBox(width: MaoSpace.xs),
                Expanded(
                  child: Text(
                    active
                        ? '多模态统一判分中（$done/$total）'
                        : '多模态作答与判分结果',
                    style: MaoType.h3Style.copyWith(
                      fontWeight: FontWeight.w600,
                      color: ac.textPrimary,
                    ),
                  ),
                ),
                Text(
                  '${items.length} 题',
                  style: MaoType.microStyle.copyWith(color: ac.textSecondary),
                ),
              ],
            ),
            if (active && total > 0) ...[
              const SizedBox(height: MaoSpace.xs),
              MJProgress(value: done / total, height: 2),
            ],
            const SizedBox(height: MaoSpace.sm),
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: MaoSpace.sm),
                  child: Container(height: MaoLine.width, color: ac.border),
                ),
              _buildCard(context, appState, ac, items[i]),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCard(
    BuildContext context,
    AppState appState,
    AppThemeColors ac,
    MultimodalAnswerContext item,
  ) {
    final file = File(item.imagePath);
    final header = item.header;
    final rating = item.committedRating;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: MathTextRenderer.buildText(
                item.question.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MaoType.captionStyle.copyWith(
                  color: ac.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: MaoSpace.xs),
            if (header != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                color: header.passed ? ac.success : ac.danger,
                child: Text(
                  '${header.score.round()}/${header.maxScore.round()}',
                  style: MaoType.number(MaoType.micro, weight: FontWeight.w600)
                      .copyWith(color: ac.onAccent),
                ),
              )
            else if (item.loading)
              const MaoLinearIndeterminate(width: 36, height: 2),
          ],
        ),
        if (file.existsSync()) ...[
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
                constraints: const BoxConstraints(maxHeight: 130),
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  cacheWidth: (MediaQuery.sizeOf(context).width *
                          MediaQuery.devicePixelRatioOf(context))
                      .round()
                      .clamp(480, 1280),
                ),
              ),
            ),
          ),
        ],
        if (item.loading && item.stage.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(item.stage,
              style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
        ] else if (item.error != null) ...[
          const SizedBox(height: 6),
          Text(item.error!,
              style: MaoType.captionStyle.copyWith(color: ac.danger)),
        ] else ...[
          if (item.transcription.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            MathTextRenderer.buildText(
              '作答识别：${item.transcription.trim()}',
              style: MaoType.captionStyle
                  .copyWith(color: ac.textSecondary, height: 1.45),
            ),
          ],
          if (header != null && header.body.isNotEmpty) ...[
            const SizedBox(height: 4),
            AiResponseWidget(text: header.body, fontSize: MaoType.body),
          ] else if (item.gradeFeedback.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            AiResponseWidget(text: item.gradeFeedback, fontSize: MaoType.body),
          ],
        ],
        if (!item.loading) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final (r, label, ok) in const [
                (1, '忘了', false),
                (2, '模糊', false),
                (3, '记得', true),
                (4, '秒答', true),
              ])
                MJChip(
                  dense: true,
                  label: rating == r ? '✓ $label' : label,
                  selected: rating == r,
                  onTap: appState.isOverridingMultimodal(item.questionId)
                      ? null
                      : () async {
                          final updated =
                              await appState.overrideDeferredMultimodalRating(
                            session,
                            item.question,
                            r,
                            ok,
                          );
                          onSessionUpdated(updated);
                        },
                ),
              TextButton.icon(
                icon: const Icon(Icons.note_add_outlined, size: 15),
                label: const Text('记入笔记'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: ac.accent,
                ),
                onPressed: () => onOpenNote(item),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
