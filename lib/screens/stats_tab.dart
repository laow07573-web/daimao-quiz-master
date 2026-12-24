import 'dart:async';

import '../utils/design_tokens.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/quiz_session.dart';
import '../services/app_state.dart';
import '../services/theme_service.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/telemetry_kit.dart';
import '../utils/accuracy_ranking.dart';
import '../utils/format_utils.dart';
import '../utils/responsive.dart';
import '../widgets/monthly_calendar.dart';
import '../widgets/trend_chart.dart';
import '../widgets/year_heatmap.dart';
import 'error_book_screen.dart';
import 'session_detail_screen.dart';

/// 统计页（v1.0.2 UI 设计稿）：
/// 统计概览（本周/本月/全部 + 四指标）/ 年度坚持（3 月横排日历 + 图例）/
/// 近30天趋势（双 Y 轴）/ 正确率排行 / 错题统计 / 历史记录
class StatsTab extends StatefulWidget {
  const StatsTab({super.key});

  @override
  State<StatsTab> createState() => StatsTabState();
}

class StatsTabState extends State<StatsTab>
    with SingleTickerProviderStateMixin {
  /// 上次已加载的统计数据版本号（见 AppState.statsRevision）：
  /// 变更时自动重载，保证从「开始」页操作后切回统计能看到新数据。
  int _loadedStatsRevision = -1;
  String _period = 'week';

  Map<String, int> _yearlyTotals = {};
  Set<String> _vacationDays = {};
  List<Map<String, dynamic>> _trendData = [];

  int _periodQuestions = 0;
  double _periodAccuracy = 0;
  int _periodDuration = 0;
  int _longestStreak = 0;

  List<Map<String, dynamic>> _bankAccuracy = [];
  List<Map<String, dynamic>> _kpAccuracy = [];
  List<Map<String, dynamic>> _errorStats = [];
  List<QuizSession> _recentSessions = [];
  // v1.0.2 七项改进：历史会话关联的题库名（session_banks）
  Map<int, List<String>> _sessionBankNames = {};

  bool _loading = true;
  bool _hasLoadedOnce = false;
  String? _error;

  /// 统计概览数字的滚动进度（0→1）。
  ///
  /// 为什么由页面持有进度而不是让数字组件自己演入场动画：
  /// 概览卡在 ListView 里，滚出屏幕会被回收、滚回来重新挂载；如果动画写在
  /// 子组件里，每次重新挂载都会从 0 再演一遍（真机反馈：上下滑动时数字会
  /// 重新播放动画）。进度放在页面 State 上，初始为 1（终态），只有点击
  /// 本周/本月/全部时才 forward(from: 0)，重挂载拿到的始终是当前进度。
  late final AnimationController _overviewCtrl;

  @override
  void initState() {
    super.initState();
    _overviewCtrl = AnimationController(
      vsync: this,
      duration: MaoMotion.slow,
      value: 1,
    );
    // 注意：排行/错题统计/历史记录的数据由 _AccuracyRanking 自己在首次
    // 构建时按需触发（见其 didChangeDependencies → onLoaded），不要再在这里
    // 额外调用 _loadRankings，否则进页面会重复查两遍库。
    _loadedStatsRevision = context.read<AppState>().statsRevision;
    _loadAll();
  }

  @override
  void dispose() {
    _overviewCtrl.dispose();
    super.dispose();
  }

  /// 供 MainShell 切 Tab 时调用
  /// v1.0.2 修复：排行/历史/错题统计一并重载（此前只加载一次永不刷新）
  Future<void> refresh() async {
    await _loadAll();
    await _loadRankings();
  }

  Future<void> _loadAll() async {
    // 首次进入显示骨架；已有数据刷新时保留旧内容，避免整页闪屏。
    if (!_hasLoadedOnce) {
      setState(() {
        _loading = true;
        _error = null;
      });
    } else {
      setState(() => _error = null);
    }
    try {
      final appState = context.read<AppState>();
      final yearly = await appState.getYearlyTotals();
      final trend = await appState.getTrendData(days: 365);
      final periodStats = await appState.getPeriodStats(_period);
      final longestStreak = await appState.getPeriodLongestStreak(_period);
      // 周期切换防竞态
      if (!mounted) return;
      setState(() {
        _yearlyTotals = yearly;
        _vacationDays = {
          for (final d in appState.vacationDateRange) dateKeyOf(d)
        };
        _trendData = trend;
        _periodQuestions = periodStats.totalQuestions;
        _periodAccuracy = periodStats.accuracy;
        _periodDuration = periodStats.totalDurationSeconds;
        _longestStreak = longestStreak;
        _loading = false;
        _hasLoadedOnce = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _switchPeriod(String period) async {
    if (_period == period) return;
    setState(() => _period = period);
    try {
      final appState = context.read<AppState>();
      final periodStats = await appState.getPeriodStats(period);
      final longestStreak = await appState.getPeriodLongestStreak(period);
      // 防竞态：切走后的结果丢弃
      if (!mounted || _period != period) return;
      setState(() {
        _periodQuestions = periodStats.totalQuestions;
        _periodAccuracy = periodStats.accuracy;
        _periodDuration = periodStats.totalDurationSeconds;
        _longestStreak = longestStreak;
      });
      // 数据到达后再从 0 滚动到新值，避免旧数据闪动或动画中途被覆盖
      _overviewCtrl.duration = MaoMotion.effective(context, MaoMotion.slow);
      _overviewCtrl.forward(from: 0);
    } catch (_) {
      // 静默
    }
  }

  Future<void> _loadRankings() async {
    try {
      final appState = context.read<AppState>();
      final banks = await appState.getBankAccuracies();
      final kps = await appState.getAccuracyByKnowledgePoint();
      final errors = await appState.getErrorBookStats();
      final sessions = await appState.getRecentSessions(10);
      // v1.0.2 七项改进：会话关联题库名（历史副标题）
      final bankNames = <int, List<String>>{};
      for (final s in sessions) {
        if (s.id != null) {
          bankNames[s.id!] = await appState.getSessionBankNames(s.id!);
        }
      }
      if (!mounted) return;
      setState(() {
        _bankAccuracy = banks
            .map((b) => {
                  'name': b.bankName,
                  'total': b.total,
                  'correct': b.correct,
                  'accuracy': b.accuracy,
                })
            .toList();
        // v1.0.2 修复：按知识点排行键名归一（UI 读 name/accuracy），
        // 缺失知识点兜底「未打标签」，total=0 不除零
        _kpAccuracy = kps.map((k) {
          final total = (k['total'] as num?) ?? 0;
          final correct = (k['correct'] as num?) ?? 0;
          return {
            'name': (k['name'] as String?)?.trim().isNotEmpty ?? false
                ? k['name'] as String
                : '未打标签',
            'total': total,
            'correct': correct,
            'accuracy': total > 0 ? correct / total * 100 : 0.0,
          };
        }).toList();
        _errorStats = errors;
        _recentSessions = sessions;
        _sessionBankNames = bankNames;
      });
    } catch (_) {
      // 排行加载失败不影响主统计展示
    }
  }

  @override
  Widget build(BuildContext context) {
    // 统计口径变化时自动重载（答题结束 / 导入 / 改判 / 模拟数据…）；
    // 仅在统计页处于前台可见时执行，避免 IndexedStack 后台 Tab 在刷题结算转场时抢跑 SQLite + 热力图重建
    final visible =
        (ModalRoute.of(context)?.isCurrent ?? true) && TickerMode.of(context);
    final rev = context.select<AppState, int>((s) => s.statsRevision);
    if (visible && rev != _loadedStatsRevision) {
      _loadedStatsRevision = rev;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) refresh();
      });
    }
    final ac = AppThemeColors.of(context);
    return Scaffold(
      // 宽屏见 [MaoPageHeader]：导航已在左侧，不再重复一条 AppBar
      appBar: isWideLayout(context)
          ? null
          : AppBar(
              title: const Text('统计'),
              actions: [
                IconButton(
                  tooltip: '刷新',
                  icon: const Icon(Icons.refresh),
                  onPressed: () async {
                    await _loadAll();
                    await _loadRankings();
                  },
                ),
              ],
            ),
      // 平板适配：内容限宽居中（手机无影响）；
      // v1.0.3 宽屏重设计：宽屏限宽自动提升至 1080 + 区块双列并排
      body: ResponsivePage(
        maxWidth: MaoWorkbench.maxWidth,
        // 这里原本是 duration: Duration.zero 的 AnimatedSwitcher——零时长的切换器
        // 是死代码（评审记为「该删」），而且它暗示"这里会动"却什么也不做。
        child: _loading
            ? const _StatsSkeleton(key: ValueKey('stats-loading'))
            : _error != null
                ? _ErrorView(
                    key: const ValueKey('stats-error'),
                    error: _error!,
                    onRetry: _loadAll)
                : RefreshIndicator(
                    key: const ValueKey('stats-body'),
                    onRefresh: () async {
                      await _loadAll();
                      await _loadRankings();
                    },
                    child: ListView(
                      padding: EdgeInsets.symmetric(
                        horizontal: workbenchPageGutter(context),
                        vertical: 14,
                      ),
                      children: isWideLayout(context)
                          ? _buildWideSections(ac)
                          : [
                              // 统计口径包含模拟数据时明确提示，避免把模拟数字当成真实成绩
                              ..._simulatedNotice(ac),
                              // 区块进场：fade + 6px 上移错落（仅前几个演，见 _StaggerEnter）
                              _StaggerEnter(
                                index: 0,
                                child: GuideAnchor(
                                  id: GuideAnchorIds.statsOverview,
                                  child: _buildOverview(context),
                                ),
                              ),
                              const SizedBox(height: 14),
                              // 2026-10-08 性能：热力图与趋势图是全页最重的两块，
                              // ① 不做进场错落动画（对整块做大范围 Opacity 正是进页面
                              //    那一下卡顿的来源）② 各自加 RepaintBoundary，滚动时
                              //    不会带着它们一起重绘。
                              _SectionCard(
                                anchorId: GuideAnchorIds.statsHeatmap,
                                title: '年度坚持',
                                child: RepaintBoundary(
                                    child: _buildYearHeatmap(ac)),
                              ),
                              const SizedBox(height: 14),
                              _SectionCard(
                                anchorId: GuideAnchorIds.statsTrend,
                                title: '近一年趋势',
                                child: RepaintBoundary(
                                    child: TrendChart(
                                        days: _trendData,
                                        onDaySelected: _showTrendDayDetail)),
                              ),
                              const SizedBox(height: 14),
                              _StaggerEnter(
                                index: 3,
                                child: _SectionCard(
                                  anchorId: GuideAnchorIds.statsRank,
                                  title: '正确率排行',
                                  child: _AccuracyRanking(
                                    banks: _bankAccuracy,
                                    kps: _kpAccuracy,
                                    onLoaded: _loadRankings,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 14),
                              _StaggerEnter(
                                index: 4,
                                child: _SectionCard(
                                  title: '到期与复习',
                                  child: _ErrorStatsSection(
                                    stats: _errorStats,
                                    onLoaded: _loadRankings,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 14),
                              // v1.0.2 七项改进：隐藏/恢复今日记录入口已移入开发者模式
                              _StaggerEnter(
                                index: 5,
                                child: _SectionCard(
                                  anchorId: GuideAnchorIds.statsHistory,
                                  title: '历史记录',
                                  child: _HistorySection(
                                      sessions: _recentSessions,
                                      bankNames: _sessionBankNames),
                                ),
                              ),
                              const SizedBox(height: 20),
                            ],
                    ),
                  ),
      ),
    );
  }

  /// 宽屏并排时「年度坚持」卡片的目标高度。
  /// 与「近一年趋势」卡片等高：趋势卡内容固定为
  /// 图表 200 + 间距 6 + 翻页控件 + 图例 + 卡片内边距，实测约需 340。
  static const double _quarterCardHeight = 344;

  /// v1.0.3 宽屏重设计：总览全宽；年度坚持/趋势、排行/错题统计两两并排；
  /// 历史记录全宽。窄屏维持原单列（见 build）。
  /// v1.0.3 窗口自适应：并排区块改用 AdaptivePair，窗口拖窄时自动上下堆叠。
  List<Widget> _buildWideSections(AppThemeColors ac) {
    return [
      MaoPageHeader(
        index: '03',
        title: '统计',
        meta: 'STATS / 学习记录',
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: Icon(Icons.refresh, color: ac.textSecondary),
            onPressed: () async {
              await _loadAll();
              await _loadRankings();
            },
          ),
        ],
      ),
      // 提示条在宽屏同样置顶
      ..._simulatedNotice(ac),
      // 区块进场：fade + 6px 上移错落（仅前几个演，见 _StaggerEnter）
      _StaggerEnter(
        index: 0,
        child: GuideAnchor(
          id: GuideAnchorIds.statsOverview,
          child: _buildOverview(context),
        ),
      ),
      const SizedBox(height: 14),
      // v1.28：并排时两卡片等高（用户反馈要求与趋势卡持平）。
      // 趋势图内容高度固定（图表 200 + 翻页条/图例），据此给年度坚持卡
      // 相同的目标高度，两张卡视觉持平。
      AdaptivePair(
        equalHeight: true,
        targetHeight: _quarterCardHeight,
        first: _SectionCard(
          anchorId: GuideAnchorIds.statsHeatmap,
          title: '年度坚持',
          fillHeight: true,
          child: RepaintBoundary(child: _buildYearHeatmap(ac)),
        ),
        second: _SectionCard(
          anchorId: GuideAnchorIds.statsTrend,
          title: '近一年趋势',
          fillHeight: true,
          child: RepaintBoundary(
              child: TrendChart(
                  days: _trendData, onDaySelected: _showTrendDayDetail)),
        ),
      ),
      const SizedBox(height: 14),
      AdaptivePair(
        first: _StaggerEnter(
          index: 3,
          child: _SectionCard(
            anchorId: GuideAnchorIds.statsRank,
            title: '正确率排行',
            child: _AccuracyRanking(
              banks: _bankAccuracy,
              kps: _kpAccuracy,
              onLoaded: _loadRankings,
            ),
          ),
        ),
        second: _StaggerEnter(
          index: 4,
          child: _SectionCard(
            title: '到期与复习',
            child: _ErrorStatsSection(
              stats: _errorStats,
              onLoaded: _loadRankings,
            ),
          ),
        ),
      ),
      const SizedBox(height: 14),
      _StaggerEnter(
        index: 5,
        child: _SectionCard(
          anchorId: GuideAnchorIds.statsHistory,
          title: '历史记录',
          child: _HistorySection(
              sessions: _recentSessions, bankNames: _sessionBankNames),
        ),
      ),
      const SizedBox(height: 20),
    ];
  }

  /// 年度坚持 = 整年热力图（GitHub 贡献图样式）
  ///
  /// v1.28 三次修订：用户明确要求改回 GitHub 贡献图的样式。
  /// 一年 53 周 × 7 天，整年铺满卡片宽度（格子按可用宽自适应），
  /// 一眼看全年坚持情况；点击某天弹轻量详情。
  Widget _buildYearHeatmap(AppThemeColors ac) {
    final now = DateTime.now();
    final todayKey = MonthCalendar.dateKeyOf(now);
    final year = now.year;

    // 年度摘要：有记录天数 / 全年题量（口径与统计一致）
    var activeDays = 0;
    var yearTotal = 0;
    _yearlyTotals.forEach((k, v) {
      if (!k.startsWith('$year-')) return;
      if (v > 0) activeDays++;
      yearTotal += v;
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        YearHeatmap(
          year: year,
          dailyTotals: _yearlyTotals,
          vacationDays: _vacationDays,
          todayKey: todayKey,
          onDayTap: (key) => _showDayDetail(key, _yearlyTotals[key] ?? 0, ac),
        ),
        const SizedBox(height: MaoSpace.sm),
        // 图例：少 / 达标 / 多 / 今天（横向可换行，避免窄屏挤压）
        Wrap(
          spacing: MaoSpace.xs,
          runSpacing: MaoSpace.xxs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _LegendItem(color: _heatColor(10, ac), label: '少'),
            _LegendItem(color: _heatColor(80, ac), label: '达标'),
            _LegendItem(color: _heatColor(250, ac), label: '多'),
            Row(mainAxisSize: MainAxisSize.min, children: [
              // 「今天」保持 accent 强调环，不参与热力色阶
              Container(
                width: ac.isTelemetry ? 11 : 13,
                height: ac.isTelemetry ? 11 : 13,
                decoration: BoxDecoration(
                  shape: ac.isTelemetry ? BoxShape.circle : BoxShape.rectangle,
                  border: Border.all(color: ac.accent, width: MaoLine.width),
                  borderRadius: ac.isTelemetry ? null : MaoRadius.chipBorder,
                ),
              ),
              const SizedBox(width: MaoSpace.xxs),
              Text('今天',
                  style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
            ]),
          ],
        ),
        const SizedBox(height: MaoSpace.xxs),
        // 年度摘要：单独一行，右对齐；窄屏也不会挤掉
        Align(
          alignment: Alignment.centerRight,
          child: Text.rich(
            // 数字等宽 + 「数字+空格+汉字」间距；年度摘要是实义数据 → textSecondary
            TextSpan(
              style: MaoType.microStyle.copyWith(color: ac.textSecondary),
              children: [
                TextSpan(
                    text: '$activeDays',
                    style:
                        MaoType.number(MaoType.micro, weight: FontWeight.w500)),
                const TextSpan(text: ' 天有记录 · 共 '),
                TextSpan(
                    text: '$yearTotal',
                    style:
                        MaoType.number(MaoType.micro, weight: FontWeight.w500)),
                const TextSpan(text: ' 题'),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  /// 点击趋势图某天：弹出当日详情。
  ///
  /// 用户原话：「要做到点击显示详细数据（今日刷题量与正确率）」。
  /// 此前 TrendChart 根本没接 onDaySelected，点了没有任何反应。
  void _showTrendDayDetail(Map<String, dynamic> day) {
    final ac = AppThemeColors.of(context);
    final date = day['date'] as DateTime;
    final total = (day['total'] as num?)?.toInt() ?? 0;
    final accuracy = (day['accuracy'] as num?)?.toDouble() ?? 0;
    final prev = previousDayTotal([..._trendData], date);
    final delta = prev == null ? null : total - prev.round();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(
            MaoSpace.lg, MaoSpace.xs, MaoSpace.lg, MaoSpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${date.year} 年 ${date.month} 月 ${date.day} 日',
                style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
            const SizedBox(height: MaoSpace.sm),
            Row(
              children: [
                _TrendDetailItem(
                    label: '刷题量',
                    value: '$total',
                    suffix: '题',
                    color: ac.textPrimary),
                const SizedBox(width: MaoSpace.lg),
                _TrendDetailItem(
                    label: '正确率',
                    value: accuracy.toStringAsFixed(1),
                    suffix: '%',
                    color: ac.accent),
              ],
            ),
            if (delta != null) ...[
              const SizedBox(height: MaoSpace.sm),
              Text(
                delta == 0
                    ? '与前一天持平'
                    : delta > 0
                        ? '比前一天多 $delta 题'
                        : '比前一天少 ${delta.abs()} 题',
                style: MaoType.captionStyle
                    .copyWith(color: delta >= 0 ? ac.textPrimary : ac.accent),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 点击热力图某天：弹出当日详情（保持轻量，不跳页）
  void _showDayDetail(String dateKey, int total, AppThemeColors ac) {
    final parts = dateKey.split('-');
    final label =
        '${parts[0]} 年 ${int.parse(parts[1])} 月 ${int.parse(parts[2])} 日';
    final isVacation = _vacationDays.contains(dateKey);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(
            MaoSpace.lg, MaoSpace.xs, MaoSpace.lg, MaoSpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
            const SizedBox(height: MaoSpace.sm),
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: YearHeatmap.levelColor(total, ac),
                    borderRadius: BorderRadius.circular(MaoRadius.small),
                  ),
                ),
                const SizedBox(width: MaoSpace.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text.rich(
                        TextSpan(
                          style: MaoType.h3Style
                              .copyWith(color: ac.textPrimary, fontSize: 15),
                          children: [
                            if (isVacation)
                              const TextSpan(text: '假期模式（不计入统计）')
                            else if (total > 0) ...[
                              const TextSpan(text: '刷题 '),
                              TextSpan(
                                  text: '$total',
                                  style: MaoType.number(15,
                                      weight: FontWeight.w600)),
                              const TextSpan(text: ' 道'),
                            ] else
                              const TextSpan(text: '当天没有刷题记录'),
                          ],
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        total >= 200
                            ? '完成量很高'
                            : total >= 50
                                ? '达标（50 题以上）'
                                : total > 0
                                    ? '有练习，继续加油'
                                    : '休息也是备考的一部分',
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 热力三档（少/达标/多）：从 accent 派生的实色档位（见 [levelShade]）。
  /// 墨黑主题 accent 是中性灰，透明度分档会退化成灰阶，故提饱和派生。
  Color _heatColor(int total, AppThemeColors ac) {
    if (total <= 0) return ac.border;
    if (total < 50) return levelShade(ac.accent, ac.surface, 0.30);
    if (total < 200) return levelShade(ac.accent, ac.surface, 0.58);
    return levelShade(ac.accent, ac.surface, 1.0);
  }

  Widget _buildOverview(BuildContext context) {
    final ac = AppThemeColors.of(context);
    if (ac.isTelemetry) {
      return _buildTelemetryOverview(context, ac);
    }
    // 2026-10-08 真机反馈：四项指标挤在一行时，「学习时长」这类复合读数
    // （如 2天11时）会被 FittedBox 压小、并与相邻读数几乎贴在一起。
    // 窄屏改为 2×2：每格可用宽度翻倍，读数不再被压缩；宽屏空间充足仍走一行四格。
    //
    // 数字滚动进度来自 _overviewCtrl（见字段注释）：只有周期切换会从 0 演一次，
    // 滚动导致的重挂载只会读到当前进度，不会重新播放。
    return AnimatedBuilder(
      animation: _overviewCtrl,
      builder: (context, _) {
        final progress = _overviewCtrl.value;
        final stats = <Widget>[
          // 瑞士版式：四个指标一律墨色数字，红只留给「当前周期」与热力块，
          // 否则一屏四色数字会失去层级（旧版用 success/danger 标语义）。
          _OverviewStat(
            label: '刷题量',
            value: _periodQuestions,
            color: ac.textPrimary,
            progress: progress,
          ),
          _OverviewStat(
            label: '正确率',
            value: _periodAccuracy,
            decimals: 1,
            suffix: '%',
            color: ac.textPrimary,
            progress: progress,
          ),
          _OverviewStat(
            label: '学习时长',
            value: _periodDuration,
            // 复合读数（'4天23时'）没有裸数值形态，按数值滚动再交给 format
            format: (v) => _formatDuration(v.round()),
            color: ac.textPrimary,
            progress: progress,
          ),
          _OverviewStat(
            label: '最长连击',
            value: _longestStreak,
            suffix: ' 天',
            color: ac.textPrimary,
            progress: progress,
          ),
        ];
        final perRow = isWideLayout(context) ? 4 : 2;
        final rows = <Widget>[];
        for (var i = 0; i < stats.length; i += perRow) {
          if (rows.isNotEmpty) rows.add(const SizedBox(height: MaoSpace.lg));
          rows.add(Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var j = 0; j < perRow; j++) ...[
                if (j > 0) const SizedBox(width: MaoSpace.md),
                Expanded(child: stats[i + j]),
              ],
            ],
          ));
        }
        return _SectionCard(
          title: '统计概览',
          trailing: _PeriodChips(
            current: _period,
            onChanged: _switchPeriod,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: rows,
          ),
        );
      },
    );
  }

  /// 精密仪表风格（Nothing OS 启发）的统计总览：
  /// 反白圆形正确率主仪表盘 + 三张 1px 细线几何微图表 Bento 卡。
  Widget _buildTelemetryOverview(BuildContext context, AppThemeColors ac) {
    final periodCaption = switch (_period) {
      'week' => '本周',
      'month' => '本月',
      _ => '全部',
    };
    final qTarget = switch (_period) {
      'week' => 350.0,
      'month' => 1500.0,
      _ => 5000.0,
    };
    final durTarget = switch (_period) {
      'week' => 7 * 1800.0,
      'month' => 30 * 1800.0,
      _ => 120 * 3600.0,
    };

    return AnimatedBuilder(
      animation: _overviewCtrl,
      builder: (context, _) {
        final progress = _overviewCtrl.value;
        final shownQ = overviewReadoutValue(_periodQuestions, progress).round();
        final shownAcc = overviewReadoutValue(_periodAccuracy, progress);
        final shownDur = overviewReadoutValue(_periodDuration, progress).round();
        final shownStreak =
            overviewReadoutValue(_longestStreak, progress).round();

        final wide = isWideLayout(context);
        final discTile = SizedBox(
          height: 174,
          child: TelemetryFocalDisc(
            label: '正确率',
            value: '${shownAcc.toStringAsFixed(1)}%',
            caption: periodCaption,
          ),
        );

        final qTile = _TelemetryMetricTile(
          title: '刷题量',
          value: '$shownQ',
          subtitle: '$periodCaption累计',
          gauge: TelemetryArcGauge(
            ratio: qTarget > 0 ? (shownQ / qTarget).clamp(0.0, 1.0) : 0,
            height: 62,
          ),
        );

        final durTile = _TelemetryMetricTile(
          title: '学习时长',
          value: _formatDuration(shownDur),
          subtitle: '专注记录',
          gauge: TelemetryDotMatrixGrid(
            ratio: durTarget > 0 ? (shownDur / durTarget).clamp(0.0, 1.0) : 0,
            height: 62,
          ),
        );

        final streakTile = _TelemetryMetricTile(
          title: '最长连击',
          value: '$shownStreak',
          suffix: '天',
          subtitle: '连续达标',
          gauge: TelemetryOrbitGauge(
            ratio: (shownStreak / 30.0).clamp(0.0, 1.0),
            height: 62,
          ),
        );

        final grid = wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(child: discTile),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(child: qTile),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(child: durTile),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(child: streakTile),
                ],
              )
            : Column(
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(child: discTile),
                      const SizedBox(width: MaoSpace.sm),
                      Expanded(child: qTile),
                    ],
                  ),
                  const SizedBox(height: MaoSpace.sm),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(child: durTile),
                      const SizedBox(width: MaoSpace.sm),
                      Expanded(child: streakTile),
                    ],
                  ),
                ],
              );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: ac.accent,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
                Expanded(
                  child: Text(
                    '统计概览',
                    style: MaoType.h2Style.copyWith(color: ac.textPrimary),
                  ),
                ),
                _PeriodChips(current: _period, onChanged: _switchPeriod),
              ],
            ),
            const SizedBox(height: MaoSpace.sm),
            grid,
          ],
        );
      },
    );
  }

  /// 模拟数据相关的提示条。
  ///
  /// 两种情况都要说清楚，否则模拟数据会「凭空消失」：
  /// · 已纳入统计 → 提醒这些不是真实学习记录；
  /// · 库里有模拟数据但未纳入（开关被关掉）→ 明确告知 + 一键纳入。
  ///   此前这种情况一个字都不提示，用户看到的是「模拟数据没法显示出来」。
  List<Widget> _simulatedNotice(AppThemeColors ac) {
    final (included, hasSim) = context.select<AppState, (bool, bool)>(
      (s) => (s.includeSimulatedStats, s.hasSimulatedData),
    );
    if (!included && !hasSim) return const [];
    return [
      Container(
        padding: const EdgeInsets.symmetric(
            horizontal: MaoSpace.sm, vertical: MaoSpace.xs),
        decoration: BoxDecoration(
          // 提示条是轻量横幅（非卡片）：瑞士版只留一条强调红细线，
          // 平涂无底色、直角无圆角。
          color: Colors.transparent,
          borderRadius: BorderRadius.zero,
          border: Border.all(color: ac.accent, width: MaoLine.width),
        ),
        child: Row(
          children: [
            Icon(Icons.science_outlined, size: 15, color: ac.accent),
            const SizedBox(width: MaoSpace.xs),
            Expanded(
              child: Text(
                included
                    ? '当前统计包含模拟数据（开发者模式生成），并非真实学习记录'
                    : '检测到模拟数据（开发者模式生成），当前未纳入统计，所以统计页看不到它们',
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
              ),
            ),
            if (!included) ...[
              const SizedBox(width: MaoSpace.xs),
              TextButton(
                onPressed: () =>
                    context.read<AppState>().setIncludeSimulatedStats(true),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                      horizontal: MaoSpace.xs, vertical: 0),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text('纳入统计',
                    style: MaoType.captionStyle.copyWith(color: ac.accent)),
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 14),
    ];
  }

  /// 时长格式化（概览四格专用）。
  /// 用紧凑写法：四格并排时 '119h25m' 这类长值会被截断，
  /// 紧凑格式（'4天23时'）能放下且不丢信息。
  String _formatDuration(int seconds) => fmtDurationCompact(seconds);
}

/// 趋势图当日详情里的一项读数（刷题量 / 正确率）。
class _TrendDetailItem extends StatelessWidget {
  const _TrendDetailItem(
      {required this.label,
      required this.value,
      required this.suffix,
      required this.color});

  final String label;
  final String value;
  final String suffix;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(value,
                style: MaoType.h1Style
                    .copyWith(color: color, fontWeight: FontWeight.w700)),
            const SizedBox(width: 2),
            Text(suffix,
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
          ],
        ),
        Text(label,
            style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
      ],
    );
  }
}

class _PeriodChips extends StatelessWidget {
  const _PeriodChips({required this.current, required this.onChanged});

  final String current;
  final ValueChanged<String> onChanged;

  static const _options = [
    ('week', '本周'),
    ('month', '本月'),
    ('all', '全部'),
  ];

  @override
  Widget build(BuildContext context) {
    // 周期筛选收敛到组件库 MJChip（手搓 chips 的选中态/水波/圆角不再各画各的）
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (value, label) in _options) ...[
          if (value != _options.first.$1) const SizedBox(width: MaoSpace.xxs),
          MJChip(
            label: label,
            selected: current == value,
            onTap: () => onChanged(value),
            dense: true,
          ),
        ],
      ],
    );
  }
}

