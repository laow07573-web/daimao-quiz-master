import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/theme_service.dart';
import '../services/update_service.dart';
import '../utils/design_tokens.dart';
import 'kit/mj_kit.dart';

/// 弹出非强制版本更新提示框。
///
/// - 展示目标版本号、当前版本对比、发布日期与更新日志；
/// - 明确提供「忽略此版本」「稍后再说」「复制链接」「前往下载更新」；
/// - 可点击空白处或按返回键关闭（非强制）。
Future<void> showAppUpdateDialog(
  BuildContext context,
  AppUpdateInfo info, {
  required String currentVersion,
  bool isManual = false,
  bool wasIgnored = false,
  Future<void> Function(String version)? onIgnoreVersion,
  Future<bool> Function(String url)? onOpenUrl,
}) {
  return showMaoDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => _AppUpdateDialog(
      info: info,
      currentVersion: currentVersion,
      isManual: isManual,
      wasIgnored: wasIgnored,
      onIgnoreVersion: onIgnoreVersion,
      onOpenUrl: onOpenUrl,
    ),
  );
}

class _AppUpdateDialog extends StatefulWidget {
  const _AppUpdateDialog({
    required this.info,
    required this.currentVersion,
    required this.isManual,
    required this.wasIgnored,
    this.onIgnoreVersion,
    this.onOpenUrl,
  });

  final AppUpdateInfo info;
  final String currentVersion;
  final bool isManual;
  final bool wasIgnored;
  final Future<void> Function(String version)? onIgnoreVersion;
  final Future<bool> Function(String url)? onOpenUrl;

  @override
  State<_AppUpdateDialog> createState() => _AppUpdateDialogState();
}

class _AppUpdateDialogState extends State<_AppUpdateDialog> {
  bool _busy = false;

