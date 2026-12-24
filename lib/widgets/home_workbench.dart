import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import 'guide/guide_anchor.dart';
import 'guide/guide_chapters.dart';
import 'kit/mj_kit.dart';
import 'kit/telemetry_kit.dart';

/// 首页书架里的一个题库。
class WorkbenchBank {
  const WorkbenchBank({
    required this.id,
    required this.name,
    required this.total,
    this.accuracy,
  });

  final int id;
  final String name;
  final int total;

  /// null = 还没有作答记录（不要显示成 0%）。
  final double? accuracy;
}

/// 首页知识点目录的一行。
class WorkbenchChapter {
  const WorkbenchChapter({
    required this.name,
    required this.total,
    required this.answered,
    required this.correct,
    required this.due,
  });

  final String name;
  final int total;
  final int answered;
  final int correct;
  final int due;

  double get accuracy => answered > 0 ? correct / answered * 100 : 0;
}

class WorkbenchDay {
  const WorkbenchDay({required this.label, required this.total});

  final String label;
  final int total;
}

/// 首页工作台的一次性数据快照。
class WorkbenchData {
  const WorkbenchData({
    required this.banks,
    required this.currentBankId,
    required this.quote,
    required this.dueCount,
    required this.todayTotal,
    required this.weekTotal,
    required this.weekAccuracy,
    required this.weekDurationSeconds,
    required this.streakDays,
    required this.weekDays,
    required this.chapters,
    required this.hasUnfinished,
    required this.unfinishedAnswered,
    required this.unfinishedTotal,
    required this.unfinishedMode,
    this.orderModeLabel = '智能排序',
  });

  final List<WorkbenchBank> banks;
  final int? currentBankId;

  /// 首页副行格言；网络不可达时由 HitokotoService 回落到本地库。
  final String quote;
  final int dueCount;
  final int todayTotal;
  final int weekTotal;
  final double weekAccuracy;
  final int weekDurationSeconds;
  final int streakDays;
  final List<WorkbenchDay> weekDays;
  final List<WorkbenchChapter> chapters;
  final bool hasUnfinished;
  final int unfinishedAnswered;
  final int unfinishedTotal;
  final String unfinishedMode;
  final String orderModeLabel;

  WorkbenchBank? get currentBank {
    for (final bank in banks) {
      if (bank.id == currentBankId) return bank;
    }
    return null;
  }

  int get selectedCount {
    final b = currentBank;
    return b == null ? 0 : b.total;
  }
}

/// 首页工作台（宽屏两栏书架 + 不对称编辑工作台；窄屏单栏流式工作台）。
class HomeWorkbenchView extends StatelessWidget {
  const HomeWorkbenchView({
    super.key,
    required this.data,
    required this.notices,
    required this.onSelectBank,
    required this.onContinue,
    required this.onNewRound,
    required this.onWrongBook,
    required this.onOpenBankManage,
    required this.onImport,
    required this.onRefresh,
  });

