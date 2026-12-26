import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/app_state.dart';
import '../models/quiz_session.dart';
import '../services/database_service.dart';
import '../services/hitokoto_service.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/format_utils.dart';
import '../utils/responsive.dart';

import '../widgets/home_workbench.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/mj_logo.dart';
import '../widgets/kit/telemetry_kit.dart';

import 'bank_manage_screen.dart';
import 'error_book_screen.dart';
import 'import_preview_screen.dart';
import 'import_screen.dart';
import 'quiz_screen.dart';
import 'settings_hub_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.onOpenQuickStart});

  /// 快捷入口第一张卡「开始刷题」：宽屏时交给外壳切 Tab，而不是 push 一个
  /// 没有 AppBar 的副本——否则进去之后整页没有返回按钮（真机反馈
  /// 「从快捷入口进入后无法返回首页」）。
  final VoidCallback? onOpenQuickStart;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// 上次已加载的统计数据版本号：AppState 每次变更统计口径都会自增，
  /// 首页据此自动重载「本周战绩」等本地统计（它们不在 AppState 里）。
  int _loadedStatsRevision = -1;
  int _weeklyLoadGen = 0;
  int _bankDetailLoadGen = 0;
  int _bankDetailLoadedRevision = -1;
  int? _weeklyLoadedRevision;
  // v1.0.2: 战绩数据（本周刷题/连续打卡/年度热力）
  Map<String, int> _yearlyTotals = {};

  int _streakDays = 0;
  int _weekTotal = 0;
  double _weekAccuracy = 0;
  int _weekDurationSeconds = 0;
  bool _statsLoaded = false; // 防横幅首帧闪现
  bool _startingQuiz = false; // 防双击主按钮连推两层 QuizScreen
  Timer? _toastTimer;

  void _toast(String message) {
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        duration: MaoMotion.toast,
      ));
    _toastTimer?.cancel();
    _toastTimer = Timer(MaoMotion.toast, () {
      if (mounted) ScaffoldMessenger.of(context).hideCurrentSnackBar();
    });
  }

  // 书架工作台（宽屏首页）：当前书架、各题库正确率、当前题库到期数与知识点。
  int? _currentBankId;
  Map<int, double> _bankAccuracies = const {};
  int _dueCount = 0;
  List<WorkbenchChapter> _chapters = const [];
  // 按题库缓存到期数与章节概览（statsRevision 变化时自动清空），书架切库 0ms 瞬切不卡 SQLite
  final Map<int, ({int due, List<WorkbenchChapter> chapters})>
      _bankDetailCache = {};

  /// 断点续刷：最新未完成会话 + 已答题数。
  /// 首页是用户回来看见的第一个屏幕，「上次刷到一半」的续刷入口必须在这里，
  /// 不能只在「开始」页（那里是主动去做题时才会进）。
  (QuizSession, int)? _unfinished;

  // v1.0.2 扩展：今日一言（开页面显示）。
  // v1.27 PC 加载修复：首帧直接显示缓存/本地一言，不再显示「正在加载一言...」，
  // 网络结果到达后静默替换；失败也不回退占位文案。
  String _hitokoto = HitokotoService.immediateText();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final appState = context.read<AppState>();
      _loadedStatsRevision = appState.statsRevision;
      _loadWeeklyData(appState);
    });
    _loadHitokoto();
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadHitokoto() async {
    final text = await HitokotoService.fetch();
    if (!mounted) return;
    // v1.27：成功更新为网络一言；失败保持首帧的缓存/本地一言，
    // 不再回退成固定默认句，也不闪「加载中」占位。
    if (text != null) {
      setState(() => _hitokoto = text);
    }
  }

  /// 顶栏「刷新」：重建 AppState 数据 + 重载首页统计与一言。
  ///
  /// `appState.init()` 是一串 DB 读写且由点击回调 fire-and-forget 发起，
  /// 中途关库（备份导入会关库重开、退出应用、测试 tearDown）同样会变成
  /// 未捕获异常；这里按页面统一的关库竞态口径处理：只对「库已关闭」静默
  /// 放弃这次刷新，其它异常原样上抛。
  Future<void> _reloadAll() async {
    if (!mounted) return;
    final appState = context.read<AppState>();
    try {
      await appState.init();
    } catch (e, st) {
      if (DatabaseService.isDatabaseClosedError(e)) return;
      Error.throwWithStackTrace(e, st);
    }
      if (!mounted) return;
      if (appState.statsRevision != _loadedStatsRevision) {
        _loadedStatsRevision = appState.statsRevision;
        await _loadWeeklyData(appState);
      } // 自身已有关库竞态守卫
    await _loadHitokoto(); // 网络；失败由 HitokotoService 回落到本地一言
  }

  Future<void> _loadWeeklyData(AppState appState) async {
    final gen = ++_weeklyLoadGen;
    final rev = appState.statsRevision;
    final initialBankId = _currentBankId;
    try {
      final yearly = await appState.getYearlyTotals();
      final streak = DatabaseService.countConsecutiveDays(
        yearly,
        now: DateTime.now(),
        vacationStart:
            appState.vacationModeEnabled ? appState.vacationStartDate : null,
        vacationEnd:
            appState.vacationModeEnabled ? appState.vacationEndDate : null,
        countTodayIfMet: true,
      );
      final weekStats = await appState.getPeriodStats('week');
      // 续刷卡与统计同批加载：答题结束后 statsRevision 自增会触发本方法，
      // 于是「完成/暂停一轮」回到首页时续刷入口自动出现或消失。
      final unfinished = await appState.getUnfinishedSessionInfo();
      // 宽屏和手机都走书架工作台：两套宽度共用同一份数据。
      // 测试替身需覆盖这三个查询，否则 FakeAsync 下会等真实 FFI。
      final loadWorkbench = mounted;
      final accuracies =
          loadWorkbench ? await appState.getBankAccuracies() : null;
      if (!mounted || gen != _weeklyLoadGen) return;
      final currentBankId = loadWorkbench
          ? _pickCurrentBank(appState, unfinished)
          : _currentBankId;
      final due = loadWorkbench && currentBankId != null
          ? await appState.countDueReviewCardsForBank(currentBankId)
          : _dueCount;
      final rawChapters = loadWorkbench && currentBankId != null
          ? await appState.getKnowledgePointOverview(currentBankId)
          : null;
      if (!mounted || gen != _weeklyLoadGen) return;
      final userSwitched = _currentBankId != initialBankId &&
          _currentBankId != null &&
          appState.banks.any((b) => b.id == _currentBankId);
      if (_weeklyLoadedRevision != rev) {
        _bankDetailCache.clear();
        _weeklyLoadedRevision = rev;
        _bankDetailLoadedRevision = rev;
      }
      final mappedChapters = _mapChapters(rawChapters ?? const []);
      if (loadWorkbench &&
          !userSwitched &&
          currentBankId != null &&
          appState.statsRevision == rev) {
        _bankDetailCache[currentBankId] = (
          due: due,
          chapters: mappedChapters,
        );
      }
      setState(() {
        _yearlyTotals = yearly;
        _streakDays = streak;
        _weekTotal = weekStats.totalQuestions;
        _weekAccuracy = weekStats.accuracy;
        _weekDurationSeconds = weekStats.totalDurationSeconds;
        _unfinished = unfinished;
        if (accuracies != null) {
          _bankAccuracies = {
            for (final a in accuracies) a.bankId: a.accuracy,
          };
        }
        if (loadWorkbench && !userSwitched) {
          _currentBankId = currentBankId;
          _dueCount = due;
          _chapters = mappedChapters;
        }
        _statsLoaded = true;
      });
    } catch (e, st) {
      // 库已关闭（退出应用 / 备份导入重开 / 重置库 / 测试 tearDown）是**预期竞态**：
      // 保留旧数据，只把「已加载」置位（否则余额提示之类永远不显示），不上抛。
      // 其它异常一律原样上抛（保留原栈）——t16 之前的 `catch (_)` 会把真错误一起
      // 吞掉，那正是「首页数据静默不对」这类问题的温床。
      if (DatabaseService.isDatabaseClosedError(e)) {
        if (!mounted) return;
        setState(() => _statsLoaded = true);
        return;
      }
      Error.throwWithStackTrace(e, st);
    }
  }

  void _syncRevision(AppState appState) {
    // 页面被答题/结算页覆盖或 Tab 处于后台时延迟重载，避免在结算转场帧里抢占主线程与 SQLite
    final visible =
        (ModalRoute.of(context)?.isCurrent ?? true) && TickerMode.of(context);
    if (!visible) return;
    if (appState.statsRevision == _loadedStatsRevision) return;
    _loadedStatsRevision = appState.statsRevision;
    _loadWeeklyData(appState);
  }

  int? _pickCurrentBank(AppState appState, (QuizSession, int)? unfinished) {
    final banks = appState.banks;
    if (banks.isEmpty) return null;
    bool exists(int id) => banks.any((b) => b.id == id);
    final current = _currentBankId;
    if (current != null && exists(current)) return current;
    if (unfinished != null) {
      for (final raw in unfinished.$1.bankIds.split(',')) {
        final id = int.tryParse(raw.trim());
        if (id != null && exists(id)) return id;
      }
    }
    for (final id in appState.selectedBankIds) {
      if (exists(id)) return id;
    }
    return banks.first.id;
  }

  List<WorkbenchChapter> _mapChapters(List<Map<String, dynamic>> rows) {
    return [
      for (final r in rows)
        WorkbenchChapter(
          name: (r['name'] as String?) ?? '未分类',
          total: (r['total'] as num?)?.toInt() ?? 0,
          answered: (r['answered'] as num?)?.toInt() ?? 0,
          correct: (r['correct'] as num?)?.toInt() ?? 0,
          due: (r['due'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  WorkbenchData _buildWorkbenchData(AppState appState) {
    final today = DateTime.now();
    final monday = DateTime(today.year, today.month, today.day - (today.weekday - 1));
    const dayLabels = ['一', '二', '三', '四', '五', '六', '日'];
    final weekDays = [
      for (var i = 0; i < 7; i++)
        WorkbenchDay(
          label: dayLabels[i],
          total: _yearlyTotals[
                  dateKeyOf(DateTime(monday.year, monday.month, monday.day + i))] ??
              0,
        ),
    ];
    final banks = [
      for (final b in appState.banks)
        WorkbenchBank(
          id: b.id!,
          name: b.name,
          total: b.questionCount,
          accuracy: _bankAccuracies[b.id],
        ),
    ];
    final unfinished = _unfinished;
    return WorkbenchData(
      banks: banks,
      currentBankId: _currentBankId,
      quote: _hitokoto,
      dueCount: _dueCount,
      todayTotal: _yearlyTotals[dateKeyOf(today)] ?? 0,
      weekTotal: _weekTotal,
      weekAccuracy: _weekAccuracy,
      weekDurationSeconds: _weekDurationSeconds,
      streakDays: _streakDays,
      weekDays: weekDays,
      chapters: _chapters,
      hasUnfinished: unfinished != null,
      unfinishedAnswered: unfinished?.$2 ?? 0,
      unfinishedTotal: unfinished?.$1.totalQuestions ?? 0,
      unfinishedMode: switch (unfinished?.$1.mode) {
        'error_review' => '错题复习',
        'kp_review' => '知识点复习',
        'recent_24h_review' => '近 24h 错题速刷',
        'sequential' => '循序渐进',
        _ => '刷题',
      },
      orderModeLabel: appState.quizOrderMode == QuizOrderMode.original
          ? '原题库顺序'
          : '智能排序',
    );
  }

  Widget _buildWideWorkbench(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Selector<
        AppState,
        ({
          int statsRev,
          String banksKey,
          String selectedKey,
          QuizOrderMode orderMode,
          bool vacation,
          double? balance,
          bool importActive,
          double importProgress,
          String importStatus,
          int previewLen,
        })>(
      selector: (_, s) => (
        statsRev: s.statsRevision,
        banksKey:
            s.banks.map((b) => '${b.id}:${b.name}:${b.questionCount}').join('|'),
        selectedKey: s.selectedBankIds.join(','),
        orderMode: s.quizOrderMode,
        vacation: s.vacationModeEnabled,
        balance: s.aiService?.cachedBalance,
        importActive: s.importTaskActive,
        importProgress: s.importProgress,
        importStatus: s.importStatus,
        previewLen: s.previewQuestions.length,
      ),
      builder: (context, _, __) {
        final appState = context.read<AppState>();
        _syncRevision(appState);
        return HomeWorkbenchView(
          data: _buildWorkbenchData(appState),
          notices: _buildNotices(appState, ac),
          onSelectBank: (id) => unawaited(_selectBank(id)),
          onContinue: () => _continueWorkbench(appState),
          onNewRound: () => unawaited(_startNewRound(appState)),
          onWrongBook: () => unawaited(_openPage(const ErrorBookScreen())),
          onOpenBankManage: () =>
              unawaited(_openPage(const BankManageScreen())),
          onImport: () => unawaited(_openPage(const ImportScreen())),
          onRefresh: () => unawaited(_reloadAll()),
        );
      },
    );
  }

  void _continueWorkbench(AppState appState) {
    if (_unfinished != null) {
      unawaited(_resumeQuiz(appState));
      return;
    }
    unawaited(_startNewRound(appState));
  }

  Future<void> _selectBank(int bankId) async {
    if (_currentBankId == bankId) return;
    final cached = _bankDetailCache[bankId];
    // 单次更新不重复触发重建；缓存未命中时不清空旧 _chapters，防止整页高度骤缩再骤扩卡顿
    _currentBankId = bankId;
    if (cached != null) {
      _dueCount = cached.due;
      _chapters = cached.chapters;
    }
    final appState = context.read<AppState>();
    final alreadyOnly = appState.selectedBankIds.length == 1 &&
        appState.selectedBankIds.contains(bankId);
    setState(() {});
    if (!alreadyOnly) {
      appState.selectOnlyBank(bankId);
    }
    if (cached != null) return;
    await _loadBankDetail(bankId);
  }

  Future<void> _loadBankDetail(int bankId) async {
    final appState = context.read<AppState>();
    final gen = ++_bankDetailLoadGen;
    final rev = appState.statsRevision;
    try {
      final results = await Future.wait([
        appState.countDueReviewCardsForBank(bankId),
        appState.getKnowledgePointOverview(bankId),
      ]);
      final due = results[0] as int;
      final chapters =
          _mapChapters(results[1] as List<Map<String, dynamic>>);
      if (!mounted || appState.statsRevision != rev) return;
      if (_bankDetailLoadedRevision != rev) {
        _bankDetailCache.clear();
        _bankDetailLoadedRevision = rev;
      }
      _bankDetailCache[bankId] = (due: due, chapters: chapters);
      if (_currentBankId != bankId || gen != _bankDetailLoadGen) return;
      setState(() {
        _dueCount = due;
        _chapters = chapters;
      });
    } catch (e, st) {
      if (DatabaseService.isDatabaseClosedError(e)) return;
      Error.throwWithStackTrace(e, st);
    }
  }

  Future<void> _startNewRound(AppState appState) async {
    if (_startingQuiz) return;
    if (appState.vacationModeEnabled) {
      _toast('寒暑假模式中，答题功能已暂停');
      return;
    }
    final bankId = _currentBankId;
    if (bankId == null) {
      await _openPage(const ImportScreen());
      return;
    }
    _startingQuiz = true;
    try {
      appState.selectOnlyBank(bankId);
      await appState.startQuiz();
      if (!mounted) return;
      if (appState.quizQuestions.isEmpty) {
        _toast('所选题库中没有题目，请先导入题目');
        return;
      }
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const QuizScreen()),
      );
      if (!mounted) return;
      _loadedStatsRevision = appState.statsRevision;
      await _loadWeeklyData(appState);
    } finally {
      _startingQuiz = false;
    }
  }

  Future<void> _openPage(Widget page) async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => page),
    );
    if (!mounted) return;
    final appState = context.read<AppState>();
    if (appState.statsRevision != _loadedStatsRevision) {
      _loadedStatsRevision = appState.statsRevision;
      await _loadWeeklyData(appState);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    if (isWideLayout(context)) return _buildWideWorkbench(context);
    return Scaffold(
      backgroundColor: ac.background,
      // 桌面（宽屏）由左侧导航承担品牌与设置入口，顶部再放一条重复的 AppBar
      // 只会白白吃掉一屏高度，所以宽屏不挂 AppBar，刷新入口挪进问候卡。
      appBar: isWideLayout(context)
          ? null
          : AppBar(
              title: ac.isTelemetry
                  ? const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TelemetryBrandMark(size: 18),
                        SizedBox(width: MaoSpace.xs),
                        Text('猫卷'),
                      ],
                    )
                  : ac.isWarmPaper
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            MJLogo(size: 22, color: ac.accent),
                            const SizedBox(width: MaoSpace.xs),
                            const Text('猫卷'),
                          ],
                        )
                      : const Text('猫卷'),
              actions: [
                IconButton(
                  icon: const Icon(Icons.refresh_rounded),
                  tooltip: '刷新',
                  onPressed: _reloadAll,
                ),
                IconButton(
                  icon: const Icon(Icons.settings_outlined),
                  tooltip: '设置',
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const SettingsHubScreen()),
                  ),
                ),
              ],
            ),
      // 手机也走书架工作台：顶部保留品牌/刷新/设置，内容里用横向书架切换题库。
      // 旧的「问候 + 月历」窄屏布局已停用，避免两套首页继续分叉。
      body: _buildWideWorkbench(context),
    );
  }

  /// 待办提示聚合：有内容才占位，无内容零高度。
  /// 首页不再放动作入口，但「需要用户知道的事」仍在此提示。
  List<Widget> _buildNotices(AppState appState, AppThemeColors ac) {
    final list = <Widget>[];
    if (appState.vacationModeEnabled) {
      list.add(_buildVacationBanner(ac));
    }
    if (_statsLoaded &&
        appState.aiService != null &&
        appState.aiService!.cachedBalance != null &&
        appState.aiService!.cachedBalance! > 0 &&
        appState.aiService!.cachedBalance! < 1.0) {
      list.add(_buildBalanceWarning(ac));
    }
    if (appState.importTaskActive) {
      if (!MJImportTask.discarded) {
        list.add(_buildImportProgressCard(appState, ac));
      }
    } else if (appState.previewQuestions.isNotEmpty) {
      list.add(_buildPreviewConfirmCard(appState, ac));
    }
    if (list.isEmpty) return const [];
    return list;
  }

  /// 断点续刷：恢复未完成会话并进入答题页。
  /// 寒暑假模式暂停答题（与「开始」页一致），此时给提示而不是静默失败。
  Future<void> _resumeQuiz(AppState appState) async {
    if (appState.vacationModeEnabled) {
      _toast('寒暑假模式中，答题功能已暂停');
      return;
    }
    final bool ok;
    try {
      ok = await appState.resumeUnfinishedSession();
    } catch (e, st) {
      // 关库竞态（续刷是一次写库）：静默放弃这次进入，等库恢复后再点；
      // 其它异常照旧上抛
      if (DatabaseService.isDatabaseClosedError(e)) return;
      Error.throwWithStackTrace(e, st);
    }
    if (!ok || !mounted) return;
    final nav = Navigator.of(context);
    await nav.push(
      MaterialPageRoute(builder: (_) => const QuizScreen()),
    );
    // 回来后重算：续刷可能已完成该会话，卡片要随之消失
      if (!mounted) return;
      if (appState.statsRevision != _loadedStatsRevision) {
        _loadedStatsRevision = appState.statsRevision;
        await _loadWeeklyData(appState);
      }
  }

  /// v1.0.2 七项改进：断点续刷卡片（最新未完成会话）
  /// 寒暑假模式横幅
  Widget _buildVacationBanner(AppThemeColors ac) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ac.danger.withOpacity(0.1),
        borderRadius: BorderRadius.circular(
            ac.isTelemetry ? 16 : MaoRadius.small),
        border: Border.all(color: ac.danger.withOpacity(0.4)),
      ),
      child: Row(
        children: [
          Icon(Icons.beach_access, color: ac.danger, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '寒暑假模式已开启，答题功能暂停，错题本仍可浏览',
              style: TextStyle(fontSize: MaoType.body, color: ac.danger),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBalanceWarning(AppThemeColors ac) {
    // v1.0.2 UI 设计稿：警告色走主题 tertiary（无硬编码色值）
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ac.accentSoft.withOpacity(0.5),
        borderRadius: BorderRadius.circular(
            ac.isTelemetry ? 16 : MaoRadius.small),
        border: Border.all(color: ac.accent.withOpacity(0.5)),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber, color: ac.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'API 余额不足 ¥1，建议尽快充值以免影响使用',
              style: TextStyle(fontSize: MaoType.body, color: ac.textPrimary),
            ),
          ),
        ],
      ),
    );
  }

  /// 后台导入任务卡：与「开始」页/导入页同一套（MJTaskCard），可取消
  Widget _buildImportProgressCard(AppState appState, AppThemeColors ac) {
    return MJTaskCard(
      progress: appState.importProgress,
      status: appState.importStatus,
      onCancel: () => _cancelImport(appState),
    );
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

  /// v1.27 后台导入：AI 解析完成、待预览确认入口（确认入库或放弃前常驻）
  /// 与「开始」页的同名卡长得一样（同一套 MJSurface 语言）
  Widget _buildPreviewConfirmCard(AppState appState, AppThemeColors ac) {
    return MJSurface(
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const ImportPreviewScreen()),
      ),
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Row(
        children: [
          Icon(Icons.fact_check_rounded, color: ac.accent, size: 18),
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
          Icon(Icons.chevron_right_rounded, color: ac.accent, size: 16),
        ],
      ),
    );
  }
}
