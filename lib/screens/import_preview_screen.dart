import '../utils/design_tokens.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/question.dart';
import '../models/question_image.dart';
import '../services/app_state.dart';
import '../services/debug_log_service.dart';
import '../services/theme_service.dart';
import '../utils/responsive.dart';
import '../utils/math_text_renderer.dart';
import '../utils/question_image_tokens.dart';
import '../utils/text_direction_helper.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/mj_rich_question_text.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';

class ImportPreviewScreen extends StatefulWidget {
  const ImportPreviewScreen({super.key});

  @override
  State<ImportPreviewScreen> createState() => _ImportPreviewScreenState();
}

class _ImportPreviewScreenState extends State<ImportPreviewScreen> {
  int? _editingIndex;
  bool _confirming = false;
  bool _proofreading = false;
  String? _confirmError;
  // v1.27：顶部统计徽章可点击，点击后列表只展示对应校验分类的题目，
  // 再次点击同一徽章取消筛选。
  _PreviewFilter _filter = _PreviewFilter.all;

  /// 逐题删除的「墓碑」：删除只记下原始下标，确认时从写入快照中排除。
  /// 为什么这么绕：应用层只有按下标移除的 API，题一旦真删，撤销时无法
  /// 插回原位——墓碑方案让撤销只是一次反悔，原始题号与编辑/删除回调永不错位。
  final Set<int> _pendingDeletes = {};

