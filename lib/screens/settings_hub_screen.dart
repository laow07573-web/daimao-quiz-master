import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import 'settings_screen.dart';

/// 设置中心（Mao Des 2.0）
///
/// 信息架构改造：原来「设置」是一条 2000 行的长滚动列表，现在拆成
/// 「中心页 → 分组子页」两级结构——分组入口在这里，各组内容在
/// [SettingsScreen]（按 [SettingsGroup] 过滤后只渲染该组）。
class SettingsHubScreen extends StatelessWidget {
  const SettingsHubScreen({super.key});

  static const _groups = <(SettingsGroup, IconData)>[
    (SettingsGroup.ai, Icons.auto_awesome_outlined),
    (SettingsGroup.appearance, Icons.palette_outlined),
    (SettingsGroup.sync, Icons.sync_outlined),
    (SettingsGroup.advanced, Icons.tune_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        // 引导锚点：设置中心里唯一三态恒存在的控件，二级页引导落在这里
        leading: const GuideAnchor(
          id: GuideAnchorIds.settingsBack,
          child: BackButton(),
        ),
        title: const Text('设置'),
        titleSpacing:
            ((MediaQuery.sizeOf(context).width - MaoWorkbench.maxWidth)
                        .clamp(0.0, double.infinity) /
                    2) +
                32,
      ),
      body: ResponsivePage(
        maxWidth: isWideLayout(context) ? MaoWorkbench.maxWidth : 640,
        child: ListView(
          padding: EdgeInsets.all(isWideLayout(context) ? 32 : MaoSpace.md),
          children: [
            const MJSectionHeader(title: '分组'),
            const SizedBox(height: MaoSpace.sm),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 1400
                    ? 4
                    : (constraints.maxWidth >= 760 ? 2 : 1);
                final cardWidth =
                    (constraints.maxWidth - MaoSpace.md * (columns - 1)) /
                        columns;
                return Wrap(
                  spacing: MaoSpace.md,
                  runSpacing: MaoSpace.xs,
                  children: [
                    for (var i = 0; i < _groups.length; i++)
                      SizedBox(
                        width: cardWidth,
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: 1),
                          duration: MaoMotion.effective(
                            context,
                            Duration(
                              milliseconds:
                                  220 + i * MaoMotion.stagger.inMilliseconds,
                            ),
                          ),
                          curve: MaoMotion.standard,
                          builder: (context, value, child) => Opacity(
                            opacity: value,
                            child: Transform.translate(
                              offset: Offset(0, (1 - value) * 4),
                              child: child,
                            ),
                          ),
                          child: _groupTile(context, _groups[i]),
                        ),
                      ),
                  ],
                );
              },
            ),
            const SizedBox(height: MaoSpace.md),
            // 全部设置（保留一次性浏览全部项的能力）
            MJSurface(
              tone: MJTone.alt,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) =>
                        const SettingsScreen(group: SettingsGroup.all)),
              ),
              padding: const EdgeInsets.symmetric(
                  horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
              child: Row(
                children: [
                  Icon(Icons.list_alt_outlined,
                      size: 16, color: ac.textSecondary),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: Text('全部设置',
                        style:
                            MaoType.h3Style.copyWith(color: ac.textSecondary)),
                  ),
                  Icon(Icons.chevron_right_sharp,
                      size: 16, color: ac.textTertiary),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _groupTile(BuildContext context, (SettingsGroup, IconData) item) {
    final (group, icon) = item;
    final ac = AppThemeColors.of(context);
    return GuideAnchor(
      // 四组入口各挂一个锚点：新手引导「设置与备份」那一章逐个指
      id: switch (group) {
        SettingsGroup.ai => GuideAnchorIds.settingsAi,
        SettingsGroup.appearance => GuideAnchorIds.settingsAppearance,
        SettingsGroup.sync => GuideAnchorIds.settingsSync,
        SettingsGroup.advanced => GuideAnchorIds.settingsAdvanced,
        SettingsGroup.all => 'settings.all',
      },
      child: MJSurface(
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => SettingsScreen(group: group)),
        ),
        padding: const EdgeInsets.symmetric(
            horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: ac.surfaceAlt,
                borderRadius: MaoRadius.smallBorder,
                border: Border.all(color: ac.border, width: MaoLine.width),
              ),
              child: Icon(icon, size: 17, color: ac.accent),
            ),
            const SizedBox(width: MaoSpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(group.label,
                      style: MaoType.h3Style.copyWith(
                          fontWeight: FontWeight.w600, color: ac.textPrimary)),
                  const SizedBox(height: 1),
                  Text(group.subtitle,
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_sharp, size: 16, color: ac.textTertiary),
          ],
        ),
      ),
    );
  }
}