  Future<void> _copyLink(String url) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    await Clipboard.setData(ClipboardData(text: url));
    messenger?.showSnackBar(
      const SnackBar(content: Text('已复制更新链接，请在浏览器中打开')),
    );
  }

  void _safePopSelf(ModalRoute<dynamic>? route, NavigatorState nav) {
    if (mounted && route != null && route.isCurrent && nav.canPop()) {
      nav.pop();
    }
  }

  Future<void> _handleDownload() async {
    if (_busy) return;
    _busy = true;
    final url = widget.info.preferredDownloadUrl();
    final messenger = ScaffoldMessenger.maybeOf(context);
    final nav = Navigator.of(context);
    final route = ModalRoute.of(context);
    try {
      final opened = widget.onOpenUrl != null
          ? await widget.onOpenUrl!(url)
          : await UpdateService.instance.openUpdateUrl(url);
      if (!opened) {
        await Clipboard.setData(ClipboardData(text: url));
        messenger?.showSnackBar(
          const SnackBar(content: Text('已复制下载链接，请在浏览器中打开')),
        );
      }
      _safePopSelf(route, nav);
    } finally {
      _busy = false;
    }
  }

  Future<void> _handleIgnore() async {
    if (_busy) return;
    _busy = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final nav = Navigator.of(context);
    final route = ModalRoute.of(context);
    try {
      if (widget.onIgnoreVersion != null) {
        await widget.onIgnoreVersion!(widget.info.version);
      } else {
        await UpdateService.instance.ignoreVersion(widget.info.version);
      }
      _safePopSelf(route, nav);
      messenger?.showSnackBar(
        SnackBar(
          content: Text('已忽略 v${widget.info.version}，可随时在「设置 → 检查更新」查看'),
        ),
      );
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final dialogRadius =
        ac.isTelemetry ? BorderRadius.circular(24) : MaoRadius.largeBorder;
    final controlRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    final downloadUrl = widget.info.preferredDownloadUrl();
    final secondaryBtnStyle = TextButton.styleFrom(
      foregroundColor: ac.textSecondary,
      textStyle: MaoType.bodyStyle.copyWith(fontWeight: FontWeight.w500),
      minimumSize: const Size(44, 44),
      padding: const EdgeInsets.symmetric(horizontal: 10),
    );

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Container(
          decoration: BoxDecoration(
            color: ac.surface,
            borderRadius: dialogRadius,
            border: Border.all(color: ac.border, width: MaoLine.width),
          ),
          padding: const EdgeInsets.all(MaoSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部标题与版本徽标
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: ac.accentSoft,
                      borderRadius: controlRadius,
                      border: Border.all(
                        color: ac.accent.withOpacity(0.28),
                        width: MaoLine.width,
                      ),
                    ),
                    child: Icon(
                      Icons.system_update_alt_rounded,
                      size: 20,
                      color: ac.accent,
                    ),
                  ),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: MaoSpace.xs,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Semantics(
                              header: true,
                              child: Text(
                                '发现新版本',
                                style: MaoType.h2Style.copyWith(
                                  color: ac.textPrimary,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            MJTag(
                              'v${widget.info.version}',
                              tone: MJTagTone.accent,
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            '${widget.currentVersion}  →  v${widget.info.version}',
                            if (widget.info.publishedAt.isNotEmpty)
                              widget.info.publishedAt,
                            if (widget.wasIgnored) '已忽略',
                          ].join(' · '),
                          style: MaoType.captionStyle.copyWith(
                            color: ac.textSecondary,
                            fontFeatures: MaoType.tabular,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    icon: Icon(Icons.close, size: 18, color: ac.textSecondary),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: MaoSpace.md),

              // 更新内容
              Text(
                '更新内容',
                style: MaoType.captionStyle.copyWith(
                  color: ac.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: MaoSpace.xs),
              Container(
                constraints: const BoxConstraints(maxHeight: 240),
                decoration: BoxDecoration(
                  color: ac.surfaceAlt,
                  borderRadius: controlRadius,
                  border: Border.all(color: ac.border, width: MaoLine.width),
                ),
                child: Scrollbar(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(MaoSpace.sm + 2),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.info.notes.isEmpty)
                          Text(
                            '包含稳定性改进与体验优化，点击下方按钮前往官网查看详情。',
                            style: MaoType.bodyStyle.copyWith(
                              color: ac.textPrimary,
                              height: 1.55,
                            ),
                          )
                        else
                          for (var i = 0; i < widget.info.notes.length; i++)
                            Padding(
                              padding: EdgeInsets.only(
                                bottom: i < widget.info.notes.length - 1 ? 6 : 0,
                              ),
                              child: Builder(builder: (_) {
                                final note = widget.info.notes[i];
                                final isHeader = note.trimLeft().startsWith('【');
                                return Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (!isHeader) ...[
                                      Padding(
                                        padding: const EdgeInsets.only(top: 7),
                                        child: Container(
                                          width: 5,
                                          height: 5,
                                          decoration: BoxDecoration(
                                            color: ac.accent,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                    ],
                                    Expanded(
                                      child: Text(
                                        note,
                                        style: MaoType.bodyStyle.copyWith(
                                          color: isHeader
                                              ? ac.accent
                                              : ac.textPrimary,
                                          fontWeight: isHeader
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          height: 1.5,
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              }),
                            ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: MaoSpace.md),

              // 主操作按钮
              MJButton(
                label: '前往下载更新',
                expand: true,
                icon: Icons.download_rounded,
                onPressed: _handleDownload,
              ),
              const SizedBox(height: MaoSpace.xs),

              // 非强制次要操作（扁平 Wrap 避免窄屏溢出）
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                runSpacing: 2,
                children: [
                  TextButton(
                    onPressed: widget.wasIgnored
                        ? () => Navigator.of(context).pop()
                        : _handleIgnore,
                    style: secondaryBtnStyle,
                    child: Text(widget.wasIgnored ? '继续忽略' : '忽略此版本'),
                  ),
                  TextButton(
                    onPressed: () => _copyLink(downloadUrl),
                    style: secondaryBtnStyle,
                    child: const Text('复制链接'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: TextButton.styleFrom(
                      foregroundColor: ac.textPrimary,
                      textStyle: MaoType.bodyStyle
                          .copyWith(fontWeight: FontWeight.w600),
                      minimumSize: const Size(44, 44),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: const Text('稍后再说'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