  final WorkbenchData data;
  final List<Widget> notices;
  final ValueChanged<int> onSelectBank;
  final VoidCallback onContinue;
  final VoidCallback onNewRound;
  final VoidCallback onWrongBook;
  final VoidCallback onOpenBankManage;
  final VoidCallback onImport;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return ColoredBox(
      color: ac.background,
      child: SafeArea(
        // 宽屏时顶部安全区已由 MainShell 的 MaoTopBar 消费，避免顶栏下方多出空白带
        top: !isWideLayout(context),
        child: LayoutBuilder(
          builder: (context, page) {
            final compact = page.maxWidth < 1280;
            final gutter =
                compact ? MaoWorkbench.compactGutter : MaoWorkbench.gutter;
            if (!isWideLayout(context)) {
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                    MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.xxl),
                child: _Main(
                  data: data,
                  notices: notices,
                  compact: true,
                  mobile: true,
                  leading: GuideAnchor(
                    id: GuideAnchorIds.homeShelf,
                    child: _MobileShelf(
                      data: data,
                      onSelect: onSelectBank,
                      onOpenBankManage: onOpenBankManage,
                    ),
                  ),
                  onContinue: onContinue,
                  onNewRound: onNewRound,
                  onWrongBook: onWrongBook,
                  onImport: onImport,
                  onRefresh: onRefresh,
                ),
              );
            }
            return SingleChildScrollView(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(maxWidth: MaoWorkbench.maxWidth),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(gutter, 28, gutter, 40),
                    child: LayoutBuilder(
                      builder: (context, c) {
                        final stacked =
                            c.maxWidth < MaoWorkbench.stackBreakpoint;
                        final shelfWidth = compact
                            ? MaoWorkbench.shelfWidthCompact
                            : MaoWorkbench.shelfWidth;
                        final shelf = GuideAnchor(
                          id: GuideAnchorIds.homeShelf,
                          child: _Shelf(
                            data: data,
                            onSelect: onSelectBank,
                            onOpenBankManage: onOpenBankManage,
                            onImport: onImport,
                          ),
                        );
                        final main = _Main(
                          data: data,
                          notices: notices,
                          compact: compact,
                          mobile: false,
                          leading: null,
                          onContinue: onContinue,
                          onNewRound: onNewRound,
                          onWrongBook: onWrongBook,
                          onImport: onImport,
                          onRefresh: onRefresh,
                        );
                        if (stacked) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              shelf,
                              const SizedBox(height: MaoSpace.xl),
                              main,
                            ],
                          );
                        }
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(width: shelfWidth, child: shelf),
                            const SizedBox(width: MaoWorkbench.gap),
                            Expanded(child: main),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 左侧书架（桌面） & 横向书脊（手机）
// ════════════════════════════════════════════════════════════

class _Shelf extends StatelessWidget {
  const _Shelf({
    required this.data,
    required this.onSelect,
    required this.onOpenBankManage,
    required this.onImport,
  });

  final WorkbenchData data;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenBankManage;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final banks = data.banks.take(8).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              '书架',
              style: MaoType.h3Style.copyWith(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: ac.textPrimary,
              ),
            ),
            Text(
              '${data.banks.length} 本',
              style: MaoType.number(12, weight: FontWeight.w500)
                  .copyWith(color: ac.textSecondary),
            ),
          ],
        ),
        const SizedBox(height: MaoSpace.sm),
        Container(height: MaoLine.width, color: ac.textPrimary),
        if (ac.isTelemetry) const SizedBox(height: MaoSpace.xs),
        if (banks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: MaoSpace.xl),
            child: Text(
              '还没有题库，可导入 DOCX、PDF 或 JSON。',
              style: MaoType.bodyStyle.copyWith(
                fontSize: 13,
                color: ac.textSecondary,
              ),
            ),
          ),
        for (final bank in banks)
          _ShelfRow(
            bank: bank,
            selected: bank.id == data.currentBankId,
            onTap: () => onSelect(bank.id),
          ),
        const SizedBox(height: MaoSpace.md),
        OutlinedButton(
          onPressed: onImport,
          style: OutlinedButton.styleFrom(
            foregroundColor: ac.textPrimary,
            side: BorderSide(color: ac.border, width: MaoLine.width),
            shape: RoundedRectangleBorder(
              borderRadius: ac.isTelemetry
                  ? BorderRadius.circular(14)
                  : MaoRadius.controlBorder,
            ),
            minimumSize: const Size.fromHeight(42),
            padding: const EdgeInsets.symmetric(horizontal: MaoSpace.sm + 2),
            textStyle: MaoType.bodyStyle.copyWith(
              fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          child: Row(
            children: [
              const Text('导入题库'),
              const Spacer(),
              Icon(Icons.add, size: 16, color: ac.textSecondary),
            ],
          ),
        ),
        const SizedBox(height: MaoSpace.sm),
        _TextAction(
          label: '全部题库',
          trailingArrow: true,
          expand: true,
          onTap: onOpenBankManage,
        ),
      ],
    );
  }
}

class _ShelfRow extends StatefulWidget {
  const _ShelfRow({
    required this.bank,
    required this.selected,
    required this.onTap,
    this.cardMode = false,
  });

  final WorkbenchBank bank;
  final bool selected;
  final VoidCallback onTap;
  final bool cardMode;

  @override
  State<_ShelfRow> createState() => _ShelfRowState();
}