/// 统计概览读数的显示值。
///
/// [progress] 为 1（默认）时直接返回终值——这是「滚动重挂载后立刻显示真实数字」
/// 的保证；只有点「本周/本月/全部」时页面才会把进度从 0 推上来，读数随之滚动。
double overviewReadoutValue(num value, double progress) =>
    value * progress.clamp(0.0, 1.0);

class _OverviewStat extends StatelessWidget {
  const _OverviewStat({
    required this.label,
    required this.value,
    this.decimals = 0,
    this.suffix = '',
    this.format,
    required this.color,
    this.progress = 1,
  });

  final String label;
  final num value;
  final int decimals;
  final String suffix;

  /// 自定义格式化（学习时长这类复合读数用）：按滚动中的数值再交给 format。
  final String Function(num value)? format;
  final Color color;

  /// 数字滚动进度（0→1）。默认 1 = 直接显示终值；
  /// 只有「本周/本月/全部」切换时由页面把进度从 0 推上来。
  final double progress;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    // 进度只缩放数值本身，不动布局；到达终态后渲染结果与静态数字完全一致。
    final shown = overviewReadoutValue(value, progress);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 等宽数字：四个指标并排时数位对齐；FittedBox 兜底防截断
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: format != null
              ? MaoNumber(format!(shown),
                  size: MaoType.h1, weight: FontWeight.w700, color: color)
              : MaoNumber(
                  decimals > 0
                      ? shown.toStringAsFixed(decimals)
                      : '${shown.round()}',
                  size: MaoType.h1,
                  weight: FontWeight.w700,
                  color: color,
                  suffix: suffix.isEmpty ? null : suffix),
        ),
        const SizedBox(height: MaoSpace.xxs + 1),
        // 指标标签是实义说明 → textSecondary（tertiary 只留占位/装饰）
        Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
      ],
    );
  }
}