  @override
  Widget build(BuildContext context) {
    return Consumer<AppState>(
      builder: (context, appState, _) {
        final questions = appState.previewQuestions;
        // v1.0.2 设计审查修复：整页蓝白硬编码 → 主题色。
        final ac = AppThemeColors.of(context);

        // v1.27：按校验结果分类（统计栏计数 + 徽章点击筛选题目共用）。
        // 保留原始题号，筛选态下编辑/删除回调不错位。
        final classified = <_Classified>[];
        var validCount = 0, warnCount = 0, errorCount = 0;
        for (var i = 0; i < questions.length; i++) {
          // 已删（撤销窗口内）不再参与展示与计数
          if (_pendingDeletes.contains(i)) continue;
          final errors = _validateQuestion(questions[i]);
          final cls = errors.isEmpty
              ? _PreviewFilter.valid
              : (errors.any((e) => e.isError)
                  ? _PreviewFilter.error
                  : _PreviewFilter.warn);
          if (cls == _PreviewFilter.valid) {
            validCount++;
          } else if (cls == _PreviewFilter.warn) {
            warnCount++;
          } else {
            errorCount++;
          }
          classified.add(_Classified(i, questions[i], errors, cls));
        }
        final shown = _filter == _PreviewFilter.all
            ? classified
            : classified.where((c) => c.cls == _filter).toList();
        // 有效题数（含撤销窗口内的删除项）
        final alive = questions.length - _pendingDeletes.length;

        return PopScope(
          // 系统返回键和 AppBar「取消」走同一套确认；无题可丢时直接放行。
          canPop: questions.isEmpty && !_confirming,
          onPopInvokedWithResult: (didPop, _) async {
            if (didPop) return;
            final nav = Navigator.of(context);
            if (await _confirmDiscard(appState) && mounted) nav.pop();
          },
          child: Scaffold(
          backgroundColor: ac.background,
          appBar: AppBar(
            title: Text('预览: ${appState.previewBankName}'),
            elevation: 0,
            backgroundColor: ac.navBar,
            foregroundColor: Theme.of(context).appBarTheme.foregroundColor,
            actions: [
              TextButton(
                // 解析结果与已做的编辑都要放弃——先确认再动手，防误触全毁
                onPressed: _confirming
                    ? null
                    : () async {
                        final nav = Navigator.of(context);
                        if (await _confirmDiscard(appState) && mounted) {
                          nav.pop();
                        }
                      },
                child: Text('取消',
                    style: TextStyle(
                        color: Theme.of(context)
                            .appBarTheme
                            .foregroundColor
                            ?.withOpacity(0.8))),
              ),
            ],
          ),
          // 平板适配：内容限宽居中（手机无影响）
          body: AbsorbPointer(
            absorbing: _confirming,
            child: ResponsivePage(
              child: questions.isEmpty
                  ? Center(
                      child: Text(
                          appState.previewParseErrors.isNotEmpty
                              // v1.0.2 设计审查修复：0 题时展示真实失败原因
                              ? '解析失败\n${appState.previewParseErrors.first}'
                              : '解析完成，共 0 道题目',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: MaoType.body, color: ac.textSecondary)))
                  : Column(
                      children: [
                        if (_confirmError != null)
                          Padding(
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            child: Text(_confirmError!,
                                style: TextStyle(color: ac.danger)),
                          ),
                        // 统计栏（v1.27：徽章可点击筛选对应分类题目）
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: MaoSpace.md, vertical: MaoSpace.xs),
                          color: ac.card,
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _buildStatusBadge(
                                  validCount, warnCount, errorCount),
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (_filter != _PreviewFilter.all)
                                    Text('已筛出 ${shown.length} 题 · 再点徽章可取消',
                                        style: TextStyle(
                                            fontSize: MaoType.caption,
                                            color: ac.textSecondary)),
                                  Text('共 $alive 题',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textSecondary)),
                                ],
                              ),
                            ],
                          ),
                        ),

                        // v1.0.2 设计审查修复：分块解析失败横幅（显性提示，不再伪装成功）
                        // v1.32：失败块 = 这一段题目根本没进预览，用危险色标出来，
                        // 避免用户看到「解析完成」就直接确认，事后才发现少题。
                        if (appState.previewParseErrors.isNotEmpty)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.fromLTRB(
                                MaoSpace.sm, MaoSpace.xs, MaoSpace.sm, 0),
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            decoration: BoxDecoration(
                              color: ac.danger.withOpacity(0.06),
                              borderRadius: MaoRadius.smallBorder,
                              border: Border.all(
                                  color: ac.danger.withOpacity(0.45),
                                  width: MaoLine.width),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${appState.previewParseErrors.length} 个分块解析失败，相应题目缺失，建议重试导入',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      fontWeight: FontWeight.w600,
                                      color: ac.danger),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  appState.previewParseErrors.join('；'),
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.textSecondary),
                                ),
                              ],
                            ),
                          ),

                        // 混排公式/缺字乱码/跳过 WMF 提醒横幅
                        if (appState.previewQualityWarning != null)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.fromLTRB(
                                MaoSpace.sm, MaoSpace.xs, MaoSpace.sm, 0),
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            decoration: BoxDecoration(
                              color: ac.warning.withOpacity(0.08),
                              borderRadius: MaoRadius.smallBorder,
                              border: Border.all(
                                  color: ac.warning.withOpacity(0.5),
                                  width: MaoLine.width),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(Icons.warning_amber_rounded,
                                    size: 16, color: ac.warning),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        appState.previewQualityWarning!,
                                        style: TextStyle(
                                            fontSize: MaoType.caption,
                                            fontWeight: FontWeight.w600,
                                            color: ac.warning),
                                      ),
                                      if (appState.previewDocPath != null) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          '若发现公式或符号缺失，可取消并返回导入页切换「整页视觉」或「在线 OCR」重试',
                                          style: TextStyle(
                                              fontSize: MaoType.caption,
                                              color: ac.textSecondary),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),

                        // v12 配图：待指派图（AI 丢占位符又挂不上题）——显性列出、手动挂题，
                        // 图片必须随题保存，宁可待指派也不静默丢
                        if (appState.previewOrphans.isNotEmpty)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.fromLTRB(
                                MaoSpace.sm, MaoSpace.xs, MaoSpace.sm, 0),
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            decoration: BoxDecoration(
                              color: ac.surfaceAlt,
                              borderRadius: MaoRadius.smallBorder,
                              border: Border.all(
                                  color: ac.border, width: MaoLine.width),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${appState.previewOrphans.length} 张图未能自动归题，请指派到所属题目：',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.textSecondary),
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    for (final e
                                        in appState.previewOrphans.entries)
                                      SizedBox(
                                        width: 140,
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(
                                                      MaoRadius.chip),
                                              child: Image.memory(
                                                  e.value.content,
                                                  height: 56,
                                                  width: double.infinity,
                                                  fit: BoxFit.cover),
                                            ),
                                            DropdownButtonHideUnderline(
                                              child: DropdownButton<int>(
                                                isDense: true,
                                                isExpanded: true,
                                                value: null,
                                                hint: Text('挂到第几题',
                                                    style: TextStyle(
                                                        fontSize: MaoType.micro,
                                                        color:
                                                            ac.textTertiary)),
                                                items: [
                                                  for (var i = 0;
                                                      i < questions.length;
                                                      i++)
                                                    // 已删题不再可挂图（挂了也会随删除丢掉）
                                                    if (!_pendingDeletes
                                                        .contains(i))
                                                      DropdownMenuItem(
                                                          value: i,
                                                          child: Text(
                                                              '第 ${i + 1} 题',
                                                              style: const TextStyle(
                                                                  fontSize: MaoType
                                                                      .micro))),
                                                ],
                                                onChanged: (v) {
                                                  if (v != null) {
                                                    appState
                                                        .assignPreviewOrphan(
                                                            e.key, v);
                                                  }
                                                },
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),

                        // 题目列表（v1.27：按徽章筛选展示；题号/编辑/删除用原始序号不错位）
                        Expanded(
                          child: shown.isEmpty
                              ? Center(
                                  child: Text('该分类下暂无题目',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textSecondary)))
                              : ListView.builder(
                                  padding: const EdgeInsets.all(MaoSpace.sm),
                                  itemCount: shown.length,
                                  itemBuilder: (context, si) {
                                    final c = shown[si];
                                    final isEditing =
                                        _editingIndex == c.originalIndex;

                                    if (isEditing) {
                                      return _EditCard(
                                        question: c.question,
                                        onSave: (updated) {
                                          appState.updatePreviewQuestion(
                                              c.originalIndex, updated);
                                          setState(() => _editingIndex = null);
                                        },
                                        onCancel: () => setState(
                                            () => _editingIndex = null),
                                      );
                                    }

                                    return _QuestionCard(
                                      index: c.originalIndex,
                                      question: c.question,
                                      errors: c.errors,
                                      onEdit: () => setState(() =>
                                          _editingIndex = c.originalIndex),
                                      onDelete: () =>
                                          _deleteQuestion(c.originalIndex),
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
            ),
          ),

          // 底部确认按钮
          bottomNavigationBar: questions.isEmpty
              ? null
              : SafeArea(
                  child: Center(
                    heightFactor: 1.0,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1040),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: SizedBox(
                          width: double.infinity,
                          child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: ac.success,
                          foregroundColor: ac.onAccent,
                          padding:
                              const EdgeInsets.symmetric(vertical: MaoSpace.sm),
                          shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small)),
                        ),
                        onPressed:
                            _confirming || alive == 0 || _editingIndex != null
                                ? null
                                : () => _confirmImport(appState),
                        child: Text(
                          _confirming
                              ? (_proofreading
                                  ? '正在校对…'
                                  : '正在导入…')
                              : '${_confirmError == null ? '确认导入' : '重试导入'} $alive 道题目',
                          style: const TextStyle(fontSize: MaoType.h3),
                        ),
                      ),
                    ),
                    ),
                    ),
                  ),
                ),
        ),
        );
      },
    );
  }

  /// 返回/取消共用：确认放弃本次预览。确认后清空预览数据并返回 true。
  Future<bool> _confirmDiscard(AppState appState) async {
    if (_confirming) return false;
    final alive = appState.previewQuestions.length - _pendingDeletes.length;
    final discard = await MJDialog.show<bool>(
      context,
      title: '放弃本次导入？',
      content: Text('放弃 $alive 道题的解析结果？已做的编辑也会丢失'),
      actions: [
        MJButton(
          label: '继续编辑',
          kind: MJButtonKind.secondary,
          dense: true,
          onPressed: () => Navigator.pop(context, false),
        ),
        MJButton(
          label: '放弃',
          kind: MJButtonKind.danger,
          dense: true,
          onPressed: () => Navigator.pop(context, true),
        ),
      ],
    );
    if (discard != true || !mounted) return false;
    appState.clearPreview();
    return true;
  }

  Future<void> _confirmImport(AppState appState) async {
    if (_confirming) return;
    final messenger = ScaffoldMessenger.of(context);
    final nav = Navigator.of(context);
    final ac = AppThemeColors.of(context);
    messenger.clearSnackBars();
    setState(() {
      _confirming = true;
      _confirmError = null;
    });
    try {
      // F2 导入校对：先检查再导入，有问题时让用户决定
      if (appState.settings.importProofread) {
        final issues = await _runProofread(appState, ac);
        if (!mounted) return;
        if (issues == null) {
          // 用户选择"返回修改"，中止导入
          setState(() => _confirming = false);
          return;
        }
      }

      final bankId = await appState.confirmImport(
          excludedIndices: Set.of(_pendingDeletes));
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(
        content: Text(appState.importStatus),
        backgroundColor: ac.success,
      ));
      // v1.30：导入成功后询问放入哪个分组（可跳过，稍后在题库管理里长按拖动）
      final bank = appState.banks.where((b) => b.id == bankId);
      await _askGroupAfterImport(
        appState,
        bank.isEmpty ? '新题库' : bank.first.name,
        bankId,
      );
      if (!mounted) return;
      // F5：导入成功后，若检测到章节结构则提示用户
      await _notifyChaptersIfAny(appState, bankId);
      if (!mounted) return;
      nav.popUntil((route) => route.isFirst);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _confirmError = '导入失败：$error\n编辑和删除状态已保留，请重试。';
      });
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  /// F2：运行 AI 校对，展示问题列表。
  /// 返回 issues 列表（用户选"直接导入"或无问题）；返回 null 表示用户要返回修改。
  Future<List<Map<String, dynamic>>?> _runProofread(
      AppState appState, AppThemeColors ac) async {
    // 先把按钮改为校对提示
    setState(() { _proofreading = true; });

    List<Map<String, dynamic>> issues;
    try {
      issues = await appState.proofreadPreviewQuestions(
        excludedIndices: Set.of(_pendingDeletes),
      );
    } catch (e) {
      DebugLogService.instance.log('PROOFREAD_UI', 'error: $e');
      issues = [];
    } finally {
      if (mounted) setState(() { _proofreading = false; });
    }
    if (!mounted) return issues; // 无问题直接通过

    if (issues.isEmpty) {
      // 无问题：短暂提示后继续
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('✅ 校对完成，未发现可疑题目'),
        backgroundColor: ac.success,
        duration: const Duration(seconds: 2),
      ));
      return issues;
    }

    // 有问题：弹出问题列表，让用户决定
    final goBack = await showMaoDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _ProofreadResultDialog(
        issues: issues,
        questions: appState.previewQuestions,
        ac: ac,
      ),
    );
    if (!mounted) return issues;
    if (goBack == true) return null; // 用户选择返回修改
    return issues; // 用户选择直接导入
  }

  /// F5：导入完成后，若题目含章节信息则告知用户。
  /// 章节已在导入时自动写入，这里只是透出「已按章节标记」的信息。
  Future<void> _notifyChaptersIfAny(AppState appState, int bankId) async {
    final chapters = await appState.getBankChapters(bankId);
    if (chapters.isEmpty) return;
    if (!mounted) return;
    final ac = AppThemeColors.of(context);
    await showMaoDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('检测到章节结构'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '已自动识别 ${chapters.length} 个章节，题目已按章节标记，可在题库内容页按章节筛选。',
              style: MaoType.bodyStyle.copyWith(color: ac.textSecondary),
            ),
            const SizedBox(height: MaoSpace.sm),
            ...chapters.take(5).map((c) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(children: [
                    Icon(Icons.bookmark_outline,
                        size: 14, color: ac.accent),
                    const SizedBox(width: 6),
                    Expanded(
                        child: Text(c,
                            style: MaoType.captionStyle
                                .copyWith(color: ac.textPrimary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis)),
                  ]),
                )),
            if (chapters.length > 5)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('…还有 ${chapters.length - 5} 个章节',
                    style: MaoType.captionStyle
                        .copyWith(color: ac.textSecondary)),
              ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// v1.30：导入完成后的分组选择窗。
  /// 没有分组时给「新建分组」入口，建完直接归入。
  Future<void> _askGroupAfterImport(
      AppState appState, String bankName, int bankId) async {
    // 一个分组都没有时不打扰用户（问了也无从选择），
    // 归组入口在题库管理页：长按卡片拖到分组即可。
    if (appState.groups.isEmpty) return;
    final ac = AppThemeColors.of(context);
    final picked = <int>{};
    final confirmed = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => GuideAnchor(
          // 引导锚点：导入完成后的归组弹窗（弹层锚点，配 awaitAction 用）
          id: GuideAnchorIds.importGroupSheet,
          child: AlertDialog(
            title: const Text('放入哪个分组？'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '「$bankName」已导入成功。现在归组，或稍后在题库管理里长按卡片拖到分组。',
                  style: MaoType.bodyStyle.copyWith(color: ac.textSecondary),
                ),
                const SizedBox(height: MaoSpace.sm),
                if (appState.groups.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('还没有分组，点「新建分组」即可创建并归入。',
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary)),
                  ),
                for (final g in appState.groups)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: picked.contains(g.id),
                    title: Text(g.name,
                        style: TextStyle(
                            fontSize: MaoType.body, color: ac.textPrimary)),
                    onChanged: (v) => setLocal(() {
                      if (v == true) {
                        picked.add(g.id!);
                      } else {
                        picked.remove(g.id!);
                      }
                    }),
                  ),
                if (appState.groups.isNotEmpty)
                  Text('一个题库可以同时属于多个分组',
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary)),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('稍后再说'),
            ),
            TextButton(
              onPressed: () async {
                final ctrl = TextEditingController();
                final name = await showMaoDialog<String>(
                  context: ctx,
                  builder: (dctx) => AlertDialog(
                    title: const Text('新建分组'),
                    content: TextField(
                      controller: ctrl,
                      autofocus: true,
                      maxLength: 20,
                      decoration: const InputDecoration(
                          labelText: '分组名', border: OutlineInputBorder()),
                      onSubmitted: (v) => Navigator.pop(dctx, v.trim()),
                    ),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(dctx),
                          child: const Text('取消')),
                      FilledButton(
                        onPressed: () =>
                            Navigator.pop(dctx, ctrl.text.trim()),
                        child: const Text('确定'),
                      ),
                    ],
                  ),
                );
                ctrl.dispose();
                if (name == null || name.isEmpty) return;
                final id = await appState.createGroup(name);
                if (id != null) {
                  await appState.setBankGroups(bankId, [id]);
                }
                if (ctx.mounted) Navigator.pop(ctx, false);
              },
              child: const Text('新建分组'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定'),
            ),
          ],
        ),
        ),
      ),
    );
    if (confirmed == true && picked.isNotEmpty) {
      await appState.setBankGroups(bankId, picked.toList());
    }
  }

  /// v1.27：统计徽章可点击——点击后列表只展示对应分类题目，
  /// 选中态加深底色+描边；再点同一徽章取消筛选。
  Widget _buildStatusBadge(int valid, int warn, int errors) {
    final ac = AppThemeColors.of(context);
    Widget badge(String text, Color color, _PreviewFilter f) {
      final active = _filter == f;
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() {
          _filter = active ? _PreviewFilter.all : f;
          _editingIndex = null;
        }),
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: MaoSpace.xs, vertical: 3),
          decoration: BoxDecoration(
            color: color.withOpacity(active ? 0.16 : 0.07),
            borderRadius: MaoRadius.chipBorder,
            border: Border.all(
                color: active ? color : ac.border, width: MaoLine.width),
          ),
          child: Text(text,
              style: TextStyle(
                  fontSize: MaoType.caption,
                  color: color,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500)),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (valid > 0) ...[
          badge('$valid 正常', ac.success, _PreviewFilter.valid),
          const SizedBox(width: 8),
        ],
        if (warn > 0) ...[
          badge('$warn 需检查', ac.warning, _PreviewFilter.warn),
          const SizedBox(width: 8),
        ],
        if (errors > 0) badge('$errors 有问题', ac.danger, _PreviewFilter.error),
      ],
    );
  }

  /// 逐题删除：即删 + SnackBar 撤销（5 秒可恢复）。
  /// 删除用墓碑记录（见 [_pendingDeletes]），撤销只是反悔一次，
  /// 原始题号永不错位；只有导入成功才统一清空预览。
  void _deleteQuestion(int index) {
    final number = index + 1;
    setState(() => _pendingDeletes.add(index));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除第 $number 题'),
        // 产品口径：删除后 5 秒内可撤回
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            if (!mounted) return;
            setState(() => _pendingDeletes.remove(index));
          },
        ),
      ),
    );
  }

  List<_QuestionError> _validateQuestion(Question q) {
    final errors = <_QuestionError>[];
    if (q.title.trim().isEmpty) {
      errors.add(_QuestionError('缺少题干', true));
    }
    // v1.32：扫描版题库常见情况是题干/选项都在，但答案在书末或另外页面，
    // 若把「缺少答案」当阻断性错误会让用户无法导入 → 降为警告，允许导入后补填。
    if (q.correctAnswer.trim().isEmpty) {
      errors.add(_QuestionError('缺少答案（可导入后在题库里编辑补填）', false));
    } else if ((q.questionType == 'single_choice' ||
            q.questionType == 'multi_choice') &&
        // v1.27 修复：选项不止四个（E/F…）时，答案含 A-Z 均为合法，
        // 此前正则只认 A-D 导致五选题被误报「答案格式异常」。
        !RegExp(r'^[A-Za-z,]+$').hasMatch(q.correctAnswer)) {
      // v1.0.2: 答案格式校验只查选择题（填空/名解/简答为文本答案）
      errors.add(_QuestionError('答案格式异常', false));
    }
    // P2-5：选择题没有选项 = 刷题页无从作答的死题，预览阶段先标出来
    // （警告而非错误：仍允许导入后编辑补选项）。
    if ((q.questionType == 'single_choice' ||
            q.questionType == 'multi_choice') &&
        q.options.isEmpty) {
      errors.add(_QuestionError('缺少选项（原文可能没解析出选项）', false));
    }
    return errors;
  }
}

