import 'dart:async';
import 'dart:math' as math;
import '../utils/answer_normalizer.dart';
import '../utils/design_tokens.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:provider/provider.dart';
import '../models/app_settings.dart';
import '../models/ink_annotation.dart';
import '../models/question.dart';
import '../services/app_state.dart';
import '../services/annotation_service.dart';
import '../services/camera_capture_service.dart';
import '../services/database_service.dart';
import '../services/quiz_service.dart';
import '../services/theme_service.dart';
import '../utils/draft_image_exporter.dart';
import '../utils/format_utils.dart';
import '../utils/math_text_renderer.dart';
import '../utils/option_shuffler.dart';
import '../utils/text_direction_helper.dart';
import '../widgets/kit/mj_kit.dart';
import '../utils/subjective_grader.dart';
import '../widgets/quiz/quiz_question_card.dart';
import '../widgets/quiz/shuffle_mapping_note.dart';
import '../widgets/quiz/cloze_card_panel.dart';
import '../widgets/quiz/compound_material_panel.dart';
import '../widgets/quiz/image_occlusion_panel.dart';
import '../widgets/quiz/math_formula_keyboard.dart';
import '../widgets/quiz/question_note_drawer.dart';
import '../widgets/quiz/subjective_grading_panel.dart';
import '../utils/responsive.dart';
import '../widgets/ai_response_widget.dart';
import '../widgets/kit/mj_rich_question_text.dart';
import '../widgets/annotation_canvas.dart';
import '../widgets/annotation_controller.dart';
import '../widgets/annotation_toolbar.dart';
import '../services/debug_log_service.dart';
import 'ai_chat_screen.dart';
import 'session_summary_screen.dart';
import 'settings_screen.dart';
import '../widgets/answer_sheet_widget.dart';
import '../widgets/question_edit_dialog.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import 'practice_screen.dart';

enum QuizMode { normal, memorize, practice }

/// 答题页底部栏是否显示。
///
/// 底栏承载各模式的收尾动作：练习模式是「提交练习 (已答 X/N)」、背题模式是
/// 「回到首页」、刷题模式是「完成刷题，查看小结」。
/// 练习模式必须**无条件**显示：提交入口若依赖"当前题是否已作答"，一题不答就
/// 没有按钮，交白卷这条路径（以及白卷彩蛋）根本走不到——真机反馈正是这个问题。
bool shouldShowBottomBar({
  required QuizMode mode,
  required bool isAnswered,
  bool isDeferred = false,
  bool isSkipped = false,
}) =>
    mode == QuizMode.practice ||
    mode == QuizMode.memorize ||
    isAnswered ||
    isDeferred ||
    isSkipped;

/// 统一答题页（v1.0.2 重构：三模式共用一套结构）
/// - normal：答完即判 + 自动跳题 + 解析/收藏/重新作答；末题左滑结束会话进小结
///   （与「完成刷题」按钮同路径同结局）
/// - memorize：背题模式，只看答案不落库；末题左滑直接回首页（不接入小结）
/// - practice：练习模式，自由跳题 + 答题卡 + 计时（限时自动交卷）+ 批量提交
class QuizScreen extends StatefulWidget {
  final QuizMode quizMode;
  final PracticeTiming? practiceTiming; // 练习：限时/不限时
  final int practiceDurationMinutes; // 练习限时分钟数

  const QuizScreen({
    super.key,
    this.quizMode = QuizMode.normal,
    this.practiceTiming,
    this.practiceDurationMinutes = 0,
  });

  @override
  State<QuizScreen> createState() => _QuizScreenState();
}