class _ShelfRowState extends State<_ShelfRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final selected = widget.selected;
    final isTelemetry = ac.isTelemetry;
    final fg = selected ? ac.background : ac.textPrimary;
    final sub = selected ? ac.background.withOpacity(0.72) : ac.textSecondary;
    final accuracy = widget.bank.accuracy;

    final Color bg;
    if (selected) {
      bg = ac.textPrimary;
    } else if (_hovered) {
      bg = ac.surfaceAlt;
    } else if (isTelemetry) {
      bg = ac.surface;
    } else if (widget.cardMode) {
      bg = ac.surfaceAlt.withOpacity(0.6);
    } else {
      bg = Colors.transparent;
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        key: ValueKey((isTelemetry, widget.cardMode)),
        duration:
            MaoMotion.effective(context, const Duration(milliseconds: 160)),
        curve: const Cubic(0.22, 1, 0.36, 1),
        margin: (isTelemetry && !widget.cardMode)
            ? const EdgeInsets.only(bottom: 6)
            : EdgeInsets.zero,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: isTelemetry ? BorderRadius.circular(14) : null,
          border: isTelemetry
              ? Border.all(
                  color: selected
                      ? ac.textPrimary
                      : (_hovered ? ac.textTertiary : ac.border),
                  width: MaoLine.width,
                )
              : widget.cardMode
                  ? Border.all(
                      color: selected ? ac.textPrimary : ac.border,
                      width: MaoLine.width,
                    )
                  : Border(
                      bottom: BorderSide(color: ac.border, width: MaoLine.width),
                    ),
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: isTelemetry ? BorderRadius.circular(14) : null,
          clipBehavior: isTelemetry ? Clip.antiAlias : Clip.none,
          child: InkWell(
            borderRadius: isTelemetry ? BorderRadius.circular(14) : null,
            onTap: widget.onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
              child: Row(
                children: [
                  AnimatedContainer(
                    duration: MaoMotion.effective(context, MaoMotion.stateChange),
                    width: 3,
                    height: 30,
                    color: selected ? ac.accent : ac.border,
                  ),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        AnimatedDefaultTextStyle(
                          duration: MaoMotion.effective(
                              context, MaoMotion.stateChange),
                          style: MaoType.h3Style.copyWith(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: fg,
                            height: 1.25,
                          ),
                          child: Text(
                            widget.bank.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(height: 3),
                        AnimatedDefaultTextStyle(
                          duration: MaoMotion.effective(
                              context, MaoMotion.stateChange),
                          style: MaoType.captionStyle.copyWith(
                            fontSize: 12,
                            color: sub,
                            height: 1.2,
                          ),
                          child: Text(
                            '${widget.bank.total} 题'
                            '${accuracy == null ? ' · 未作答' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (accuracy != null) ...[
                  const SizedBox(width: MaoSpace.xs),
                  Text(
                    '${accuracy.toStringAsFixed(0)}%',
                    style: MaoType.number(12, weight: FontWeight.w600)
                        .copyWith(color: sub),
                  ),
                ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手机端横向书架：可横滑题库卡片，字号与触区舒适清晰。
class _MobileShelf extends StatelessWidget {
  const _MobileShelf({
    required this.data,
    required this.onSelect,
    required this.onOpenBankManage,
  });

  final WorkbenchData data;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenBankManage;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final banks = data.banks.take(8).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '书架',
              style: MaoType.h3Style.copyWith(
                color: ac.textPrimary,
                fontSize: 14,
              ),
            ),
            const SizedBox(width: MaoSpace.xs),
            Text(
              '${data.banks.length} 本',
              style: MaoType.number(12, weight: FontWeight.w400)
                  .copyWith(color: ac.textSecondary),
            ),
            const Spacer(),
            _TextAction(label: '全部题库', onTap: onOpenBankManage),
          ],
        ),
        const SizedBox(height: MaoSpace.xs),
        if (banks.isEmpty)
          Text(
            '还没有题库，导入后书架会出现在这里。',
            style: MaoType.captionStyle.copyWith(
              color: ac.textSecondary,
              fontSize: 13,
            ),
          )
        else
          SizedBox(
            height: 78,
            child: RepaintBoundary(
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: banks.length,
                separatorBuilder: (_, __) => const SizedBox(width: MaoSpace.xs),
                itemBuilder: (context, i) {
                  final bank = banks[i];
                  return SizedBox(
                    width: 176,
                    child: _ShelfRow(
                      bank: bank,
                      selected: bank.id == data.currentBankId,
                      cardMode: true,
                      onTap: () => onSelect(bank.id),
                    ),
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 主工作区：直入标题 + 行动/指标融合带 + 7:4 不对称下栏
// ════════════════════════════════════════════════════════════

class _Main extends StatelessWidget {
  const _Main({
    required this.data,
    required this.notices,
    required this.compact,
    required this.mobile,
    required this.leading,
    required this.onContinue,
    required this.onNewRound,
    required this.onWrongBook,
    required this.onImport,
    required this.onRefresh,
  });

  final WorkbenchData data;
  final List<Widget> notices;
  final bool compact;
  final bool mobile;
  final Widget? leading;
  final VoidCallback onContinue;
  final VoidCallback onNewRound;
  final VoidCallback onWrongBook;
  final VoidCallback onImport;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final bank = data.currentBank;
    final longName = (bank?.name.length ?? 0) > 16;
    final titleSize = mobile
        ? (longName ? 28.0 : 32.0)
        : (compact ? (longName ? 38.0 : 46.0) : (longName ? 44.0 : 54.0));

    return LayoutBuilder(
      builder: (context, mainBox) {
        final splitWide = !mobile && mainBox.maxWidth >= 820;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (leading != null) ...[
              leading!,
              const SizedBox(height: MaoSpace.lg),
            ],
            // 切书架题库时就地更新字段，不再用整页 MJSwitchFade/AnimatedSwitcher 销毁并双倍渲染
            // 整棵首页树（此前每次切库会在 120Hz 下同时 saveLayer 两份整页，导致明显掉帧卡顿）。
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                  // ── Stage 1：直入主题头（零多余面包屑与眉题） ──
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              bank?.name ?? '先建一本题库',
                              maxLines: mobile ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: MaoType.heroStyle.copyWith(
                                fontSize: titleSize,
                                height: mobile ? 1.12 : 1.04,
                                letterSpacing: mobile ? -1.2 : -2.2,
                                color: ac.textPrimary,
                              ),
                            ),
                            const SizedBox(height: MaoSpace.sm),
                            Text(
                              bank == null
                                  ? '导入题库后即可开始刷题与记忆复习'
                                  : '${bank.total} 题'
                                      '${bank.accuracy == null ? '' : ' · 正确率 ${bank.accuracy!.toStringAsFixed(1)}%'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MaoType.bodyStyle.copyWith(
                                color: ac.textSecondary,
                                fontSize: 13.5,
                                height: 1.3,
                                fontFeatures: MaoType.tabular,
                              ),
                            ),
                            if (data.quote.trim().isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                data.quote.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.captionStyle.copyWith(
                                  color: ac.textTertiary,
                                  fontSize: 12.5,
                                  height: 1.4,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: MaoSpace.lg),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          if (!mobile)
                            Padding(
                              padding: const EdgeInsets.only(bottom: MaoSpace.xs),
                              child: IconButton(
                                tooltip: '刷新',
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 28, minHeight: 28),
                                icon: Icon(Icons.refresh_rounded,
                                    size: 17, color: ac.textTertiary),
                                onPressed: onRefresh,
                              ),
                            ),
                          if (ac.isTelemetry)
                            TelemetryFocalDisc(
                              label: '今日到期',
                              value: '${data.dueCount}',
                              diameter: mobile ? 92 : (compact ? 104 : 114),
                            )
                          else
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                _CountUp(
                                  value: data.dueCount,
                                  style: MaoType.number(
                                    mobile ? 42 : (compact ? 48 : 58),
                                    weight: FontWeight.w600,
                                  ).copyWith(
                                    color: data.dueCount > 0
                                        ? ac.textPrimary
                                        : ac.textTertiary,
                                    height: 0.96,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '今日到期',
                                  style: MaoType.captionStyle.copyWith(
                                    color: ac.textSecondary,
                                    fontSize: 12,
                                    height: 1.1,
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: MaoSpace.md),
                  Container(height: MaoLine.width, color: ac.textPrimary),
                  const SizedBox(height: MaoSpace.lg),

                  // ── Stage 2：主行动 + 今日三指标融合带 ──
                  if (splitWide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: 7,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              GuideAnchor(
                                id: GuideAnchorIds.homeAction,
                                child: _PrimaryAction(
                                  bank: bank,
                                  data: data,
                                  onContinue: onContinue,
                                  onNewRound: onNewRound,
                                  onImport: onImport,
                                ),
                              ),
                              const SizedBox(height: MaoSpace.sm),
                              _SecondaryLinks(
                                hasUnfinished: data.hasUnfinished,
                                onNewRound: onNewRound,
                                onWrongBook: onWrongBook,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: MaoSpace.lg),
                        Expanded(
                          flex: 5,
                          child: _TodaySummaryStrip(
                            data: data,
                            alignedHeight: 92,
                          ),
                        ),
                      ],
                    )
                  else ...[
                    GuideAnchor(
                      id: GuideAnchorIds.homeAction,
                      child: _PrimaryAction(
                        bank: bank,
                        data: data,
                        onContinue: onContinue,
                        onNewRound: onNewRound,
                        onImport: onImport,
                      ),
                    ),
                    const SizedBox(height: MaoSpace.sm),
                    _SecondaryLinks(
                      hasUnfinished: data.hasUnfinished,
                      onNewRound: onNewRound,
                      onWrongBook: onWrongBook,
                    ),
                    const SizedBox(height: MaoSpace.md),
                    RepaintBoundary(child: _TodaySummaryStrip(data: data)),
                  ],

                  if (notices.isNotEmpty) ...[
                    const SizedBox(height: MaoSpace.md),
                    for (final notice in notices) ...[
                      notice,
                      const SizedBox(height: MaoSpace.sm),
                    ],
                  ],

                  SizedBox(height: splitWide ? MaoSpace.xl : MaoSpace.lg),

                  // ── Stage 3：宽屏 7:4 不对称双栏（知识点目录 + 本周节奏首屏同现） ──
                  if (splitWide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 7, child: _Chapters(data: data)),
                        const SizedBox(width: MaoWorkbench.gap),
                        Expanded(
                          flex: 4,
                          child: RepaintBoundary(child: _Rhythm(data: data)),
                        ),
                      ],
                    )
                  else ...[
                    RepaintBoundary(child: _Rhythm(data: data)),
                    const SizedBox(height: MaoSpace.xl),
                    _Chapters(data: data),
                  ],
                ],
              ),
          ],
        );
      },
    );
  }
}

class _SecondaryLinks extends StatelessWidget {
  const _SecondaryLinks({
    required this.hasUnfinished,
    required this.onNewRound,
    required this.onWrongBook,
  });

  final bool hasUnfinished;
  final VoidCallback onNewRound;
  final VoidCallback onWrongBook;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        if (hasUnfinished) ...[
          _TextAction(label: '开始新一轮', onTap: onNewRound),
          const SizedBox(width: MaoSpace.xl),
        ],
        _TextAction(label: '错题回炉', onTap: onWrongBook),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 主行动 CTA
// ════════════════════════════════════════════════════════════

class _PrimaryAction extends StatefulWidget {
  const _PrimaryAction({
    required this.bank,
    required this.data,
    required this.onContinue,
    required this.onNewRound,
    required this.onImport,
  });

  final WorkbenchBank? bank;
  final WorkbenchData data;
  final VoidCallback onContinue;
  final VoidCallback onNewRound;
  final VoidCallback onImport;

  @override
  State<_PrimaryAction> createState() => _PrimaryActionState();
}

class _PrimaryActionState extends State<_PrimaryAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final bank = widget.bank;
    final data = widget.data;
    // 有未完成会话时即使题库列表还没刷新，也要按「继续」渲染红色主动作
    final noBank = bank == null && !data.hasUnfinished;
    final title = data.hasUnfinished
        ? '继续上次刷题'
        : noBank
            ? '导入第一本题库'
            : '开始一轮刷题';
    final subtitle = noBank
        ? '支持 DOCX / PDF / JSON，也可先建空题库'
        : data.hasUnfinished
            ? '已答 ${data.unfinishedAnswered}/${data.unfinishedTotal} 题 · ${data.unfinishedMode}'
            : '${bank!.total} 题 · ${data.orderModeLabel}';
    final pct = data.hasUnfinished && data.unfinishedTotal > 0
        ? (data.unfinishedAnswered / data.unfinishedTotal).clamp(0.0, 1.0)
        : 0.0;
    final foreground = noBank ? ac.textPrimary : ac.onAccent;
    final background = noBank ? ac.surfaceAlt : ac.accent;
    final reduced = MaoMotion.reduced(context);

    return MaoPressScale(
      scale: 0.985,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Material(
          color: background,
          borderRadius: ac.isTelemetry ? BorderRadius.circular(20) : null,
          clipBehavior: ac.isTelemetry ? Clip.antiAlias : Clip.none,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 92),
            child: Stack(
              children: [
                InkWell(
                  onTap: noBank
                      ? widget.onImport
                      : data.hasUnfinished
                          ? widget.onContinue
                          : widget.onNewRound,
                  hoverColor: Colors.black.withOpacity(0.06),
                  splashColor: Colors.black.withOpacity(0.04),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: MaoSpace.xl, vertical: MaoSpace.md),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.h2Style.copyWith(
                                  fontSize: 21,
                                  color: foreground,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.captionStyle.copyWith(
                                  fontSize: 12.5,
                                  fontFeatures: MaoType.tabular,
                                  color: noBank
                                      ? ac.textSecondary
                                      : ac.onAccent.withOpacity(0.84),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: MaoSpace.sm),
                        AnimatedSlide(
                          offset: _hovered && !reduced
                              ? const Offset(0.20, 0)
                              : Offset.zero,
                          duration: MaoMotion.effective(
                              context, const Duration(milliseconds: 180)),
                          curve: const Cubic(0.22, 1, 0.36, 1),
                          child: Icon(Icons.arrow_forward,
                              size: 24, color: foreground),
                        ),
                      ],
                    ),
                  ),
                ),
                if (!noBank && pct > 0)
                  Positioned(
                    left: ac.isTelemetry ? 16 : 0,
                    right: ac.isTelemetry ? 16 : 0,
                    bottom: ac.isTelemetry ? 6 : 0,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: pct),
                      duration: MaoMotion.effective(context, MaoMotion.readout),
                      curve: MaoMotion.vernierCurve,
                      builder: (context, value, _) => ClipRRect(
                        borderRadius: ac.isTelemetry
                            ? BorderRadius.circular(999)
                            : BorderRadius.zero,
                        child: LinearProgressIndicator(
                          value: value,
                          minHeight: 3,
                          backgroundColor: ac.onAccent.withOpacity(0.22),
                          valueColor: AlwaysStoppedAnimation<Color>(ac.onAccent),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TextAction extends StatefulWidget {
  const _TextAction({
    required this.label,
    required this.onTap,
    this.trailingArrow = true,
    this.expand = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool trailingArrow;
  final bool expand;

  @override
  State<_TextAction> createState() => _TextActionState();
}

class _TextActionState extends State<_TextAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final color = _hovered ? ac.textPrimary : ac.textSecondary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
            children: [
              Text(
                widget.label,
                style: MaoType.captionStyle.copyWith(
                  color: color,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (widget.expand) const Spacer(),
              if (widget.trailingArrow) ...[
                const SizedBox(width: 5),
                Icon(Icons.arrow_forward, size: 13, color: color),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 今日三指标读数带（宽屏与主行动等高并排；窄屏紧凑三等分）
// ════════════════════════════════════════════════════════════

class _TodaySummaryStrip extends StatelessWidget {
  const _TodaySummaryStrip({
    required this.data,
    this.alignedHeight,
  });

  final WorkbenchData data;
  final double? alignedHeight;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);

    if (ac.isTelemetry) {
      final tiles = [
        ('${data.todayTotal}', '今日已刷', ac.textPrimary),
        ('${data.streakDays}', '连续天数', ac.accent),
        (_duration(data.weekDurationSeconds), '本周时长', ac.textPrimary),
      ];
      return MJSurface(
        radius: 20,
        padding: EdgeInsets.zero,
        child: SizedBox(
          height: alignedHeight ?? 84,
          child: Row(
            children: [
              for (var i = 0; i < tiles.length; i++) ...[
                if (i > 0)
                  Container(
                    width: MaoLine.width,
                    height: 44,
                    color: ac.border,
                  ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: MaoSpace.sm + 2),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: DotMatrixText(
                            tiles[i].$1,
                            dotSize: 3.1,
                            dotGap: 1.0,
                            charGap: 3.4,
                            color: tiles[i].$3,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          tiles[i].$2,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: MaoType.captionStyle.copyWith(
                            color: ac.textSecondary,
                            fontSize: 12,
                            height: 1.1,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final items = [
      (_CountUp(value: data.todayTotal), '今日已刷', ac.textPrimary),
      (_CountUp(value: data.streakDays), '连续天数', ac.accent),
      (
        _DurationReadout(seconds: data.weekDurationSeconds),
        '本周时长',
        ac.textPrimary
      ),
    ];

    return Container(
      height: alignedHeight,
      decoration: BoxDecoration(
        color: ac.surfaceAlt.withOpacity(0.55),
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      padding: EdgeInsets.symmetric(
        vertical: alignedHeight == null ? MaoSpace.sm + 2 : 0,
      ),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0)
              Container(width: MaoLine.width, height: 42, color: ac.border),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: MaoSpace.md),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: DefaultTextStyle.merge(
                        style: MaoType.number(26, weight: FontWeight.w600)
                            .copyWith(color: items[i].$3),
                        child: items[i].$1,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      items[i].$2,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.captionStyle.copyWith(
                        color: ac.textSecondary,
                        fontSize: 12,
                        height: 1.1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 知识点目录（内联掌握度细条 + 清晰三阶字号，无无意义 01/02 序号）
// ════════════════════════════════════════════════════════════

class _Chapters extends StatelessWidget {
  const _Chapters({required this.data});

  final WorkbenchData data;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final rows = [
      for (var i = 0; i < data.chapters.length; i++)
        _ChapterRow(index: i, chapter: data.chapters[i]),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHead(title: '知识点目录', trailing: '按正确率'),
        const SizedBox(height: 2),
        if (data.chapters.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: MaoSpace.xl),
            child: Text(
              '还没有作答记录，刷一轮后这里会按知识点列出掌握度。',
              style: MaoType.bodyStyle
                  .copyWith(fontSize: 13.5, color: ac.textSecondary),
            ),
          )
        else
          MJSwitchFade(
            switchKey: data.currentBankId ?? -1,
            animateSize: false,
            slideDistance: 6,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          ),
      ],
    );
  }
}

class _ChapterRow extends StatefulWidget {
  const _ChapterRow({required this.index, required this.chapter});

  final int index;
  final WorkbenchChapter chapter;

  @override
  State<_ChapterRow> createState() => _ChapterRowState();
}

class _ChapterRowState extends State<_ChapterRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final chapter = widget.chapter;
    final pct = chapter.accuracy.clamp(0.0, 100.0);
    final barColor = pct < 60 ? ac.accent : ac.textPrimary;

    return _Reveal(
      index: widget.index,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration:
              MaoMotion.effective(context, const Duration(milliseconds: 150)),
          curve: const Cubic(0.22, 1, 0.36, 1),
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          decoration: BoxDecoration(
            color: _hovered
                ? ac.surfaceAlt.withOpacity(ac.isTelemetry ? 0.65 : 0.45)
                : Colors.transparent,
            border: Border(
              bottom: BorderSide(color: ac.border, width: MaoLine.width),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  chapter.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: MaoType.bodyStyle.copyWith(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: ac.textPrimary,
                    height: 1.2,
                  ),
                ),
              ),
              const SizedBox(width: MaoSpace.xs + 2),
              // 内联掌握度微进度条（窄屏收窄到 40dp 避免挤吞章节名）
              SizedBox(
                width: MediaQuery.sizeOf(context).width < 400 ? 40 : 56,
                height: 3,
                child: ClipRRect(
                  borderRadius: ac.isTelemetry
                      ? BorderRadius.circular(999)
                      : BorderRadius.zero,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(color: ac.border),
                      TweenAnimationBuilder<double>(
                        tween: Tween<double>(
                            begin: 0, end: (pct / 100).clamp(0.0, 1.0)),
                        duration:
                            MaoMotion.effective(context, MaoMotion.readout),
                        curve: MaoMotion.inkCurve,
                        builder: (context, v, _) => FractionallySizedBox(
                          alignment: Alignment.centerLeft,
                          widthFactor: v,
                          child: ColoredBox(color: barColor),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: MaoSpace.xs),
              SizedBox(
                width: 40,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    '${pct.toStringAsFixed(0)}%',
                    maxLines: 1,
                    textAlign: TextAlign.right,
                    style: MaoType.number(12.5, weight: FontWeight.w500)
                        .copyWith(color: ac.textSecondary),
                  ),
                ),
              ),
              const SizedBox(width: MaoSpace.xs),
              SizedBox(
                width: 54,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    chapter.due > 0 ? '${chapter.due} 到期' : '—',
                    maxLines: 1,
                    textAlign: TextAlign.right,
                    style: MaoType.number(12, weight: FontWeight.w500).copyWith(
                      color: chapter.due > 0 ? ac.accent : ac.textTertiary,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 知识点行入场：淡入 + 5px 上移，按行错落（上限 [MaoMotion.staggerMax] 防长列表卡顿）。
class _Reveal extends StatelessWidget {
  const _Reveal({required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (index >= MaoMotion.staggerMax || MaoMotion.reduced(context)) {
      return child;
    }
    final ms = 200 + index * MaoMotion.stagger.inMilliseconds;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MaoMotion.effective(context, Duration(milliseconds: ms)),
      curve: const Cubic(0.22, 1, 0.36, 1),
      builder: (context, value, child) => Opacity(
        opacity: value,
        child: Transform.translate(
          offset: Offset(0, (1 - value) * 5),
          child: child,
        ),
      ),
      child: child,
    );
  }
}

/// 首页读数：从 0 滚到目标值，只在数据变化时播一次。
class _CountUp extends StatelessWidget {
  const _CountUp({required this.value, this.style});

  final num value;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: value.toDouble()),
      duration: MaoMotion.effective(context, MaoMotion.readout),
      curve: MaoMotion.lively,
      builder: (context, current, _) =>
          Text('${current.round()}', style: style),
    );
  }
}

class _DurationReadout extends StatelessWidget {
  const _DurationReadout({required this.seconds});

  final int seconds;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: seconds.toDouble()),
      duration: MaoMotion.effective(context, MaoMotion.readout),
      curve: MaoMotion.lively,
      builder: (context, current, _) => Text(_duration(current.round())),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 本周节奏（桌面右栏首屏直接可见）
// ════════════════════════════════════════════════════════════

class _Rhythm extends StatelessWidget {
  const _Rhythm({required this.data});

  final WorkbenchData data;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    var maxTotal = 1;
    for (final day in data.weekDays) {
      if (day.total > maxTotal) maxTotal = day.total;
    }
    final today = DateTime.now().weekday - 1;

    if (ac.isTelemetry) {
      return MJSurface(
        radius: 20,
        padding: const EdgeInsets.all(MaoSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MJSectionHeader(
              title: '本周节奏',
              trailing: Text(
                '连续 ${data.streakDays} 天',
                style: MaoType.captionStyle
                    .copyWith(color: ac.textSecondary, fontSize: 12),
              ),
            ),
            const SizedBox(height: MaoSpace.sm),
            TelemetryDotBarChart(
              labels: [for (final d in data.weekDays) d.label],
              values: [for (final d in data.weekDays) d.total],
              todayIndex: today,
            ),
            const SizedBox(height: MaoSpace.md),
            Row(
              children: [
                Flexible(
                  child: Text(
                    '本周 ${data.weekTotal} 题',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.captionStyle.copyWith(
                      color: ac.textSecondary,
                      fontSize: 12.5,
                      fontFeatures: MaoType.tabular,
                    ),
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
                Flexible(
                  child: Text(
                    '正确率 ${data.weekAccuracy.toStringAsFixed(1)}%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: MaoType.captionStyle.copyWith(
                      color: ac.textSecondary,
                      fontSize: 12.5,
                      fontFeatures: MaoType.tabular,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHead(title: '本周节奏', trailing: '连续 ${data.streakDays} 天'),
        const SizedBox(height: MaoSpace.md),
        Container(
          padding: const EdgeInsets.fromLTRB(
              MaoSpace.md, MaoSpace.md, MaoSpace.md, MaoSpace.sm + 2),
          decoration: BoxDecoration(
            color: ac.surfaceAlt.withOpacity(0.55),
            border: Border.all(color: ac.border, width: MaoLine.width),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 132,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (var i = 0; i < data.weekDays.length; i++)
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(
                            left: i == 0 ? 0 : 4,
                            right: i == 6 ? 0 : 4,
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Expanded(
                                child: LayoutBuilder(
                                  builder: (ctx, box) {
                                    final maxBarH = (box.maxHeight - 24)
                                        .clamp(20.0, 76.0);
                                    return Column(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        if (data.weekDays[i].total > 0)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                                bottom: 4),
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Text(
                                                '${data.weekDays[i].total}',
                                                maxLines: 1,
                                                style: MaoType.number(11,
                                                        weight: i == today
                                                            ? FontWeight.w600
                                                            : FontWeight.w400)
                                                    .copyWith(
                                                  color: i == today
                                                      ? ac.accent
                                                      : ac.textTertiary,
                                                ),
                                              ),
                                            ),
                                          ),
                                        TweenAnimationBuilder<double>(
                                          tween: Tween(
                                            begin: 0,
                                            end: 6 +
                                                (data.weekDays[i].total /
                                                        maxTotal) *
                                                    (maxBarH - 6),
                                          ),
                                          duration: MaoMotion.effective(
                                            context,
                                            Duration(
                                                milliseconds: 420 + i * 30),
                                          ),
                                          curve: const Cubic(0.22, 1, 0.36, 1),
                                          builder: (context, height, _) =>
                                              Container(
                                            height: height,
                                            color: i == today
                                                ? ac.accent
                                                : ac.textPrimary
                                                    .withOpacity(0.24),
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                data.weekDays[i].label,
                                maxLines: 1,
                                style: MaoType.captionStyle.copyWith(
                                  color: i == today
                                      ? ac.accent
                                      : ac.textSecondary,
                                  fontWeight: i == today
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: MaoSpace.sm + 2),
              Container(height: MaoLine.width, color: ac.border),
              const SizedBox(height: MaoSpace.sm),
              Row(
                children: [
                  Flexible(
                    child: Text(
                      '本周 ${data.weekTotal} 题',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.captionStyle.copyWith(
                        color: ac.textSecondary,
                        fontSize: 12.5,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                  ),
                  const SizedBox(width: MaoSpace.xs),
                  Flexible(
                    child: Text(
                      '正确率 ${data.weekAccuracy.toStringAsFixed(1)}%',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: MaoType.captionStyle.copyWith(
                        color: ac.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SectionHead extends StatelessWidget {
  const _SectionHead({required this.title, required this.trailing});

  final String title;
  final String trailing;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Container(
      padding: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: ac.textPrimary, width: MaoLine.width),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            title,
            style: MaoType.h3Style.copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: ac.textPrimary,
            ),
          ),
          const Spacer(),
          Text(
            trailing,
            style: MaoType.captionStyle.copyWith(
              color: ac.textSecondary,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

String _duration(int seconds) {
  if (seconds <= 0) return '0m';
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (hours > 0) return '${hours}h${minutes.toString().padLeft(2, '0')}';
  return '${minutes}m';
}