/// v1.27：预览列表筛选分类（全部/正常/需检查/有问题）
enum _PreviewFilter { all, valid, warn, error }

/// 校验分类结果（保留原始题号，筛选态下编辑/删除不错位）
class _Classified {
  final int originalIndex;
  final Question question;
  final List<_QuestionError> errors;
  final _PreviewFilter cls;
  _Classified(this.originalIndex, this.question, this.errors, this.cls);
}

class _QuestionError {
  final String message;
  final bool isError; // true=error, false=warning
  _QuestionError(this.message, this.isError);
}

class _QuestionCard extends StatelessWidget {
  final int index;
  final Question question;
  final List<_QuestionError> errors;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _QuestionCard({
    required this.index,
    required this.question,
    required this.errors,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    // v1.0.2 设计审查修复：硬编码色 → 主题色/语义色
    final ac = AppThemeColors.of(context);
    final hasError = errors.any((e) => e.isError);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: ac.card,
        borderRadius: BorderRadius.circular(MaoRadius.small),
        border: Border.all(
          color: hasError ? ac.danger.withOpacity(0.55) : ac.border,
          width: MaoLine.width,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 题号 + 操作按钮
          Padding(
            padding: const EdgeInsets.fromLTRB(
                MaoSpace.sm, MaoSpace.xs, MaoSpace.xxs, 0),
            child: Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: ac.accent.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(MaoRadius.chip),
                  ),
                  child: Text('第 ${index + 1} 题',
                      style: TextStyle(
                          fontSize: MaoType.caption, color: ac.accent)),
                ),
                const SizedBox(width: 8),
                // 题型标签：单选是默认题型不标，其余六种都要显示，
                // 否则填空/名解/简答/问答在预览里看不出题型
                if (question.questionType != 'single_choice')
                  _Tag(
                    question.typeLabel,
                    switch (question.questionType) {
                      'multi_choice' => ac.warning,
                      'true_false' => ac.success,
                      'fill_blank' => ac.accent,
                      _ => ac.textTertiary,
                    },
                  ),
                // 知识点标签：模板里填了「知识点」列 / 【知识点】行时，导入前
                // 就能核对标签是否落在正确题上（缺标签可去设置页批量补）。
                if ((question.knowledgePoint ?? '').trim().isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: _Tag(
                      question.knowledgePoint!.trim(),
                      ac.textSecondary,
                    ),
                  ),
                ],
                const Spacer(),
                IconButton(
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    padding: EdgeInsets.zero,
                    // 触达目标 ≥40×40：图标视觉不变，热区达标
                    constraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                    onPressed: onEdit),
                const SizedBox(width: 8),
                IconButton(
                    icon: Icon(Icons.delete_outline,
                        size: 18, color: ac.danger.withOpacity(0.6)),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                    onPressed: onDelete),
              ],
            ),
          ),

          // 题干（v12：含图题随占位符位置内联出图——预览要能核对图文归属）
          Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: MaoSpace.sm, vertical: MaoSpace.xxs),
            child: imageSlotsIn(question.title).isNotEmpty
                ? MjRichQuestionText(
                    text: question.title,
                    images: question.images,
                    // 一屏多题：Hero 分组取原始题号，避免同槽位 tag 撞车
                    heroGroup: 'q$index',
                    style: TextStyle(
                      fontSize: MaoType.body,
                      fontWeight: FontWeight.w500,
                      color: ac.textPrimary,
                    ),
                  )
                : MathTextRenderer.buildText(
                    question.title.isEmpty ? '(空题干)' : question.title,
                    textDirection: detectTextDirection(question.title),
                    style: TextStyle(
                      fontSize: MaoType.body,
                      fontWeight: FontWeight.w500,
                      color:
                          question.title.isEmpty ? ac.danger : ac.textPrimary,
                    ),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                  ),
          ),

          // 选项（摘要行放不下内联图：去占位符，含图时给标记）
          if (question.options.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.sm, 0, MaoSpace.sm, MaoSpace.xxs),
              child: Wrap(
                spacing: 16,
                runSpacing: 2,
                children: [
                  ...question.optionsWithLabels.map((o) {
                    final cleaned = stripImageTokens(o);
                    return MathTextRenderer.buildText(
                      cleaned,
                      textDirection: detectTextDirection(cleaned),
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textSecondary),
                    );
                  }),
                  if (question.options.any((o) => imageSlotsIn(o).isNotEmpty))
                    Text('〔选项含图〕',
                        style: TextStyle(
                            fontSize: MaoType.caption, color: ac.textTertiary)),
                ],
              ),
            ),

          // 答案
          Padding(
            padding: const EdgeInsets.fromLTRB(
                MaoSpace.sm, 0, MaoSpace.sm, MaoSpace.xxs),
            child: Wrap(
              spacing: 8,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                MathTextRenderer.buildText(
                  '答案: ${question.correctAnswer.isEmpty ? '(未识别)' : question.correctAnswer}',
                  textDirection: detectTextDirection(question.correctAnswer),
                  style: TextStyle(
                    fontSize: MaoType.body,
                    color:
                        question.correctAnswer.isEmpty ? ac.danger : ac.success,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (question.analysis != null &&
                    imageSlotsIn(question.analysis!).isNotEmpty)
                  Text(
                    '〔解析含图〕',
                    style: TextStyle(
                        fontSize: MaoType.caption, color: ac.textTertiary),
                  ),
              ],
            ),
          ),

          // 错误提示
          if (errors.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.sm, 0, MaoSpace.sm, MaoSpace.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: errors
                    .map((e) => Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              e.isError ? Icons.error : Icons.warning_amber,
                              size: 14,
                              color: e.isError ? ac.danger : ac.warning,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(e.message,
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color:
                                          e.isError ? ac.danger : ac.warning)),
                            ),
                          ],
                        ))
                    .toList(),
              ),
            ),
        ],
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  final String text;
  final Color color;
  const _Tag(this.text, this.color);

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: color.withOpacity(0.1),
        borderRadius: BorderRadius.circular(MaoRadius.chip),
      ),
      child:
          Text(text, style: TextStyle(fontSize: MaoType.micro, color: color)),
    );
  }
}