class _QuizScreenState extends State<QuizScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _dragOffsetCtrl =
      AnimationController.unbounded(vsync: this);
  final FocusNode _quizShortcutFocus = FocusNode();

  void _snapBackDrag({double velocity = 0.0}) {
    if (MaoMotion.reduced(context)) {
      _dragOffsetCtrl.stop();
      _dragOffsetCtrl.value = 0;
      return;
    }
    if (_dragOffsetCtrl.value.abs() < 0.2) {
      _dragOffsetCtrl.stop();
      _dragOffsetCtrl.value = 0;
      return;
    }
    final sim = SpringSimulation(
      MaoSpring.snappy,
      _dragOffsetCtrl.value,
      0.0,
      velocity,
    );
    _dragOffsetCtrl.animateWith(sim);
  }
  final List<TextEditingController> _fillBlankControllers = [];
  // v1.0.2 完善：填空逐空回车跳转下一空
  final List<FocusNode> _fillBlankFocusNodes = [];
  final TextEditingController _textAnswerController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  // v1.0.3 手写批注同期优化：AudioPlayer 懒加载（首次播声音才创建，
  // 避免静音/测试环境白建 EventChannel）
  AudioPlayer? _audioPlayerInstance;
  AudioPlayer get _audioPlayer => _audioPlayerInstance ??= AudioPlayer();
  bool _showManualAnalysis = false;
  bool _showLocalAnalysis = false;
  bool _inErrorBook = false;
  int? _lastQuestionId;
  int _questionSlideDir = 1; // 1 = 下一题（右入），-1 = 上一题（左入）
  int _streakCount = 0; // 本轮连续答对计数（≥3 显示瑞士小角标）
  bool _clozeOrOcclusionCanRate = false;
  bool _showAnalysis = false;
  // P1 主观题三层评分：已进入本地采分点核对态时的作答文本与 0ms 预评结果
  String? _subjectiveDraftAnswer;
  SubjectiveEvalResult? _subjectiveEval;
  // 按题暂存本轮已勾选的采分点（返回上一题时恢复口述/自评勾选状态）
  final Map<int, List<bool>> _subjectiveCheckedByQuestion = {};
  // P2 窄屏复合材料题顶栏折叠态（同组切小题时保持折叠习惯，换新材料组自动复位展开）
  bool _materialCollapsed = false;
  String? _lastMaterialGroupKey;
  final Set<String> _selectedOptions = {};
  bool _isMemorizeMode = false;
  // 练习模式状态（v1.0.2 统一重构：练习能力内聚于本页）
  final List<PracticeAnswerState> _practiceAnswers = [];
  final Map<int, String> _practiceAnswersMap = {};
  // v1.0.2 设计审查修复：计时改 ValueNotifier + 墙钟
  // （每秒 setState 重建整页 → 只重建计时徽标；墙钟保证切后台倒计时依旧准确）
  final ValueNotifier<int> _elapsedSeconds = ValueNotifier(0);
  final ValueNotifier<int> _remainingSeconds = ValueNotifier(0);
  DateTime? _practiceStartAt; // 练习开始墙钟
  DateTime? _practiceDeadline; // 限时截止墙钟
  Timer? _practiceTimer;
  bool _practiceSubmitted = false;
  bool _modalOpen = false; // 挡路弹窗标记（答题卡/提交确认）
  // v1.0.2 修复：提交防重（双击不产生重复作答记录）
  bool _submitting = false;
  // v1.0.2 设计审查修复：结束会话防重（双击“完成刷题”不再抛未捕获 StateError）
  bool _ending = false;
  // v1.0.3 PC 鼠标慢速拖动：累计横向位移（速度为 0 时按位移切题，批注态不使用）
  double _hDragOuter = 0;
  // v1.0.3 手写批注：交互状态机 + 模式标记
  // _annoPersistent：false=答题时即时批注（内存态，切题即弃，REQ-002~005）
  //                 true=答题后持久批注（按题落库，REQ-006~012）
  final AnnotationController _anno = AnnotationController();
  bool _annotating = false;
  bool _annoPersistent = false;
  bool _annoDirty = false;
  int _annoLoadedVersion = 0;
  int? _annoLoadedQuestionId;

  void _onAnnoChanged() {
    if (_annoPersistent && _anno.editVersion != _annoLoadedVersion) {
      _annoDirty = true;
    }
  }
  // 每题独立文字笔记（按题持久化，侧滑抽屉 Markdown 录入 + 5 星重要度）
  String _currentQuestionNote = '';
  int _currentQuestionNoteStars = 0;
  // 计算题专属多页滑动数学公式键盘开关（默认开启，可一键切换系统键盘）
  bool _useMathKeyboard = true;

  @override
  void initState() {
    super.initState();
    _anno.addListener(_onAnnoChanged);
    if (widget.quizMode == QuizMode.memorize) {
      _isMemorizeMode = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.read<AppState>().skipFSRS = true;
      });
    }
    if (widget.quizMode == QuizMode.practice) {
      _startPracticeTimer();
    }
  }

  void _startPracticeTimer() {
    _practiceTimer?.cancel();
    _practiceStartAt = DateTime.now();
    _practiceDeadline = widget.practiceTiming == PracticeTiming.timed
        ? _practiceStartAt!
            .add(Duration(minutes: widget.practiceDurationMinutes))
        : null;
    _elapsedSeconds.value = 0;
    _remainingSeconds.value = widget.practiceTiming == PracticeTiming.timed
        ? widget.practiceDurationMinutes * 60
        : 0;
    _practiceTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _practiceSubmitted) return;
      _tickPracticeClock();
    });
  }

  void _tickPracticeClock() {
    // v1.0.2 设计审查修复：墙钟计时（App 切后台期间 Timer 暂停，
    // 恢复后按真实时间修正；限时归零照常自动交卷）
    final now = DateTime.now();
    final elapsed = now.difference(_practiceStartAt!).inSeconds;
    _elapsedSeconds.value = elapsed < 0 ? 0 : elapsed;
    if (_practiceDeadline != null) {
      final remaining = _practiceDeadline!.difference(now).inSeconds;
      _remainingSeconds.value = remaining < 0 ? 0 : remaining;
      if (remaining <= 0) {
        _practiceTimer?.cancel();
        // 限时归零自动交卷：先关闭挡路弹窗
        if (_modalOpen) {
          Navigator.of(context).pop();
          _modalOpen = false;
        }
        _submitPractice(context.read<AppState>());
      }
    }
  }

  String _fmtTime(int s) =>
      '${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';

  /// 限时练习剩余 10%（60~300s 下限）进入红色警告态
  bool _isPracticeTimeWarn(int remaining) {
    if (widget.practiceTiming != PracticeTiming.timed) return false;
    final total = widget.practiceDurationMinutes * 60;
    if (total <= 0) return false;
    final warnSec = (total * 0.1).ceil().clamp(60, 300);
    return remaining > 0 && remaining <= warnSec;
  }

  @override
  void dispose() {
    _practiceTimer?.cancel();
    _elapsedSeconds.dispose();
    _remainingSeconds.dispose();
    // v1.0.3 手写批注：退出页面时持久批注兑底保存（fire-and-forget；
    // 正常路径已在切题/完成处保存，此处只覆盖直接退出页面的场景）
    if (_annoPersistent && _annoDirty && _lastQuestionId != null) {
      AnnotationService.instance.save(_lastQuestionId!, _anno.strokes);
    }
    _anno.removeListener(_onAnnoChanged);
    _anno.dispose();
    _dragOffsetCtrl.dispose();
    _quizShortcutFocus.dispose();
    for (final c in _fillBlankControllers) {
      c.dispose();
    }
    _fillBlankControllers.clear();
    for (final f in _fillBlankFocusNodes) {
      f.dispose();
    }
    _fillBlankFocusNodes.clear();
    _textAnswerController.dispose();
    _scrollController.dispose();
    _audioPlayerInstance?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppState>(
      builder: (context, appState, _) {
        final ac = AppThemeColors.of(context);
        final question = appState.currentQuestion;
        if (question == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('刷题中')),
            body: const Center(child: Text('加载题目中...')),
          );
        }

        final lastRecord = appState.lastAnswerRecord;
        // v1.0.2 统一重构：练习模式“已答”按练习答案表判断（可随时修改，不判定）
        final isPractice = widget.quizMode == QuizMode.practice;
        final isAnswered = isPractice
            ? _practiceAnswersMap.containsKey(appState.currentQuestionIndex)
            : lastRecord != null;

        // v1.0.3 画布扩区：宽屏开关 + 持久批注显示条件（答案已展示才回显，REQ-006）
        final wide = isWideLayout(context);
        final showPersistCond = !_annoPersistent ||
            _isMemorizeMode ||
            widget.quizMode == QuizMode.memorize ||
            isAnswered;

        // v1.27 需求纠偏：非批注态左右拖动切题（整个答题区域，速度或位移任一达标）；
        // 批注模式由手势入口直接禁止，不再与画布联动。
        // 返回 bool 表示是否实际触发切题（用于决定瞬间归位还是弹簧回弹）。
        bool doSwipe(DragEndDetails details, double hDrag) {
          final v = details.primaryVelocity ?? 0.0;
          // v1.0.2 设计审查修复：提交期间禁止切题（防历史槽位写入错位）
          if (_submitting) return false;
          // v1.0.3 鼠标慢速拖动：速度或累计位移任一达标即切题（鼠标拖动常无速度）
          final byVelocity = v.abs() >= 300;
          final back = v < -300 || (!byVelocity && hDrag < -60);
          final prev = v > 300 || (!byVelocity && hDrag > 60);
          if (back) {
            final curQid = appState.currentQuestion?.id;
            final isDeferred = curQid != null &&
                (appState.multimodalContextFor(curQid)?.isDeferred ?? false);
            final isSkipped =
                appState.isQuestionSkipped(appState.currentQuestionIndex);
            // 练习/背题自由前进；刷题已作答、暂存多模态或已跳过均可前进
            if (isPractice ||
                _isMemorizeMode ||
                isAnswered ||
                isDeferred ||
                isSkipped) {
              _advanceQuestion(appState);
              return true;
            }
          } else if (prev && appState.hasPrevious) {
            _gotoPrevious(appState);
            return true;
          }
          return false;
        }

        if (isPractice &&
            _practiceAnswers.length != appState.quizQuestions.length) {
          _practiceAnswers.clear();
          for (int i = 0; i < appState.quizQuestions.length; i++) {
            _practiceAnswers.add(PracticeAnswerState());
          }
        }
        if (appState.currentQuestion?.id != _lastQuestionId) {
          if (_dragOffsetCtrl.isAnimating || _dragOffsetCtrl.value != 0.0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _dragOffsetCtrl.stop();
              _dragOffsetCtrl.value = 0;
            });
          }
          // v1.0.3 手写批注：切题前保存当前题持久批注（fire-and-forget，
          // save 幂等），随后退出批注态并清空
          // （REQ-003/004：即时批注不落库不跨题）
          if (_annoPersistent && _annoDirty && _lastQuestionId != null) {
            AnnotationService.instance.save(_lastQuestionId!, _anno.strokes);
          }
          _annotating = false;
          _annoPersistent = false;
          _annoDirty = false;
          _annoLoadedQuestionId = null;
          _inErrorBook = false;
          final nextQid = appState.currentQuestion?.id;
          // v1.0.2: 切题清空作答残留（多选状态/填空草稿/简答草稿/追问状态）
          // 把通知监听器的 clear 操作移出 build() 到帧回调，避免触发 setState-during-build
          _showAnalysis = false;
          _showManualAnalysis = false;
          _showLocalAnalysis = false;
          _selectedOptions.clear();
          _subjectiveDraftAnswer = null;
          _subjectiveEval = null;
          _clozeOrOcclusionCanRate = false;
          final nextGroup = appState.currentQuestion?.groupKey;
          if (nextGroup != _lastMaterialGroupKey) {
            _materialCollapsed = false;
            _lastMaterialGroupKey = nextGroup;
          }
          _lastQuestionId = nextQid;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _lastQuestionId != nextQid) return;
            if (!_annoPersistent && !_annotating) {
              _anno.clearAll();
            }
            for (final c in _fillBlankControllers) {
              c.clear();
            }
            _textAnswerController.clear();
          });
          _currentQuestionNote = '';
          _currentQuestionNoteStars = 0;
          // 切题时批量并行查询错题本/笔记/星级/批注，合并为单次 setState 避免连刷 6 次整页重建
          final qid = appState.currentQuestion?.id;
          if (qid != null) {
            unawaited(_loadQuestionMeta(appState, qid));
          }
        }

        final page = PopScope(
          // v1.0.2 修复：系统返回键不再产生未结束的幽灵会话
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _handleExit(appState);
          },
          child: Scaffold(
            backgroundColor: ac.background,
            appBar: AppBar(
              // P3-②：题号两位（第 10/10 题）时不再被省略号截断，
              // 空间不足时整体缩小而不是丢字
              titleTextStyle: MaoType.h3Style.copyWith(
                color: ac.textPrimary,
                fontWeight: FontWeight.w600,
              ),
              title: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                        '第 ${appState.currentQuestionIndex + 1}/${appState.quizQuestions.length} 题'),
                    if (!isPractice && !_isMemorizeMode && _streakCount >= 3) ...[
                      const SizedBox(width: MaoSpace.xs),
                      TweenAnimationBuilder<double>(
                        key: ValueKey('streak-$_streakCount'),
                        tween: Tween<double>(begin: 0, end: 1),
                        duration: MaoMotion.effective(
                            context, MaoMotion.stateChange),
                        curve: MaoMotion.mechanical,
                        builder: (context, t, child) => Opacity(
                          opacity: t,
                          child: Transform.translate(
                            offset: Offset(0, (1 - t) * 5),
                            child: child,
                          ),
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          color: ac.accent,
                          child: Text(
                            '连对 ×$_streakCount',
                            style: MaoType.number(MaoType.micro,
                                    weight: FontWeight.w600)
                                .copyWith(color: ac.onAccent),
                          ),
                        ),
                      ),
                    ],
                    if (appState.pendingSubjectiveGradeCount > 0) ...[
                      const SizedBox(width: MaoSpace.xs),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        color: ac.infoSoft,
                        child: Text(
                          'AI 后台批改中(${appState.pendingSubjectiveGradeCount})',
                          style: MaoType.microStyle.copyWith(
                            color: ac.info,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                // v1.0.2 统一重构：练习模式计时徽标
                // v1.0.2 设计审查修复：ValueListenableBuilder 只重建徽标，不重建整页
                if (isPractice)
                  ValueListenableBuilder<int>(
                    valueListenable: _elapsedSeconds,
                    builder: (context, elapsed, _) =>
                        ValueListenableBuilder<int>(
                      valueListenable: _remainingSeconds,
                      builder: (context, remaining, _) {
                        final warn = _isPracticeTimeWarn(remaining);
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: warn
                                    ? ac.danger
                                    : ac.accent.withOpacity(0.2),
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.control),
                              ),
                              child: Text(
                                widget.practiceTiming == PracticeTiming.timed
                                    ? '剩余 ${_fmtTime(remaining)}'
                                    : '已用 ${_fmtTime(elapsed)}',
                                // 计时每秒都在变字：数字用等宽（MaoType.number 的
                                // tabular figures），比例数字会让徽标宽度每秒抖一下；
                                // 警示态是 danger 实底，前景取语义 onAccent 不写死白
                                style: MaoType.number(
                                        MaoType.caption,
                                        weight: FontWeight.bold)
                                    .copyWith(
                                        color: warn
                                            ? ac.onAccent
                                            : ac.textPrimary),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                if (!isPractice)
                  IconButton(
                    icon: const Icon(Icons.edit, size: 18),
                    tooltip: '编辑此题',
                    onPressed: () => _showEditDialog(context, appState),
                  ),
                if (isPractice)
                  IconButton(
                    icon: const Icon(Icons.list_alt, size: 20),
                    tooltip: '答题卡',
                    onPressed: () => _showAnswerSheet(context, appState, ac),
                  ),
                // v1.0.2 设计审查修复：仅正常刷题可切背题
                // （练习模式切背题高亮答案属作弊路径）
                if (widget.quizMode == QuizMode.normal)
                  IconButton(
                    icon: Icon(
                        _isMemorizeMode
                            ? Icons.visibility_off
                            : Icons.visibility,
                        size: 20),
                    tooltip: _isMemorizeMode ? '切回刷题' : '背题模式',
                    onPressed: () =>
                        setState(() => _isMemorizeMode = !_isMemorizeMode),
                  ),
                if (!isPractice)
                  IconButton(
                    icon: Icon(
                      _currentQuestionNote.isNotEmpty
                          ? Icons.sticky_note_2
                          : Icons.sticky_note_2_outlined,
                      size: 20,
                      color:
                          _currentQuestionNote.isNotEmpty ? ac.accent : null,
                    ),
                    tooltip: _currentQuestionNote.isNotEmpty
                        ? (isDesktopPlatform(context)
                            ? '本题笔记（已记录）(N)'
                            : '本题笔记（已记录）')
                        : (isDesktopPlatform(context) ? '本题笔记 (N)' : '本题笔记'),
                    onPressed: () => _openQuestionNoteDrawer(
                      question,
                      appState,
                      isAnswered: isAnswered ||
                          _isMemorizeMode ||
                          widget.quizMode == QuizMode.memorize,
                    ),
                  ),
                // v1.0.3 手写批注（REQ-001/005）：正常刷题与背题模式可入，
                // 练习模式不显示
                if (!isPractice)
                  IconButton(
                    icon: Icon(Icons.draw,
                        size: 20, color: _annotating ? ac.accent : null),
                    tooltip:
                        isDesktopPlatform(context) ? '手写批注 (A)' : '手写批注',
                    onPressed: () => _toggleAnnotate(appState),
                  ),
                if (widget.quizMode == QuizMode.memorize)
                  TextButton(
                    onPressed: () => _handleExit(appState),
                    // v1.0.2 设计审查修复：跟随导航栏前景色（浅色导航栏主题下
                    // 白字不可见）
                    child: Text('结束',
                        style: TextStyle(
                            color:
                                Theme.of(context).appBarTheme.foregroundColor)),
                  ),
              ],
            ),
            // 平板适配：内容限宽居中（手机无影响）；
            // v1.0.3 宽屏重设计：宽屏限宽 920（选项双列后信息密度更合理）
            body: ResponsivePage(
              maxWidth: isWideLayout(context)
                  ? (question.hasMaterial ? 1240 : 920)
                  : kContentMaxWidth,
              child: Column(
                children: [
                  // v1.0.3 手写批注：批注模式工具栏（REQ-014），平滑展开收起
                  MJCollapse(
                    expanded: _annotating,
                    child: AnnotationToolbar(
                      controller: _anno,
                      persistent: _annoPersistent,
                      onFinish: () => _finishAnnotate(appState),
                      // v1.0.3 PC 快捷键：桌面平台按钮提示追快捷键标注
                      shortcuts: _isDesktop,
                    ),
                  ),
                  // 进度条：游标制动曲线推进
                  TweenAnimationBuilder<double>(
                    tween: Tween(
                      begin: 0,
                      end: (appState.currentQuestionIndex +
                              (isAnswered ? 1 : 0)) /
                          appState.quizQuestions.length,
                    ),
                    duration: MaoMotion.effective(context, MaoMotion.overlay),
                    curve: MaoMotion.vernierCurve,
                    builder: (context, value, _) {
                      return LinearProgressIndicator(
                        value: value,
                        backgroundColor: ac.surfaceAlt,
                        color: ac.accent,
                        minHeight: 4,
                      );
                    },
                  ),

                  // 滚动区域（宽屏复合材料题：左栏固定共用材料 + 右栏独立滚动刷小题）
                  Expanded(
                    child: Builder(
                      builder: (context) {
                        final quizStack = Stack(
                      // 手势层铺满整个中间区域：上方 AppBar/进度条与下方
                      // 错题本/下一题栏都不属于这里，其余画面范围都应能左右滑动切题
                      fit: StackFit.expand,
                      children: [
                        GestureDetector(
                          // 2026-10-08 真机反馈：左右滑动切题的区域应覆盖「除上方 UI 与
                          // 下方错题本/下一题以外的整个画面」。此前用默认的
                          // deferToChild，而 SingleChildScrollView 只在**内容**范围内
                          // 命中——内容没铺满时（如「查看 AI 解析」下方的空白）就拖不动。
                          // opaque 让手势层在自身范围内始终参与命中；子级按钮仍优先响应。
                          behavior: HitTestBehavior.opaque,
                          onHorizontalDragEnd: (details) {
                            // v1.27 需求纠偏：批注模式下禁止左右滑动切题（画布接管全部指针）；
                            // 非批注态整个答题区域（本手势包裹全部滚动内容）均可左右拖动切题。
                            if (_annotating) return;
                            // 鼠标慢速拖动：速度为 0 时按累计位移切题（REQ：鼠标左右拖动切题）
                            final dd = _hDragOuter;
                            _hDragOuter = 0;
                            final switched = doSwipe(details, dd);
                            if (switched) {
                              MaoHaptics.light();
                              _dragOffsetCtrl.stop();
                              _dragOffsetCtrl.value = 0;
                            } else {
                              _snapBackDrag(
                                velocity: (details.primaryVelocity ?? 0) * 0.15,
                              );
                            }
                          },
                          onHorizontalDragUpdate: (details) {
                            // 非批注态跟手阻尼位移（零 setState，GPU Transform.translate 直驱）
                            if (_annotating || _submitting) return;
                            _hDragOuter += details.delta.dx;
                            if (MaoMotion.reduced(context)) return;
                            final curQid = appState.currentQuestion?.id;
                            final isDeferred = curQid != null &&
                                (appState.multimodalContextFor(curQid)
                                        ?.isDeferred ??
                                    false);
                            final isSkipped = appState
                                .isQuestionSkipped(appState.currentQuestionIndex);
                            final canNext = isPractice ||
                                _isMemorizeMode ||
                                isAnswered ||
                                isDeferred ||
                                isSkipped;
                            final canPrev = appState.hasPrevious;
                            final absDx = _hDragOuter.abs();
                            final allowed =
                                _hDragOuter < 0 ? canNext : canPrev;
                            final visualDx = allowed
                                ? _hDragOuter.sign *
                                    math.min(absDx * 0.45, 96.0)
                                : _hDragOuter.sign *
                                    26.0 *
                                    (1.0 - math.exp(-absDx / 80.0));
                            _dragOffsetCtrl.stop();
                            _dragOffsetCtrl.value = visualDx;
                          },
                          onHorizontalDragCancel: () {
                            _hDragOuter = 0;
                            _snapBackDrag();
                          },
                          child: SingleChildScrollView(
                            controller: _scrollController,
                            // v1.0.3 手写批注：批注中锁滚动（画布接管手势）
                            physics: _annotating
                                ? const NeverScrollableScrollPhysics()
                                : null,
                            padding: const EdgeInsets.all(16),
                            // 切题是全 App 最高频的手势动作（一晚上百次），
                            // 所以走 L2 内容替换（contentSwap 180ms）而不是 L3 浮层的
                            // 260ms——高频动作的时长预算必须更紧。
                            // 用 MJSwitchFade 而不是 AnimatedSwitcher：后者交叉淡入
                            // 会让新旧题干同帧并存（本题区很高，重叠一眼可见），
                            // 且快速连滑时每次从 0 重演。
                            // axis 水平 = 保留「从侧边推入」的前后方向感；
                            // animateSize 关掉——那是布局动画，在最热的交互上不该有。
                            child: AnimatedBuilder(
                              animation: _dragOffsetCtrl,
                              builder: (context, child) {
                                final dx = _dragOffsetCtrl.value;
                                if (dx == 0) return child!;
                                return Transform.translate(
                                  offset: Offset(dx, 0),
                                  child: child,
                                );
                              },
                              child: RepaintBoundary(
                                child: MJSwitchFade(
                              switchKey: question.id ?? question.title,
                              axis: Axis.horizontal,
                              slideDistance: 22.0 * _questionSlideDir,
                              animateSize: false,
                              // 键盘连按 Enter/→ 时不做过渡：这是逐题推进，不是
                              // 「切到别处」，180ms 的位移在自动化操作下纯属延迟。
                              duration: _instantMotion
                                  ? Duration.zero
                                  : MaoMotion.contentSwap,
                              // v1.0.3 手写批注：渲染条件——持久批注仅答案展示时显示
                              // （REQ-006）；即时批注本题内持续可见（REQ-004 只约束跨题）
                              child: Stack(
                                key: ValueKey(question.id),
                                children: [
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (question.hasMaterial && !wide) ...[
                                        _buildCompoundMaterial(
                                          appState,
                                          question,
                                          sideBySide: false,
                                        ),
                                        const SizedBox(height: MaoSpace.sm + 2),
                                      ],
                                      if ((question.isCloze ||
                                              question.isImageOcclusion) &&
                                          !isPractice) ...[
                                        if (question.isImageOcclusion)
                                          _buildImageOcclusionArea(
                                              appState, question, isAnswered)
                                        else
                                          _buildClozeCardArea(
                                              appState, question, isAnswered),
                                        if (isAnswered) ...[
                                          const SizedBox(height: 8),
                                          _buildUnifiedAnalysisSection(
                                              appState, question, ac),
                                        ],
                                      ] else ...[
                                      _buildQuestionCard(
                                          question, appState, ac),
                                      const SizedBox(height: 16),
                                      // v1.0.2 统一重构：选择题跨未答/已答/背题/练习保持同一棵选项树
                                      if ((question.questionType ==
                                                  'single_choice' ||
                                              question.questionType ==
                                                  'multi_choice') &&
                                          question.options.isNotEmpty) ...[
                                        GuideAnchor(
                                          id: GuideAnchorIds.quizOptions,
                                          child: _buildUnifiedChoiceOptions(
                                            appState,
                                            question,
                                            ac,
                                            isAnswered: isAnswered,
                                            isPractice: isPractice,
                                          ),
                                        ),
                                        if (!_isMemorizeMode &&
                                            !isPractice &&
                                            !isAnswered) ...[
                                          const SizedBox(height: 20),
                                          Center(
                                            child: Text(
                                              answerHintText(
                                                  question.questionType),
                                              style: TextStyle(
                                                  fontSize: MaoType.body,
                                                  color: ac.textSecondary),
                                            ),
                                          ),
                                        ],
                                        if (!_isMemorizeMode &&
                                            !isPractice &&
                                            isAnswered) ...[
                                          const SizedBox(height: 12),
                                          _buildResultFeedback(
                                              appState, question, ac),
                                        ],
                                      ] else if (_isMemorizeMode)
                                        _buildMemorizeOptions(
                                            question, ac, appState)
                                      else if (isPractice ||
                                          (!isAnswered &&
                                              _subjectiveEval == null)) ...[
                                        // 引导锚点：新手引导「刷题」那章的选项区
                                        GuideAnchor(
                                          id: GuideAnchorIds.quizOptions,
                                          child: _buildOptionsArea(
                                              appState, question, ac),
                                        ),
                                        // v1.0.2 UI 审查修复：未作答时下方大片空白，
                                        // 加轻提示引导答题（文案按题型区分，
                                        // 见 utils/format_utils.dart 的 answerHintText）
                                        if (!isPractice && !isAnswered) ...[
                                          const SizedBox(height: 20),
                                          Center(
                                            child: Text(
                                              answerHintText(
                                                  question.questionType),
                                              style: TextStyle(
                                                  fontSize: MaoType.body,
                                                  color: ac.textSecondary),
                                            ),
                                          ),
                                        ],
                                      ] else if (_usesSubjectiveGrading(
                                              question, appState) &&
                                          !isPractice) ...[
                                        _buildSubjectiveGradingArea(
                                            appState, question, ac),
                                      ] else ...[
                                        _buildAnsweredResult(
                                            appState, question, ac),
                                        // P3-⑤：填空/判断题的结果卡已展示「你的答案/
                                        // 正确答案」，再渲染 QuizResultFeedback 会重复
                                        // 一遍。
                                        if (question.questionType != 'fill_blank' &&
                                            question.questionType != 'calc' &&
                                            question.questionType !=
                                                'true_false') ...[
                                          const SizedBox(height: 12),
                                          _buildResultFeedback(
                                              appState, question, ac),
                                        ],
                                      ],
                                      // v1.0.2 完善：已答题目可重新作答（更新原记录，不新增）
                                      if (isAnswered &&
                                          widget.quizMode !=
                                              QuizMode.memorize &&
                                          !isPractice) ...[
                                        const SizedBox(height: 4),
                                        Align(
                                          alignment: Alignment.centerRight,
                                          child: TextButton.icon(
                                            icon: const Icon(
                                                Icons.edit_outlined,
                                                size: 15),
                                            label: const Text('重新作答',
                                                style: TextStyle(
                                                    fontSize:
                                                        MaoType.caption)),
                                            style: TextButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              foregroundColor:
                                                  ac.textSecondary,
                                            ),
                                            onPressed: () {
                                              if (_submitting) {
                                                return; // 提交期间禁重做
                                              }
                                              _selectedOptions.clear();
                                              for (final c
                                                  in _fillBlankControllers) {
                                                c.clear();
                                              }
                                              _textAnswerController.clear();
                                              _subjectiveDraftAnswer = null;
                                              _subjectiveEval = null;
                                              final rqKey = question.id ??
                                                  appState
                                                      .currentQuestionIndex;
                                              _subjectiveCheckedByQuestion
                                                  .remove(rqKey);
                                              _showAnalysis = false;
                                              _showManualAnalysis = false;
                                              _showLocalAnalysis = false;
                                              appState.resetCurrentAnswer();
                                            },
                                          ),
                                        ),
                                      ],
                                      if (!_isMemorizeMode &&
                                          !isPractice &&
                                          isAnswered) ...[
                                        const SizedBox(height: 8),
                                        _buildUnifiedAnalysisSection(
                                            appState, question, ac),
                                      ],
                                      ],
                                    ],
                                  ),
                                  // v1.0.3 手写批注：旧版 question 坐标系笔迹仅作只读回显，
                                  // 避免升级全屏批注后历史笔迹错位。
                                  if (_anno.strokes
                                          .any((s) => s.frame == kFrameQuestion) &&
                                      (_annotating || showPersistCond))
                                    Positioned.fill(
                                      child: AnnotationCanvas(
                                        controller: _anno,
                                        interactive: false,
                                        frameFilter: kFrameQuestion,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                              ),
                            ),
                          ),
                        ),
                        // 全端画布扩区：移动端与桌面端统一使用页面层画布，覆盖整个滚动区
                        // （包括题目下方全部留白），进入批注时已瞬时归顶以保证回显坐标一致。
                        if (_annotating ||
                            (_anno.strokes.any((s) => s.frame == kFramePage) &&
                                showPersistCond))
                          Positioned.fill(
                            child: AnnotationCanvas(
                              controller: _anno,
                              interactive: _annotating,
                              frameFilter: kFramePage,
                            ),
                          ),
                      ],
                        );
                        if (!wide || !question.hasMaterial) return quizStack;
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                flex: 5,
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: _buildCompoundMaterial(
                                    appState,
                                    question,
                                    sideBySide: true,
                                  ),
                                ),
                              ),
                              const SizedBox(width: MaoSpace.md),
                              Expanded(flex: 6, child: quizStack),
                            ],
                          ),
                        );
                      },
                    ),
                  ),

                  // 底部按钮：练习模式**始终**显示——它的底栏里就是「提交练习」，
                  // 提交入口不能依赖"当前题是否已作答"，否则一题不答就没有按钮，
                  // 交白卷这一整条路径（含白卷彩蛋）根本走不到。真机反馈「练习模式
                  // 交白卷的彩蛋去哪了」，根因就是这里。
                  // 刷题模式仍是答后才显示（答前显示的是选项区），背题模式始终显示。
                  if (shouldShowBottomBar(
                    mode: widget.quizMode,
                    isAnswered: isAnswered,
                    isDeferred: question.id != null &&
                        (appState.multimodalContextFor(question.id)
                                ?.isDeferred ??
                            false),
                    isSkipped:
                        appState.isQuestionSkipped(appState.currentQuestionIndex),
                  ))
                    _buildBottomBar(appState, ac),
                ],
              ),
            ),
          ),
        );
        // 桌面端与外接键盘平板统一启用快捷键（输入焦点位于 TextField 时自动让位）。
        return CallbackShortcuts(
          bindings: _desktopShortcuts(appState),
          child: Focus(
            focusNode: _quizShortcutFocus,
            autofocus: true,
            child: page,
          ),
        );
      },
    );
  }

  /// v1.0.3 手写批注：进入/退出批注模式（REQ-001/002/005）
  void _toggleAnnotate(AppState appState) {
    if (_annotating) {
      _finishAnnotate(appState);
      return;
    }
    // 全端画布扩区：移动端与桌面端统一使用页面坐标系（覆盖题目下方所有空白），
    // 进入时瞬时归顶，保证回显位置与书写时完全一致。
    _anno.activeFrame = kFramePage;
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    final isMemorizeState =
        _isMemorizeMode || widget.quizMode == QuizMode.memorize;
    final answered = appState.lastAnswerRecord != null;
    if (isMemorizeState || answered) {
      // 答题后批注（持久）：加载该题已存批注（REQ-006~012）
      _annoPersistent = true;
      final startEditVersion = _anno.editVersion;
      _annoLoadedVersion = startEditVersion;
      _annoDirty = false;
      final qid = appState.currentQuestion?.id;
      if (qid != null && _annoLoadedQuestionId != qid) {
        AnnotationService.instance.load(qid).then((strokes) {
          if (!mounted || !_annotating || !_annoPersistent) return;
          if (appState.currentQuestion?.id != qid) return; // 已切题
          _annoLoadedQuestionId = qid;
          // 若用户在异步载入期间已经编辑（落笔/擦除/清空），不再用旧快照覆盖新状态
          if (_anno.editVersion != startEditVersion) return;
          _anno.loadFrom(strokes);
          _annoLoadedVersion = _anno.editVersion;
        }).catchError((_) {});
      }
    } else {
      // 答题时批注（即时）：内存态从空白开始，不落库（REQ-002/003）
      _annoPersistent = false;
      _annoDirty = false;
      _anno.clearAll();
      _annoLoadedVersion = _anno.editVersion;
    }
    setState(() {
      _annotating = true;
    });
  }

  Future<void> _loadQuestionMeta(AppState appState, int qid) async {
    try {
      final results = await Future.wait<Object?>([
        appState.isInErrorBook(qid).then<Object?>((v) => v).catchError((_) => false),
        DatabaseService.instance.getQuestionNote(qid).then<Object?>((v) => v).catchError((_) => ''),
        DatabaseService.instance.getQuestionNoteMeta(qid).then<Object?>((v) => v).catchError((_) => null),
        AnnotationService.instance.load(qid).then<Object?>((v) => v).catchError((_) => const <InkStroke>[]),
      ]);
      if (!mounted || appState.currentQuestion?.id != qid) return;
      final inBook = (results[0] as bool?) ?? false;
      final note = (results[1] as String?) ?? '';
      final metaStars = (results[2] as dynamic)?.clampedStars as int? ?? 0;
      final strokes = (results[3] as List<InkStroke>?) ?? const <InkStroke>[];
      var changed = false;
      if (_inErrorBook != inBook) {
        _inErrorBook = inBook;
        changed = true;
      }
      if (_currentQuestionNote != note) {
        _currentQuestionNote = note;
        changed = true;
      }
      if (_currentQuestionNoteStars != metaStars) {
        _currentQuestionNoteStars = metaStars;
        changed = true;
      }
      if (!_annotating) {
        _annoLoadedQuestionId = qid;
        if (strokes.isNotEmpty) {
          _annoPersistent = true;
          _anno.loadFrom(strokes);
          changed = true;
        }
      }
      if (changed) setState(() {});
    } catch (_) {}
  }

  /// v1.0.3 手写批注：完成编辑。仅当确实修改过持久批注时立即落库
  /// （切题与 dispose 另有兜底保存，save 幂等）
  void _finishAnnotate(AppState appState) {
    setState(() => _annotating = false);
    if (_annoPersistent && _annoDirty) {
      final qid = appState.currentQuestion?.id;
      if (qid != null) {
        AnnotationService.instance.save(qid, _anno.strokes);
        _annoDirty = false;
        _annoLoadedVersion = _anno.editVersion;
      }
    }
  }

  // ======================== v1.0.3 PC 快捷键（仅桌面平台） ========================

  static final bool _isDesktop =
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// 焦点在可编辑文本框（填空/简答）时快捷键让位，不干扰输入
  bool _focusInEditable() =>
      FocusManager.instance.primaryFocus?.context?.widget is EditableText;

  /// Ctrl+Delete 一键清除（弹确认，与工具栏「清全部/清草稿」同逻辑）
  Future<void> _confirmClearByShortcut() async {
    final label = _annoPersistent ? '一键清除旧手写批注' : '清空本次草稿';
    final ok = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(label),
        content: const Text('清除后不可恢复，确定继续吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清除')),
        ],
      ),
    );
    if (mounted && ok == true) {
      _anno.clearAll(userAction: true);
    }
  }

  /// 快捷键映射（仅桌面平台）：
  /// 批注态——A 进入/退出；1-4 颜色；Q/W/E 笔型；R 橡皮；S 选择；
  /// Delete 删选中；Ctrl+Delete 清除；Esc 完成。
  /// 非批注态（交互#11 答题侧）——1-4 选选项；Enter 提交/下一题；←→ 切题。
  /// 1-4 双态互斥（批注调色 ⇄ 答题选项），不与批注键冲突；
  /// 输入框聚焦时一律让位，不干扰打字
  Map<ShortcutActivator, VoidCallback> _desktopShortcuts(AppState appState) {
    void guarded(void Function() fn, {bool needAnnotating = true}) {
      if (_focusInEditable()) return;
      if (needAnnotating && !_annotating) return;
      fn();
    }

    // 答题侧守卫：批注态让位给批注键；提交中不受理（防按键连发双触发）
    void answerGuarded(void Function() fn) {
      if (_focusInEditable() || _annotating || _submitting) return;
      fn();
    }

    return {
      const SingleActivator(LogicalKeyboardKey.keyA): () {
        if (_focusInEditable()) return;
        _toggleAnnotate(appState);
      },
      // N 键：桌面端一键唤出/记录本题文字笔记本
      const SingleActivator(LogicalKeyboardKey.keyN): () => answerGuarded(() {
            final q = appState.currentQuestion;
            if (q != null && widget.quizMode != QuizMode.practice) {
              final answeredNow = appState.lastAnswerRecord != null ||
                  _isMemorizeMode ||
                  widget.quizMode == QuizMode.memorize;
              _openQuestionNoteDrawer(
                q,
                appState,
                isAnswered: answeredNow,
              );
            }
          }),
      // 1-6 双态分发：1-4 批注态调色板，非批注态按选项顺序作答（5/6 供五/六选题）
      const SingleActivator(LogicalKeyboardKey.digit1): () =>
          _digitKey(appState, 0),
      const SingleActivator(LogicalKeyboardKey.digit2): () =>
          _digitKey(appState, 1),
      const SingleActivator(LogicalKeyboardKey.digit3): () =>
          _digitKey(appState, 2),
      const SingleActivator(LogicalKeyboardKey.digit4): () =>
          _digitKey(appState, 3),
      const SingleActivator(LogicalKeyboardKey.digit5): () =>
          answerGuarded(() => _answerByShortcut(appState, 4)),
      const SingleActivator(LogicalKeyboardKey.digit6): () =>
          answerGuarded(() => _answerByShortcut(appState, 5)),
      const SingleActivator(LogicalKeyboardKey.keyQ): () => guarded(() {
            _anno.setPenType(PenType.fine);
            _anno.setTool(AnnoTool.pen);
          }),
      const SingleActivator(LogicalKeyboardKey.keyW): () => guarded(() {
            _anno.setPenType(PenType.normal);
            _anno.setTool(AnnoTool.pen);
          }),
      const SingleActivator(LogicalKeyboardKey.keyE): () => guarded(() {
            _anno.setPenType(PenType.highlighter);
            _anno.setTool(AnnoTool.pen);
          }),
      const SingleActivator(LogicalKeyboardKey.keyR): () =>
          guarded(() => _anno.setTool(AnnoTool.eraser)),
      const SingleActivator(LogicalKeyboardKey.keyS): () => guarded(() {
            // 选择工具仅持久批注提供（与工具栏一致）
            if (_annoPersistent) _anno.setTool(AnnoTool.select);
          }),
      const SingleActivator(LogicalKeyboardKey.keyZ, control: true): () =>
          guarded(() => _anno.undo()),
      const SingleActivator(LogicalKeyboardKey.keyY, control: true): () =>
          guarded(() => _anno.redo()),
      const SingleActivator(LogicalKeyboardKey.keyZ,
          control: true, shift: true): () => guarded(() => _anno.redo()),
      const SingleActivator(LogicalKeyboardKey.delete): () =>
          guarded(() => _anno.deleteSelected()),
      const SingleActivator(LogicalKeyboardKey.delete, control: true): () =>
          guarded(_confirmClearByShortcut),
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (_focusInEditable()) return;
        if (_annotating) {
          _finishAnnotate(appState);
        } else {
          _handleExit(appState);
        }
      },
      const SingleActivator(LogicalKeyboardKey.enter): () =>
          answerGuarded(() => _submitOrAdvance(appState)),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
          answerGuarded(() => _gotoPrevious(appState)),
      const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
          answerGuarded(() => _nextByShortcut(appState)),
    };
  }

  /// 当前是否背题态（独立背题模式，或刷题中途切了背题）
  bool get _memorizeState =>
      _isMemorizeMode || widget.quizMode == QuizMode.memorize;

  /// 数字键 1-4 双态分发：批注态取色，非批注态按选项作答
  void _digitKey(AppState appState, int index) {
    if (_focusInEditable()) return;
    if (_annotating) {
      _anno.setColor(kAnnoColors[index]);
      return;
    }
    if (_submitting) return;
    _answerByShortcut(appState, index);
  }

  /// 键盘触发的本次切换不做过渡动画（每步省 ~180ms）。
  ///
  /// 只持续到本帧结束：置位后由紧接着的 setState 触发一次 build，本次
  /// MJSwitchFade 拿到 Duration.zero；post-frame 立刻复位，下一帧起恢复正常动效。
  /// 连按 Enter/→ 时每一帧都重新置位，所以整串操作都是瞬时的。
  bool _instantMotion = false;

  void _markInstantMotion() {
    if (_instantMotion) return;
    _instantMotion = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _instantMotion = false;
    });
  }

  /// 快捷键作答：1-4 对应选项 A~D（判断题 1=对、2=错）。
  /// 与屏幕可点区域同口径：背题不作答、已作答不再受理
  void _answerByShortcut(AppState appState, int index) {
    _markInstantMotion();
    if (_memorizeState) return;
    final q = appState.currentQuestion;
    if (q == null) return;
    final isPractice = widget.quizMode == QuizMode.practice;
    if (!isPractice &&
        _usesSubjectiveGrading(q, appState) &&
        (_subjectiveEval != null || appState.lastAnswerRecord != null)) {
      final rating = index + 1; // 1=忘了, 2=模糊, 3=记得, 4=秒答
      _commitSubjectiveRating(appState, q, rating, rating >= 3);
      return;
    }
    if (!isPractice && (q.isCloze || q.isImageOcclusion)) {
      if (!(_clozeOrOcclusionCanRate || appState.lastAnswerRecord != null)) {
        return;
      }
      final rating = index + 1; // 1=忘了, 2=模糊, 3=记得, 4=秒答
      _commitClozeRating(appState, q, rating, rating >= 3);
      return;
    }
    if (!isPractice && appState.lastAnswerRecord != null) return;
    if (q.questionType == 'true_false') {
      if (index > 1) return;
      final v = index == 0 ? '对' : '错';
      if (isPractice) {
        _recordPracticeAnswer(appState, v);
      } else {
        _handleSubmitAnswer(appState, v);
      }
      return;
    }
    if (index >= q.options.length) return;
    _onOptionTap(appState, q, String.fromCharCode(65 + index));
  }

  /// Enter（交互#11）：有提交动作就提交（多选确认/填空/简答），否则下一题；
  /// 末题与按钮/左滑同一路径进小结
  void _submitOrAdvance(AppState appState) {
    _markInstantMotion();
    final q = appState.currentQuestion;
    if (q == null) return;
    final isPractice = widget.quizMode == QuizMode.practice;
    final isAnswered = isPractice
        ? _practiceAnswersMap.containsKey(appState.currentQuestionIndex)
        : appState.lastAnswerRecord != null;
    final curQid = q.id;
    final isDeferred = curQid != null &&
        (appState.multimodalContextFor(curQid)?.isDeferred ?? false);
    final isSkipped = appState.isQuestionSkipped(appState.currentQuestionIndex);
    if (isAnswered || _memorizeState || isDeferred || isSkipped) {
      _advanceQuestion(appState);
      return;
    }
    switch (q.questionType) {
      case 'fill_blank':
        _submitFillBlank(appState);
      case 'calc':
        _submitCalcAnswer(appState);
      case 'multi_choice':
        if (_selectedOptions.isEmpty) return;
        final shuffle = appState.optionShuffleFor(q);
        final answer = _selectedOptions.toList()..sort();
        _selectedOptions.clear();
        final canonical = shuffle != null
            ? shuffle.displayAnswerToOriginal(answer.join(','), isMulti: true)
            : answer.join(',');
        _handleSubmitAnswer(appState, canonical);
      case 'ming_jie' || 'jian_da' || 'jie_da':
        _submitTextAnswer(appState);
    }
  }

  /// → 切题（交互#11）：与左右滑动同一门槛——刷题需已作答才前进，练习/背题自由
  void _nextByShortcut(AppState appState) {
    _markInstantMotion();
    final isPractice = widget.quizMode == QuizMode.practice;
    final isAnswered = isPractice
        ? _practiceAnswersMap.containsKey(appState.currentQuestionIndex)
        : appState.lastAnswerRecord != null;
    final curQid = appState.currentQuestion?.id;
    final isDeferred = curQid != null &&
        (appState.multimodalContextFor(curQid)?.isDeferred ?? false);
    final isSkipped = appState.isQuestionSkipped(appState.currentQuestionIndex);
    if (!isPractice && !_memorizeState && !isAnswered && !isDeferred && !isSkipped) {
      return;
    }
    _advanceQuestion(appState);
  }

  /// v1.0.2 修复：统一退出路径（系统返回键/结束按钮）。
  /// 交互#1 减负：确认弹窗只留给真会丢数据的两种场景——练习（记录不落库、
  /// 退出即丢）与已作答刷题（确认后走暂停保进度）；背题零落库、普通刷题尚未
  /// 作答都不产生记录，直接退出不打扰
  Future<void> _handleExit(AppState appState) async {
    if (_submitting) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('正在提交判分，请稍候…'),
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    final isPractice = widget.quizMode == QuizMode.practice;
    if (!isPractice &&
        !appState.hasSessionAnswers &&
        appState.pendingDeferredMultimodalCount == 0) {
      // 无作答（背题/普通刷题未作答）：不产生记录，放弃也不心疼，免掉确认弹窗
      try {
        await appState.abortSession();
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败：$e')),
        );
        return;
      }
      if (!mounted) return;
      Navigator.pop(context);
      return;
    }
    if (!isPractice && appState.pendingDeferredMultimodalCount > 0) {
      final pendingCount = appState.pendingDeferredMultimodalCount;
      final choice = await showMaoDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('尚有待判分作答'),
          content: Text(
            '本轮还有 $pendingCount 道多模态作答图尚未统一判分。'
            '现在退出将丢失待判队列，建议先结算判分。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('继续刷题'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'exit'),
              child: const Text('退出'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'settle'),
              child: const Text('立即结算'),
            ),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      if (choice == 'settle') {
        await _handleEndSession(appState);
        return;
      }
      try {
        if (!appState.hasSessionAnswers) {
          await appState.abortSession();
        } else {
          await appState.pauseSession();
        }
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败：$e')),
        );
        return;
      }
      if (!mounted) return;
      Navigator.pop(context);
      return;
    }
    final hint = isPractice
        ? '退出后本次练习记录将不保存。'
        // v1.0.2 七项改进：退出改为暂停，进度保留可下次继续
        : '本次进度将保留，可下次从首页继续。';
    final confirmed = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出刷题'),
        content: Text(hint),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续刷题'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (isPractice) {
        await appState.abortSession();
      } else {
        // v1.0.2 七项改进：断点续刷——暂停保留进度，而非直接结束
        await appState.pauseSession();
      }
    } catch (e) {
      // v1.0.2 设计审查修复：保存失败不再静默，留在页面提示重试
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
      return;
    }
    if (!mounted) return;
    Navigator.pop(context);
  }

  /// 背题模式：选项中高亮正确选项。
  /// 复用 QuizOptionRow：与未答/答后选项同形状同着色（22px 方角徽标），
  /// 不再手拼 26px 圆徽标行，切态时形状不跳变
  Widget _buildMemorizeOptions(
      Question question, AppThemeColors ac, AppState appState) {
    final options =
        question.questionType == 'true_false' ? ['对', '错'] : question.options;
    if (options.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: ac.successContainer,
            borderRadius: BorderRadius.circular(MaoRadius.small),
            border: Border.all(color: ac.success)),
        child: _buildAnswerFeedbackLine(
          '正确答案: ',
          question.correctAnswer,
          isCalc: question.isCalc,
          style: TextStyle(
            fontSize: MaoType.h3,
            fontWeight: FontWeight.bold,
            color: ac.success,
          ),
        ),
      );
    }
    final isTF = question.questionType == 'true_false';
    final shuffle = isTF ? null : appState.optionShuffleFor(question);
    final displayOptions =
        (!isTF && shuffle != null) ? shuffle.applyOptions(options) : options;
    final correctSet = isTF
        ? {
            QuizService.normalizeTrueFalse(question.correctAnswer) ??
                question.correctAnswer.trim()
          }
        : question.questionType == 'multi_choice'
            ? (shuffle != null
                    ? shuffle.originalAnswerToDisplay(question.correctAnswer,
                        isMulti: true)
                    : normalizeChoiceAnswer(question.correctAnswer))
                .split(',')
                .map((e) => e.trim().toUpperCase())
                .where((e) => e.isNotEmpty)
                .toSet()
            : {
                (shuffle != null
                        ? shuffle.originalAnswerToDisplay(
                            question.correctAnswer,
                            isMulti: false)
                        : normalizeChoiceAnswer(question.correctAnswer))
                    .toUpperCase()
                    .trim()
              };
    return Column(
        children: List.generate(displayOptions.length, (i) {
      final label = question.questionType == 'true_false'
          ? (i == 0 ? '对' : '错')
          : String.fromCharCode(65 + i);
      final isCorrect = correctSet.contains(
          question.questionType == 'true_false' ? (i == 0 ? '对' : '错') : label);
      return QuizOptionRow(
        label: label,
        text: displayOptions[i],
        images: question.images,
        selected: false,
        // 正确项绿勾高亮，其余按答后弱化样式（surfaceAlt 底 + 灰字）衬托
        state: isCorrect ? QuizOptionState.correct : QuizOptionState.answered,
        onTap: null,
      );
    }));
  }

  Widget _buildQuestionCard(
      Question question, AppState appState, AppThemeColors ac) {
    final stats = appState.currentQuestionStats;
    final attempts = stats['total'] ?? 0;
    final correct = stats['correct'] ?? 0;
    return QuizQuestionCard(
      question: question,
      attempts: attempts,
      accuracyPercent: attempts > 0 ? (correct / attempts * 100).round() : 0,
      // v1.0.2 FSRS 可见化：答完题展示下次复习时间
      nextReviewLabel: appState.currentFsrsCard == null
          ? null
          : relativeDayLabel(appState.currentFsrsCard!.nextReviewAt),
    );
  }

  /// 统一的选择题渲染器：跨未答 / 已答 / 背题 / 练习保持同一棵选项组件树，
  /// 确保 `QuizOptionRow` 的 `AnimatedContainer` 着色过渡与答错 `MaoShake` 抖动真正触发。
  Widget _buildUnifiedChoiceOptions(
    AppState appState,
    Question question,
    AppThemeColors ac, {
    required bool isAnswered,
    required bool isPractice,
  }) {
    final options = question.options;
    final isMulti = question.questionType == 'multi_choice';
    final shuffle = appState.optionShuffleFor(question);
    final displayOptions =
        shuffle != null ? shuffle.applyOptions(options) : options;
    final correctDisplay = shuffle != null
        ? shuffle.originalAnswerToDisplay(question.correctAnswer,
            isMulti: isMulti)
        : normalizeChoiceAnswer(question.correctAnswer);
    final correctNorm = correctDisplay.toUpperCase().trim();
    final correctAnswers = isMulti
        ? correctNorm.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet()
        : {correctNorm};
    final lastRecord = appState.lastAnswerRecord;
    final userRaw = lastRecord?.userAnswer ?? '';
    final userDisplay = shuffle != null
        ? shuffle.originalAnswerToDisplay(userRaw, isMulti: isMulti)
        : normalizeChoiceAnswer(userRaw);
    final userNorm = userDisplay.toUpperCase().trim();
    final userAnswers = isMulti
        ? userNorm.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet()
        : {userNorm};
    final practiceCanonical =
        _practiceAnswersMap[appState.currentQuestionIndex] ?? '';
    final practiceAnswer = (shuffle != null && practiceCanonical.isNotEmpty)
        ? shuffle.originalAnswerToDisplay(practiceCanonical, isMulti: isMulti)
        : practiceCanonical;
    final practiceSel = isMulti
        ? practiceAnswer.split(',').where((e) => e.isNotEmpty).toSet()
        : {practiceAnswer};
    final qKey = question.id ?? appState.currentQuestionIndex;

    final optionWidgets = displayOptions.asMap().entries.map((entry) {
      final idx = entry.key;
      final label = String.fromCharCode(65 + idx);
      final QuizOptionState state;
      final bool selected;
      final VoidCallback? onTap;

      if (_isMemorizeMode) {
        state = correctAnswers.contains(label)
            ? QuizOptionState.correct
            : QuizOptionState.answered;
        selected = false;
        onTap = null;
      } else if (!isPractice && isAnswered) {
        final isCorrect = correctAnswers.contains(label);
        final isUserWrong = !isCorrect && userAnswers.contains(label);
        state = isCorrect
            ? QuizOptionState.correct
            : isUserWrong
                ? QuizOptionState.wrong
                : QuizOptionState.answered;
        selected = false;
        onTap = null;
      } else {
        state = QuizOptionState.neutral;
        selected = isPractice
            ? practiceSel.contains(label)
            : _selectedOptions.contains(label);
        onTap = () => _onOptionTap(appState, question, label);
      }

      return QuizOptionRow(
        key: ValueKey('opt-$qKey-$label'),
        label: label,
        text: entry.value,
        images: question.images,
        selected: selected,
        state: state,
        onTap: onTap,
      );
    }).toList();

    return Column(
      children: [
        _arrangeOptionWidgets(optionWidgets),
        MJCollapse(
          expanded: isMulti && !isPractice && !isAnswered && !_isMemorizeMode,
          child: Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.check_circle),
                label: Text('确认提交 (已选${_selectedOptions.length}项)',
                    style: const TextStyle(fontSize: MaoType.h3)),
                style: ElevatedButton.styleFrom(
                  backgroundColor:
                      _selectedOptions.isEmpty ? ac.surfaceAlt : ac.accent,
                  foregroundColor:
                      _selectedOptions.isEmpty ? ac.textSecondary : ac.onAccent,
                ),
                onPressed: _selectedOptions.isEmpty
                    ? null
                    : () {
                        final answer = _selectedOptions.toList()..sort();
                        _selectedOptions.clear();
                        final canonical = shuffle != null
                            ? shuffle.displayAnswerToOriginal(
                                answer.join(','),
                                isMulti: true,
                              )
                            : answer.join(',');
                        _handleSubmitAnswer(appState, canonical);
                      },
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOptionsArea(
      AppState appState, Question question, AppThemeColors ac) {
    final qt = question.questionType;
    if (qt == 'fill_blank') {
      return _buildFillBlankInput(appState, ac);
    }
    if (qt == 'calc') {
      return _buildCalcInput(appState, ac);
    }
    if (qt == 'true_false') {
      return _buildTrueFalseButtons(appState, ac);
    }
    if (qt == 'ming_jie' || qt == 'jian_da' || qt == 'jie_da') {
      return _buildTextAnswerInput(appState, ac, qt);
    }
    final options = question.options;
    // P2-5：无选项的单选/多选（AI 解析漏了选项）渲染成空白作答区会让用户
    // 永远无法作答。显性提示 + 就地编辑入口，不渲染任何提交按钮。
    if (options.isEmpty) {
      return _buildMissingOptionsHint(appState, ac);
    }

    return _buildUnifiedChoiceOptions(
      appState,
      question,
      ac,
      isAnswered: false,
      isPractice: widget.quizMode == QuizMode.practice,
    );
  }

  /// 缺选项题目的兜底：说明原因 + 编辑入口。
  ///
  /// 不渲染选项/提交按钮（无从选择，也禁止空提交）；练习模式没有「编辑本题」
  /// 入口（与 AppBar 编辑按钮同口径），只提示跳过。
  Widget _buildMissingOptionsHint(AppState appState, AppThemeColors ac) {
    final isPractice = widget.quizMode == QuizMode.practice;
    return MJSurface(
      accentEdge: true,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.error_outline, size: 20, color: ac.danger),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '本题缺少选项（原文可能没解析出选项）',
                  style: MaoType.bodyStyle.copyWith(
                      color: ac.textPrimary, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            isPractice
                ? '本题无法作答，请先跳过；退出练习后可在题库里编辑本题补上选项。'
                : '本题无法作答。请点「编辑本题」补上选项，或跳过本题。',
            style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
          ),
          if (!isPractice) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.edit, size: 16),
              label: const Text('编辑本题'),
              onPressed: () => _showEditDialog(context, appState),
            ),
          ],
        ],
      ),
    );
  }

  /// v1.0.3 窗口自适应：选项随可用宽度自动排列——
  /// 宽度足够时自然形成多列，窄窗口自动回到单列，
  /// 拖动窗口尺寸时连续适配（替代早期硬编码双列）。
  /// 批注画布覆盖外层 Stack，归一化坐标随排布边界自适应。
  Widget _arrangeOptionWidgets(List<Widget> optionWidgets) {
    if (!isWideLayout(context) || optionWidgets.length < 4) {
      return Column(children: optionWidgets);
    }
    return _AdaptiveOptionsColumn(children: optionWidgets);
  }

  /// 选项点击/键盘 1-4 共用：练习记录选项（可改）；正常模式单选即提交、多选切换勾选
  void _onOptionTap(AppState appState, Question question, String label) {
    HapticFeedback.selectionClick();
    final isPractice = widget.quizMode == QuizMode.practice;
    final isMulti = question.questionType == 'multi_choice';
    final shuffle = appState.optionShuffleFor(question);
    if (isPractice) {
      // v1.0.2 统一重构：练习只记录答案（规范原始字母），不提交不判定
      if (isMulti) {
        final rawCur = _practiceAnswersMap[appState.currentQuestionIndex] ?? '';
        final displayCur = (shuffle != null && rawCur.isNotEmpty)
            ? shuffle.originalAnswerToDisplay(rawCur, isMulti: true)
            : rawCur;
        final x = displayCur.split(',').where((e) => e.isNotEmpty).toSet();
        x.contains(label) ? x.remove(label) : x.add(label);
        final displayJoined = (x.toList()..sort()).join(',');
        final canonical = (shuffle != null && displayJoined.isNotEmpty)
            ? shuffle.displayAnswerToOriginal(displayJoined, isMulti: true)
            : displayJoined;
        _recordPracticeAnswer(appState, canonical);
      } else {
        final canonical = shuffle != null
            ? shuffle.displayAnswerToOriginal(label, isMulti: false)
            : label;
        _recordPracticeAnswer(appState, canonical);
      }
      return;
    }
    if (isMulti) {
      setState(() {
        if (_selectedOptions.contains(label)) {
          _selectedOptions.remove(label);
        } else {
          _selectedOptions.add(label);
        }
      });
    } else {
      _selectedOptions.clear();
      final canonical = shuffle != null
          ? shuffle.displayAnswerToOriginal(label, isMulti: false)
          : label;
      _handleSubmitAnswer(appState, canonical);
    }
  }

  Widget _buildFillBlankInput(AppState appState, AppThemeColors ac) {
    final title = appState.currentQuestion?.title ?? '';
    // v1.0.2 设计审查修复：识别单个下划线（此前 _{2,} 漏掉 "_"）
    final blankCount = RegExp(r'_{1,}|（\s*）|\(\s*\)').allMatches(title).length;
    final n = blankCount > 0 ? blankCount : 1;

    // v1.0.2 设计审查修复：build 中只增不删；多余控制器待帧后销毁，
    // 避免在构建阶段 dispose 尚挂在树上的 controller
    while (_fillBlankControllers.length < n) {
      _fillBlankControllers.add(TextEditingController());
    }
    while (_fillBlankFocusNodes.length < n) {
      _fillBlankFocusNodes.add(FocusNode());
    }
    if (_fillBlankControllers.length > n || _fillBlankFocusNodes.length > n) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final curTitle = context.read<AppState>().currentQuestion?.title ?? '';
        final curBlanks =
            RegExp(r'_{1,}|（\s*）|\(\s*\)').allMatches(curTitle).length;
        final keep = curBlanks > 0 ? curBlanks : 1;
        while (_fillBlankControllers.length > keep) {
          _fillBlankControllers.removeLast().dispose();
        }
        while (_fillBlankFocusNodes.length > keep) {
          _fillBlankFocusNodes.removeLast().dispose();
        }
      });
    }

    return Column(
      children: [
        for (int i = 0; i < n; i++) ...[
          TextField(
            controller: _fillBlankControllers[i],
            focusNode: _fillBlankFocusNodes[i],
            textDirection: detectTextDirection(title),
            decoration: InputDecoration(
              hintText: n == 1 ? '请输入答案...' : '第 ${i + 1} 空',
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(MaoRadius.control)),
              prefixIcon: const Icon(Icons.edit),
            ),
            style: TextStyle(fontSize: MaoType.h3, color: ac.textPrimary),
            // v1.0.2 完善：回车跳到下一空，最后一空提交
            onSubmitted: (v) {
              if (i < n - 1) {
                _fillBlankFocusNodes[i + 1].requestFocus();
              } else {
                _submitFillBlank(appState);
              }
            },
          ),
          const SizedBox(height: 8),
        ],
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            icon: const Icon(Icons.check),
            label: const Text('提交答案'),
            onPressed: () => _submitFillBlank(appState),
          ),
        ),
      ],
    );
  }

  Widget _buildTextAnswerInput(
      AppState appState, AppThemeColors ac, String type) {
    final label = appState.currentQuestion?.typeLabel ?? '题目';
    final isPractice = widget.quizMode == QuizMode.practice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _textAnswerController,
          textDirection:
              detectTextDirection(appState.currentQuestion?.title ?? ''),
          maxLines: 5,
          decoration: InputDecoration(
            hintText: isPractice
                ? '请输入$label答案...'
                : '输入要点即可（也可先口述回忆，直接点右侧「免打字核对」）',
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(MaoRadius.control)),
            alignLabelWithHint: true,
          ),
          style: TextStyle(fontSize: MaoType.h3, color: ac.textPrimary),
        ),
        const SizedBox(height: 12),
        if (isPractice)
          MJButton(
            label: '保存作答',
            icon: Icons.check_sharp,
            expand: true,
            onPressed: () => _submitTextAnswer(appState),
          )
        else
          Row(
            children: [
              Expanded(
                flex: 3,
                child: MJButton(
                  label: '提交并秒评',
                  icon: Icons.check_sharp,
                  expand: true,
                  onPressed: () => _submitTextAnswer(appState),
                ),
              ),
              const SizedBox(width: MaoSpace.xs),
              Expanded(
                flex: 2,
                child: MJButton(
                  label: '口述核对',
                  kind: MJButtonKind.secondary,
                  expand: true,
                  onPressed: () => _openSubjectiveReview(appState, oral: true),
                ),
              ),
            ],
          ),
        if (!isPractice) ...[
          const SizedBox(height: MaoSpace.xs),
          _buildMultimodalAndSkipBar(appState, showSkip: false),
          _buildDeferredStatusCard(appState, ac),
        ],
      ],
    );
  }

  /// 简答/名解/问答提交：
  /// - 练习模式：仅记录答案；
  /// - 刷题模式：0ms 本地采分点拆解 + 高亮预评，进入自评/可选 AI 精批面板（零等待）。
  void _submitTextAnswer(AppState appState) {
    final answer = _textAnswerController.text.trim();
    if (widget.quizMode == QuizMode.practice) {
      if (answer.isEmpty) return;
      _textAnswerController.clear();
      _recordPracticeAnswer(appState, answer);
      return;
    }
    _openSubjectiveReview(appState, oral: answer.isEmpty);
  }

  void _openSubjectiveReview(AppState appState, {required bool oral}) {
    final q = appState.currentQuestion;
    if (q == null) return;
    final typed = oral ? '' : _textAnswerController.text.trim();
    final eval = SubjectiveGrader.evaluate(
      referenceAnswer: q.correctAnswer,
      userAnswer: typed,
    );
    FocusScope.of(context).unfocus();
    setState(() {
      _subjectiveDraftAnswer = typed;
      _subjectiveEval = eval;
    });
  }

  /// P2 复合材料题共用材料面板：计算当前小题在同组里的序号与总题数。
  Widget _buildCompoundMaterial(
    AppState appState,
    Question question, {
    required bool sideBySide,
  }) {
    final gk = question.groupKey?.trim();
    int? order = question.groupOrder;
    int? total;
    if (gk != null && gk.isNotEmpty) {
      final siblings = appState.quizQuestions
          .where((q) => q.groupKey?.trim() == gk)
          .toList();
      if (siblings.length > 1) {
        total = siblings.length;
        final pos = siblings.indexWhere((q) => q.id == question.id);
        if (pos >= 0) order = pos + 1;
      }
    }
    return CompoundMaterialPanel(
      material: question.material ?? '',
      images: question.images,
      sideBySide: sideBySide,
      collapsed: _materialCollapsed,
      onToggleCollapse: sideBySide
          ? null
          : () => setState(() => _materialCollapsed = !_materialCollapsed),
      groupOrder: order,
      groupTotal: total,
    );
  }

  /// P3 图片遮挡题作答与就地画框区
  Widget _buildImageOcclusionArea(
    AppState appState,
    Question question,
    bool isAnswered,
  ) {
    final stats = appState.currentQuestionStats;
    final attempts = stats['total'] ?? 0;
    final correct = stats['correct'] ?? 0;
    final record = appState.lastAnswerRecord;
    return ImageOcclusionPanel(
      question: question,
      memorizeMode: _memorizeState,
      onCanRateChanged: (canRate) {
        if (_clozeOrOcclusionCanRate != canRate && mounted) {
          setState(() => _clozeOrOcclusionCanRate = canRate);
        }
      },
      isSettled: isAnswered,
      settledIsCorrect: record?.isCorrect ?? false,
      settledRating: appState.committedRatingFor(question.id),
      submitting: _submitting,
      attempts: attempts,
      accuracyPercent: attempts > 0 ? (correct / attempts * 100).round() : 0,
      nextReviewLabel: appState.currentFsrsCard == null
          ? null
          : relativeDayLabel(appState.currentFsrsCard!.nextReviewAt),
      onCommitRating: (rating, isCorrect) =>
          _commitClozeRating(appState, question, rating, isCorrect),
      onSaveBoxes: (boxes) async {
        await appState.updateCurrentQuestionOcclusion(boxes);
      },
    );
  }

  static bool _isComplexMathAnswer(Question? q) {
    if (q == null) return false;
    final ans = q.correctAnswer.trim();
    final title = q.title;
    return ans.contains(r'\begin{') ||
        ans.contains('\n') ||
        ans.length > 45 ||
        (title.contains('(1)') && title.contains('(2)')) ||
        (title.contains('（1）') && title.contains('（2）')) ||
        title.contains('证明');
  }

  /// P3 计算题作答区：支持等价数值/代数表达式/定积分/单位判分 + 多页滑动数学公式键盘 + 草稿纸联动；
  /// 对于复杂矩阵/多步推导/证明题，提供「草稿算完，直接核对解答」免打字对照自评路径。
  Widget _buildCalcInput(AppState appState, AppThemeColors ac) {
    final isPractice = widget.quizMode == QuizMode.practice;
    final isComplex = _isComplexMathAnswer(appState.currentQuestion);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isComplex && !isPractice) ...[
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm,
              vertical: MaoSpace.xs + 2,
            ),
            decoration: BoxDecoration(
              color: ac.infoSoft,
              borderRadius: ac.isTelemetry
                  ? BorderRadius.circular(12)
                  : MaoRadius.smallBorder,
              border: Border.all(
                  color: ac.info.withOpacity(0.35), width: MaoLine.width),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.lightbulb_outline, size: 15, color: ac.info),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '复杂矩阵/多步推导题建议先点「草稿纸」演算，再点「核对参考解答」对照自评',
                    style: MaoType.microStyle
                        .copyWith(color: ac.info, height: 1.45),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: MaoSpace.xs),
        ],
        TextField(
          controller: _textAnswerController,
          // 手机端收起系统输入法避免遮挡公式键盘；Windows/桌面端保留实体键盘与公式按键同时输入
          readOnly: _useMathKeyboard && !_isDesktop,
          showCursor: true,
          keyboardType: (_useMathKeyboard && !_isDesktop)
              ? TextInputType.none
              : const TextInputType.numberWithOptions(
                  signed: true, decimal: true),
          style: MaoType.number(MaoType.h3, weight: FontWeight.w500)
              .copyWith(color: ac.textPrimary),
          decoration: InputDecoration(
            hintText: '输入公式或数值（支持分式、积分上下限、等价代数式）',
            prefixIcon: const Icon(Icons.calculate_outlined, size: 19),
            suffixIcon: IconButton(
              icon: Icon(
                _useMathKeyboard
                    ? Icons.keyboard_outlined
                    : Icons.functions_rounded,
                size: 19,
                color: ac.accent,
              ),
              tooltip: _useMathKeyboard ? '切换系统键盘' : '切回公式键盘',
              onPressed: () {
                setState(() => _useMathKeyboard = !_useMathKeyboard);
                if (_useMathKeyboard) {
                  FocusScope.of(context).unfocus();
                }
              },
            ),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(MaoRadius.control)),
          ),
          onSubmitted: (_) => _submitCalcAnswer(appState),
        ),
        if (_useMathKeyboard) ...[
          const SizedBox(height: MaoSpace.xs),
          MathFormulaKeyboard(
            controller: _textAnswerController,
            onSubmit: () => _submitCalcAnswer(appState),
            onSwitchSystemKeyboard: () =>
                setState(() => _useMathKeyboard = false),
          ),
        ],
        const SizedBox(height: MaoSpace.sm),
        Row(
          children: [
            Expanded(
              flex: 5,
              child: MJButton(
                label: isPractice ? '保存结果' : '提交验算',
                icon: Icons.check_sharp,
                expand: true,
                onPressed: () => _submitCalcAnswer(appState),
              ),
            ),
            if (!isPractice) ...[
              const SizedBox(width: MaoSpace.xs),
              Expanded(
                flex: 4,
                child: MJButton(
                  label: _annotating ? '收起草稿' : '草稿纸',
                  kind: MJButtonKind.secondary,
                  icon: Icons.draw_outlined,
                  expand: true,
                  onPressed: () => _toggleAnnotate(appState),
                ),
              ),
            ],
          ],
        ),
        if (!isPractice) ...[
          const SizedBox(height: MaoSpace.xs),
          MJButton(
            label: '草稿算完，直接核对解答',
            kind: isComplex ? MJButtonKind.primary : MJButtonKind.ghost,
            icon: Icons.fact_check_outlined,
            expand: true,
            onPressed: () => _openSubjectiveReview(appState, oral: true),
          ),
          const SizedBox(height: MaoSpace.xs),
          _buildMultimodalAndSkipBar(appState, showSkip: isComplex),
          _buildDeferredStatusCard(appState, ac),
        ],
      ],
    );
  }

  Widget _buildMultimodalAndSkipBar(
    AppState appState, {
    bool showSkip = false,
  }) {
    final multimodalBtn = MJButton(
      label: '多模态判分',
      kind: MJButtonKind.secondary,
      icon: Icons.document_scanner_outlined,
      dense: true,
      expand: true,
      onPressed: () => _showMultimodalSourceSheet(appState),
    );
    if (!showSkip) return multimodalBtn;
    return Row(
      children: [
        Expanded(child: multimodalBtn),
        const SizedBox(width: MaoSpace.xs),
        Expanded(
          child: MJButton(
            label: '跳过本题',
            kind: MJButtonKind.ghost,
            icon: Icons.skip_next_outlined,
            dense: true,
            expand: true,
            onPressed: () => _skipCurrentQuestion(appState),
          ),
        ),
      ],
    );
  }

  Widget _buildDeferredStatusCard(AppState appState, AppThemeColors ac) {
    final q = appState.currentQuestion;
    final ctx = appState.multimodalContextFor(q?.id);
    if (ctx == null || !ctx.isDeferred || q?.id == null) {
      return const SizedBox.shrink();
    }
    final file = File(ctx.imagePath);
    return Padding(
      padding: const EdgeInsets.only(top: MaoSpace.xs),
      child: MJSurface(
        tone: MJTone.alt,
        padding: const EdgeInsets.all(MaoSpace.sm),
        child: Row(
          children: [
            if (file.existsSync())
              ClipRRect(
                borderRadius: BorderRadius.circular(MaoRadius.small),
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: Image.file(file, fit: BoxFit.cover),
                ),
              )
            else
              Icon(Icons.image_outlined, size: 28, color: ac.info),
            const SizedBox(width: MaoSpace.sm),
            Expanded(
              child: Text(
                '已保存作答图，结算时统一判分',
                style: MaoType.captionStyle.copyWith(color: ac.textPrimary),
              ),
            ),
            TextButton(
              onPressed: () => _showMultimodalSourceSheet(appState),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              child: const Text('替换'),
            ),
            TextButton(
              onPressed: () =>
                  appState.removeDeferredMultimodalSubmission(q!.id!),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: ac.danger,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }

  void _skipCurrentQuestion(AppState appState) {
    if (_submitting) return;
    appState.markCurrentQuestionSkipped();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已跳过本题（不计入 FSRS 复习曲线与错题本）'),
        duration: Duration(milliseconds: 1400),
      ),
    );
    _advanceQuestion(appState);
  }

  Future<void> _showMultimodalSourceSheet(AppState appState) async {
    final q = appState.currentQuestion;
    if (q == null || q.id == null) return;
    if (_annotating) {
      _finishAnnotate(appState);
    }
    final ac = AppThemeColors.of(context);
    final hasStrokes = _anno.strokes.isNotEmpty;
    final choice = await showMaoBottomSheet<String>(
      context: context,
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            MaoSpace.md,
            MaoSpace.md,
            MaoSpace.md,
            MaoSpace.md,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '选择多模态作答来源',
                style: MaoType.h3Style.copyWith(
                  fontWeight: FontWeight.w600,
                  color: ac.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                appState.settings.multimodalGradeTiming ==
                        MultimodalGradeTiming.onSummary
                    ? '当前模式：结算统一判分（提交后自动切下一题）'
                    : '当前模式：即时判分（提交后立刻识图并点评）',
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
              ),
              const SizedBox(height: MaoSpace.sm),
              ListTile(
                leading: Icon(
                  Icons.draw_outlined,
                  color: hasStrokes ? ac.accent : ac.textTertiary,
                ),
                title: const Text('提交当前草稿纸'),
                subtitle: Text(
                  hasStrokes ? '自动白底高对比导出并压缩' : '草稿纸暂无笔迹，请先点「草稿纸」书写',
                ),
                enabled: hasStrokes,
                onTap: () => Navigator.pop(sheetCtx, 'draft'),
              ),
              if (CameraCaptureService.supportsCamera)
                ListTile(
                  leading: Icon(Icons.photo_camera_outlined, color: ac.info),
                  title: const Text('拍照上传纸质草稿'),
                  subtitle: const Text('调用系统相机，自动压缩并留档'),
                  onTap: () => Navigator.pop(sheetCtx, 'camera'),
                ),
              ListTile(
                leading: Icon(Icons.photo_library_outlined, color: ac.info),
                title: const Text('从相册 / 本地文件选图'),
                subtitle: const Text('支持 JPG / PNG 纸质草稿照片'),
                onTap: () => Navigator.pop(sheetCtx, 'gallery'),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    await _submitMultimodalChoice(appState, q, choice);
  }

  Future<void> _submitMultimodalChoice(
    AppState appState,
    Question q,
    String choice,
  ) async {
    final submitIndex = appState.currentQuestionIndex;
    try {
      Uint8List? bytes;
      if (choice == 'draft') {
        bytes = await DraftImageExporter.renderStrokesToJpeg(_anno.strokes);
      } else if (choice == 'camera') {
        bytes = await CameraCaptureService.captureFromCamera();
      } else if (choice == 'gallery') {
        bytes = await CameraCaptureService.pickFromGalleryOrFiles();
      }
      if (bytes == null || !mounted) return;
      final path = await DraftImageExporter.saveNoteAttachmentImage(
        bytes,
        questionId: q.id!,
      );
      if (!mounted) return;
      final stillSameQuestion = appState.currentQuestion?.id == q.id;
      final typed = stillSameQuestion ? _textAnswerController.text.trim() : '';
      if (appState.settings.multimodalGradeTiming ==
          MultimodalGradeTiming.onSummary) {
        appState.queueDeferredMultimodalSubmission(
          questionIndex: submitIndex,
          question: q,
          imageBytes: bytes,
          imagePath: path,
          typedAnswer: typed,
        );
        if (stillSameQuestion) {
          _textAnswerController.clear();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('已保存作答图，结算时统一判分'),
              duration: Duration(milliseconds: 1400),
            ),
          );
          _advanceQuestion(appState);
        }
        return;
      }

      if (stillSameQuestion) {
        _openSubjectiveReview(appState, oral: typed.isEmpty);
      }
      unawaited(
        appState.runInstantMultimodalGrade(
          question: q,
          imageBytes: bytes,
          imagePath: path,
          typedAnswer: typed,
          questionIndex: submitIndex,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('提交作答图失败：$e')),
      );
    }
  }

  void _submitCalcAnswer(AppState appState) {
    final answer = _textAnswerController.text.trim();
    if (answer.isEmpty) return;
    if (widget.quizMode == QuizMode.practice) {
      _textAnswerController.clear();
      _recordPracticeAnswer(appState, answer);
      return;
    }
    // 复杂矩阵/多步推导题不再走 0/1 精确字符串比对，避免少几个汉字或换行即误判红叉
    if (_isComplexMathAnswer(appState.currentQuestion)) {
      _openSubjectiveReview(appState, oral: false);
      return;
    }
    _textAnswerController.clear();
    _handleSubmitAnswer(appState, answer);
  }

  /// P2 Cloze 挖空遮罩闪卡作答区：点击遮罩逐个揭露，四档直通 FSRS。
  Widget _buildClozeCardArea(
    AppState appState,
    Question question,
    bool isAnswered,
  ) {
    final stats = appState.currentQuestionStats;
    final attempts = stats['total'] ?? 0;
    final correct = stats['correct'] ?? 0;
    final record = appState.lastAnswerRecord;
    return ClozeCardPanel(
      question: question,
      memorizeMode: _memorizeState,
      onCanRateChanged: (canRate) {
        if (_clozeOrOcclusionCanRate != canRate && mounted) {
          setState(() => _clozeOrOcclusionCanRate = canRate);
        }
      },
      isSettled: isAnswered,
      settledIsCorrect: record?.isCorrect ?? false,
      settledRating: appState.committedRatingFor(question.id),
      submitting: _submitting,
      attempts: attempts,
      accuracyPercent: attempts > 0 ? (correct / attempts * 100).round() : 0,
      nextReviewLabel: appState.currentFsrsCard == null
          ? null
          : relativeDayLabel(appState.currentFsrsCard!.nextReviewAt),
      onCommitRating: (rating, isCorrect) =>
          _commitClozeRating(appState, question, rating, isCorrect),
    );
  }

  Future<void> _commitClozeRating(
    AppState appState,
    Question question,
    int rating,
    bool isCorrect,
  ) async {
    if (_submitting) return;
    final prevRecord = appState.lastAnswerRecord;
    if (prevRecord != null &&
        appState.committedRatingFor(question.id) == rating) {
      return;
    }
    final idx = appState.currentQuestionIndex;
    _submitting = true;
    final stored = question.correctAnswer.trim().isNotEmpty
        ? question.correctAnswer.trim()
        : '[挖空自评]';
    try {
      await appState.submitAnswer(
        stored,
        isCorrectOverride: isCorrect,
        fsrsRatingOverride: rating,
      );
      if (!mounted) return;
      _applyRatingFeedback(
        appState,
        questionIndex: idx,
        prevIsCorrect: prevRecord?.isCorrect,
        isCorrect: isCorrect,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('提交失败：$e')),
      );
    } finally {
      _submitting = false;
    }
  }

  /// 统一连击与反馈：按每题首答前的基线计算连击，同题改判/重答绝对幂等、绝不刷连击。
  void _applyRatingFeedback(
    AppState appState, {
    required int questionIndex,
    required bool? prevIsCorrect,
    required bool isCorrect,
  }) {
    final nextStreak = appState.currentTrailingCorrectStreak;
    if (_streakCount != nextStreak) {
      setState(() => _streakCount = nextStreak);
    }
    if (prevIsCorrect == null) {
      if (isCorrect) {
        HapticFeedback.lightImpact();
        _playSound('correct.wav', appState);
      } else {
        HapticFeedback.mediumImpact();
        _playSound('wrong.wav', appState);
      }
      return;
    }
    if (prevIsCorrect == isCorrect) {
      HapticFeedback.selectionClick();
    } else if (isCorrect) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.mediumImpact();
    }
  }

  bool _usesSubjectiveGrading(Question q, AppState appState) {
    if (SubjectiveGrader.isSubjectiveType(q.questionType)) return true;
    if (q.questionType == 'calc') {
      return _subjectiveEval != null ||
          _isComplexMathAnswer(q) ||
          appState.multimodalContextFor(q.id) != null ||
          appState.lastAnswerRecord?.userAnswer == '[口述自评]';
    }
    return false;
  }

  Widget _buildSubjectiveGradingArea(
    AppState appState,
    Question question,
    AppThemeColors ac,
  ) {
    final record = appState.lastAnswerRecord;
    final answerText = _subjectiveDraftAnswer ?? record?.userAnswer ?? '';
    final eval = _subjectiveEval ??
        SubjectiveGrader.evaluate(
          referenceAnswer: question.correctAnswer,
          userAnswer: answerText == '[口述自评]' ? '' : answerText,
        );

    final qKey = question.id ?? appState.currentQuestionIndex;
    return SubjectiveGradingPanel(
      questionId: question.id,
      typeLabel: question.typeLabel,
      referenceAnswer: question.correctAnswer,
      userAnswer: answerText == '[口述自评]' ? '' : answerText,
      evalResult: eval,
      aiGrade: appState.subjectiveGradeFor(question.id),
      aiConfigured: appState.settings.isConfigured,
      submitting: _submitting,
      isSettled: record != null,
      settledIsCorrect: record?.isCorrect ?? false,
      settledRating: appState.committedRatingFor(question.id),
      initialChecked: _subjectiveCheckedByQuestion[qKey],
      multimodalContext: appState.multimodalContextFor(question.id),
      onRetryMultimodal: () {
        final mm = appState.multimodalContextFor(question.id);
        if (mm == null) return;
        final file = File(mm.imagePath);
        if (!file.existsSync()) return;
        file.readAsBytes().then((bytes) {
          if (!mounted) return;
          appState.runInstantMultimodalGrade(
            question: question,
            imageBytes: bytes,
            imagePath: mm.imagePath,
            typedAnswer: mm.typedAnswer,
          );
        });
      },
      onOpenNoteWithAnswer: () => _openQuestionNoteDrawer(
        question,
        appState,
        isAnswered: record != null ||
            appState.multimodalContextFor(question.id) != null,
      ),
      onCheckedChanged: (checked) {
        _subjectiveCheckedByQuestion[qKey] = List<bool>.from(checked);
      },
      onCommitRating: (rating, isCorrect) =>
          _commitSubjectiveRating(appState, question, rating, isCorrect),
      onRequestAiGrade: ({required bool background}) {
        final effectiveAnswer = answerText.trim();
        if (effectiveAnswer.isEmpty) return;
        appState.startSubjectiveAiGrade(
          question: question,
          userAnswer: effectiveAnswer,
        );
        if (background) {
          // 后台异步批改模式：先按当前本地推荐档写入 FSRS，立刻切下一题不等待
          final rec = eval.recommendedRating;
          _commitSubjectiveRating(
            appState,
            question,
            rec,
            rec >= 3,
            advanceImmediately: true,
          );
        }
      },
      onApplyAiScore: (rating, passed) =>
          _commitSubjectiveRating(appState, question, rating, passed),
    );
  }

  Future<void> _commitSubjectiveRating(
    AppState appState,
    Question question,
    int rating,
    bool isCorrect, {
    bool advanceImmediately = false,
  }) async {
    if (_submitting) return;
    final prevRecord = appState.lastAnswerRecord;
    if (!advanceImmediately &&
        prevRecord != null &&
        appState.committedRatingFor(question.id) == rating) {
      return;
    }
    final idx = appState.currentQuestionIndex;
    _submitting = true;
    final draft = (_subjectiveDraftAnswer ??
            appState.lastAnswerRecord?.userAnswer ??
            '')
        .trim();
    final mm = appState.multimodalContextFor(question.id);
    final storedAnswer = draft.isNotEmpty
        ? draft
        : (mm != null ? mm.displayAnswer : '[口述自评]');
    try {
      await appState.submitAnswer(
        storedAnswer,
        isCorrectOverride: isCorrect,
        fsrsRatingOverride: rating,
      );
      if (!mounted) return;
      _applyRatingFeedback(
        appState,
        questionIndex: idx,
        prevIsCorrect: prevRecord?.isCorrect,
        isCorrect: isCorrect,
      );
      if (advanceImmediately && !appState.isLastQuestion) {
        _advanceQuestion(appState);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('提交失败：$e')),
      );
    } finally {
      _submitting = false;
    }
  }

  Widget _buildTrueFalseButtons(AppState appState, AppThemeColors ac) {
    final isPractice = widget.quizMode == QuizMode.practice;
    final cur = _practiceAnswersMap[appState.currentQuestionIndex] ?? '';
    void answer(String v) {
      if (isPractice) {
        _recordPracticeAnswer(appState, v);
        return;
      }
      _handleSubmitAnswer(appState, v);
    }

    return QuizTrueFalseButtons(
      practiceSelected: isPractice ? cur : null,
      onTrue: () => answer('对'),
      onFalse: () => answer('错'),
    );
  }

  void _submitFillBlank(AppState appState) {
    // v1.0.2: 填空提交要求所有空填满（与逐空判定一致）
    final texts = _fillBlankControllers.map((c) => c.text.trim()).toList();
    if (texts.any((t) => t.isEmpty)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('还有空未填写')),
      );
      return;
    }
    final answer = texts.join('；');
    for (final c in _fillBlankControllers) {
      c.clear();
    }
    if (widget.quizMode == QuizMode.practice) {
      // v1.0.2 统一重构：练习只记录答案
      _recordPracticeAnswer(appState, answer);
      return;
    }
    _handleSubmitAnswer(appState, answer);
  }

  /// v1.0.2 设计审查修复：练习答案记录 5 处复制粘贴收敛为单方法
  void _recordPracticeAnswer(AppState appState, String answer) {
    setState(() {
      _practiceAnswersMap[appState.currentQuestionIndex] = answer;
      _syncPracticeSheet(appState);
    });
  }

  Future<void> _handleSubmitAnswer(AppState appState, String answer) async {
    if (_submitting) return; // v1.0.2 修复：双击防重
    final prevRecord = appState.lastAnswerRecord;
    final idx = appState.currentQuestionIndex;
    _submitting = true;
    try {
      await appState.submitAnswer(answer);
      if (!mounted) return;
      final record = appState.lastAnswerRecord;
      if (record != null) {
        _applyRatingFeedback(
          appState,
          questionIndex: idx,
          prevIsCorrect: prevRecord?.isCorrect,
          isCorrect: record.isCorrect,
        );
      }
      final hasLocalAnalysis =
          (appState.currentQuestion?.analysis?.trim().isNotEmpty ?? false);
      if (record != null &&
          record.isCorrect &&
          !appState.isLastQuestion &&
          appState.settings.autoAdvanceOnCorrect &&
          !(appState.settings.autoShowLocalAnalysis && hasLocalAnalysis)) {
        // v1.0.2 修复：延迟自动跳题前比对题号，
        // 用户在窗口内手动跳题或展开本地解析时不重复跳转
        // v1.0.2 UI 审查修复：600 → 800ms，给答案反馈留足节奏
        final answeredIndex = appState.currentQuestionIndex;
        await Future.delayed(const Duration(milliseconds: 800));
        if (mounted &&
            appState.currentQuestionIndex == answeredIndex &&
            !_showLocalAnalysis &&
            !_showAnalysis &&
            !_modalOpen &&
            !_annotating) {
          _advanceQuestion(appState);
        }
      }
    } catch (e) {
      // v1.0.2 完善：提交异常（如数据库写入失败）不崩溃页面，提示后重试
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('提交失败：$e')),
      );
    } finally {
      _submitting = false;
    }
  }

  void _playSound(String asset, AppState appState) {
    if (!appState.settings.soundEnabled) return;
    try {
      unawaited(_audioPlayer.play(AssetSource(asset)).catchError((_) {}));
    } catch (_) {}
  }

  /// 渲染带数学公式支持的答案对比行（解决计算题提交后显示原始 `\int`/`\,dx` 源码问题）。
  Widget _buildAnswerFeedbackLine(
    String prefix,
    String value, {
    required bool isCalc,
    required TextStyle style,
  }) {
    final hasFormulaToken = isCalc ||
        value.contains(r'\') ||
        value.contains('^') ||
        value.contains('_') ||
        value.contains('∫') ||
        value.contains('∑');
    final spans = hasFormulaToken && !MathTextRenderer.containsMath(value)
        ? MathTextRenderer.buildFormulaSpans(value, style)
        : MathTextRenderer.buildInlineSpans(value, style);
    return Text.rich(
      TextSpan(
        style: style,
        children: [TextSpan(text: prefix), ...spans],
      ),
    );
  }

  Future<void> _openQuestionNoteDrawer(
    Question question,
    AppState appState, {
    bool isAnswered = true,
  }) async {
    final qid = question.id;
    if (qid == null) return;
    final matchedBank =
        appState.banks.where((b) => b.id == question.bankId).firstOrNull;
    final mm = appState.multimodalContextFor(qid);
    final lastRec = appState.lastAnswerRecord;
    final defaultAns = mm?.displayAnswer ??
        (lastRec?.questionId == qid ? lastRec?.userAnswer : null);
    final defaultCorrect = mm?.committedIsCorrect ??
        mm?.header?.passed ??
        (lastRec?.questionId == qid ? lastRec?.isCorrect : null);
    final defaultGrade = mm?.header?.body ?? mm?.gradeFeedback;
    _modalOpen = true;
    try {
      final saved = await showQuestionNoteDrawer(
        context: context,
        question: question,
        initialNote: _currentQuestionNote,
        initialStars: _currentQuestionNoteStars,
        bankName: matchedBank?.name,
        bankSubject: matchedBank?.subject,
        revealAnswerByDefault: isAnswered,
        defaultAnswerImagePath: mm?.imagePath,
        defaultUserAnswer: defaultAns,
        defaultGradeSummary: defaultGrade,
        defaultIsCorrect: defaultCorrect,
        onSave: (note, stars) async {
          await DatabaseService.instance.saveQuestionNoteWithMeta(
            qid,
            note,
            stars: stars,
          );
          if (mounted && _lastQuestionId == qid) {
            setState(() {
              _currentQuestionNote = note;
              _currentQuestionNoteStars = note.trim().isEmpty ? 0 : stars;
            });
          }
        },
      );
      if (saved != null && mounted && _lastQuestionId == qid) {
        setState(() {
          _currentQuestionNote = saved.content;
          _currentQuestionNoteStars =
              saved.content.trim().isEmpty ? 0 : saved.stars;
        });
      }
    } finally {
      _modalOpen = false;
      if (mounted && !_focusInEditable()) {
        _quizShortcutFocus.requestFocus();
      }
    }
  }

  Future<void> _showEditDialog(BuildContext context, AppState appState) async {
    final q = appState.currentQuestion;
    if (q == null) return;
    _modalOpen = true;
    try {
      await showMaoDialog(
        context: context,
        builder: (ctx) => QuestionEditDialog(
          question: q,
          onSave: (r) async {
            await appState.saveQuestionEdits(
              q,
              title: r.title,
              answer: r.answer,
              type: r.type,
              images: r.images,
              analysis: r.analysis,
              resetRecords: r.resetRecords,
            );
            if (r.resetRecords) return;
            // v1.0.2 设计审查修复：已作答题目修改答案后按新答案重判，
            // 否则判定显示与落库记录脱节（仅当编辑的是当前仍在展示的题）
            if (appState.currentQuestion?.id == q.id) {
              await appState.rejudgeCurrentAnswerAfterEdit();
            }
          },
        ),
      );
    } finally {
      _modalOpen = false;
    }
  }

  void _showAnswerSheet(
      BuildContext context, AppState appState, AppThemeColors ac) {
    _modalOpen = true;
    // 用户反馈两件事，一起处理：
    //   ① 「答题卡页面应该折叠，只有用户点开才展示完整答题卡」——默认只占屏幕
    //      下半部分（折叠态），可上拖展开；
    //   ② 「无法上下滑动来选择题目」——此前弹层里直接放 AnswerSheetWidget
    //      （内部是 Wrap，不滚动），50 题超出默认高度后被裁掉且滑不动。
    // 改用 DraggableScrollableSheet + 可滚动内容：折叠展开都顺，题目全可见。
    showMaoBottomSheet(
      context: context,
      isScrollControlled: true,
      // 平板适配：弹窗限宽居中
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      builder: (sheetContext) => DraggableScrollableSheet(
        initialChildSize: 0.42,
        minChildSize: 0.28,
        maxChildSize: 0.92,
        expand: false,
        builder: (context, scrollController) => SingleChildScrollView(
          controller: scrollController,
          child: AnswerSheetWidget(
            answers: _practiceAnswers,
            currentIndex: appState.currentQuestionIndex,
            onJumpTo: (i) {
              Navigator.pop(sheetContext);
              // v1.0.2 设计审查修复：单次跳转替代 while 逐题循环
              appState.jumpToQuestion(i);
              _scrollToTop();
            },
          ),
        ),
      ),
    ).then((_) => _modalOpen = false);
  }

  /// v1.0.2 统一重构：同步练习答题卡状态（已答/未答）
  void _syncPracticeSheet(AppState appState) {
    final i = appState.currentQuestionIndex;
    if (i < _practiceAnswers.length) {
      _practiceAnswers[i].answered = _practiceAnswersMap.containsKey(i);
    }
  }

  /// v1.0.2 统一重构：末题左滑处理
  /// - normal：结束会话（落统计）进小结页，与「完成刷题」按钮同路径同结局
  /// - memorize：背题零落库，直接回首页
  /// - practice：触发提交确认
  Future<void> _handleFinishSwipe(AppState appState) async {
    if (widget.quizMode == QuizMode.memorize) {
      // v1.0.2 设计审查修复：末题左滑不走 endSession/abortSession，
      // 此处显式复位 skipFSRS（生命周期收口，防泄漏到下一会话）
      context.read<AppState>().skipFSRS = false;
      if (!mounted) return;
      Navigator.pop(context);
      return;
    }
    if (widget.quizMode == QuizMode.practice) {
      _showSubmit(appState);
      return;
    }
    // 交互#9：左滑与按钮结局一致——同样落库进小结页，不再半路直接 pop
    await _handleEndSession(appState);
  }

  void _advanceQuestion(AppState appState) {
    if (appState.isLastQuestion) {
      // v1.0.2 统一重构：最后一题继续左滑 = 完成
      _handleFinishSwipe(appState);
      return;
    }
    _questionSlideDir = 1;
    _showAnalysis = false;
    _showManualAnalysis = false;
    _showLocalAnalysis = false;
    appState.nextQuestion();
    _scrollToTop();
  }

  /// 切题回顶：渐进归顶与切题过渡同节奏（瞬移会在滑动切换中「跳」一下）；
  /// 系统「减弱动态效果」时照常瞬时落位
  void _scrollToTop() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: MaoMotion.effective(context, MaoMotion.fast),
      curve: MaoMotion.standard,
    );
  }

  /// 上一题（滑动/按钮/键盘共用）：清解析与追问残留后回退，同样渐进归顶
  void _gotoPrevious(AppState appState) {
    if (_submitting || !appState.hasPrevious) return;
    _questionSlideDir = -1;
    _showAnalysis = false;
    _showManualAnalysis = false;
    _showLocalAnalysis = false;
    appState.previousQuestion();
    _scrollToTop();
  }

  /// 判定结果块的出现/更新过渡（P0-1）：淡入 + 0.98→1 微放大落位。
  /// 键随判定内容变化——重新作答后新块演入，不硬切。
  ///
  /// 走组件库的 [MJSwitchFade] 而不是 AnimatedSwitcher：后者交叉淡入会让新旧两块
  /// 同帧并存（本题区很高，重叠一眼可见），且不同高度的结果块之间会跳变。
  /// 这里保留 animateSize——一次作答才发生一次，高度平滑是值得的。
  Widget _resultSwitch({required Key key, required Widget child}) {
    return MJSwitchFade(
      switchKey: key,
      scaleFrom: 0.98,
      slideDistance: 4,
      animateSize: true,
      // 键盘提交同样走零动画（见 _markInstantMotion）
      duration:
          _instantMotion ? Duration.zero : MaoMotion.contentSwap,
      // 引导锚点：新手引导「刷题」那章指向判定结果块
      child: GuideAnchor(id: GuideAnchorIds.quizResult, child: child),
    );
  }

  Widget _buildAnsweredResult(
      AppState appState, Question question, AppThemeColors ac) {
    final qt = question.questionType;
    // v1.0.2 UI 审查修复：对/错反馈统一用语义色 success(绿)/danger(红)，
    // 原 tertiary/error 在部分主题下呈现粉紫/橙，与"绿对红错"心智不符
    if (qt == 'fill_blank' || qt == 'true_false' || qt == 'calc') {
      final lastRecord = appState.lastAnswerRecord;
      final userAnswer = lastRecord?.userAnswer ?? '';
      final correctAnswer = question.correctAnswer;
      final isCorrect = lastRecord?.isCorrect ?? false;

      final result = Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isCorrect ? ac.successContainer : ac.dangerContainer,
          borderRadius: BorderRadius.circular(MaoRadius.control),
          border: Border.all(color: isCorrect ? ac.success : ac.danger),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(isCorrect ? Icons.check_circle : Icons.cancel,
                    color: isCorrect ? ac.success : ac.danger, size: 20),
                const SizedBox(width: 8),
                Text(isCorrect ? '回答正确' : '回答错误',
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: MaoType.h3,
                        color: isCorrect ? ac.success : ac.danger)),
              ],
            ),
            const SizedBox(height: 10),
            if (qt == 'fill_blank' || qt == 'calc') ...[
              _buildAnswerFeedbackLine(
                '你的答案: ',
                userAnswer,
                isCalc: qt == 'calc',
                style: TextStyle(
                  fontSize: MaoType.body,
                  color: isCorrect ? ac.success : ac.danger,
                ),
              ),
              if (!isCorrect) ...[
                const SizedBox(height: 4),
                _buildAnswerFeedbackLine(
                  '正确答案: ',
                  correctAnswer,
                  isCalc: qt == 'calc',
                  style: TextStyle(
                    fontSize: MaoType.body,
                    fontWeight: FontWeight.bold,
                    color: ac.success,
                  ),
                ),
              ],
            ],
            if (qt == 'true_false') ...[
              Text(
                  '你选择了: ${(QuizService.normalizeTrueFalse(userAnswer) ?? userAnswer) == "对" ? "✓ 正确" : "✗ 错误"}',
                  style: TextStyle(
                      fontSize: MaoType.body,
                      color: isCorrect ? ac.success : ac.danger)),
              if (!isCorrect)
                Text(
                    '正确答案: ${(QuizService.normalizeTrueFalse(correctAnswer) ?? correctAnswer) == "对" ? "✓ 正确" : "✗ 错误"}',
                    style: TextStyle(
                        fontSize: MaoType.body,
                        fontWeight: FontWeight.bold,
                        color: ac.success)),
            ],
          ],
        ),
      );
      return _resultSwitch(
        key: ValueKey('judged-$isCorrect-$userAnswer'),
        child: result,
      );
    }
    return _buildAnsweredOptions(appState, question, ac);
  }

  Widget _buildAnsweredOptions(
      AppState appState, Question question, AppThemeColors ac) {
    final lastRecord = appState.lastAnswerRecord;
    final userAnswer = lastRecord?.userAnswer ?? '';
    final correctAnswer = question.correctAnswer.toUpperCase().trim();
    final isMulti = question.questionType == 'multi_choice';
    final userNorm = normalizeChoiceAnswer(userAnswer).toUpperCase().trim();
    final correctNorm = normalizeChoiceAnswer(correctAnswer).toUpperCase().trim();
    final userAnswers = isMulti
        ? userNorm.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet()
        : {userNorm};
    final correctAnswers = isMulti
        ? correctNorm.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet()
        : {correctNorm};

    final options = question.options;
    if (options.isEmpty) return const SizedBox.shrink();

    // 复用 QuizOptionRow（P0-1）：判定着色由 AnimatedContainer 过渡，
    // 与未答态同形状（22px 方角徽标），答前答后不再 26px 圆徽标 ⇄ 方徽标跳变；
    // 对/错判定着色统一走 ac.success/ac.danger（正确项绿勾、误选项红叉）
    final optionWidgets = options.asMap().entries.map((entry) {
      final idx = entry.key;
      final label = String.fromCharCode(65 + idx);
      final isCorrect = correctAnswers.contains(label);
      final isUserWrong = !isCorrect && userAnswers.contains(label);

      return QuizOptionRow(
        label: label,
        text: entry.value,
        images: question.images,
        selected: false,
        state: isCorrect
            ? QuizOptionState.correct
            : isUserWrong
                ? QuizOptionState.wrong
                : QuizOptionState.answered,
        onTap: null,
      );
    }).toList();
    return _arrangeOptionWidgets(optionWidgets);
  }

  Widget _buildResultFeedback(
      AppState appState, Question question, AppThemeColors ac) {
    final lastRecord = appState.lastAnswerRecord;
    if (lastRecord == null) return const SizedBox.shrink();
    final correct = question.correctAnswer;
    final user = lastRecord.userAnswer;
    final isChoice = question.questionType == 'single_choice' ||
        question.questionType == 'multi_choice';
    final isMulti = question.questionType == 'multi_choice';
    final shuffle = isChoice ? appState.optionShuffleFor(question) : null;
    final displayCorrect = (shuffle != null && shuffle.isShuffled)
        ? shuffle.originalAnswerToDisplay(correct, isMulti: isMulti)
        : correct;
    final displayUser = (shuffle != null && shuffle.isShuffled && user != null)
        ? shuffle.originalAnswerToDisplay(user, isMulti: isMulti)
        : (user ?? '');
    DebugLogService.instance.logResultFeedback(displayCorrect, user ?? 'null');
    return _resultSwitch(
      key: ValueKey('feedback-${lastRecord.isCorrect}-$user'),
      child: QuizResultFeedback(
        correctAnswer: displayCorrect,
        userAnswer: displayUser,
        isCorrect: lastRecord.isCorrect,
      ),
    );
  }

  /// v1.28.1 新生引导：跳转设置页配置 API Key，返回后刷新解析区
  Future<void> _openSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => const SettingsScreen(group: SettingsGroup.ai)),
    );
    if (mounted) setState(() {});
  }

  /// 统一解析区：将「本地解析」与「AI 解析」合并为单一入口按钮。
  /// - 优先展示本地解析（0 Token、瞬时打开），卡片底部附「使用 AI 深度解析」轻量升阶入口；
  /// - 无本地解析时，点击「查看解析」直接回退调用 AI 解析。
  Widget _buildShuffleMappingNote(String hint, AppThemeColors ac) =>
      ShuffleMappingNote(hint: hint);

  Widget _buildUnifiedAnalysisSection(
      AppState appState, Question question, AppThemeColors ac) {
    final localText = question.analysis?.trim() ?? '';
    final hasLocal = localText.isNotEmpty;
    final localOpen = hasLocal &&
        (appState.settings.autoShowLocalAnalysis || _showLocalAnalysis);
    final aiRequested = _showAnalysis ||
        appState.currentAnalysis != null ||
        appState.analysisLoading;

    if (!localOpen && !aiRequested) {
      return SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          icon: const Icon(Icons.visibility_outlined, size: 18),
          label: const Text('查看解析'),
          onPressed: () {
            if (hasLocal) {
              setState(() => _showLocalAnalysis = true);
            } else {
              setState(() {
                _showAnalysis = true;
                _showManualAnalysis = true;
              });
              appState.showAnalysis();
            }
          },
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hasLocal)
          MJCollapse(
            expanded: localOpen,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: MJSurface(
                padding: const EdgeInsets.all(MaoSpace.sm + 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.menu_book_outlined,
                            color: ac.accent, size: 19),
                        const SizedBox(width: 8),
                        Text(
                          '本地解析',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: MaoType.h3,
                            color: ac.accent,
                          ),
                        ),
                        const Spacer(),
                        if (!appState.settings.autoShowLocalAnalysis)
                          IconButton(
                            icon: Icon(Icons.visibility_off_outlined,
                                size: 18, color: ac.textSecondary),
                            tooltip: '收起本地解析',
                            visualDensity: VisualDensity.compact,
                            onPressed: () =>
                                setState(() => _showLocalAnalysis = false),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (appState.optionShuffleFor(question)?.isShuffled ==
                        true) ...[
                      _buildShuffleMappingNote(
                        appState.optionShuffleFor(question)!.mappingHint(),
                        ac,
                      ),
                      const SizedBox(height: 6),
                    ],
                    MjRichQuestionText(
                      text: localText,
                      images: question.images,
                      textBuilder: (context, t) => AiResponseWidget(text: t),
                    ),
                    if (!aiRequested) ...[
                      const SizedBox(height: MaoSpace.xs),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          icon: const Icon(Icons.auto_awesome, size: 15),
                          label: const Text('使用 AI 深度解析'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            foregroundColor: ac.accent,
                          ),
                          onPressed: () {
                            setState(() {
                              _showAnalysis = true;
                              _showManualAnalysis = true;
                            });
                            appState.showAnalysis();
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        if (aiRequested) ...[
          _buildAnalysisArea(appState, question, ac),
          if (appState.currentAnalysis != null) ...[
            const SizedBox(height: 4),
            _buildRegenerateButton(appState, ac),
          ],
        ],
      ],
    );
  }

  Widget _buildRegenerateButton(AppState appState, AppThemeColors ac) {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.refresh, size: 16),
        label: const Text('重新生成解析', style: TextStyle(fontSize: MaoType.body)),
        style: OutlinedButton.styleFrom(
          foregroundColor: ac.textSecondary,
          padding: const EdgeInsets.symmetric(vertical: 8),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(MaoRadius.small)),
        ),
        onPressed: () {
          // v1.0.2: API 未配置拦截重新生成
          if (!appState.settings.isConfigured) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                  content: const Text('请先在设置中配置 API Key 后再查看解析。'),
                  backgroundColor: AppThemeColors.of(context).warning,
                  action:
                      SnackBarAction(label: '去设置', onPressed: _openSettings)),
            );
            return;
          }
          appState.regenerateAnalysis();
        },
      ),
    );
  }

  Widget _buildAnalysisArea(
      AppState appState, Question question, AppThemeColors ac) {
    final lastRecord = appState.lastAnswerRecord;
    final isCorrect = lastRecord?.isCorrect ?? false;
    final bool noKey = !appState.settings.isConfigured;
    // 题目自带解析（示例题库每题都有）：无 Key 时也能看，_loadAnalysis 会回落到它
    final bool hasBuiltin = (question.analysis?.trim() ?? '').isNotEmpty;

    if (isCorrect && !_showManualAnalysis) {
      // 答对后默认折叠解析；点卡片才展示。
      // 注意：只有「既没 Key、又没有自带解析」时才拦截——此前这里无条件要求 Key，
      // 导致无 Key 用户在示例题库里答对题、点开解析却被拦（而答错时同一份自带解析
      // 能正常显示），与 _loadAnalysis 的回落逻辑及产品承诺都矛盾。
      return _analysisTransition(
        expanded: false,
        child: QuizViewAnalysisCard(
          exampleOnly: noKey && hasBuiltin,
          onTap: () {
            if (noKey && !hasBuiltin) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                    content: const Text('请先在设置中配置 API Key 后再查看解析。'),
                    backgroundColor: AppThemeColors.of(context).warning,
                    action:
                        SnackBarAction(label: '去设置', onPressed: _openSettings)),
              );
              return;
            }
            setState(() => _showManualAnalysis = true);
            appState.showAnalysis();
          },
        ),
      );
    }

    return _analysisTransition(
      expanded: true,
      child: MJSurface(
        padding: const EdgeInsets.all(MaoSpace.sm + 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.psychology_outlined, color: ac.accent, size: 20),
                const SizedBox(width: 8),
                Text(noKey ? '示例解析' : 'AI解析',
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: MaoType.h3,
                        color: ac.accent)),
                const Spacer(),
                if (appState.analysisLoading)
                  const MaoLinearIndeterminate(width: 36, height: 2),
              ],
            ),
            const SizedBox(height: 10),
            if (appState.optionShuffleFor(question)?.isShuffled == true) ...[
              _buildShuffleMappingNote(
                appState.optionShuffleFor(question)!.mappingHint(),
                ac,
              ),
              const SizedBox(height: 8),
            ],
            if (appState.currentAnalysis != null) ...[
              // v12 配图：解析里的图随文本段内联（文本仍走原 markdown 渲染）
              MjRichQuestionText(
                text: appState.currentAnalysis!,
                images: appState.currentQuestion?.images ?? const [],
                textBuilder: (context, t) => AiResponseWidget(text: t),
              ),
              if (appState.analysisLoading) ...[
                const SizedBox(height: MaoSpace.xxs),
                const MaoBlinkCursor(),
              ],
            ] else if (appState.analysisLoading)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('正在生成AI解析',
                      style: TextStyle(
                          color: ac.textSecondary, fontSize: MaoType.body)),
                  const SizedBox(width: MaoSpace.xs),
                  const MaoBlinkCursor(),
                ],
              )
            else ...[
              // v1.28.1 新生引导：无 Key 且无自带解析 → 引导去配置，而不是裸错误
              Text('配置 API Key 后，这里会显示 AI 逐题讲解\n（题眼破题 · 关键词高亮 · 追问）。',
                  style: TextStyle(
                      color: ac.textSecondary, fontSize: MaoType.body)),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                icon: const Icon(Icons.settings, size: 16),
                label: const Text('去设置'),
                onPressed: _openSettings,
              ),
            ],
            if (appState.currentAnalysis != null &&
                appState.currentAnalysis!.isNotEmpty) ...[
              const SizedBox(height: MaoSpace.sm + 2),
              const Divider(),
              const SizedBox(height: MaoSpace.xs),
              // v1.28：追问改为独立全屏对话页（旧版嵌在解析卡里空间局促）
              _buildChatEntry(appState, ac),
            ],
          ],
        ),
      ),
    );
  }

  /// P0-2 解析展开过渡：折叠卡 ↔ 解析面板互换处补展开动画——
  /// AnimatedSize 平滑高度（ClipRect 裁住动画中的溢出），内容淡入；
  /// 淡入的键随展开态变化，展开瞬间重新演入而不是带着旧透明度
  Widget _analysisTransition({required bool expanded, required Widget child}) {
    return ClipRect(
      child: AnimatedSize(
        duration: MaoMotion.effective(context, MaoMotion.normal),
        curve: MaoMotion.standard,
        alignment: Alignment.topCenter,
        child: MJSwitchFade(
          switchKey: expanded,
          animateSize: false,
          slideDistance: 4,
          duration: MaoMotion.normal,
          child: child,
        ),
      ),
    );
  }

  /// AI 对话入口（v1.28）：进入独立全屏对话页
  ///
  /// 旧版把追问聊天嵌在解析卡内，空间局促、要滚很久才看得到。
  /// 现在解析卡下方只放一个入口，点进去是全屏对话页。
  Widget _buildChatEntry(AppState appState, AppThemeColors ac) {
    final count = appState.followUpHistory.length;
    final hasHistory = count > 0;
    return Material(
      color: ac.surface,
      borderRadius: MaoRadius.controlBorder,
      child: InkWell(
        borderRadius: MaoRadius.controlBorder,
        onTap: () async {
          if (!appState.settings.isConfigured) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                  content: const Text('请先在设置中配置 API Key 后再追问。'),
                  backgroundColor: ac.warning,
                  action:
                      SnackBarAction(label: '去设置', onPressed: _openSettings)),
            );
            return;
          }
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const AiChatScreen()),
          );
          if (mounted) setState(() {}); // 返回后刷新入口上的历史条数
        },
        child: Container(
          padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm + 2, vertical: MaoSpace.sm + 2),
          decoration: BoxDecoration(
            borderRadius: MaoRadius.controlBorder,
            border: Border.all(color: ac.border, width: MaoShadow.hairline),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: ac.accentSoft,
                  borderRadius: MaoRadius.smallBorder,
                ),
                child: Icon(Icons.forum_outlined, size: 18, color: ac.accent),
              ),
              const SizedBox(width: MaoSpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('向 AI 追问',
                        style: MaoType.h3Style
                            .copyWith(color: ac.textPrimary, fontSize: 15)),
                    const SizedBox(height: 2),
                    Text(
                      hasHistory ? '已有 $count 条对话记录' : '没看懂？直接问，对话式讲解',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded,
                  size: 20, color: ac.textTertiary),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(AppState appState, AppThemeColors ac) {
    // v1.0.2 统一重构：练习模式底部栏（自由跳题 + 提交练习）
    if (widget.quizMode == QuizMode.practice) {
      final answered = _practiceAnswersMap.length;
      final total = appState.quizQuestions.length;
      return Container(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
        decoration: BoxDecoration(
          color: ac.background,
          border: Border(
            top: BorderSide(color: ac.border, width: MaoLine.width),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_ios, size: 18),
                  onPressed: appState.hasPrevious
                      ? () => _gotoPrevious(appState)
                      : null,
                ),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: List.generate(total, (i) {
                        final cur = i == appState.currentQuestionIndex;
                        final ans = _practiceAnswersMap.containsKey(i);
                        return GestureDetector(
                          onTap: () {
                            // v1.0.2 设计审查修复：单次跳转替代 while 循环
                            if (_submitting) return;
                            appState.jumpToQuestion(i);
                            _scrollToTop();
                          },
                          child: Container(
                            width: 26,
                            height: 26,
                            margin: const EdgeInsets.symmetric(horizontal: 1.5),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: cur
                                  ? ac.accent
                                  : ans
                                      ? ac.accent.withOpacity(0.35)
                                      : ac.surfaceAlt,
                              border: cur
                                  ? Border.all(color: ac.onAccent, width: 2)
                                  : null,
                            ),
                            child: Center(
                              child: Text('${i + 1}',
                                  style: TextStyle(
                                      fontSize: MaoType.micro,
                                      fontWeight: cur
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                      color:
                                          cur ? ac.onAccent : ac.textPrimary)),
                            ),
                          ),
                        );
                      }),
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.arrow_forward_ios, size: 18),
                  onPressed: !appState.isLastQuestion
                      ? () {
                          if (_submitting) return;
                          appState.nextQuestion();
                          _scrollToTop();
                        }
                      : null,
                ),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              // 引导锚点：新手引导「刷题」那章的提交
              child: GuideAnchor(
                id: GuideAnchorIds.quizSubmit,
                child: FilledButton.icon(
                  icon: const Icon(Icons.assignment_turned_in),
                  label: Text('提交练习 ($answered/$total)'),
                  onPressed: () => _showSubmit(appState),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(MaoSpace.md),
      decoration: BoxDecoration(
        color: ac.background,
        // 精密暗色：底栏与内容的分隔用一条发丝线，不用投影
        border: Border(top: BorderSide(color: ac.border, width: MaoLine.width)),
      ),
      child: appState.isLastQuestion
          ? GuideAnchor(
              // 引导锚点：新手引导「刷题」那章的最后一步
              id: GuideAnchorIds.quizEnd,
              child: MJButton(
                expand: true,
                label: widget.quizMode == QuizMode.memorize
                    ? '回到首页'
                    : '完成刷题，查看小结',
                onPressed: () {
                  if (widget.quizMode == QuizMode.memorize) {
                    _handleExit(appState);
                  } else {
                    _handleEndSession(appState);
                  }
                },
              ),
            )
          : Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: Icon(
                        _inErrorBook ? Icons.bookmark : Icons.bookmark_border,
                        size: 17),
                    // v1.0.2 UI 审查修复：单行不换行 + 紧凑内边距（竖排问题）
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(_inErrorBook ? '已收藏' : '错题本',
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: MaoType.body)),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () async {
                      final q = appState.currentQuestion;
                      if (q?.id != null) {
                        final qid = q!.id!;
                        await appState.toggleErrorBook(qid);
                        if (!mounted) return;
                        final inBook = await appState.isInErrorBook(qid);
                        if (!mounted || appState.currentQuestion?.id != qid) {
                          return;
                        }
                        setState(() => _inErrorBook = inBook);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 10),
                if (appState.hasPrevious) ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.arrow_back, size: 18),
                      label: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('上一题',
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: MaoType.body)),
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ac.textSecondary,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () => _gotoPrevious(appState),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  // 引导锚点：新手引导「刷题」那章的下一题
                  child: GuideAnchor(
                    id: GuideAnchorIds.quizNext,
                    child: ElevatedButton(
                      onPressed: () {
                        if (_submitting) return; // 提交期间禁切题
                        _advanceQuestion(appState);
                      },
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        visualDensity: VisualDensity.compact,
                      ),
                      child: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('下一题',
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: MaoType.h3)),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  /// v1.0.2 统一重构：练习提交确认弹窗（对齐里程碑文案：确认提交 (已选 X 题)）
  void _showSubmit(AppState appState) {
    if (_practiceSubmitted) return;
    if (_modalOpen) return; // v1.0.2 设计审查修复：弹窗防重
    final total = appState.quizQuestions.length;
    final answered = _practiceAnswersMap.length;
    _modalOpen = true;
    showMaoDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('确认提交 (已选 $answered 题)'),
        content: Text(
            '共$total题，已答$answered题，未答${total - answered}题。\n\n提交后将无法修改，确定提交？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('继续检查')),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _submitPractice(appState);
            },
            child: const Text('确认提交'),
          ),
        ],
      ),
    ).then((_) => _modalOpen = false);
  }

  /// v1.0.2 统一重构：练习批量批改 → 结果页（零落库，纯判定）
  void _submitPractice(AppState appState) {
    if (_practiceSubmitted) return;
    _practiceSubmitted = true;
    _practiceTimer?.cancel();
    // 记住本页路由：交卷可能发生在答题卡/AI 追问/设置等路由之上，
    // 直接 pushReplacement 会替换栈顶而不是本页，留下已交卷的僵尸答题页。
    final practiceRoute = ModalRoute.of(context);
    final nav = Navigator.of(context);
    final qs = appState.quizQuestions;
    int correct = 0, wrong = 0, blank = 0;
    final wrongList = <Map<String, dynamic>>[];
    // v1.0.2 七项改进：复盘答题卡状态（已答 + 判定结果）
    final answerStates = List<PracticeAnswerState>.generate(qs.length, (i) {
      final ua = _practiceAnswersMap[i];
      final st = PracticeAnswerState();
      st.answered = ua != null && ua.isNotEmpty;
      if (st.answered) st.correct = QuizService.judgeAnswer(qs[i], ua!);
      return st;
    });
    for (int i = 0; i < qs.length; i++) {
      final ua = _practiceAnswersMap[i];
      if (ua == null || ua.isEmpty) {
        blank++;
        continue;
      }
      if (QuizService.judgeAnswer(qs[i], ua)) {
        correct++;
      } else {
        wrong++;
        wrongList.add({'idx': i, 'q': qs[i], 'ua': ua});
      }
    }
    Future.delayed(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      // 等 400ms 再收口：若交卷由提交确认框触发，此时弹窗已关闭；
      // 若计时器在 AI 追问/设置页上触发，先弹回本页再替换，结果页才不会
      // 顶掉那些路由、把 QuizScreen 留在栈底。
      if (practiceRoute != null && !practiceRoute.isCurrent) {
        nav.popUntil((r) => r == practiceRoute);
      }
      if (!mounted) return;
      final acc =
          qs.isNotEmpty ? (correct / qs.length * 100).toStringAsFixed(1) : '0';
      final optionShuffles = <int, OptionShuffleMap>{
        for (var i = 0; i < qs.length; i++)
          if (appState.optionShuffleFor(qs[i])?.isShuffled == true)
            i: appState.optionShuffleFor(qs[i])!,
      };
      nav.pushReplacement(
        MaterialPageRoute(
          builder: (_) => PracticeResultScreen(
            correct: correct,
            wrong: wrong,
            blank: blank,
            total: qs.length,
            accuracy: acc,
            elapsedSeconds: _elapsedSeconds.value,
            timing: widget.practiceTiming ?? PracticeTiming.untimed,
            durationMinutes: widget.practiceDurationMinutes,
            wrongList: wrongList,
            questions: qs,
            answers: _practiceAnswersMap,
            // v1.0.2 七项改进：复盘答题卡
            answerStates: answerStates,
            optionShuffles: optionShuffles,
          ),
        ),
      );
    });
  }

  /// v1.0.2 设计审查修复：结束会话防重（_ending 标志）+ 保存失败提示重试/放弃
  /// （此前双击会因会话已 reset 抛未捕获 StateError）
  Future<void> _handleEndSession(AppState appState) async {
    if (_ending) return;
    if (_submitting) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('正在提交判分，请稍候…'),
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    _ending = true;
    try {
      final skippedCount = appState.skippedQuestionCount;
      final session = await appState.endSession();
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => SessionSummaryScreen(
            session: session,
            skippedCount: skippedCount,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final retry = await showMaoDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('保存失败'),
          content: Text('会话保存失败：$e\n\n可重试保存，或放弃本次进度。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('放弃')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('重试')),
          ],
        ),
      );
      if (!mounted) return;
      if (retry == true) {
        _ending = false;
        await _handleEndSession(appState);
      } else {
        Navigator.pop(context);
      }
    } finally {
      _ending = false;
    }
  }
}