/// 区块进场：fade + 6px 上移，按 [MaoMotion.stagger] 节拍错落。
/// 只演前 [MaoMotion.staggerMax] 个，超出直接显示——长列表不做开幕典礼。
/// 本页私有：错落是统计页的编排需求，不做成全站组件。
///
/// 2026-10-10 动效评审：错落**每次进统计页都重播**，而统计页是底部导航的一级
/// 页面、一天要进出几十次——重复的开场编排会从"精致"变成"拖沓"。改为每次启动
/// 只演一遍（[_staggerPlayed] 是进程级标志），之后各区块直接呈现。
class _StaggerEnter extends StatelessWidget {
  const _StaggerEnter({required this.index, required this.child});

  static bool _staggerPlayed = false;

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (index >= MaoMotion.staggerMax || _staggerPlayed) {
      return child;
    }
    final delay = MaoMotion.stagger * index;
    final total = MaoMotion.normal + delay;
    // 错拍段先保持 t=0（不可见），到点后在剩余时长内落位
    final delayFrac = delay.inMilliseconds / total.inMilliseconds;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: MaoMotion.effective(context, total),
      curve: Interval(delayFrac, 1.0, curve: MaoMotion.standard),
      onEnd: () {
        if (index == 0) _staggerPlayed = true;
      },
      child: child,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child:
            Transform.translate(offset: Offset(0, 6 * (1 - t)), child: child),
      ),
    );
  }
}