class _EditCard extends StatefulWidget {
  final Question question;
  final void Function(Question) onSave;
  final VoidCallback onCancel;

  const _EditCard({
    required this.question,
    required this.onSave,
    required this.onCancel,
  });

  @override
  State<_EditCard> createState() => _EditCardState();
}

class _EditCardState extends State<_EditCard> {
  late TextEditingController _titleCtrl;
  // v1.27 修复：选项不再写死 A~D 四个——动态控制器列表，
  // 支持任意数量选项（A~Z）的查看、修改、增删。
  late List<TextEditingController> _optCtrls;
  late TextEditingController _answerCtrl;
  late TextEditingController _analysisCtrl;

  /// v12 配图：编辑期持有（删图连同占位符一起移除）
  late List<QuestionImage> _images;

  /// 选择题初始至少展示 4 行选项输入（保持原有手感；判断题无选项时也留 4 行备用）
  static const int _minOptionRows = 4;

  /// 选项上限：标签只支持 A~Z
  static const int _maxOptions = 26;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.question.title);
    final existing = widget.question.options;
    final count =
        existing.length > _minOptionRows ? existing.length : _minOptionRows;
    _optCtrls = [
      for (var i = 0; i < count; i++)
        TextEditingController(text: i < existing.length ? existing[i] : ''),
    ];
    _answerCtrl = TextEditingController(text: widget.question.correctAnswer);
    _analysisCtrl = TextEditingController(text: widget.question.analysis ?? '');
    _images = List.of(widget.question.images);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    for (final c in _optCtrls) {
      c.dispose();
    }
    _answerCtrl.dispose();
    _analysisCtrl.dispose();
    super.dispose();
  }

  /// 选项标签：0→A, 1→B … 25→Z（与 Question.optionsWithLabels 同口径）
  String _optLabel(int i) => String.fromCharCode(65 + i);

  /// 删图：占位符随之从题干/选项/解析移除（图片是题目的一部分）
  void _removeImage(QuestionImage img) {
    final token = '{{img:${img.position}}}';
    setState(() {
      _images = _images.where((i) => i.position != img.position).toList();
      _titleCtrl.text = _titleCtrl.text.replaceAll(token, '');
      for (final c in _optCtrls) {
        c.text = c.text.replaceAll(token, '');
      }
      _analysisCtrl.text = _analysisCtrl.text.replaceAll(token, '');
    });
  }

  void _addOption() {
    if (_optCtrls.length >= _maxOptions) return;
    setState(() => _optCtrls.add(TextEditingController()));
  }

  void _removeOption(int i) {
    if (_optCtrls.length <= 2) return; // 至少保留 2 行选项输入。
    late final TextEditingController removed;
    setState(() {
      removed = _optCtrls.removeAt(i);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
  }

  @override
  Widget build(BuildContext context) {
    // v1.0.2 设计审查修复：硬编码色 → 主题色
    final ac = AppThemeColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(MaoSpace.sm),
      decoration: BoxDecoration(
        color: ac.card,
        borderRadius: BorderRadius.circular(MaoRadius.small),
        border: Border.all(color: ac.accent),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 题干
          const Text('题干',
              style: TextStyle(
                  fontSize: MaoType.body, fontWeight: FontWeight.w500)),
          const SizedBox(height: 4),
          TextField(
            controller: _titleCtrl,
            maxLines: 3,
            decoration: InputDecoration(
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(MaoRadius.chip)),
              contentPadding: const EdgeInsets.all(10),
              isDense: true,
            ),
            style: const TextStyle(fontSize: MaoType.body),
          ),
          const SizedBox(height: 10),

          // v12 配图：图片是题目的一部分（{{img:N}} 位置可在文本里挪，缩略图可删）
          if (_images.isNotEmpty) ...[
            const Text('题目配图',
                style: TextStyle(
                    fontSize: MaoType.body, fontWeight: FontWeight.w500)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final img in _images)
                  SizedBox(
                    width: 64,
                    height: 64,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(MaoRadius.chip),
                            child: Image.memory(img.content, fit: BoxFit.cover),
                          ),
                        ),
                        Positioned(
                          top: 0,
                          right: 0,
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () => _removeImage(img),
                            child: Container(
                              padding: const EdgeInsets.all(2),
                              // 图上删除徽标：底取主文字半透明、图标取 surface——
                              // 反转双色在两套主题任意图片上都保持对比，不写死黑白
                              decoration: BoxDecoration(
                                  color: ac.textPrimary.withOpacity(0.55),
                                  shape: BoxShape.circle),
                              child: Icon(Icons.close,
                                  size: 12, color: ac.surface),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],

          // 选项（v1.27：任意数量动态行，每行两个选项，可增删）
          ..._buildOptionRows(),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _optCtrls.length >= _maxOptions ? null : _addOption,
              icon: const Icon(Icons.add, size: 16),
              label: Text(
                  _optCtrls.length >= _maxOptions ? '选项已达上限 (Z)' : '添加选项',
                  style: const TextStyle(fontSize: MaoType.body)),
            ),
          ),
          const SizedBox(height: 6),

          // 答案
          const Text('正确答案',
              style: TextStyle(
                  fontSize: MaoType.body, fontWeight: FontWeight.w500)),
          const SizedBox(height: 4),
          TextField(
            controller: _answerCtrl,
            decoration: InputDecoration(
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(MaoRadius.chip)),
              contentPadding: const EdgeInsets.all(10),
              isDense: true,
              hintText: 'A / B / …（多选逗号分隔） / 对 / 错 / 文本答案',
            ),
            style: const TextStyle(fontSize: MaoType.body),
          ),
          const SizedBox(height: 10),

          // 操作按钮
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(onPressed: widget.onCancel, child: const Text('取消')),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: () {
                  final rawAns = _answerCtrl.text.trim();
                  final isChoice =
                      widget.question.questionType == 'single_choice' ||
                          widget.question.questionType == 'multi_choice';
                  widget.onSave(widget.question.copyWith(
                    title: _titleCtrl.text.trim(),
                    // v1.27：收集全部非空选项（不再限四个，选项顺序即标签顺序）
                    options: [
                      for (final c in _optCtrls)
                        if (c.text.trim().isNotEmpty) c.text.trim(),
                    ],
                    correctAnswer: isChoice ? rawAns.toUpperCase() : rawAns,
                    analysis: _analysisCtrl.text.trim().isEmpty
                        ? null
                        : _analysisCtrl.text.trim(),
                    images: _images,
                  ));
                },
                child: const Text('保存'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// v1.27：选项输入动态布局——宽屏每行两个选项，窄屏单列防挤压
  List<Widget> _buildOptionRows() {
    final wide = MediaQuery.sizeOf(context).width >= 520;
    final rows = <Widget>[];
    if (!wide) {
      for (var i = 0; i < _optCtrls.length; i++) {
        rows.add(Padding(
          padding: const EdgeInsets.only(bottom: MaoSpace.xs),
          child: _optFieldWithDelete(i),
        ));
      }
      return rows;
    }
    for (var i = 0; i < _optCtrls.length; i += 2) {
      final hasSecond = i + 1 < _optCtrls.length;
      rows.add(Padding(
        padding: const EdgeInsets.only(bottom: MaoSpace.xs),
        child: Row(
          children: [
            Expanded(child: _optFieldWithDelete(i)),
            const SizedBox(width: MaoSpace.xs),
            hasSecond
                ? Expanded(child: _optFieldWithDelete(i + 1))
                : const Expanded(child: SizedBox.shrink()),
          ],
        ),
      ));
    }
    return rows;
  }

  Widget _optFieldWithDelete(int i) {
    return Row(
      children: [
        Expanded(child: _optField(_optLabel(i), _optCtrls[i])),
        if (_optCtrls.length > 2)
          IconButton(
            icon: const Icon(Icons.close, size: 16),
            tooltip: '删除选项 ${_optLabel(i)}',
            padding: EdgeInsets.zero,
            // 触达目标 ≥40×40：图标视觉不变，热区达标
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            onPressed: () => _removeOption(i),
          ),
      ],
    );
  }

  Widget _optField(String label, TextEditingController ctrl) {
    return TextField(
      controller: ctrl,
      decoration: InputDecoration(
        labelText: '选项 $label',
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(MaoRadius.chip)),
        contentPadding: const EdgeInsets.all(10),
        isDense: true,
        labelStyle: const TextStyle(fontSize: MaoType.caption),
      ),
      style: const TextStyle(fontSize: MaoType.body),
    );
  }
}

