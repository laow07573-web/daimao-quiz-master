import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import 'kit/mj_kit.dart';
import 'kit/mj_logo.dart';
import 'kit/telemetry_kit.dart';

/// 宽屏顶部导航（书架工作台）。
///
/// 取代旧的 232px 左侧 DesktopRail：品牌、一级导航、设置都在一条 64px
/// 顶栏里，把左侧整列让给「书架」这一业务内容，而不是再放一条导航。
/// Mao Motion 3.0：4 个一级入口共享底部 2px 强调红游标，切页时沿轨道一次性滑停。
class MaoTopBar extends StatelessWidget {
  const MaoTopBar({
    super.key,
    required this.index,
    required this.onSelect,
    required this.onOpenSettings,
  });

  final int index;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenSettings;

  static const labels = ['书架', '开始', '统计', '我的'];

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return LayoutBuilder(
      builder: (context, c) {
        final compact = c.maxWidth < 1280;
        final alignShelf = c.maxWidth >= 900;
        final baseGutter =
            compact ? MaoWorkbench.compactGutter : MaoWorkbench.gutter;
        // 1920 下首页内容被 maxWidth 居中，顶栏品牌也要落在同一条竖线上。
        final centered = c.maxWidth > MaoWorkbench.maxWidth
            ? (c.maxWidth - MaoWorkbench.maxWidth) / 2
            : 0.0;
        final gutter = baseGutter + centered;
        final brandWidth = compact
            ? MaoWorkbench.shelfWidthCompact
            : MaoWorkbench.shelfWidth;
        final brand = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ac.isTelemetry)
              const TelemetryBrandMark(size: 18)
            else if (ac.isWarmPaper)
              MJLogo(size: 22, color: ac.accent)
            else
              Container(width: 12, height: 12, color: ac.accent),
            const SizedBox(width: MaoSpace.xs + 2),
            Text(
              '猫卷',
              style: MaoType.h2Style.copyWith(
                fontSize: 20,
                fontWeight: FontWeight.w600,
                color: ac.textPrimary,
                letterSpacing: -0.6,
                height: 1.0,
              ),
            ),
          ],
        );
        return Container(
          height: MaoWorkbench.topBarHeight,
          decoration: BoxDecoration(
            color: ac.background,
            border: Border(
              bottom: BorderSide(color: ac.border, width: MaoLine.width),
            ),
          ),
          padding: EdgeInsets.symmetric(horizontal: gutter),
          child: Row(
            children: [
              if (alignShelf)
                SizedBox(width: brandWidth, child: brand)
              else
                brand,
              // ≥900dp 与首页主内容区左边缘（shelfWidth + 32）严格对齐；840–899dp 堆叠态收紧间距
              SizedBox(
                width: alignShelf
                    ? (MaoWorkbench.gap - MaoSpace.md)
                    : MaoSpace.xl,
              ),
              _TopNavStrip(
                labels: labels,
                index: index,
                onSelect: onSelect,
              ),
              const Spacer(),
              MaoPressScale(
                scale: 0.94,
                haptic: true,
                child: IconButton(
                  tooltip: '设置',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.settings_outlined,
                      size: 20, color: ac.textSecondary),
                  onPressed: onOpenSettings,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _TopNavStrip extends StatefulWidget {
  const _TopNavStrip({
    required this.labels,
    required this.index,
    required this.onSelect,
  });

  final List<String> labels;
  final int index;
  final ValueChanged<int> onSelect;

  @override
  State<_TopNavStrip> createState() => _TopNavStripState();
}

class _TopNavStripState extends State<_TopNavStrip> {
  final GlobalKey _rowKey = GlobalKey();
  late final List<GlobalKey> _itemKeys =
      List.generate(widget.labels.length, (_) => GlobalKey());
  double? _indicatorLeft;
  double _indicatorWidth = 18;

  @override
  void initState() {
    super.initState();
    _scheduleMeasure();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant _TopNavStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      _scheduleMeasure();
    }
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final idx = widget.index.clamp(0, _itemKeys.length - 1);
      final rowBox = _rowKey.currentContext?.findRenderObject() as RenderBox?;
      final itemBox =
          _itemKeys[idx].currentContext?.findRenderObject() as RenderBox?;
      if (rowBox == null ||
          itemBox == null ||
          !rowBox.hasSize ||
          !itemBox.hasSize) {
        return;
      }
      final offset = itemBox.localToGlobal(Offset.zero, ancestor: rowBox);
      final isTelemetry = AppThemeColors.of(context).isTelemetry;
      final targetW = isTelemetry ? 5.0 : 20.0;
      final left = offset.dx + (itemBox.size.width - targetW) / 2;
      if (_indicatorLeft == null ||
          (_indicatorLeft! - left).abs() > 0.5 ||
          (_indicatorWidth - targetW).abs() > 0.5) {
        setState(() {
          _indicatorLeft = left;
          _indicatorWidth = targetW;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final vernier = MaoMotion.effective(context, const Duration(milliseconds: 240));

    return SizedBox(
      height: MaoWorkbench.topBarHeight,
      child: RepaintBoundary(
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            Row(
              key: _rowKey,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.labels.length; i++)
                  _TopNavItem(
                    key: _itemKeys[i],
                    label: widget.labels[i],
                    selected: i == widget.index,
                    showFallbackBar: _indicatorLeft == null,
                    onTap: () => widget.onSelect(i),
                  ),
              ],
            ),
            if (_indicatorLeft != null)
              AnimatedPositioned(
                duration: vernier,
                curve: MaoMotion.fluidOut,
                left: _indicatorLeft!,
                bottom: ac.isTelemetry ? 10 : 12,
                width: _indicatorWidth,
                height: ac.isTelemetry ? 5 : 2,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: ac.accent,
                      shape: ac.isTelemetry
                          ? BoxShape.circle
                          : BoxShape.rectangle,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TopNavItem extends StatelessWidget {
  const _TopNavItem({
    super.key,
    required this.label,
    required this.selected,
    required this.showFallbackBar,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool showFallbackBar;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final family = Theme.of(context).textTheme.bodyMedium?.fontFamily;
    final btnRadius =
        ac.isTelemetry ? BorderRadius.circular(999) : MaoRadius.chipBorder;
    return MaoPressScale(
      scale: 0.96,
      haptic: true,
      child: TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        foregroundColor: selected ? ac.textPrimary : ac.textSecondary,
        minimumSize: const Size(0, MaoWorkbench.topBarHeight),
        padding: const EdgeInsets.symmetric(horizontal: MaoSpace.md),
        shape: RoundedRectangleBorder(borderRadius: btnRadius),
      ).copyWith(
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return ac.accent.withOpacity(0.12);
          }
          if (states.contains(WidgetState.hovered)) {
            return ac.textPrimary.withOpacity(0.045);
          }
          if (states.contains(WidgetState.pressed)) {
            return ac.textPrimary.withOpacity(0.07);
          }
          return null;
        }),
      ),
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          Text(
            label,
            style: MaoType.bodyStyle.copyWith(
              fontFamily: family,
              fontSize: 13.5,
              height: 1.1,
              color: selected ? ac.textPrimary : ac.textSecondary,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
          if (showFallbackBar && selected)
            Positioned(
              bottom: ac.isTelemetry ? -10 : -8,
              child: Container(
                width: ac.isTelemetry ? 5 : 20,
                height: ac.isTelemetry ? 5 : 2,
                decoration: BoxDecoration(
                  color: ac.accent,
                  shape: ac.isTelemetry ? BoxShape.circle : BoxShape.rectangle,
                ),
              ),
            ),
        ],
      ),
    ),
    );
  }
}