/// 加载骨架：按「区块卡」形态占位（标题条 + 一行读数 + 一行说明），
/// 比转圈更接近真实布局，淡切到真内容时不跳版。
class _StatsSkeleton extends StatelessWidget {
  const _StatsSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(14),
      physics: const NeverScrollableScrollPhysics(),
      children: [
        for (var i = 0; i < 3; i++) ...[
          const MJSurface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    MJSkeleton(width: MaoLine.accentBarWidth, height: 14),
                    SizedBox(width: MaoSpace.xs),
                    MJSkeleton(width: 72, height: 14),
                  ],
                ),
                SizedBox(height: MaoSpace.sm),
                MJSkeleton(height: 32, radius: MaoRadius.small),
                SizedBox(height: MaoSpace.xs),
                MJSkeleton(width: 120, height: 10),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],
      ],
    );
  }
}

/// 热力图例条目（少/达标/多）
class _LegendItem extends StatelessWidget {
  const _LegendItem({required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: ac.isTelemetry ? 11 : 14,
          height: ac.isTelemetry ? 11 : 14,
          decoration: BoxDecoration(
            color: color,
            shape: ac.isTelemetry ? BoxShape.circle : BoxShape.rectangle,
            borderRadius:
                ac.isTelemetry ? null : BorderRadius.circular(MaoRadius.chip),
          ),
        ),
        const SizedBox(width: 3),
        Text(label,
            style:
                TextStyle(fontSize: MaoType.caption, color: ac.textSecondary)),
        const SizedBox(width: 8),
      ],
    );
  }
}

