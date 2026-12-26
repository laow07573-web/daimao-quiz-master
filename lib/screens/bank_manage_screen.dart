import '../utils/design_tokens.dart';
import '../services/theme_service.dart';
import '../widgets/kit/mj_kit.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../models/bank_group.dart';
import '../services/app_state.dart';
import '../services/bank_file_service.dart';
import '../models/question_bank.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import 'bank_questions_screen.dart';
import 'import_screen.dart';

/// 题库管理（v1.30：加入分组、长按拖动归组、长按菜单预览/编辑）
class BankManageScreen extends StatefulWidget {
  const BankManageScreen({super.key});

  @override
  State<BankManageScreen> createState() => _BankManageScreenState();
}

class _BankManageScreenState extends State<BankManageScreen> {
  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        title: const Text('题库管理'),
        actions: [
          GuideAnchor(
            id: GuideAnchorIds.banksToolbar,
            child: IconButton(
              tooltip: '新建分组',
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: () => _createGroup(context),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ImportScreen()),
            ),
          ),
        ],
      ),
      body: ResponsivePage(
        child: Selector<
            AppState,
            ({
              String banksKey,
              String groupsKey,
              String membershipKey,
              String groupFilter,
              String selectedKey,
              int questionCount,
              QuizOrderMode orderMode,
            })>(
          selector: (_, s) => (
            banksKey: s.banks
                .map((b) =>
                    '${b.id}:${b.name}:${b.questionCount}:${b.subject ?? ''}')
                .join('|'),
            groupsKey: s.groups.map((g) => '${g.id}:${g.name}').join('|'),
            membershipKey: s.banks
                .map((b) => '${b.id}:${s.groupsOfBank(b.id!).join(",")}')
                .join('|'),
            groupFilter: s.groupFilter.toString(),
            selectedKey: s.selectedBankIds.join(','),
            questionCount: s.selectedQuestionCount,
            orderMode: s.quizOrderMode,
          ),
          builder: (context, _, __) {
            final appState = context.read<AppState>();
            if (appState.banks.isEmpty) {
              return _buildEmpty(context, ac);
            }
            final visible = appState.banksOfGroup(appState.groupFilter);
            return Column(
              children: [
                _buildGroupBar(context, appState, ac),
                const Divider(height: 1),
                _buildQuizSettings(appState, ac, visible),
                const Divider(height: 1),
                Expanded(
                  child: visible.isEmpty
                      ? Center(
                          child: Text(
                            '这个分组下还没有题库\n长按题库卡片拖到分组即可放入',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: MaoType.body, color: ac.textSecondary),
                          ),
                        )
                      : Builder(builder: (context) {
                          final wide = isWideLayout(context);
                          Widget buildCard(int index) {
                            final bank = visible[index];
                            final card = _buildDraggableCard(
                                context, appState, ac, bank,
                                wide: wide, index: index + 1);
                            // 引导锚点只挂第一张：卡片是列表项，
                            // 每张都挂会撞同一个 id
                            return index == 0
                                ? GuideAnchor(
                                    id: GuideAnchorIds.banksCard,
                                    child: card,
                                  )
                                : card;
                          }

                          if (wide) {
                            // 桌面：瑞士表格——一行一个题库，编号 / 题库 / 题数
                            // 三者左对齐成列，行间只有细线；不再用网格卡片。
                            return ListView.builder(
                              padding: const EdgeInsets.fromLTRB(
                                  MaoDesktop.pageGutter,
                                  MaoSpace.sm,
                                  MaoDesktop.pageGutter,
                                  MaoDesktop.pageGutter),
                              itemCount: visible.length + 1,
                              itemBuilder: (context, index) {
                                if (index == 0) {
                                  final micro = MaoType.microStyle.copyWith(
                                    color: ac.textSecondary,
                                    letterSpacing: MaoType.labelSpacing,
                                    fontWeight: FontWeight.w600,
                                  );
                                  return Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                        MaoSpace.sm + MaoLine.width,
                                        0,
                                        MaoSpace.sm + MaoLine.width,
                                        6),
                                    child: Row(
                                      children: [
                                        SizedBox(
                                            width: 30,
                                            child: Text('编号', style: micro)),
                                        const SizedBox(width: 32 + MaoSpace.xs),
                                        Expanded(
                                            child: Text('题库 / BANK',
                                                style: micro)),
                                        SizedBox(
                                          width: 56,
                                          child: Text(
                                            '题数',
                                            textAlign: TextAlign.right,
                                            style: micro,
                                          ),
                                        ),
                                        const SizedBox(width: 36),
                                      ],
                                    ),
                                  );
                                }
                                return buildCard(index - 1);
                              },
                            );
                          }
                          return ListView.builder(
                            padding: const EdgeInsets.all(16),
                            itemCount: visible.length,
                            itemBuilder: (context, index) => Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: buildCard(index),
                            ),
                          );
                        }),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildEmpty(BuildContext context, AppThemeColors ac) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.library_books_outlined, size: 64, color: ac.border),
          const SizedBox(height: 16),
          Text('还没有题库',
              style: TextStyle(fontSize: MaoType.h3, color: ac.textSecondary)),
          const SizedBox(height: 8),
          ElevatedButton.icon(
            icon: const Icon(Icons.upload_file),
            label: const Text('导入题库'),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ImportScreen()),
            ),
          ),
        ],
      ),
    );
  }

  /// 分组条：全部 / 未分组 / 自建分组 —— 每个 chip 都是拖放目标
  Widget _buildGroupBar(
      BuildContext context, AppState appState, AppThemeColors ac) {
    final groups = appState.groups;
    return Container(
      color: ac.surface,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GuideAnchor(
            // 引导锚点：分组条（全部 / 未分组 / 自建组）
            id: GuideAnchorIds.banksGroups,
            child: SizedBox(
              height: 40,
              child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _GroupChip(
                  label: '全部',
                  count: appState.banks.length,
                  selected: appState.groupFilter == null,
                  onTap: () => appState.setGroupFilter(null),
                ),
                _GroupChip(
                  label: '未分组',
                  count: appState.banksOfGroup(BankGroup.ungroupedId).length,
                  selected:
                      appState.groupFilter == BankGroup.ungroupedId,
                  onTap: () =>
                      appState.setGroupFilter(BankGroup.ungroupedId),
                  // 拖到这里 = 移出所有分组
                  onDropBankIds: (ids) async {
                    for (final id in ids) {
                      await appState.moveBankToUngrouped(id);
                    }
                    return true;
                  },
                ),
                for (final g in groups)
                  _GroupChip(
                    label: g.name,
                    count: appState.banksOfGroup(g.id).length,
                    selected: appState.groupFilter == g.id,
                    onTap: () => appState.setGroupFilter(g.id),
                    onDropBankIds: (ids) async {
                      await appState.addBanksToGroup(g.id!, ids);
                      return true;
                    },
                    onLongPress: () => _groupMenu(context, appState, g),
                    onSecondaryTapUp: isDesktopPlatform(context)
                        ? (d) => _showGroupContextMenu(
                            context, appState, g, d.globalPosition)
                        : null,
                  ),
                GuideAnchor(
                  // 引导锚点：新建分组
                  id: GuideAnchorIds.banksNewGroup,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: ActionChip(
                    avatar: Icon(Icons.add, size: 16, color: ac.accent),
                    label: Text('新建分组',
                        style: TextStyle(
                            fontSize: MaoType.caption, color: ac.accent)),
                    onPressed: () => _createGroup(context),
                    backgroundColor: ac.surfaceAlt,
                    side: BorderSide(color: ac.border, width: 0.6),
                  ),
                  ),
                ),
              ],
            ),
          ),
          ),
          const SizedBox(height: 6),
          Text(
            // 桌面讲鼠标，手机/平板触屏讲长按——同一句提示不能两端通用
            isDesktopPlatform(context)
                ? '单击卡片进入题库；点左边方块只切换选中；右键或悬停右侧「更多」可预览 / 编辑 / 移动 / 删除'
                : '点击卡片进入题库；点左边方块只切换选中；长按卡片或点右侧「更多」可预览 / 编辑 / 移动 / 删除',
            style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
          ),
        ],
      ),
    );
  }

  /// 可拖动 + 长按菜单的题库卡片
  Widget _buildDraggableCard(BuildContext context, AppState appState,
      AppThemeColors ac, QuestionBank bank,
      {bool wide = false, int index = 0}) {
    // 多选态：拖动其中任一题库 = 拖动整批已勾选的题库
    final dragIds = appState.selectedBankIds.contains(bank.id) &&
            appState.selectedBankIds.length > 1
        ? appState.selectedBankIds.toList()
        : <int>[bank.id!];
    final groupNames = _groupNames(appState, bank);
    final isSelected = appState.selectedBankIds.contains(bank.id);
    final cardWidget = _BankCard(
      bank: bank,
      groupNames: groupNames,
      isSelected: isSelected,
      wide: wide,
      index: index,
      onOpen: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => BankQuestionsScreen(bank: bank)),
      ),
      onToggle: () => appState.toggleBankSelection(bank.id!),
      onMenu: () => _bankMenu(context, appState, bank),
      onContextMenu: (pos) =>
          _showBankContextMenu(context, appState, bank, pos),
    );
    return LongPressDraggable<List<int>>(
      data: dragIds,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        color: Colors.transparent,
        child: Opacity(
          opacity: 0.9,
          child: Container(
            constraints:
                BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.7),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: ac.accent,
              borderRadius: MaoRadius.cardBorder,
            ),
            child: Text(
              dragIds.length > 1
                  ? '移动 ${dragIds.length} 个题库'
                  : bank.name,
              style: TextStyle(fontSize: MaoType.body, color: ac.onAccent),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
      childWhenDragging: Opacity(
        opacity: 0.35,
        child: IgnorePointer(child: cardWidget),
      ),
      onDragEnd: (details) {
        // 没落在任何分组 = 视为「原地松手」，弹菜单
        if (!details.wasAccepted) {
          _bankMenu(context, appState, bank);
        }
      },
      child: cardWidget,
    );
  }

  Future<void> _showBankContextMenu(
    BuildContext context,
    AppState appState,
    QuestionBank bank,
    Offset globalPosition,
  ) async {
    final ids = appState.selectedBankIds.contains(bank.id) &&
            appState.selectedBankIds.length > 1
        ? appState.selectedBankIds.toList()
        : <int>[bank.id!];
    final action = await showMaoContextMenu<String>(
      context: context,
      globalPosition: globalPosition,
      items: [
        if (ids.length == 1)
          const MaoMenuItem(
            value: 'open',
            label: '预览 / 编辑题目',
            icon: Icons.article_outlined,
          ),
        if (ids.length == 1)
          const MaoMenuItem(
            value: 'subject',
            label: '设置学科',
            icon: Icons.school_outlined,
          ),
        const MaoMenuItem(
          value: 'groups',
          label: '移动到分组',
          icon: Icons.drive_file_move_outline,
        ),
        if (ids.length == 1)
          const MaoMenuItem(
            value: 'export',
            label: '导出为 .json',
            icon: Icons.file_download_outlined,
          ),
        MaoMenuItem(
          value: 'delete',
          label: ids.length > 1 ? '删除已选 ${ids.length} 个题库' : '删除题库',
          icon: Icons.delete_outline,
          danger: true,
        ),
      ],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'open':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => BankQuestionsScreen(bank: bank)),
        );
      case 'subject':
        await _pickSubject(context, appState, bank);
      case 'groups':
        await _pickGroupsForBanks(context, appState, ids);
      case 'export':
        await _exportBank(bank);
      case 'delete':
        if (ids.length > 1) {
          _confirmDeleteBatch(context, appState, ids);
        } else {
          _confirmDelete(context, appState, bank);
        }
    }
  }

  Future<void> _showGroupContextMenu(
    BuildContext context,
    AppState appState,
    BankGroup group,
    Offset globalPosition,
  ) async {
    final action = await showMaoContextMenu<String>(
      context: context,
      globalPosition: globalPosition,
      items: const [
        MaoMenuItem(
          value: 'rename',
          label: '重命名分组',
          icon: Icons.drive_file_rename_outline,
        ),
        MaoMenuItem(
          value: 'delete',
          label: '删除分组',
          icon: Icons.delete_outline,
          danger: true,
        ),
      ],
    );
    if (!context.mounted || action == null) return;
    if (action == 'rename') {
      final name = await _askGroupName(context, initial: group.name);
      if (name != null && context.mounted) {
        await _renameGroup(context, appState, group, name);
      }
    } else if (action == 'delete') {
      _confirmDeleteGroup(context, appState, group);
    }
  }

  List<String> _groupNames(AppState appState, QuestionBank bank) {
    final ids = appState.groupsOfBank(bank.id!);
    if (ids.isEmpty) return const [];
    return [
      for (final g in appState.groups)
        if (ids.contains(g.id)) g.name,
    ];
  }

  // ======================== 长按菜单 / 分组操作 ========================

  void _bankMenu(BuildContext context, AppState appState, QuestionBank bank) {
    final ac = AppThemeColors.of(context);
    final ids = appState.selectedBankIds.contains(bank.id) &&
            appState.selectedBankIds.length > 1
        ? appState.selectedBankIds.toList()
        : <int>[bank.id!];
    showMaoBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                ids.length > 1 ? '已选 ${ids.length} 个题库' : bank.name,
                style: TextStyle(
                    fontSize: MaoType.h3,
                    fontWeight: FontWeight.w600,
                    color: ac.textPrimary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (ids.length == 1)
              GuideAnchor(
                // 引导锚点：长按卡片弹出的菜单里的「预览 / 编辑题目」
                // （弹层锚点，必须配 awaitAction 用）
                id: GuideAnchorIds.banksMenuEdit,
                child: ListTile(
                  leading: const Icon(Icons.article_outlined),
                  title: const Text('预览 / 编辑题目'),
                  subtitle: Text('查看全部题目，可就地改题干、答案、解析、题型',
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary)),
                  onTap: () {
                    Navigator.pop(ctx);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => BankQuestionsScreen(bank: bank)),
                    );
                  },
                ),
              ),
            if (ids.length == 1)
              ListTile(
                leading: const Icon(Icons.school_outlined),
                title: const Text('设置学科'),
                subtitle: Text(
                    bank.subject != null ? '当前：${bank.subject}' : '未设置，AI 讲解使用通用口吻',
                    style: MaoType.captionStyle
                        .copyWith(color: ac.textSecondary)),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickSubject(context, appState, bank);
                },
              ),
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline),
              title: const Text('移动到分组'),
              onTap: () {
                Navigator.pop(ctx);
                _pickGroupsForBanks(context, appState, ids);
              },
            ),
            if (ids.length == 1)
              ListTile(
                leading: const Icon(Icons.file_download_outlined),
                title: const Text('导出为 .json'),
                onTap: () {
                  Navigator.pop(ctx);
                  _exportBank(bank);
                },
              ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: ac.danger),
              title: Text(
                ids.length > 1 ? '删除已选 ${ids.length} 个题库' : '删除题库',
                style: TextStyle(color: ac.danger),
              ),
              onTap: () {
                Navigator.pop(ctx);
                if (ids.length > 1) {
                  _confirmDeleteBatch(context, appState, ids);
                } else {
                  _confirmDelete(context, appState, bank);
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 把一批题库放进哪些分组（多选；取消全部勾选 = 移出所有分组）
  Future<void> _pickGroupsForBanks(
      BuildContext context, AppState appState, List<int> bankIds) async {
    final ac = AppThemeColors.of(context);
    final groups = List<BankGroup>.of(appState.groups);
    final initial = <int>{
      for (final g in groups)
        if (bankIds.every((b) => appState.groupsOfBank(b).contains(g.id)))
          g.id!,
    };
    final picked = Set<int>.of(initial);
    await showMaoDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(bankIds.length > 1
              ? '把 ${bankIds.length} 个题库放进分组'
              : '放进哪个分组'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (groups.isEmpty)
                  Text('还没有分组，先新建一个吧',
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textSecondary)),
                for (final g in groups)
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
                        picked.remove(g.id);
                      }
                    }),
                  ),
                const SizedBox(height: 4),
                Text('一个题库可以同时属于多个分组；全部取消 = 移出分组',
                    style: MaoType.captionStyle
                        .copyWith(color: ac.textSecondary)),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                Navigator.pop(ctx);
                final name = await _askGroupName(context);
                if (name != null && name.isNotEmpty) {
                  await appState.createGroup(name);
                  if (context.mounted) {
                    await _pickGroupsForBanks(context, appState, bankIds);
                  }
                }
              },
              child: const Text('新建分组'),
            ),
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: () async {
                Navigator.pop(ctx);
                for (final bankId in bankIds) {
                  await appState.setBankGroups(bankId, picked.toList());
                }
              },
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
  }

  void _groupMenu(
      BuildContext context, AppState appState, BankGroup group) {
    final ac = AppThemeColors.of(context);
    showMaoBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(group.name,
                  style: TextStyle(
                      fontSize: MaoType.h3,
                      fontWeight: FontWeight.w600,
                      color: ac.textPrimary)),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline),
              title: const Text('重命名分组'),
              onTap: () async {
                Navigator.pop(ctx);
                final name = await _askGroupName(context, initial: group.name);
                if (name != null) {
                  // _askGroupName 返回的是「已有同名分组」时才用的 id，
                  // 重命名走独立接口
                }
                if (name != null && context.mounted) {
                  await _renameGroup(context, appState, group, name);
                }
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: ac.danger),
              title: Text('删除分组', style: TextStyle(color: ac.danger)),
              subtitle: Text('只删分组，组内题库回到「未分组」',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
              onTap: () {
                Navigator.pop(ctx);
                _confirmDeleteGroup(context, appState, group);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// F3b 预设学科列表
  static const List<String> _subjectOptions = [
    '数学', '物理', '化学', '生物', '历史', '政治', '语文', '英语',
    '地理', '医学', '计算机', '经济', '法律', '工程', '其他',
  ];

  /// F3b：弹出学科选择对话框，选完写入题库
  Future<void> _pickSubject(
      BuildContext context, AppState appState, QuestionBank bank) async {
    final ac = AppThemeColors.of(context);
    var selected = bank.subject;
    final confirmed = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('选择学科'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('AI 讲解时会按所选学科调整口吻和示例',
                    style: MaoType.captionStyle
                        .copyWith(color: ac.textSecondary)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final s in _subjectOptions)
                      ChoiceChip(
                        label: Text(s),
                        selected: selected == s,
                        onSelected: (_) => setLocal(() => selected = s),
                      ),
                    ChoiceChip(
                      label: const Text('清除（通用）'),
                      selected: selected == null,
                      onSelected: (_) => setLocal(() => selected = null),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
    if (confirmed == true && context.mounted) {
      await appState.updateBankSubject(bank.id!, selected);
    }
  }

  Future<void> _createGroup(BuildContext context) async {
    final appState = context.read<AppState>();
    final name = await _askGroupName(context);
    if (name == null || !context.mounted) return;
    final id = await appState.createGroup(name);
    if (!context.mounted) return;
    if (id == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('分组「$name」已存在')));
    } else {
      // 新建分组成功后清空题库勾选，避免残留状态混入下一次操作
      appState.setBankSelection({});
    }
  }

  Future<void> _renameGroup(BuildContext context, AppState appState,
      BankGroup group, String name) async {
    final ok = await appState.renameGroup(group.id!, name);
    if (!context.mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('分组「$name」已存在')));
    }
  }

  /// 输入分组名。返回输入的字符串；取消返回 null。
  Future<String?> _askGroupName(BuildContext context,
      {String initial = ''}) async {
    final ctrl = TextEditingController(text: initial);
    final name = await showMaoDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(initial.isEmpty ? '新建分组' : '重命名分组'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 20,
          decoration: const InputDecoration(
              labelText: '分组名', border: OutlineInputBorder()),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return null;
    return name;
  }

  void _confirmDeleteGroup(
      BuildContext context, AppState appState, BankGroup group) {
    final ac = AppThemeColors.of(context);
    showMaoDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除分组'),
        content: Text('确定删除分组「${group.name}」吗？\n'
            '组内题库不会被删除，只会回到「未分组」。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              appState.deleteGroup(group.id!);
              Navigator.pop(ctx);
            },
            style: TextButton.styleFrom(foregroundColor: ac.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
  }

  Widget _buildQuizSettings(
      AppState appState, AppThemeColors ac, List<QuestionBank> visible) {
    final selected = appState.selectedBankIds;
    final visibleIds = <int>[
      for (final bank in visible)
        if (bank.id != null) bank.id!,
    ];
    final allVisibleSelected =
        visibleIds.isNotEmpty && visibleIds.every(selected.contains);

    // 文字动作：直角、贴边、不抢主块的红。选中态由左侧方块与计数体现。
    Widget action(String label, VoidCallback? onTap, {Color? color}) {
      return TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          foregroundColor: color ?? ac.textPrimary,
          minimumSize: const Size(0, 30),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
          textStyle: TextStyle(
            fontSize: MaoType.body,
            fontWeight: FontWeight.w500,
            // ButtonStyle.textStyle 会替换页面默认样式，不显式带上 family
            // 时按钮文字会落回系统默认字体（测试渲染里是方块）。
            fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
          ),
        ),
        child: Text(label),
      );
    }

    void toggleVisible() {
      if (allVisibleSelected) {
        // 只取消当前分组里可见的题库，其他分组的选择保留。
        appState.setBankSelection(selected.difference(visibleIds.toSet()));
      } else {
        appState.setBankSelection({...selected, ...visibleIds});
      }
    }

    return Container(
      padding: const EdgeInsets.all(16),
      color: ac.surfaceAlt,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tune, size: 18, color: ac.accent),
              const SizedBox(width: 6),
              Text('刷题设置',
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: MaoType.h3,
                      color: ac.textPrimary)),
              const Spacer(),
              action(
                allVisibleSelected ? '取消全选' : '全选',
                visibleIds.isEmpty ? null : toggleVisible,
              ),
              if (selected.isNotEmpty)
                action(
                  '清空',
                  () => appState.setBankSelection(const <int>[]),
                  color: ac.textSecondary,
                ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Text('刷题模式: ',
                  style: TextStyle(
                      fontSize: MaoType.body, color: ac.textSecondary)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  // 瑞士版：选中态是实红块，混合态退成透明 + 细线
                  color: appState.selectedBankIds.length > 1
                      ? Colors.transparent
                      : ac.accent,
                  border: appState.selectedBankIds.length > 1
                      ? Border.all(color: ac.border, width: MaoLine.width)
                      : null,
                  borderRadius: BorderRadius.zero,
                ),
                child: Text(
                  appState.selectedBankIds.length > 1 ? '混合刷题' : '单题库刷题',
                  style: TextStyle(
                    fontSize: MaoType.body,
                    color: appState.selectedBankIds.length > 1
                        ? ac.textSecondary
                        : ac.onAccent,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  appState.selectedBankIds.isEmpty
                      ? '点击题库前方选择框'
                      : '已选 ${appState.selectedBankIds.length} 个题库',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                      fontSize: MaoType.body, color: ac.textSecondary),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _confirmDelete(
      BuildContext context, AppState appState, QuestionBank bank) {
    final ac = AppThemeColors.of(context);
    showMaoDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除'),
        content: Text('确定要删除题库"${bank.name}"吗？\n该题库下的所有题目也将被删除，此操作不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              appState.deleteBank(bank.id!);
              Navigator.pop(ctx);
            },
            style: TextButton.styleFrom(foregroundColor: ac.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDeleteBatch(
      BuildContext context, AppState appState, List<int> ids) async {
    final ac = AppThemeColors.of(context);
    final ok = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除已选的 ${ids.length} 个题库？'),
        content: const Text('将同时删除这些题库内的全部题目和作答记录，不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: ac.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    for (final id in ids) {
      await appState.deleteBank(id);
    }
  }

  /// v1.0.2 扩展：导出题库（含打标签/解析的整理后字段）为 .json 并分享
  Future<void> _exportBank(QuestionBank bank) async {
    final messenger = ScaffoldMessenger.of(context);
    Directory? dir;
    try {
      dir = Directory.systemTemp.createTempSync('bank_export');
      var safeName = bank.name
          .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
          .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
          .trim()
          .replaceAll(RegExp(r'^\.+|\.+$'), '');
      if (safeName.isEmpty) safeName = 'bank_${bank.id ?? 0}';
      if (RegExp(r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$',
              caseSensitive: false)
          .hasMatch(safeName)) {
        safeName = '_$safeName';
      }
      final path = '${dir.path}/$safeName.json';
      final result = await BankFileService.exportBank(bank.id!, bank.name, path);
      if (result == null) {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
        if (!mounted) return;
        messenger.showSnackBar(
          const SnackBar(content: Text('该题库没有题目，无法导出')),
        );
        return;
      }
      if (!mounted) {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
        return;
      }
      messenger.showSnackBar(
        SnackBar(
          content: Text('已导出 ${bank.questionCount} 道题目为 .json 文件'),
          duration: const Duration(seconds: 3),
        ),
      );
      await Share.shareXFiles([XFile(result)], subject: '猫卷题库导出');
    } catch (e) {
      if (dir != null) {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (_) {}
      }
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text('导出或分享失败：$e')),
      );
    }
  }
}

/// 分组 chip：可点筛选，也是落点（接收拖动的题库）
class _GroupChip extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final GestureTapUpCallback? onSecondaryTapUp;
  final Future<bool> Function(List<int> bankIds)? onDropBankIds;

  const _GroupChip({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryTapUp,
    this.onDropBankIds,
  });

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final chip = Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        onLongPress: onLongPress,
        onSecondaryTapUp: onSecondaryTapUp,
        child: ChoiceChip(
          selected: selected,
          onSelected: (_) => onTap(),
          label: Text('$label $count',
              style: TextStyle(
                  fontSize: MaoType.caption,
                  color: selected ? ac.onAccent : ac.textPrimary)),
          backgroundColor: ac.surfaceAlt,
          selectedColor: ac.accent,
          side: BorderSide(color: ac.border, width: 0.6),
        ),
      ),
    );
    final drop = onDropBankIds;
    if (drop == null) return chip;
    return DragTarget<List<int>>(
      onWillAcceptWithDetails: (_) => true,
      onAcceptWithDetails: (details) async {
        final ok = await drop(details.data);
        if (ok && details.data.isNotEmpty) {
          // 落点反馈：数量 + 目标分组名，避免「拖过去没反应」的错觉
          debugPrint('drag → ${details.data.length} banks to $label');
        }
      },
      builder: (context, candidate, rejected) {
        final hovering = candidate.isNotEmpty;
        return AnimatedContainer(
          duration: MaoMotion.effective(context, MaoMotion.hover),
          decoration: BoxDecoration(
            color: hovering ? ac.accentSoft : Colors.transparent,
            borderRadius: MaoRadius.chipBorder,
            border: Border.all(
              color: hovering ? ac.accent : Colors.transparent,
              width: MaoLine.width,
            ),
          ),
          child: chip,
        );
      },
    );
  }
}

