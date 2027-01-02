import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/quiz_session.dart';
import '../services/app_state.dart';
import '../services/database_service.dart';
import '../services/theme_service.dart';
import '../utils/app_constants.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import 'bank_manage_screen.dart';
import 'error_book_screen.dart';
import 'import_preview_screen.dart';
import 'import_screen.dart';
import 'practice_screen.dart';
import 'quiz_screen.dart';
import 'sequential_setup_screen.dart';

/// 快速开始（独立导航项 · Mao Des 2.0）
///
/// 从首页拆出来的「动作区」：首页只负责「看」（战绩与数据），
/// 这里只负责「做」（开始刷题 / 题库 / 错题 / 导入）。
/// 同时承接后台导入的任务状态（进行中进度、待确认预览）。
class QuickStartScreen extends StatefulWidget {
  const QuickStartScreen({super.key});

  @override
  State<QuickStartScreen> createState() => _QuickStartScreenState();
}

class _QuickStartScreenState extends State<QuickStartScreen> {
  /// 断点续刷：最新未完成会话 + 已答题数（续刷是「做」的动作，故在开始页）
  (QuizSession, int)? _unfinished;

  /// 实时状态徽标（精简列表右侧展示）
  int _dueErrorCount = 0;
  int _recent24hCount = 0;
  int? _lastSeqOrdinal;

  /// 「发起刷题」弹层是否已打开：连点入口时防止叠出多层弹层。
  bool _sheetOpen = false;