/// 精密仪表风格单格指标卡：标题 + 点阵大数 + 1px 细线几何微图表。
class _TelemetryMetricTile extends StatelessWidget {
  const _TelemetryMetricTile({
    required this.title,
    required this.value,
    required this.subtitle,
    required this.gauge,
    this.suffix,
  });

  final String title;
  final String value;
  final String subtitle;
  final Widget gauge;
  final String? suffix;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      radius: 22,
      padding: const EdgeInsets.fromLTRB(
          MaoSpace.md, MaoSpace.sm + 2, MaoSpace.md, MaoSpace.sm + 2),
      child: SizedBox(
        height: 144,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.h3Style.copyWith(
                      fontSize: 13,
                      color: ac.textPrimary,
                    ),
                  ),
                ),
                Text(
                  subtitle,
                  style: MaoType.microStyle.copyWith(
                    color: ac.textTertiary,
                    fontSize: 9.5,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: DotMatrixText(
                value,
                dotSize: 3.1,
                dotGap: 1.1,
                charGap: 3.6,
                color: ac.textPrimary,
                suffix: suffix,
                suffixColor: ac.textSecondary,
              ),
            ),
            const Spacer(),
            gauge,
          ],
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.child,
    this.trailing,
    this.fillHeight = false,
    this.anchorId,
  });

  final String title;
  final Widget child;
  final Widget? trailing;

  /// v1.28：并排等高时置 true —— 内容区用 Expanded 撑满卡片高度，
  /// 使相邻两张卡片视觉持平（配合 AdaptivePair.equalHeight）。
  /// 单列场景保持 false（高度由内容决定，避免无界高度下 Expanded 报错）。
  final bool fillHeight;

  /// 引导锚点：窄/宽两套布局都会构造 _SectionCard，
  /// 锚点在这里统一挂，省得两边各写一遍（写漏一边就等于平板丢引导）。
  final String? anchorId;

  @override
  Widget build(BuildContext context) {
    Column body({required bool bounded}) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
          children: [
            MJSectionHeader(title: title, trailing: trailing),
            const SizedBox(height: MaoSpace.sm),
            // 2026-10-19 桌面版式：等高时有固定高度，内容若仍顶对齐就会在卡片
            // 底部留一大片空白（年度坚持尤其明显）。有界高度时占满 + 垂直居中，
            // 空白均分到上下；**无界高度（单列堆叠）时绝不能加 flex**，
            // 否则 RenderFlex 直接抛「非零 flex 但高度无界」。
            if (bounded) Expanded(child: Center(child: child)) else child,
          ],
        );
    final content = fillHeight
        ? LayoutBuilder(
            builder: (context, c) => body(bounded: c.maxHeight.isFinite))
        : body(bounded: false);
    // 精密暗色：区块容器统一为发丝描边面板
    final card = MJSurface(
      padding: const EdgeInsets.all(MaoSpace.sm + 2),
      child: content,
    );
    final id = anchorId;
    return id == null ? card : GuideAnchor(id: id, child: card);
  }
}

