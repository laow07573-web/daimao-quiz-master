import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/app_state.dart';
import '../services/database_service.dart';
import '../services/stats_service.dart';
import '../services/theme_service.dart';
import '../utils/app_constants.dart';
import '../utils/design_tokens.dart';
import '../utils/format_utils.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/mj_logo.dart';
import '../widgets/mao_quote_tappable.dart';
import 'backup_screen.dart';
import 'developer_options_screen.dart';
import 'guide_hub_screen.dart';
import 'notes_hub_screen.dart';
import 'settings_hub_screen.dart';

/// 我的页（Mao Des 2.0 · 精密暗色）
///
/// 精简后的单行实用入口 + 右侧实时状态徽标 + 本机数据 + 底部版本号页脚。
class ProfileTab extends StatefulWidget {
  const ProfileTab({super.key});

  @override
  State<ProfileTab> createState() => _ProfileTabState();
}

class _ProfileTabState extends State<ProfileTab> {
  String get _greeting => greetingNow();
  int _noteCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadNoteCount());
  }

  Future<void> _loadNoteCount() async {
    if (!mounted) return;
    try {
      final count = await context.read<AppState>().getQuestionNoteCount();
      if (!mounted) return;
      setState(() => _noteCount = count);
    } catch (e, st) {
      if (DatabaseService.isDatabaseClosedError(e)) return;
      Error.throwWithStackTrace(e, st);
    }
  }

  Future<void> _open(Widget page) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => page));
    if (mounted) _loadNoteCount();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final nickname = context.select<AppState, String>((s) => s.settings.nickname);
    final isAiConfigured =
        context.select<AppState, bool>((s) => s.settings.isConfigured);
    final bankCount = context.select<AppState, int>((s) => s.banks.length);
    final stats = context.select<AppState, HomeStats?>((s) => s.homeStats);

    final entries = <Widget>[
      _EntryTile(
        icon: Icons.sticky_note_2_outlined,
        title: '我的笔记',
        trailingMeta: _noteCount > 0 ? '$_noteCount 条' : '去记录',
        highlightMeta: _noteCount > 0,
        onTap: () => _open(const NotesHubScreen()),
      ),
      GuideAnchor(
        id: GuideAnchorIds.profileSettings,
        child: _EntryTile(
          icon: Icons.settings_outlined,
          title: '设置',
          trailingMeta: isAiConfigured ? 'AI 已配' : '未配 Key',
          onTap: () => _open(const SettingsHubScreen()),
        ),
      ),
      _EntryTile(
        icon: Icons.backup_outlined,
        title: '备份与恢复',
        trailingMeta: 'AES 加密',
        onTap: () => _open(const BackupScreen()),
      ),
      GuideAnchor(
        id: GuideAnchorIds.profileGuide,
        child: _EntryTile(
          icon: Icons.school_outlined,
          title: '新手引导',
          trailingMeta: '8 模块',
          onTap: () async {
            final guide = GuideScope.maybeOf(context);
            final targetTab = await Navigator.of(context).push<int>(
              MaterialPageRoute(
                builder: (_) => const GuideHubScreen(),
              ),
            );
            if (mounted && targetTab != null) {
              guide?.requestTab(targetTab);
            }
          },
        ),
      ),
      _EntryTile(
        icon: Icons.developer_mode,
        title: '开发者选项',
        onTap: () => _open(const DeveloperOptionsScreen()),
      ),
    ];

    return Scaffold(
      backgroundColor: ac.background,
      appBar: isWideLayout(context) ? null : AppBar(title: const Text('我的')),
      body: ResponsivePage(
        maxWidth: isWideLayout(context) ? 1120 : 0,
        child: ListView(
          padding: EdgeInsets.symmetric(
            horizontal: workbenchPageGutter(context),
            vertical: MaoSpace.md,
          ),
          children: [
            if (isWideLayout(context))
              const MaoPageHeader(
                index: '04',
                title: '我的',
                meta: 'PROFILE / 本机',
              ),
            MJSurface(
              accentEdge: true,
              padding: const EdgeInsets.all(MaoSpace.md),
              child: Row(
                children: [
                  const MaoQuoteTappable(
                    box: 42,
                    child: MJLogoBadge(box: 42),
                  ),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          nickname.isEmpty ? '猫卷' : nickname,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: MaoType.h2Style.copyWith(
                            color: ac.textPrimary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _greeting,
                          style: MaoType.captionStyle
                              .copyWith(color: ac.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: MaoSpace.lg),
            const MJSectionHeader(
              index: '01',
              title: '个人空间',
            ),
            const SizedBox(height: MaoSpace.sm),
            if (isWideLayout(context)) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: entries[0]),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(child: entries[1]),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: entries[2]),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(child: entries[3]),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: entries[4]),
                  const SizedBox(width: MaoSpace.xs),
                  const Expanded(child: SizedBox.shrink()),
                ],
              ),
            ] else ...[
              for (var i = 0; i < entries.length; i++) ...[
                entries[i],
                if (i < entries.length - 1) const SizedBox(height: MaoSpace.xs),
              ],
            ],
            const SizedBox(height: MaoSpace.lg),
            const MJSectionHeader(index: '02', title: '本机数据'),
            const SizedBox(height: MaoSpace.sm),
            MJSurface(
              tone: MJTone.alt,
              padding: const EdgeInsets.symmetric(vertical: MaoSpace.md),
              child: Row(
                children: [
                  _ProfileMetric(
                      value: '$bankCount', label: '题库'),
                  _ProfileMetric(
                      value: '${stats?.totalQuestions ?? 0}', label: '累计刷题'),
                  _ProfileMetric(
                      value: stats?.formattedAccuracy ?? '0%', label: '正确率'),
                  _ProfileMetric(
                      value: '${(stats?.totalDurationSeconds ?? 0) ~/ 3600}h',
                      label: '学习时长'),
                ],
              ),
            ),
            const SizedBox(height: MaoSpace.xl),
            Center(
              child: Column(
                children: [
                  Text(
                    '猫卷 $kAppVersion',
                    style: MaoType.captionStyle.copyWith(
                      color: ac.textTertiary,
                      fontFeatures: MaoType.tabular,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '做题有数，学习有度。',
                    style: MaoType.microStyle.copyWith(
                      color: ac.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: MaoSpace.md),
          ],
        ),
      ),
    );
  }
}

class _ProfileMetric extends StatelessWidget {
  const _ProfileMetric({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                maxLines: 1,
                style: MaoType.h2Style.copyWith(
                  color: ac.textPrimary,
                  fontWeight: FontWeight.w600,
                  fontFeatures: MaoType.tabular,
                ),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: MaoType.captionStyle.copyWith(color: ac.textTertiary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 精简单行入口行：图标 + 单行标题 + 可选右侧实时状态 + 细箭头。
class _EntryTile extends StatelessWidget {
  const _EntryTile({
    required this.icon,
    required this.title,
    required this.onTap,
    this.trailingMeta,
    this.highlightMeta = false,
  });

  final IconData icon;
  final String title;
  final String? trailingMeta;
  final bool highlightMeta;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(
          horizontal: MaoSpace.sm, vertical: MaoSpace.sm + 2),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: ac.surfaceAlt,
              borderRadius: ac.isTelemetry
                  ? BorderRadius.circular(10)
                  : MaoRadius.smallBorder,
              border: Border.all(color: ac.border, width: MaoLine.width),
            ),
            child: Icon(icon, size: 16, color: ac.accent),
          ),
          const SizedBox(width: MaoSpace.sm),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.h3Style.copyWith(
                fontWeight: FontWeight.w600,
                color: ac.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: MaoSpace.sm),
          Expanded(
            child: trailingMeta == null
                ? const SizedBox.shrink()
                : Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      trailingMeta!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.microStyle.copyWith(
                        color: highlightMeta ? ac.accent : ac.textTertiary,
                        fontWeight:
                            highlightMeta ? FontWeight.w600 : FontWeight.w400,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                  ),
          ),
          const SizedBox(width: MaoSpace.xxs),
          Icon(Icons.chevron_right_sharp, size: 16, color: ac.textTertiary),
        ],
      ),
    );
  }
}