  /// 轻提示的兜底定时器：无障碍导航开启时框架会忽略 SnackBar 的 duration，
  /// 必须自己按时清掉（见 [_toast]）。
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    // 首帧之后再取库数据（首帧读库会拖慢进场）；生命周期/关库竞态在
    // [_loadQuickMeta] 里统一处理
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadQuickMeta());
  }

  /// 加载续刷会话及各入口右侧的实时状态（顺序查询，做好关库竞态守卫）。
  Future<void> _loadQuickMeta() async {
    if (!mounted) return;
    final appState = context.read<AppState>();
    try {
      final info = await appState.getUnfinishedSessionInfo();
      if (!mounted) return;
      final due = await appState.getFullErrorCount('wrong');
      if (!mounted) return;
      final recent = await appState.getRecent24hWrongItems();
      if (!mounted) return;
      int? lastOrdinal;
      for (final b in appState.banks) {
        if (b.id != null) {
          final p = await appState.getSequentialResumePoint(b.id!);
          if (p != null && p > 0) {
            lastOrdinal = p;
            break;
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _unfinished = info;
        _dueErrorCount = due;
        _recent24hCount = recent.length;
        _lastSeqOrdinal = lastOrdinal;
      });
    } catch (e, st) {
      if (DatabaseService.isDatabaseClosedError(e)) return;
      Error.throwWithStackTrace(e, st);
    }
  }

  /// 统一的轻提示：**先收起上一条再显示**。
  ///
  /// 2026-10-08 真机反馈：连点「定向爆破」会连弹多条提示叠在一起。
  /// ScaffoldMessenger 默认把 SnackBar 排队逐条播，快速连点就会叠成一片；
  /// 这里统一收敛入口，保证同一时刻只有一条提示。
  ///
  /// 2026-10-09 用户要求：「提示需要在 2s 内消散」。
  /// 只传 `duration` **在这台真机上不够**——设备开着无障碍服务
  /// （accessibility_enabled=1），此时 Flutter 会让 SnackBar 常驻、忽略 duration
  /// （实测点击后 3.8 秒仍在，只有切页才消失）。所以这里再挂一个定时器兜底，
  /// 保证「2 秒内消散」与系统无障碍设置无关。
  ///
  /// 兜底只收**当前这一条**（`hideCurrentSnackBar`，它自带 isEmpty/isDismissed
  /// 守卫，对已自动消失的条目是空操作），不要用 `clearSnackBars`——那是全局清空，
  /// 会把别处（或用户已经切过去的下一个页面）刚弹出的提示一起清掉。
  /// 离开本页时定时器会被 [_navigateAndRefresh] / dispose 取消，提示不跟着走。
  void _toast(String message, {SnackBarAction? action}) {
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        action: action,
        duration: MaoMotion.toast,
      ));
    _toastTimer?.cancel();
    _toastTimer = Timer(MaoMotion.toast, () {
      if (mounted) ScaffoldMessenger.of(context).hideCurrentSnackBar();
    });
  }

  bool _vacationBlocked(AppState appState) {
    if (!appState.vacationModeEnabled) return false;
    _toast('寒暑假模式中，答题功能已暂停');
    return true;
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    super.dispose();
  }

  /// 一键导入内置示例题库（免 Key、免文件，转后台执行）
  void _importSampleBank(AppState appState) {
    // 后台导入互斥在应用层是静默 return——UI 层提前明示，别让用户干等
    if (appState.importTaskActive) {
      _toast('已有导入任务进行中');
      return;
    }
    MJImportTask.discarded = false;
    unawaited(appState.startBackgroundSampleImport());
    _toast('已开始导入示例题库，进度见开始页顶部卡片');
  }

  /// 取消导入：置取消令牌（解析侧停止后续请求）+ 丢弃解析结果。
  /// 已发出的 HTTP 请求无法掐断，但其响应到达后会被丢弃、不再重试/拆块。
  void _cancelImport(AppState appState) {
    MJImportTask.discarded = true;
    appState.cancelActiveImport();
    // 丢弃解析结果，并借 clearPreview 的通知让各页立即隐藏任务卡
    appState.clearPreview();
    _toast('已取消导入，正在停止后续请求');
  }

  Future<void> _navigateAndRefresh(
      BuildContext context, AppState appState, Widget page) async {
    // 2026-10-09 用户要求：「切入其他页面的时候就不要显示这个提示了」。
    // 点提示里的「去选择 / 去导入」会进二级页，提示不该跟着过去。
    // 同时要把兜底定时器一起取消：否则它会在 1.5s 时触发，去清掉**新页面**上
    // 刚弹出的提示（提示没跟过去，但清提示的定时器跟过去了）。
    _toastTimer?.cancel();
    ScaffoldMessenger.of(context).clearSnackBars();
    await Navigator.push(context, MaterialPageRoute(builder: (_) => page));
    if (mounted) unawaited(_loadQuickMeta());
  }

  /// 宽屏把入口卡排成两列。
  ///
  /// 单列时每张卡只有 1 行高度，1320dp 的内容区里一屏看到的入口太少，
  /// 两侧留白又多，桌面窗口的空间利用率明显偏低（评审 P1）。
  /// 窄屏保持原样（手机上一列更好读）。
  List<Widget> _twoColumnWide(BuildContext context, List<Widget> children) {
    if (!isWideLayout(context)) return children;
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i += 2) {
      final hasRight = i + 1 < children.length;
      rows.add(Row(
        // 高度不固定（Row 在滚动视图里是无界的），不能用 stretch
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: children[i]),
          const SizedBox(width: MaoSpace.sm),
          Expanded(
            child: hasRight ? children[i + 1] : const SizedBox.shrink(),
          ),
        ],
      ));
      rows.add(const SizedBox(height: MaoSpace.sm));
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      backgroundColor: ac.background,
      // 宽屏：左侧导航已给出当前位置，顶部 AppBar 只剩重复标题 → 不挂，
      // 改用内容区的 [MaoPageHeader]，把那一整条高度还给列表。
      appBar: isWideLayout(context) ? null : AppBar(title: const Text('快速开始')),
      body: Selector<
          AppState,
          ({
            bool importActive,
            double importProgress,
            String importStatus,
            int previewLen,
            int banksLen,
            int totalQuestions,
            String selectedKey,
            int questionCount,
            QuizOrderMode orderMode,
            bool shuffleOptions,
            int statsRev,
          })>(
        selector: (_, s) => (
          importActive: s.importTaskActive,
          importProgress: s.importProgress,
          importStatus: s.importStatus,
          previewLen: s.previewQuestions.length,
          banksLen: s.banks.length,
          totalQuestions: s.banks.fold<int>(0, (sum, b) => sum + b.questionCount),
          selectedKey: s.selectedBankIds.join(','),
          questionCount: s.selectedQuestionCount,
          orderMode: s.quizOrderMode,
          shuffleOptions: s.shuffleOptions,
          statsRev: s.statsRevision,
        ),
        builder: (context, _, __) {
          final appState = context.read<AppState>();
          return SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            child: ResponsivePage(
              maxWidth: isWideLayout(context) ? 1200 : 0,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: workbenchPageGutter(context),
                  vertical: MaoSpace.md,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (isWideLayout(context))
                      const MaoPageHeader(
                        index: '02',
                        title: '快速开始',
                        meta: 'START / 练习入口',
                      ),
                    // 后台导入：进行中进度卡
                    if (appState.importTaskActive &&
                        !MJImportTask.discarded) ...[
                      MJTaskCard(
                        progress: appState.importProgress,
                        status: appState.importStatus,
                        onCancel: () => _cancelImport(appState),
                      ),
                      const SizedBox(height: MaoSpace.sm),
                    ],
                    // 后台导入：AI 解析完成、待预览确认
                    if (!appState.importTaskActive &&
                        appState.previewQuestions.isNotEmpty) ...[
                      _PreviewConfirmCard(
                        appState: appState,
                        onOpen: () => _navigateAndRefresh(
                            context, appState, const ImportPreviewScreen()),
                      ),
                      const SizedBox(height: MaoSpace.sm),
                    ],

                    // 新生引导卡：零题库时置顶
                    if (appState.banks.isEmpty) ...[
                      MJSurface(
                        accentEdge: true,
                        padding: const EdgeInsets.all(MaoSpace.sm),
                        child: Row(
                          children: [
                            Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: ac.accentSoft,
                                borderRadius: MaoRadius.smallBorder,
                                border: Border.all(
                                    color: ac.border, width: MaoLine.width),
                              ),
                              child: Icon(Icons.school_outlined,
                                  color: ac.accent, size: 18),
                            ),
                            const SizedBox(width: MaoSpace.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('新生第一步',
                                      style: MaoType.h3Style.copyWith(
                                          fontWeight: FontWeight.w600,
                                          color: ac.textPrimary)),
                                  const SizedBox(height: 2),
                                  Text('导入全题型示例题库（19 题，覆盖全部 10 种题型），无需配置立即体验',
                                      style: MaoType.captionStyle.copyWith(
                                          color: ac.textSecondary,
                                          height: 1.35)),
                                ],
                              ),
                            ),
                            const SizedBox(width: MaoSpace.xs),
                            MJButton(
                              label: '导入',
                              dense: true,
                              onPressed: () => _importSampleBank(appState),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: MaoSpace.md),
                    ],

                    // 断点续刷：有未完成会话时置顶
                    if (_unfinished != null) ...[
                      MJResumeCard(
                        session: _unfinished!.$1,
                        answered: _unfinished!.$2,
                        onTap: () async {
                          if (_vacationBlocked(appState)) return;
                          // 先取 navigator 再跨异步：context 不能再用
                          final nav = Navigator.of(context);
                          final ok = await appState.resumeUnfinishedSession();
                          if (!ok || !mounted) return;
                          await nav.push(
                            MaterialPageRoute(
                                builder: (_) => const QuizScreen()),
                          );
                          if (mounted) _loadQuickMeta();
                        },
                      ),
                      const SizedBox(height: MaoSpace.md),
                    ],
                    const MJSectionHeader(
                      index: '01',
                      title: '开始刷题',
                    ),
                    const SizedBox(height: MaoSpace.sm),
                    ..._twoColumnWide(context, [
                      GuideAnchor(
                        // 引导锚点：首启引导「开始刷题」那步
                        id: GuideAnchorIds.quickPrimary,
                        child: _QuickActionTile(
                          index: '01',
                          icon: Icons.rocket_launch_rounded,
                          // 原版素材「爆」字（漫画风）：这个功能就叫定向爆破，
                          // 用原图的辨识度比通用火箭图标强。用 burst_icon_ui.png
                          // （裁边缩放的 UI 版）而不是 1MB 的原图；按主题色着色。
                          iconWidget: Image.asset(
                            'assets/burst_icon_ui.png',
                            width: 20,
                            height: 20,
                            color: ac.accent,
                            colorBlendMode: BlendMode.srcIn,
                            filterQuality: FilterQuality.medium,
                          ),
                          label: '定向爆破',
                          trailingMeta: appState.selectedBankIds.isEmpty
                              ? '未选题库'
                              : '${appState.selectedBankIds.length}库 · ${appState.selectedQuestionCount >= kQuestionCountAll ? '全部' : '${appState.selectedQuestionCount}题'} · ${appState.quizOrderMode == QuizOrderMode.original ? '原题库顺序' : '智能排序'}${appState.shuffleOptions ? ' · 乱序' : ''}',
                          iconColor: ac.accent,
                          onTap: appState.selectedBankIds.isEmpty
                              ? () {
                                  final hasBanks = appState.banks.isNotEmpty;
                                  _toast(
                                    hasBanks ? '先勾选要刷的题库' : '还没有题库，先导入一份吧',
                                    action: SnackBarAction(
                                      label: hasBanks ? '去选择' : '去导入',
                                      onPressed: () => _navigateAndRefresh(
                                        context,
                                        appState,
                                        hasBanks
                                            ? const BankManageScreen()
                                            : const ImportScreen(),
                                      ),
                                    ),
                                  );
                                }
                              : () {
                                  if (_vacationBlocked(appState)) return;
                                  _showStartQuizSheet(context, appState);
                                },
                        ),
                      ),
                      GuideAnchor(
                        // 引导锚点：新手引导「题库与分组」那章从这里进管理页
                        id: GuideAnchorIds.quickBanks,
                        child: _QuickActionTile(
                          index: '02',
                          icon: Icons.library_books_outlined,
                          label: '管理题库',
                          trailingMeta: appState.banks.isEmpty
                              ? '暂无题库'
                              : '${appState.banks.length}库 · ${appState.banks.fold<int>(0, (s, b) => s + b.questionCount)}题',
                          iconColor: ac.accent,
                          onTap: () => _navigateAndRefresh(
                              context, appState, const BankManageScreen()),
                        ),
                      ),
                      GuideAnchor(
                        // 引导锚点：新手引导「循序渐进」那章从这里进设置页
                        id: GuideAnchorIds.quickSequential,
                        child: _QuickActionTile(
                          index: '03',
                          icon: Icons.trending_up_sharp,
                          label: '循序渐进',
                          trailingMeta: _lastSeqOrdinal != null
                              ? '上次 #$_lastSeqOrdinal'
                              : '按题号推进',
                          iconColor: ac.accent,
                          onTap: () => _navigateAndRefresh(
                              context, appState, const SequentialSetupScreen()),
                        ),
                      ),
                      GuideAnchor(
                        // 引导锚点：首启引导「错题本」那步
                        id: GuideAnchorIds.quickErrorBook,
                        child: _QuickActionTile(
                          index: '04',
                          icon: Icons.replay_sharp,
                          label: '错题本',
                          trailingMeta:
                              (_dueErrorCount > 0 || _recent24hCount > 0)
                                  ? [
                                      if (_dueErrorCount > 0)
                                        '到期 $_dueErrorCount',
                                      if (_recent24hCount > 0)
                                        '近24h $_recent24hCount',
                                    ].join(' · ')
                                  : '已清空',
                          highlightMeta:
                              _dueErrorCount > 0 || _recent24hCount > 0,
                          iconColor: ac.danger,
                          onTap: () => _navigateAndRefresh(
                              context, appState, const ErrorBookScreen()),
                        ),
                      ),
                      GuideAnchor(
                        // 引导锚点：首启引导「导入题库」那步
                        id: GuideAnchorIds.quickImport,
                        child: _QuickActionTile(
                          index: '05',
                          icon: Icons.upload_file_outlined,
                          label: '导入题库',
                          trailingMeta: appState.importTaskActive
                              ? '${(appState.importProgress * 100).round()}%'
                              : appState.previewQuestions.isNotEmpty
                                  ? '待确认 ${appState.previewQuestions.length}题'
                                  : 'DOCX/PDF/JSON',
                          highlightMeta: appState.importTaskActive ||
                              appState.previewQuestions.isNotEmpty,
                          iconColor: ac.accent,
                          onTap: () => _navigateAndRefresh(
                              context, appState, const ImportScreen()),
                        ),
                      ),
                    ]),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  // ══════════ 发起刷题（数量 + 模式一张面板一次确认） ══════════

  /// 原「数量 sheet → 自动关 → 模式 sheet」两连弹合一：连环弹层既打断节奏，
  /// 又在两步之间丢失「我要干什么」的上下文；这里数量 chips + 模式单选 +
  /// 底部「开始」主按钮，一次确认发起。
  void _showStartQuizSheet(BuildContext context, AppState appState) {
    // 连点防护：底部弹层是异步路由，第二次点击若在弹层出现前到达就会再压一层
    // （真机表现为叠层 / 半透明穿插）。这里用状态位保证同一时刻只有一层。
    if (_sheetOpen) return;
    _sheetOpen = true;
    MJSheet.show<void>(
      context,
      title: '发起刷题',
      maxWidth: kSheetMaxWidth,
      child: _StartQuizSheet(
        appState: appState,
        onStart: (mode, count, orderMode, questionTypes, shuffleOptions) {
          appState.setQuestionCount(count);
          unawaited(appState.setQuizOrderMode(orderMode));
          unawaited(appState.setShuffleOptions(shuffleOptions));
          switch (mode) {
            case _StartMode.quiz:
              _startQuiz(appState,
                  orderMode: orderMode,
                  questionTypes: questionTypes,
                  shuffleOptions: shuffleOptions);
            case _StartMode.practice:
              _startPractice(appState,
                  orderMode: orderMode,
                  questionTypes: questionTypes,
                  shuffleOptions: shuffleOptions);
            case _StartMode.memorize:
              _startMemorize(appState,
                  orderMode: orderMode,
                  questionTypes: questionTypes,
                  shuffleOptions: shuffleOptions);
          }
        },
      ),
    ).whenComplete(() => _sheetOpen = false);
  }

  Future<void> _startQuiz(
    AppState appState, {
    required QuizOrderMode orderMode,
    Set<String>? questionTypes,
    required bool shuffleOptions,
  }) async {
    if (_vacationBlocked(appState)) return;
    await appState.startQuiz(
      orderMode: orderMode,
      questionTypes: questionTypes,
      shuffleOptions: shuffleOptions,
    );
    if (!mounted) return;
    if (appState.quizQuestions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('所选范围中没有符合题型的题目')),
      );
      return;
    }
    await Navigator.push(
        context, MaterialPageRoute(builder: (_) => const QuizScreen()));
  }

  Future<void> _startPractice(
    AppState appState, {
    required QuizOrderMode orderMode,
    Set<String>? questionTypes,
    required bool shuffleOptions,
  }) async {
    if (_vacationBlocked(appState)) return;
    if (appState.selectedBankIds.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('请先选择要练习的题库'),
          action: SnackBarAction(
            label: '去选择',
            onPressed: () => _navigateAndRefresh(
                context, appState, const BankManageScreen()),
          ),
        ),
      );
      return;
    }
    await appState.startQuiz(
      persistSession: false,
      orderMode: orderMode,
      questionTypes: questionTypes,
      shuffleOptions: shuffleOptions,
    );
    if (!mounted) return;
    if (appState.quizQuestions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('所选范围中没有符合题型的题目')),
      );
      return;
    }
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => const PracticeEntryScreen()));
  }

  Future<void> _startMemorize(
    AppState appState, {
    required QuizOrderMode orderMode,
    Set<String>? questionTypes,
    required bool shuffleOptions,
  }) async {
    if (_vacationBlocked(appState)) return;
    if (appState.selectedBankIds.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('请先选择要背的题库'),
          action: SnackBarAction(
            label: '去选择',
            onPressed: () => _navigateAndRefresh(
                context, appState, const BankManageScreen()),
          ),
        ),
      );
      return;
    }
    await appState.startQuiz(
      persistSession: false,
      orderMode: orderMode,
      questionTypes: questionTypes,
      shuffleOptions: shuffleOptions,
    );
    if (!mounted) return;
    if (appState.quizQuestions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('所选题库中没有题目，请先导入题目')),
      );
      return;
    }
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => const QuizScreen(quizMode: QuizMode.memorize)));
  }
}

