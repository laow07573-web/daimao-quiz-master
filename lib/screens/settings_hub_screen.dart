import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../services/update_service.dart';
import '../utils/app_constants.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/update_dialog.dart';
import 'settings_screen.dart';

/// 设置中心（Mao Des 2.0）
///
/// 信息架构改造：原来「设置」是一条 2000 行的长滚动列表，现在拆成
/// 「中心页 → 分组子页」两级结构——分组入口在这里，各组内容在
/// [SettingsScreen]（按 [SettingsGroup] 过滤后只渲染该组）。
class SettingsHubScreen extends StatefulWidget {
  const SettingsHubScreen({super.key});

  @override
  State<SettingsHubScreen> createState() => _SettingsHubScreenState();
}

class _SettingsHubScreenState extends State<SettingsHubScreen> {
  bool _checkingUpdate = false;

  Future<void> _checkUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final res = await UpdateService.instance.checkForUpdate(manual: true);
      if (!mounted) return;
      switch (res.status) {
        case UpdateCheckStatus.available:
        case UpdateCheckStatus.ignored:
          if (res.info != null) {
            await showAppUpdateDialog(
              context,
              res.info!,
              currentVersion: res.currentVersion,
              isManual: true,
              wasIgnored: res.wasIgnored,
            );
          }
        case UpdateCheckStatus.upToDate:
          messenger.showSnackBar(
            SnackBar(content: Text('当前已是最新版本（${res.currentVersion}）')),
          );
        case UpdateCheckStatus.error:
          messenger.showSnackBar(
            SnackBar(content: Text(res.errorMessage ?? '检查更新失败，请稍后重试')),
          );
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  static const _groups = <(SettingsGroup, IconData)>[
    (SettingsGroup.ai, Icons.auto_awesome_outlined),
    (SettingsGroup.appearance, Icons.palette_outlined),
    (SettingsGroup.sync, Icons.sync_outlined),
    (SettingsGroup.advanced, Icons.tune_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final w = MediaQuery.sizeOf(context).width;
    final gutter = workbenchPageGutter(context);
    final maxW = isWideLayout(context) ? 1080.0 : (isTablet(context) ? 720.0 : kContentMaxWidth);
    final titleOffset = (((w - maxW).clamp(0.0, double.infinity) / 2) + gutter - 56.0)
        .clamp(0.0, double.infinity);
    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        // 引导锚点：设置中心里唯一三态恒存在的控件，二级页引导落在这里
        leading: const GuideAnchor(
          id: GuideAnchorIds.settingsBack,
          child: BackButton(),
        ),
        title: const Text('设置'),
        titleSpacing: titleOffset,
      ),
      body: ResponsivePage(
        maxWidth: maxW,
        child: ListView(
          padding: EdgeInsets.all(gutter),
          children: [
            const MJSectionHeader(title: '分组'),
            const SizedBox(height: MaoSpace.sm),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 760 ? 2 : 1;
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
                        child: _groupTile(context, _groups[i]),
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
            const SizedBox(height: MaoSpace.xs),
            // 检查更新（手动检查无视忽略状态，始终展示可用新版本）
            MJSurface(
              tone: MJTone.alt,
              onTap: _checkingUpdate ? null : _checkUpdate,
              padding: const EdgeInsets.symmetric(
                  horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
              child: Row(
                children: [
                  Icon(Icons.system_update_alt_outlined,
                      size: 16, color: ac.accent),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: Text('检查更新',
                        style:
                            MaoType.h3Style.copyWith(color: ac.textPrimary)),
                  ),
                  if (_checkingUpdate) ...[
                    Text(
                      '检查中…',
                      style: MaoType.microStyle.copyWith(
                        color: ac.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: ac.accent,
                      ),
                    ),
                  ] else ...[
                    Text(
                      kAppVersion,
                      style: MaoType.microStyle.copyWith(
                        color: ac.textSecondary,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(Icons.chevron_right_sharp,
                        size: 16, color: ac.textTertiary),
                  ],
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