class _BankCard extends StatefulWidget {
  final QuestionBank bank;
  final List<String> groupNames;
  final bool isSelected;
  final bool wide;
  final int index;
  final VoidCallback onOpen;
  final VoidCallback onToggle;
  final VoidCallback onMenu;
  final ValueChanged<Offset>? onContextMenu;

  const _BankCard({
    required this.bank,
    required this.groupNames,
    required this.isSelected,
    required this.onOpen,
    required this.onToggle,
    required this.onMenu,
    this.onContextMenu,
    this.wide = false,
    this.index = 0,
  });

  @override
  State<_BankCard> createState() => _BankCardState();
}

class _BankCardState extends State<_BankCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final bank = widget.bank;
    final isSelected = widget.isSelected;
    final groupNames = widget.groupNames;
    // 悬停才显形的动作按钮：桌面上「卡片上有什么可点的」靠 hover 提示，
    // 常驻一排小图标只会把标题挤窄、也容易误点删除。
    final hoverMotion = MaoMotion.effective(context, MaoMotion.hover);

    return Semantics(
      button: true,
      selected: isSelected,
      label: '${bank.name}，${bank.questionCount} 道题目'
          '${groupNames.isEmpty ? '，未分组' : '，分组：${groupNames.join('、')}'}'
          '${isSelected ? '，已选中' : '，未选中'}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          // 右键释放弹出鼠标锚定菜单（桌面端），触屏保留长按与可见的「更多」按钮
          onSecondaryTapUp: isDesktopPlatform(context)
              ? (d) {
                  if (widget.onContextMenu != null) {
                    widget.onContextMenu!(d.globalPosition);
                  } else {
                    widget.onMenu();
                  }
                }
              : null,
          child: MJSurface(
            onTap: widget.onOpen,
            hoverable: true,
            padding: widget.wide
                ? const EdgeInsets.symmetric(
                    horizontal: MaoSpace.sm, vertical: MaoSpace.sm)
                : const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                    if (widget.wide) ...[
                      SizedBox(
                        width: 30,
                        child: Text(
                          widget.index.toString().padLeft(2, '0'),
                          style: MaoType.microStyle.copyWith(
                            color: _hover ? ac.accent : ac.textTertiary,
                            fontWeight: FontWeight.w600,
                            letterSpacing: MaoType.labelSpacing,
                          ),
                        ),
                      ),
                    ],
                    // 勾选热区 32×32（视觉方块仍是 20×20）：点方块只切换选择，
                    // 点卡片其余位置进入题库——这是桌面列表的通行分工。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onToggle,
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: Center(
                          child: AnimatedContainer(
                            duration: hoverMotion,
                            curve: MaoMotion.standard,
                            width: 18,
                            height: 18,
                            decoration: BoxDecoration(
                              color:
                                  isSelected ? ac.accent : Colors.transparent,
                              border: Border.all(
                                color: isSelected
                                    ? ac.accent
                                    : (_hover ? ac.textTertiary : ac.border),
                                width: 1.2,
                              ),
                            ),
                            child: isSelected
                                ? Icon(Icons.check,
                                    size: 11, color: ac.onAccent)
                                : null,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(bank.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: MaoType.h3,
                                fontWeight: FontWeight.w600,
                                color: ac.textPrimary)),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            if (!widget.wide)
                              Text('${bank.questionCount} 道题目',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.textSecondary)),
                            if (groupNames.isNotEmpty) ...[
                              if (!widget.wide) const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  widget.wide
                                      ? groupNames.join(' / ')
                                      : '· ${groupNames.join(' / ')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.accent),
                                ),
                              ),
                            ] else if (widget.wide)
                              Text('未分组',
                                  style: MaoType.microStyle
                                      .copyWith(color: ac.textTertiary)),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (widget.wide)
                    SizedBox(
                      width: 56,
                      child: Text(
                        '${bank.questionCount}',
                        textAlign: TextAlign.right,
                        style: MaoType.bodyStyle.copyWith(
                          color: ac.textSecondary,
                          fontFeatures: MaoType.tabular,
                        ),
                      ),
                    ),
                  // 右侧动作：桌面端默认淡出 hover 时淡入；触屏平板/手机始终可见可点
                  AnimatedOpacity(
                    opacity: isDesktopPlatform(context) ? (_hover ? 1 : 0) : 1,
                    duration: hoverMotion,
                    curve: MaoMotion.standard,
                    child: IgnorePointer(
                      ignoring: isDesktopPlatform(context) && !_hover,
                      child: SizedBox(
                        width: 36,
                        height: 36,
                        child: IconButton(
                          tooltip: '更多操作',
                          icon: Icon(Icons.more_horiz_rounded,
                              color: ac.textSecondary, size: 20),
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 36, minHeight: 36),
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: widget.onMenu,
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