/// F2 导入校对结果弹窗：列出 AI 发现的可疑题目，
/// 用户逐条查看后选择「返回修改」或「直接导入」。
class _ProofreadResultDialog extends StatelessWidget {
  final List<Map<String, dynamic>> issues;
  final List<Question> questions;
  final AppThemeColors ac;

  const _ProofreadResultDialog({
    required this.issues,
    required this.questions,
    required this.ac,
  });

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MaoRadius.card)),
      title: Row(
        children: [
          Icon(Icons.warning_amber_rounded, color: ac.warning, size: 22),
          const SizedBox(width: 8),
          Text('发现 ${issues.length} 道可疑题目',
              style: TextStyle(
                  fontSize: MaoType.h3,
                  fontWeight: FontWeight.w600,
                  color: ac.textPrimary)),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: issues.length,
          itemBuilder: (context, i) {
            final issue = issues[i];
            final idx = (issue['index'] as int?) ?? -1;
            final q =
                idx >= 0 && idx < questions.length ? questions[idx] : null;
            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: ac.surfaceAlt,
                borderRadius: BorderRadius.circular(MaoRadius.small),
                border: Border.all(color: ac.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('第 ${idx + 1} 题',
                      style: TextStyle(
                          fontSize: MaoType.caption,
                          color: ac.accent,
                          fontWeight: FontWeight.w600)),
                  if (q != null)
                    MathTextRenderer.buildText(
                      stripImageTokens(q.title),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: MaoType.caption,
                          color: ac.textSecondary,
                          height: 1.4),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline,
                          size: 14, color: ac.danger),
                      const SizedBox(width: 4),
                      Expanded(
                        child: MathTextRenderer.buildText(
                          issue['issue']?.toString() ?? '',
                          style: TextStyle(
                              fontSize: MaoType.caption,
                              color: ac.textPrimary,
                              height: 1.4),
                        ),
                      ),
                    ],
                  ),
                  if ((issue['suggestion']?.toString() ?? '').isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, left: 18),
                      child: MathTextRenderer.buildText(
                        '建议：${issue['suggestion']}',
                        style: TextStyle(
                            fontSize: MaoType.caption,
                            color: ac.textSecondary,
                            height: 1.4),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('返回修改'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('直接导入'),
        ),
      ],
    );
  }
}