/// 正确率排行：按题库 + 按知识点（懒加载）
class _AccuracyRanking extends StatefulWidget {
  const _AccuracyRanking({
    required this.banks,
    required this.kps,
    required this.onLoaded,
  });

  final List<Map<String, dynamic>> banks;
  final List<Map<String, dynamic>> kps;
  final Future<void> Function() onLoaded;

  @override
  State<_AccuracyRanking> createState() => _AccuracyRankingState();
}

class _AccuracyRankingState extends State<_AccuracyRanking> {
  bool _byBank = true;
  bool _loaded = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded) {
      _loaded = true;
      widget.onLoaded();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    // 排行按正确率降序（同率时作答多的在前）——查询层顺序另有用途，见
    // lib/utils/accuracy_ranking.dart。
    final data = rankAccuracyRows(_byBank ? widget.banks : widget.kps);
    return Column(
      children: [
        // 维度切换收敛到组件库 MJSegmentedControl（凹槽+滑块，取代手搓按钮对）
        MJSegmentedControl<bool>(
          segments: const [(true, '按题库'), (false, '按知识点')],
          value: _byBank,
          onChanged: (v) => setState(() => _byBank = v),
          dense: true,
        ),
        const SizedBox(height: 10),
        // 切换过渡收敛到组件库 MJSwitchFade：旧内容立即移除、新内容淡入上移。
        // 之前用 AnimatedSwitcher 交叉淡入——新旧两份列表同时存在，真机反馈
        // 「切换存在重叠画面」，且高度不同的两份还会互相挤压。
        MJSwitchFade(
          switchKey: 'ranking-$_byBank-${data.length}',
          child: data.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text('暂无数据，刷几道题后再来看看',
                      style: TextStyle(
                          color: ac.textSecondary, fontSize: MaoType.caption)),
                )
              : ClipRect(
                  child: Column(
                    children: [
                      for (final (i, item) in data.take(8).indexed)
                        _RankingSlideIn(
                          key: ValueKey('ranking-$_byBank-$i-${item['name']}'),
                          replayKey: 'ranking-$_byBank-$i-${item['name']}',
                          index: i,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Column(
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '${item['name']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                            fontSize: MaoType.body,
                                            color: ac.textPrimary),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Container(
                                      width: 8,
                                      height: 8,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: accuracyTierColor(
                                            (item['accuracy'] as num?)
                                                    ?.toDouble() ??
                                                0,
                                            ac),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    MaoNumber(
                                      (item['accuracy'] as num?)
                                              ?.toStringAsFixed(1) ??
                                          '0.0',
                                      size: MaoType.body,
                                      weight: FontWeight.w600,
                                      color: ac.textPrimary,
                                      suffix: '%',
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                SizedBox(
                                  height: 3,
                                  child: Stack(
                                    children: [
                                      Positioned.fill(
                                        child: ColoredBox(color: ac.border),
                                      ),
                                      FractionallySizedBox(
                                        alignment: Alignment.centerLeft,
                                        widthFactor:
                                            (((item['accuracy'] as num?)
                                                            ?.toDouble() ??
                                                        0) /
                                                    100)
                                                .clamp(0.0, 1.0)
                                                .toDouble(),
                                        child: ColoredBox(
                                          color: accuracyTierColor(
                                              (item['accuracy'] as num?)
                                                      ?.toDouble() ??
                                                  0,
                                              ac),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }
}

/// 正确率排行的一行：从右侧滑入，前一行开始后下一行再进。
/// 50ms 行距 + 240ms easeOutCubic；reduce-motion 时直接显示终态。
class _RankingSlideIn extends StatefulWidget {
  const _RankingSlideIn({
    super.key,
    required this.index,
    required this.replayKey,
    required this.child,
  });

  final int index;
  final String replayKey;
  final Widget child;

  @override
  State<_RankingSlideIn> createState() => _RankingSlideInState();
}

class _RankingSlideInState extends State<_RankingSlideIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  Timer? _delay;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: MaoMotion.inkWipe,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduled) return;
    _scheduled = true;
    if (MaoMotion.reduced(context)) {
      _controller.value = 1;
    } else {
      _delay = Timer(
        Duration(milliseconds: 28 * widget.index.clamp(0, MaoMotion.staggerMax)),
        () {
          if (mounted) _controller.forward();
        },
      );
    }
  }

  @override
  void didUpdateWidget(covariant _RankingSlideIn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.replayKey != widget.replayKey) {
      _delay?.cancel();
      _controller.reset();
      if (MaoMotion.reduced(context)) {
        _controller.value = 1;
      } else {
        _delay = Timer(
          Duration(milliseconds: 28 * widget.index.clamp(0, MaoMotion.staggerMax)),
          () {
            if (mounted) _controller.forward();
          },
        );
      }
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = MaoMotion.lively.transform(_controller.value);
        return Opacity(
          opacity: 0.10 + 0.90 * t,
          child: Transform.translate(
            // 文字从右侧滑入；只做水平位移，避免整行倾斜后正文发虚。
            offset: Offset(18.0 * (1 - t), 0),
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// 错题统计：总数/待复习卡片 + 按题库分布
class _ErrorStatsSection extends StatelessWidget {
  const _ErrorStatsSection({required this.stats, required this.onLoaded});

  final List<Map<String, dynamic>> stats;
  final Future<void> Function() onLoaded;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final totalCount =
        stats.fold<int>(0, (sum, s) => sum + ((s['all_count'] as int?) ?? 0));
    final dueCount =
        stats.fold<int>(0, (sum, s) => sum + ((s['due_count'] as int?) ?? 0));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: _ErrorCard(
                label: '到期/收藏',
                value: '$totalCount',
                color: ac.danger,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const ErrorBookScreen(initialFilter: 'all'),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _ErrorCard(
                label: '已到期',
                value: '$dueCount',
                color: ac.accent,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) =>
                        const ErrorBookScreen(initialFilter: 'wrong'),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // P3-⑥：这两个数只统计 FSRS 到期卡与收藏，不是「全部历史错题」。
        // 不改查询口径，至少把标题/说明改成与实际口径一致，避免误导。
        Text('统计口径：到期待复习（FSRS 到期 ∪ 收藏），不含全部历史错题',
            style: TextStyle(fontSize: MaoType.micro, color: ac.textTertiary)),
        const SizedBox(height: 12),
        Text('按题库分布',
            style: TextStyle(fontSize: MaoType.body, color: ac.textSecondary)),
        const SizedBox(height: 6),
        if (stats.isEmpty)
          // 空状态：还没有到期/收藏的错题（与上面的口径保持一致）
          Text('还没有到期或收藏的错题',
              style: TextStyle(fontSize: MaoType.body, color: ac.textSecondary))
        else
          for (final s in stats.take(5))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${s['bank_name']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 数字等宽 + 「数字+空格+汉字」间距（到期/收藏是实义数据）
                  Flexible(
                    child: Text.rich(
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      TextSpan(
                        style: TextStyle(
                            fontSize: MaoType.caption, color: ac.textSecondary),
                        children: [
                          const TextSpan(text: '到期 '),
                          TextSpan(
                              text: '${s['due_count'] ?? 0}',
                              style: MaoType.number(MaoType.caption,
                                  weight: FontWeight.w400)),
                          const TextSpan(text: ' · 收藏 '),
                          TextSpan(
                              text: '${s['bookmark_count'] ?? 0}',
                              style: MaoType.number(MaoType.caption,
                                  weight: FontWeight.w400)),
                          // v1.0.2 FSRS 可见化：该题库最早到期的卡（SQL 只取 <= now 的卡，
                          // 只可能是「已到期/今天」，写「下次到期」语义自相矛盾）
                          if (s['next_due_at'] is String &&
                              DateTime.tryParse(s['next_due_at'] as String) !=
                                  null)
                            TextSpan(
                                text:
                                    ' · 最早到期：${relativeDayLabel(DateTime.parse(s['next_due_at'] as String))}'),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({
    required this.label,
    required this.value,
    required this.color,
    required this.onTap,
  });

  final String label;
  final String value;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    // 可点指标卡走组件库次级面板（不再自拼淡底+圆角）
    return MJSurface(
      tone: MJTone.alt,
      radius: MaoRadius.small,
      padding: const EdgeInsets.symmetric(vertical: 12),
      onTap: onTap,
      child: Column(
        children: [
          // v1.0.2 UI 设计稿：数值带单位（0题错题总数 / 0题待复习）；
          // 等宽数字 + 「数字+空格+汉字」间距（单位走 MaoNumber 后缀机制）
          MaoNumber(value,
              size: MaoType.h2,
              weight: FontWeight.w700,
              color: color,
              suffix: ' 题'),
          Text(label,
              style: TextStyle(
                  fontSize: MaoType.caption, color: ac.textSecondary)),
        ],
      ),
    );
  }
}

/// 历史记录：最近 10 次会话
class _HistorySection extends StatelessWidget {
  const _HistorySection({required this.sessions, required this.bankNames});

  final List<QuizSession> sessions;
  // v1.0.2 七项改进：session_id → 关联题库名
  final Map<int, List<String>> bankNames;

  /// 会话标签。模拟数据优先标注——它的 source='simulation' 而 mode 仍是
  /// single/mixed，只看 mode 会把它显示成「单题库」，让人误以为是真实记录。
  String _modeLabel(QuizSession s) {
    if (s.source == 'simulation') return '模拟数据';
    return _modeByMode(s.mode);
  }

  String _modeByMode(String mode) {
    switch (mode) {
      case 'kp_review':
        return '知识点复习';
      case 'error_review':
        return '错题重刷';
      case 'recent_24h_review':
        return '近 24h 错题速刷';
      case 'sequential':
        return '循序渐进';
      case 'mixed':
        return '混合题库';
      case 'single':
        // v1.0.2 修复：单题库模式不再误标为「全部题库」
        return '单题库';
      case 'practice':
        return '练习模式';
      case 'memorize':
        return '背题模式';
      case 'simulation':
        return '模拟数据';
      default:
        return '全部题库';
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    if (sessions.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Center(
          // v1.0.2 UI 设计稿：空状态提示
          child: Text('暂无练习记录',
              style:
                  TextStyle(fontSize: MaoType.body, color: ac.textSecondary)),
        ),
      );
    }
    return Column(
      children: [
        for (final s in sessions)
          InkWell(
            borderRadius: BorderRadius.circular(MaoRadius.small),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => SessionDetailScreen(session: s),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _modeLabel(s),
                          style: TextStyle(
                              fontSize: MaoType.body,
                              fontWeight: FontWeight.w600,
                              // 模拟数据降一级文字色，和真实记录一眼可分
                              //（实义标签仍用 secondary；tertiary 只留占位/装饰）
                              color: s.source == 'simulation'
                                  ? ac.textSecondary
                                  : ac.textPrimary),
                        ),
                        // v1.0.2 七项改进：会话关联题库名副标题
                        if (s.id != null &&
                            (bankNames[s.id]?.isNotEmpty ?? false))
                          Text(
                            (() {
                              final names = bankNames[s.id]!;
                              // 「数字+空格+汉字」间距与全站一致
                              return names.take(2).join('、') +
                                  (names.length > 2
                                      ? ' 等 ${names.length} 个'
                                      : '');
                            })(),
                            style: TextStyle(
                                fontSize: MaoType.caption,
                                color: ac.textSecondary),
                          ),
                        Text.rich(
                          TextSpan(
                            style: TextStyle(
                                fontSize: MaoType.caption,
                                color: ac.textSecondary),
                            children: [
                              // 时间是数字读数：等宽，行内多条历史对齐不跳
                              TextSpan(
                                  text: _formatTime(s.startTime),
                                  style: MaoType.number(MaoType.caption,
                                      weight: FontWeight.w400)),
                              // v1.0.2 修复：未完成会话（异常退出遗留）加标识
                              if (s.endTime == null || s.endTime!.isEmpty)
                                const TextSpan(text: ' · 未完成'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  // 数字等宽 + 「数字+空格+汉字」间距（'X 题 · Y%' 混排规整）
                  Text.rich(
                    TextSpan(
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textSecondary),
                      children: [
                        TextSpan(
                            text: '${s.totalQuestions}',
                            style: MaoType.number(MaoType.body,
                                weight: FontWeight.w400)),
                        const TextSpan(text: ' 题 · '),
                        TextSpan(
                            text: s.accuracy.toStringAsFixed(0),
                            style: MaoType.number(MaoType.body,
                                weight: FontWeight.w400)),
                        const TextSpan(text: '%'),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.chevron_right, size: 16, color: ac.textSecondary),
                ],
              ),
            ),
          ),
      ],
    );
  }

  String _formatTime(String iso) {
    final dt = DateTime.tryParse(iso);
    if (dt == null) return iso;
    return '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}';
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({super.key, required this.error, required this.onRetry});

  final String error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    // 错误态走组件库空态 + 统一按钮（图标/字阶/间距不再自拼）
    return MJEmptyState(
      icon: Icons.error_outline,
      title: '加载失败',
      description: error,
      action: MJButton(
        label: '重试',
        kind: MJButtonKind.secondary,
        dense: true,
        onPressed: onRetry,
      ),
    );
  }
}