/// v1.0.3 窗口自适应：选项随可用宽度自动排列。
/// 每个选项固定单元宽（300，含底部间距），宽度足够时自然形成多列，
/// 窗口拖窄时自动折行回到单列；单元高度取同排最大值，不裁剪长文本。
class _AdaptiveOptionsColumn extends StatelessWidget {
  const _AdaptiveOptionsColumn({required this.children});

  final List<Widget> children;

  static const double _cellWidth = 300;
  static const double _hGap = 12;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final w = constraints.maxWidth;
      // 仅当容器本身 ≥620dp（如 920dp 独立刷题页）才启用双列；材料题窄右栏保持单列阅读
      final cols = w < 620
          ? 1
          : (w / (_cellWidth + _hGap)).floor().clamp(1, children.length);
      if (cols <= 1) {
        return Column(children: children);
      }
      final cellW = (w - _hGap * (cols - 1)) / cols;
      final rows = <Widget>[];
      for (var i = 0; i < children.length; i += cols) {
        final row = children.sublist(
            i, i + cols > children.length ? children.length : i + cols);
        rows.add(IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var j = 0; j < row.length; j++) ...[
                if (j > 0) const SizedBox(width: _hGap),
                SizedBox(width: cellW, child: row[j]),
              ],
            ],
          ),
        ));
      }
      return Column(children: rows);
    });
  }
}