// ════════════════════════════════════════════════════════════
// 局部组件
// ════════════════════════════════════════════════════════════

class _QuickActionTile extends StatefulWidget {
  const _QuickActionTile({
    required this.icon,
    required this.label,
    required this.trailingMeta,
    required this.iconColor,
    required this.onTap,
    this.index = '',
    this.iconWidget,
    this.highlightMeta = false,
  });

  final String index;
  final IconData icon;
  final String label;
  final String trailingMeta;
  final bool highlightMeta;
  final Color iconColor;
  final VoidCallback onTap;

  /// 自定义图标（覆盖 [icon]）。用于非 Material 图形的品牌/原版素材，
  /// 例如「定向爆破」用原版「爆」字图（assets/burst_icon_ui.png）。
  final Widget? iconWidget;

  @override
  State<_QuickActionTile> createState() => _QuickActionTileState();
}

class _QuickActionTileState extends State<_QuickActionTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);

    final d = MaoMotion.effective(context, MaoMotion.stateChange);

    // 瑞士版式：精简单行索引行（编号 + 图标 + 名称 + 右侧实时状态 + 箭头），
    // 去掉臃肿的整行说明副标题，信息密度更清爽实用。
    return MaoPressScale(
      scale: 0.985,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: d,
            curve: MaoMotion.standard,
            decoration: BoxDecoration(
              color: _hover ? ac.surfaceAlt : Colors.transparent,
              border: Border(
                bottom: BorderSide(color: ac.border, width: MaoLine.width),
              ),
            ),
            padding: const EdgeInsets.symmetric(
                horizontal: MaoSpace.sm, vertical: MaoSpace.md + 2),
            child: Row(
              children: [
                SizedBox(
                  width: 26,
                  child: Text(
                    widget.index,
                    style: MaoType.microStyle.copyWith(
                      color: _hover ? ac.accent : ac.textTertiary,
                      fontWeight: FontWeight.w600,
                      letterSpacing: MaoType.labelSpacing,
                    ),
                  ),
                ),
                const SizedBox(width: MaoSpace.xs + 2),
                SizedBox(
                  width: 22,
                  height: 22,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: widget.iconWidget ??
                        Icon(widget.icon,
                            color: _hover ? ac.accent : widget.iconColor,
                            size: 18),
                  ),
                ),
                const SizedBox(width: MaoSpace.sm),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 132),
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.h3Style.copyWith(
                      color: ac.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: MaoSpace.sm),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      widget.trailingMeta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.microStyle.copyWith(
                        color: widget.highlightMeta
                            ? ac.accent
                            : ac.textTertiary,
                        fontWeight: widget.highlightMeta
                            ? FontWeight.w600
                            : FontWeight.w400,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: MaoSpace.xs + 2),
                Icon(Icons.arrow_forward_sharp,
                    color: _hover ? ac.textPrimary : ac.textTertiary,
                    size: 17),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 发起刷题的三种模式
enum _StartMode { quiz, practice, memorize }

/// 「发起刷题」面板内容：数量 chips + 题型多选 + 出题顺序 + 模式单选 + 底部「开始」。
class _StartQuizSheet extends StatefulWidget {
  const _StartQuizSheet({required this.appState, required this.onStart});

  final AppState appState;
  final void Function(
    _StartMode mode,
    int count,
    QuizOrderMode orderMode,
    Set<String>? questionTypes,
    bool shuffleOptions,
  ) onStart;

  @override
  State<_StartQuizSheet> createState() => _StartQuizSheetState();
}

class _StartQuizSheetState extends State<_StartQuizSheet> {
  static const List<(String key, String label)> _typeOrder = [
    ('single_choice', '单选'),
    ('multi_choice', '多选'),
    ('true_false', '判断'),
    ('fill_blank', '填空'),
    ('cloze', '挖空'),
    ('calc', '计算'),
    ('image_occlusion', '图遮'),
    ('ming_jie', '名解'),
    ('jian_da', '简答'),
    ('jie_da', '问答'),
  ];

  late int _count = widget.appState.selectedQuestionCount;
  late QuizOrderMode _orderMode = widget.appState.quizOrderMode;
  late bool _shuffleOptions = widget.appState.shuffleOptions;
  bool _custom = false;
  _StartMode _mode = _StartMode.quiz;
  final Set<String> _selectedTypes = {};
  Map<String, int> _typeCounts = const {};
  final _customCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadTypeCounts();
  }

  Future<void> _loadTypeCounts() async {
    try {
      final counts = await widget.appState.getSelectedBanksTypeCounts();
      if (!mounted) return;
      setState(() => _typeCounts = counts);
    } catch (_) {}
  }

  @override
  void dispose() {
    _customCtrl.dispose();
    super.dispose();
  }

  /// 解析最终题数；自定义输入非法时返回 null（面板不关，提示后继续改）
  int? get _resolvedCount {
    if (!_custom) {
      return _count >= kQuestionCountAll ? kQuestionCountAll : _count;
    }
    final n = int.tryParse(_customCtrl.text.trim());
    return (n == null || n <= 0) ? null : n;
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final availableTypes = [
      for (final item in _typeOrder)
        if ((_typeCounts[item.$1] ?? 0) > 0) item,
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
            Text('每轮题数 · 已选 ${widget.appState.selectedBankIds.length} 个题库',
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
            const SizedBox(height: MaoSpace.sm),
            Wrap(
              spacing: MaoSpace.xs,
              runSpacing: MaoSpace.xs,
              children: [
                for (final n in const [10, 20, 30, 50, 80, 100])
                  MJChip(
                    label: '$n 题',
                    dense: true,
                    selected: !_custom && _count == n,
                    onTap: () => setState(() {
                      _custom = false;
                      _count = n;
                    }),
                  ),
                MJChip(
                  label: '全部',
                  dense: true,
                  selected: !_custom && _count >= kQuestionCountAll,
                  onTap: () => setState(() {
                    _custom = false;
                    _count = kQuestionCountAll;
                  }),
                ),
                MJChip(
                  label: '自定义',
                  dense: true,
                  selected: _custom,
                  onTap: () => setState(() => _custom = true),
                ),
              ],
            ),
            MJCollapse(
              expanded: _custom,
              child: Padding(
                padding: const EdgeInsets.only(top: MaoSpace.sm),
                child: TextField(
                  controller: _customCtrl,
                  autofocus: _custom,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(hintText: '输入题数'),
                  style: const TextStyle(fontSize: MaoType.body),
                ),
              ),
            ),
            MJCollapse(
              expanded: availableTypes.isNotEmpty,
              child: Padding(
                padding: const EdgeInsets.only(top: MaoSpace.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _selectedTypes.isEmpty
                          ? '刷题题型 · 默认全部'
                          : '刷题题型 · 已选 ${_selectedTypes.length} 种',
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary),
                    ),
                    const SizedBox(height: MaoSpace.xs),
                    Wrap(
                      spacing: MaoSpace.xs,
                      runSpacing: MaoSpace.xs,
                      children: [
                        MJChip(
                          label: '全部题型',
                          dense: true,
                          selected: _selectedTypes.isEmpty,
                          onTap: () => setState(() => _selectedTypes.clear()),
                        ),
                        for (final (key, lbl) in availableTypes)
                          MJChip(
                            label: '$lbl (${_typeCounts[key]})',
                            dense: true,
                            selected: _selectedTypes.contains(key),
                            onTap: () => setState(() {
                              if (!_selectedTypes.remove(key)) {
                                _selectedTypes.add(key);
                              }
                            }),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: MaoSpace.md),
            Text('出题顺序',
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
            const SizedBox(height: MaoSpace.xs),
            Row(
              children: [
                Expanded(
                  child: _orderButton(
                    mode: QuizOrderMode.original,
                    icon: Icons.format_list_numbered_rounded,
                    label: '按原题库顺序',
                    desc: '按导入题号依次出题',
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
                Expanded(
                  child: _orderButton(
                    mode: QuizOrderMode.smart,
                    icon: Icons.auto_awesome_rounded,
                    label: '智能排序',
                    desc: '错题与未做题优先',
                  ),
                ),
              ],
            ),
            const SizedBox(height: MaoSpace.xs + 2),
            _shuffleOptionsCard(),
            const SizedBox(height: MaoSpace.md),
            Text('刷题模式',
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
            _modeRow(
                _StartMode.quiz, Icons.bolt_outlined, '正常刷题', '答完即判，立刻校对解析'),
            _modeRow(_StartMode.practice, Icons.edit_note_outlined, '练习',
                '答题卡模式，限时/不限时，统一批改'),
            _modeRow(_StartMode.memorize, Icons.visibility_outlined, '背题模式',
                '直接展示答案，快速浏览记忆'),
            const SizedBox(height: MaoSpace.md),
            // 首启引导的最后一步落在这个按钮上：用户在真实弹窗里点「开始」，
            // 引导就带着他走完了「导入 → 刷题」全程（随后的页面跳转即收尾）
            GuideAnchor(
              id: GuideAnchorIds.sheetConfirm,
              child: MJButton(
                label: '开始',
                expand: true,
                onPressed: () {
                  final count = _resolvedCount;
                  if (count == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('请输入大于 0 的有效题数')),
                    );
                    return;
                  }
                  final types = _selectedTypes.isEmpty
                      ? null
                      : Set<String>.from(_selectedTypes);
                  Navigator.of(context).pop();
                  widget.onStart(
                    _mode,
                    count,
                    _orderMode,
                    types,
                    _shuffleOptions,
                  );
                },
              ),
            ),
          ],
        );
  }

  Widget _shuffleOptionsCard() {
    final ac = AppThemeColors.of(context);
    final selected = _shuffleOptions;
    final cardRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    return MaoPressScale(
      scale: 0.985,
      child: Material(
        color: Colors.transparent,
        borderRadius: cardRadius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _shuffleOptions = !_shuffleOptions),
          borderRadius: cardRadius,
          child: AnimatedContainer(
            duration: MaoMotion.effective(context, MaoMotion.stateChange),
            curve: MaoMotion.standard,
            padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm,
              vertical: MaoSpace.xs + 2,
            ),
            decoration: BoxDecoration(
              color: selected ? ac.accentSoft : ac.surfaceAlt,
              borderRadius: cardRadius,
              border: Border.all(
                color: selected ? ac.accent : ac.border,
                width: MaoLine.width,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.shuffle_rounded,
                  size: 17,
                  color: selected ? ac.accent : ac.textSecondary,
                ),
                const SizedBox(width: MaoSpace.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '打乱选项排序',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MaoType.bodyStyle.copyWith(
                          fontWeight: FontWeight.w600,
                          color: selected ? ac.accent : ac.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        '随机打乱单选/多选题选项位置，防背字母',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MaoType.microStyle
                            .copyWith(color: ac.textSecondary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
                Switch.adaptive(
                  value: selected,
                  activeColor: ac.accent,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: (v) => setState(() => _shuffleOptions = v),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _orderButton({
    required QuizOrderMode mode,
    required IconData icon,
    required String label,
    required String desc,
  }) {
    final ac = AppThemeColors.of(context);
    final selected = _orderMode == mode;
    final btnRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    return MaoPressScale(
      scale: 0.98,
      child: Material(
        color: Colors.transparent,
        borderRadius: btnRadius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _orderMode = mode),
          borderRadius: btnRadius,
          child: AnimatedContainer(
            duration: MaoMotion.effective(context, MaoMotion.stateChange),
            curve: MaoMotion.standard,
            padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm,
              vertical: MaoSpace.sm,
            ),
            decoration: BoxDecoration(
              color: selected ? ac.accentSoft : ac.surfaceAlt,
              borderRadius: btnRadius,
              border: Border.all(
                color: selected ? ac.accent : ac.border,
                width: MaoLine.width,
              ),
            ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: selected ? ac.accent : ac.textSecondary,
                ),
                const Spacer(),
                if (selected)
                  Icon(
                    Icons.check_circle_rounded,
                    size: 15,
                    color: ac.accent,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.bodyStyle.copyWith(
                fontWeight: FontWeight.w600,
                color: selected ? ac.accent : ac.textPrimary,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              desc,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.microStyle.copyWith(color: ac.textSecondary),
            ),
          ],
        ),
          ),
        ),
      ),
    );
  }

  /// 模式单选行：Linear 式小方块选择器（与题库选择/答题选项同一套语言）
  Widget _modeRow(_StartMode mode, IconData icon, String label, String desc) {
    final ac = AppThemeColors.of(context);
    final selected = _mode == mode;
    final rowRadius =
        ac.isTelemetry ? BorderRadius.circular(10) : MaoRadius.smallBorder;
    final checkRadius =
        ac.isTelemetry ? BorderRadius.circular(4) : MaoRadius.chipBorder;
    return InkWell(
      onTap: () => setState(() => _mode = mode),
      borderRadius: rowRadius,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: MaoSpace.xs),
        child: Row(
          children: [
            Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: selected ? ac.accent : Colors.transparent,
                border: Border.all(
                  color: selected ? ac.accent : ac.border,
                  width: 1.2,
                ),
                borderRadius: checkRadius,
              ),
              child: selected
                  ? Icon(Icons.check_rounded, size: 12, color: ac.onAccent)
                  : null,
            ),
            const SizedBox(width: MaoSpace.sm),
            Icon(icon,
                size: 18, color: selected ? ac.accent : ac.textSecondary),
            const SizedBox(width: MaoSpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: MaoType.h3Style.copyWith(
                          fontWeight: FontWeight.w600, color: ac.textPrimary)),
                  const SizedBox(height: 2),
                  Text(desc,
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 待确认预览入口
class _PreviewConfirmCard extends StatelessWidget {
  const _PreviewConfirmCard({required this.appState, required this.onOpen});

  final AppState appState;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      onTap: onOpen,
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Row(
        children: [
          Icon(Icons.fact_check_outlined, color: ac.accent, size: 18),
          const SizedBox(width: MaoSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('已解析 ${appState.previewQuestions.length} 道题，待确认',
                    style: MaoType.h3Style.copyWith(
                        fontWeight: FontWeight.w600, color: ac.accent)),
                const SizedBox(height: 2),
                Text('点击查看预览，确认后入库',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary)),
              ],
            ),
          ),
          Icon(Icons.chevron_right_sharp, color: ac.accent, size: 16),
        ],
      ),
    );
  }
}
