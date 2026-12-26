import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/question_note.dart';
import '../services/app_state.dart';
import '../services/export_storage.dart';
import '../services/obsidian_export_service.dart';
import '../services/theme_service.dart';
import '../utils/cloze_parser.dart';
import '../utils/design_tokens.dart';
import '../utils/math_text_renderer.dart';
import '../utils/question_image_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/markdown_note_view.dart';
import '../widgets/quiz/question_note_drawer.dart';
import 'quiz_screen.dart';

/// 我的笔记管理中心：
/// - 自动按「学科（支持合并相近学科）」→「题型」两级归类；
/// - 内置 1~5 星重要度评分（点星即存，默认高星级优先排列）；
/// - 宽屏左右分栏对照原题与 Markdown 渲染笔记，窄屏上下紧凑对照；
/// - 支持一键导出为标准 Obsidian 仓库（ZIP 包 / 桌面端直写文件夹）。
class NotesHubScreen extends StatefulWidget {
  const NotesHubScreen({super.key});

  @override
  State<NotesHubScreen> createState() => _NotesHubScreenState();
}

enum _NoteSort { stars, recent }

class _NotesHubScreenState extends State<NotesHubScreen> {
  List<QuestionNoteRecord> _notes = const [];
  Map<String, String> _merges = const {};
  bool _loading = true;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _searchQuery = '';
  String _selectedSubject = 'all';
  String _selectedType = 'all';
  int _minStars = 0; // 0 = 全部，4 = ★4+ 重点，5 = ★5 核心
  _NoteSort _sort = _NoteSort.stars;
  final Set<int> _expandedQuestionIds = {};

  static const _typeOrder = [
    'single_choice',
    'multi_choice',
    'true_false',
    'fill_blank',
    'cloze',
    'calc',
    'image_occlusion',
    'ming_jie',
    'jian_da',
    'jie_da',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final appState = context.read<AppState>();
      final notes = await appState.getAllQuestionNotes();
      final merges = await appState.getNoteSubjectMerges();
      if (!mounted) return;
      final subjects = {for (final n in notes) n.effectiveSubject};
      setState(() {
        _notes = notes;
        _merges = merges;
        if (_selectedSubject != 'all' && !subjects.contains(_selectedSubject)) {
          _selectedSubject = 'all';
          _selectedType = 'all';
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _notes = const [];
        _loading = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('加载笔记失败：$e')),
      );
    }
  }

  List<QuestionNoteRecord> _filteredNotes() {
    final q = _searchQuery.trim().toLowerCase();
    final out = _notes.where((n) {
      if (_selectedSubject != 'all' && n.effectiveSubject != _selectedSubject) {
        return false;
      }
      if (_selectedType != 'all' && n.question.questionType != _selectedType) {
        return false;
      }
      if (n.stars < _minStars) return false;
      if (q.isNotEmpty) {
        final hay = [
          n.question.title,
          n.content,
          n.question.knowledgePoint ?? '',
          n.question.chapter ?? '',
          n.question.material ?? '',
          n.question.options.join(' '),
          n.question.correctAnswer,
          n.question.analysis ?? '',
          n.effectiveSubject,
          n.bankName,
        ].join(' ').toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }).toList();

    out.sort((a, b) {
      if (_sort == _NoteSort.stars) {
        final s = b.stars.compareTo(a.stars);
        if (s != 0) return s;
      }
      final bt = b.updatedAt?.millisecondsSinceEpoch ?? 0;
      final at = a.updatedAt?.millisecondsSinceEpoch ?? 0;
      if (bt != at) return bt.compareTo(at);
      return (b.question.id ?? 0).compareTo(a.question.id ?? 0);
    });
    return out;
  }

  Future<void> _setStars(QuestionNoteRecord rec, int stars) async {
    final qid = rec.question.id;
    if (qid == null) return;
    final next = rec.stars == stars ? 0 : stars;
    final prev = rec.stars;
    final idx = _notes.indexWhere((r) => r.question.id == qid);
    if (idx >= 0 && mounted) {
      final updated = List<QuestionNoteRecord>.of(_notes);
      updated[idx] = QuestionNoteRecord(
        question: rec.question,
        content: rec.content,
        stars: next,
        updatedAt: DateTime.now(),
        bankName: rec.bankName,
        bankSubject: rec.bankSubject,
        customSubject: rec.customSubject,
        effectiveSubject: rec.effectiveSubject,
        snapshot: rec.snapshot,
        isArchivedQuestion: rec.isArchivedQuestion,
      );
      setState(() => _notes = updated);
    }
    try {
      await context.read<AppState>().updateQuestionNoteMeta(qid, stars: next);
    } catch (_) {
      final rollbackIdx = _notes.indexWhere((r) => r.question.id == qid);
      if (rollbackIdx >= 0 && _notes[rollbackIdx].stars == next && mounted) {
        final rolledBack = List<QuestionNoteRecord>.of(_notes);
        rolledBack[rollbackIdx] = QuestionNoteRecord(
          question: rec.question,
          content: rec.content,
          stars: prev,
          updatedAt: rec.updatedAt,
          bankName: rec.bankName,
          bankSubject: rec.bankSubject,
          customSubject: rec.customSubject,
          effectiveSubject: rec.effectiveSubject,
          snapshot: rec.snapshot,
          isArchivedQuestion: rec.isArchivedQuestion,
        );
        setState(() => _notes = rolledBack);
      }
    }
  }

  Future<void> _editNote(QuestionNoteRecord rec) async {
    final qid = rec.question.id;
    if (qid == null) return;
    await showQuestionNoteDrawer(
      context: context,
      question: rec.question,
      initialNote: rec.content,
      initialStars: rec.stars,
      bankName: rec.bankName,
      bankSubject: rec.bankSubject,
      revealAnswerByDefault: true,
      onSave: (content, stars) async {
        await context.read<AppState>().saveQuestionNoteWithMeta(
              qid,
              content,
              stars: stars,
              snapshot: rec.snapshot,
            );
      },
    );
    if (mounted) await _load();
  }

  Future<void> _deleteNote(QuestionNoteRecord rec) async {
    final qid = rec.question.id;
    if (qid == null) return;
    final ac = AppThemeColors.of(context);
    final ok = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这条笔记？'),
        content: const Text('删除后仅移除该题的本地笔记与星级评分，题目与作答记录不受影响。'),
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
    if (ok != true || !mounted) return;
    await context.read<AppState>().deleteQuestionNote(qid);
    if (mounted) await _load();
  }

  Future<void> _practiceOne(QuestionNoteRecord rec) async {
    final appState = context.read<AppState>();
    await appState.startCustomErrorReview(
      questions: [rec.question],
      sessionMode: 'note_review',
      shuffle: false,
      persistSession: false,
    );
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const QuizScreen()),
    );
    if (mounted) await _load();
  }

  Future<void> _showMergeSubjectsDialog() async {
    final subjects = <String>{for (final n in _notes) n.effectiveSubject}.toList()
      ..sort();
    if (subjects.length < 2 && _merges.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('至少需要 2 个学科才能合并')),
      );
      return;
    }
    await showMaoDialog<void>(
      context: context,
      builder: (_) => _MergeSubjectsDialog(
        subjectsProvider: () {
          final list = <String>{for (final n in _notes) n.effectiveSubject}
              .toList()
            ..sort();
          return list;
        },
        mergesProvider: () => _merges,
        onUndoMerge: (source) async {
          await context.read<AppState>().removeNoteSubjectMerge(source);
          await _load();
        },
        onConfirmMerge: (sources, target) async {
          await context.read<AppState>().mergeNoteSubjects(sources, target);
          if (!mounted) return;
          setState(() => _selectedSubject = target);
          await _load();
        },
      ),
    );
  }

  Future<void> _showExportObsidianSheet() async {
    final targetNotes = _filteredNotes();
    if (targetNotes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前没有可导出的笔记')),
      );
      return;
    }
    final ac = AppThemeColors.of(context);
    final action = await MJSheet.show<String>(
      context,
      title: '导出为 Obsidian 仓库',
      maxWidth: kSheetMaxWidth,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '将按「学科 → 题型」生成标准 Obsidian 目录树，含 YAML 属性、原题/折叠答案 Callout、总览索引与 4-5 星重点页（共 ${targetNotes.length} 条）。',
            style: MaoType.captionStyle.copyWith(
              color: ac.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: MaoSpace.md),
          MJButton(
            label: '导出为 ZIP 压缩包（全平台）',
            icon: Icons.folder_zip_outlined,
            expand: true,
            onPressed: () => Navigator.pop(context, 'zip'),
          ),
          if (ExportStorage.canReveal) ...[
            const SizedBox(height: MaoSpace.xs),
            MJButton(
              label: '直接写入本地文件夹（Obsidian 立即可开）',
              kind: MJButtonKind.secondary,
              icon: Icons.drive_file_move_outlined,
              expand: true,
              onPressed: () => Navigator.pop(context, 'dir'),
            ),
          ],
        ],
      ),
    );
    if (action == null || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      if (action == 'zip') {
        final path = await ObsidianExportService.exportAsZip(targetNotes);
        if (!mounted) return;
        try {
          await Share.shareXFiles([XFile(path)], subject: '猫卷 Obsidian 笔记库');
        } catch (_) {}
        messenger.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 7),
            content: Text(
              '已导出 Obsidian ZIP：${ExportStorage.fileNameOf(path)}\n位置：${ExportStorage.folderOf(path)}',
            ),
            action: SnackBarAction(
              label: ExportStorage.canReveal ? '打开目录' : '复制路径',
              onPressed: () async {
                if (ExportStorage.canReveal) {
                  await ExportStorage.revealInFileManager(path);
                } else {
                  await Clipboard.setData(ClipboardData(text: path));
                }
              },
            ),
          ),
        );
      } else if (action == 'dir') {
        final selectedDir = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '选择 Obsidian 笔记库存放目录',
        );
        if (selectedDir == null || !mounted) return;
        final vaultPath = await ObsidianExportService.exportToDirectory(
          targetNotes,
          Directory(selectedDir),
        );
        if (!mounted) return;
        messenger.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 7),
            content: Text('已写入 Obsidian 仓库：$vaultPath'),
            action: SnackBarAction(
              label: '打开目录',
              onPressed: () => ExportStorage.revealInFileManager(vaultPath),
            ),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final wide = isWideLayout(context);

    // 统计各学科与当前学科下的题型计数
    final subjectCounts = <String, int>{};
    for (final n in _notes) {
      subjectCounts[n.effectiveSubject] =
          (subjectCounts[n.effectiveSubject] ?? 0) + 1;
    }
    final subjects = subjectCounts.keys.toList()..sort();

    final subjectScoped = _selectedSubject == 'all'
        ? _notes
        : _notes.where((n) => n.effectiveSubject == _selectedSubject).toList();
    final typeCounts = <String, int>{};
    final typeLabels = <String, String>{};
    for (final n in subjectScoped) {
      final t = n.question.questionType;
      typeCounts[t] = (typeCounts[t] ?? 0) + 1;
      typeLabels[t] = n.typeLabel;
    }
    final orderedTypes = [
      for (final t in _typeOrder)
        if (typeCounts.containsKey(t)) t,
      for (final t in typeCounts.keys)
        if (!_typeOrder.contains(t)) t,
    ];

    final filtered = _filteredNotes();

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            _searchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_searchCtrl.text.isNotEmpty) {
            _searchCtrl.clear();
            setState(() => _searchQuery = '');
          } else {
            Navigator.of(context).maybePop();
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        title: const Text('我的笔记'),
        actions: [
          IconButton(
            tooltip: '合并学科',
            icon: const Icon(Icons.merge_type_rounded),
            onPressed: _notes.isEmpty ? null : _showMergeSubjectsDialog,
          ),
          IconButton(
            tooltip: '导出 Obsidian',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: _notes.isEmpty ? null : _showExportObsidianSheet,
          ),
        ],
      ),
      body: ResponsivePage(
        maxWidth: isWideLayout(context) ? 1120 : 0,
        alignTop: true,
        child: _loading
            ? const Center(child: MJSkeleton(width: 200))
            : _notes.isEmpty
                ? const MJEmptyState(
                    icon: Icons.sticky_note_2_outlined,
                    title: '还没有本地笔记',
                    description: '刷题时点右上角笔记图标（桌面端按 N 键），即可用 Markdown 记录并打星评级。',
                  )
                : CustomScrollView(
                    slivers: [
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          workbenchPageGutter(context),
                          MaoSpace.md,
                          workbenchPageGutter(context),
                          0,
                        ),
                        sliver: SliverToBoxAdapter(
                          child: MJSurface(
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                TextField(
                                  controller: _searchCtrl,
                                  focusNode: _searchFocus,
                                  decoration: InputDecoration(
                                    hintText: '搜索题干、笔记内容、学科或知识点…',
                                    isDense: true,
                                    prefixIcon:
                                        const Icon(Icons.search, size: 18),
                                    suffixIcon: _searchQuery.isEmpty
                                        ? null
                                        : IconButton(
                                            icon: const Icon(Icons.close,
                                                size: 16),
                                            onPressed: () {
                                              _searchCtrl.clear();
                                              setState(() => _searchQuery = '');
                                            },
                                          ),
                                  ),
                                  onChanged: (v) =>
                                      setState(() => _searchQuery = v),
                                ),
                                const SizedBox(height: MaoSpace.sm),
                                // 排序 + 星级过滤
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    MJChip(
                                      dense: true,
                                      label: '重要度优先',
                                      selected: _sort == _NoteSort.stars,
                                      onTap: () => setState(
                                          () => _sort = _NoteSort.stars),
                                    ),
                                    MJChip(
                                      dense: true,
                                      label: '最近更新',
                                      selected: _sort == _NoteSort.recent,
                                      onTap: () => setState(
                                          () => _sort = _NoteSort.recent),
                                    ),
                                    const SizedBox(width: 4),
                                    for (final (minS, lbl) in const [
                                      (0, '全部星级'),
                                      (4, '★4+ 重点'),
                                      (5, '★5 核心'),
                                    ])
                                      MJChip(
                                        dense: true,
                                        label: lbl,
                                        selected: _minStars == minS,
                                        onTap: () =>
                                            setState(() => _minStars = minS),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: MaoSpace.xs + 2),
                                // 第一层：学科
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    MJChip(
                                      dense: true,
                                      label: '全部学科 (${_notes.length})',
                                      selected: _selectedSubject == 'all',
                                      onTap: () => setState(() {
                                        _selectedSubject = 'all';
                                        _selectedType = 'all';
                                      }),
                                    ),
                                    for (final s in subjects)
                                      MJChip(
                                        dense: true,
                                        label: '$s (${subjectCounts[s]})',
                                        selected: _selectedSubject == s,
                                        onTap: () => setState(() {
                                          _selectedSubject = s;
                                          _selectedType = 'all';
                                        }),
                                      ),
                                  ],
                                ),
                                // 第二层：题型
                                if (orderedTypes.length > 1) ...[
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      MJChip(
                                        dense: true,
                                        label: '全部题型',
                                        selected: _selectedType == 'all',
                                        onTap: () => setState(
                                            () => _selectedType = 'all'),
                                      ),
                                      for (final t in orderedTypes)
                                        MJChip(
                                          dense: true,
                                          label:
                                              '${typeLabels[t]} (${typeCounts[t]})',
                                          selected: _selectedType == t,
                                          onTap: () => setState(
                                              () => _selectedType = t),
                                        ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (filtered.isEmpty)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: MJEmptyState(
                            icon: Icons.filter_list_off,
                            title: '当前筛选没有匹配的笔记',
                            description: '放宽星级、题型或清空搜索词试试',
                          ),
                        )
                      else
                        SliverPadding(
                          padding: EdgeInsets.all(workbenchPageGutter(context)),
                          sliver: SliverList(
                            delegate: SliverChildBuilderDelegate(
                              (ctx, i) {
                                final rec = filtered[i];
                                final qid = rec.question.id ?? -i;
                                return Padding(
                                  padding: const EdgeInsets.only(
                                      bottom: MaoSpace.sm),
                                  child: _NoteCard(
                                    record: rec,
                                    wide: wide,
                                    expanded:
                                        _expandedQuestionIds.contains(qid),
                                    onToggleExpand: () => setState(() {
                                      if (!_expandedQuestionIds.remove(qid)) {
                                        _expandedQuestionIds.add(qid);
                                      }
                                    }),
                                    onRate: (s) => _setStars(rec, s),
                                    onEdit: () => _editNote(rec),
                                    onPractice: () => _practiceOne(rec),
                                    onDelete: () => _deleteNote(rec),
                                  ),
                                );
                              },
                              childCount: filtered.length,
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

class _NoteCard extends StatelessWidget {
  const _NoteCard({
    required this.record,
    required this.wide,
    required this.expanded,
    required this.onToggleExpand,
    required this.onRate,
    required this.onEdit,
    required this.onPractice,
    required this.onDelete,
  });

  final QuestionNoteRecord record;
  final bool wide;
  final bool expanded;
  final VoidCallback onToggleExpand;
  final ValueChanged<int> onRate;
  final VoidCallback onEdit;
  final VoidCallback onPractice;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final q = record.question;
    final cleanStem = ClozeParser.stripSyntax(stripImageTokens(q.title));

    final questionPane = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            MJTag(record.effectiveSubject, tone: MJTagTone.neutral),
            MJTag(record.typeLabel, filled: false),
            if (record.isArchivedQuestion)
              const MJTag('原题已归档', tone: MJTagTone.warning, filled: false),
            if (record.bankName != record.effectiveSubject)
              Text(
                record.bankName,
                style: MaoType.microStyle.copyWith(color: ac.textTertiary),
              ),
            if ((q.chapter ?? '').trim().isNotEmpty)
              MJTag(q.chapter!.trim(), filled: false),
            if ((q.knowledgePoint ?? '').trim().isNotEmpty)
              MJTag(q.knowledgePoint!.trim(), filled: false),
            if (record.imageCount > 0)
              Text(
                '含 ${record.imageCount} 图',
                style: MaoType.microStyle.copyWith(color: ac.textTertiary),
              ),
          ],
        ),
        const SizedBox(height: 6),
        InkWell(
          onTap: onToggleExpand,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: MathTextRenderer.buildText(
                  cleanStem,
                  maxLines: expanded ? null : 3,
                  overflow:
                      expanded ? TextOverflow.visible : TextOverflow.ellipsis,
                  style: MaoType.bodyStyle.copyWith(
                    color: ac.textPrimary,
                    fontWeight: FontWeight.w500,
                    height: 1.5,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                expanded ? Icons.expand_less : Icons.expand_more,
                size: 18,
                color: ac.textTertiary,
              ),
            ],
          ),
        ),
        MJCollapse(
          expanded: expanded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (q.hasMaterial) ...[
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(MaoSpace.xs),
                  decoration: BoxDecoration(
                    color: ac.surfaceAlt,
                    borderRadius: BorderRadius.circular(MaoRadius.small),
                    border: Border.all(color: ac.border, width: MaoLine.width),
                  ),
                  child: MathTextRenderer.buildText(
                    '材料：${stripImageTokens(q.material!).trim()}',
                    style: MaoType.captionStyle.copyWith(
                      color: ac.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 6),
              if (q.options.isNotEmpty)
                for (var i = 0; i < q.options.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: MathTextRenderer.buildText(
                      '${String.fromCharCode(65 + i)}. ${stripImageTokens(q.options[i])}',
                      style: MaoType.captionStyle.copyWith(
                        color: q.correctAnswer
                                .toUpperCase()
                                .contains(String.fromCharCode(65 + i))
                            ? ac.success
                            : ac.textSecondary,
                      ),
                    ),
                  ),
              const SizedBox(height: 4),
              Text.rich(
                TextSpan(
                  style: MaoType.captionStyle.copyWith(
                    color: ac.success,
                    fontWeight: FontWeight.w600,
                  ),
                  children: [
                    const TextSpan(text: '答案：'),
                    if (q.correctAnswer.trim().isEmpty)
                      const TextSpan(text: '（未填写）')
                    else if (q.isCalc &&
                        !MathTextRenderer.containsMath(q.correctAnswer))
                      ...MathTextRenderer.buildFormulaSpans(
                        q.correctAnswer,
                        MaoType.captionStyle.copyWith(
                          color: ac.success,
                          fontWeight: FontWeight.w600,
                        ),
                      )
                    else
                      ...MathTextRenderer.buildInlineSpans(
                        q.correctAnswer.trim(),
                        MaoType.captionStyle.copyWith(
                          color: ac.success,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
              ),
              if ((q.analysis ?? '').trim().isNotEmpty) ...[
                const SizedBox(height: 4),
                MathTextRenderer.buildText(
                  '解析：${stripImageTokens(q.analysis!.trim())}',
                  style: MaoType.captionStyle.copyWith(
                    color: ac.textSecondary,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    final notePane = Container(
      padding: const EdgeInsets.all(MaoSpace.sm),
      decoration: BoxDecoration(
        color: ac.surfaceAlt.withOpacity(0.55),
        borderRadius: BorderRadius.circular(MaoRadius.small),
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      child: MarkdownNoteView(
        text: record.content,
        fontSize: MaoType.body,
        selectable: false,
      ),
    );

    return GestureDetector(
      onSecondaryTapUp: isDesktopPlatform(context)
          ? (d) async {
              final act = await showMaoContextMenu<String>(
                context: context,
                globalPosition: d.globalPosition,
                items: const [
                  MaoMenuItem(
                    value: 'edit',
                    label: '编辑笔记',
                    icon: Icons.edit_outlined,
                  ),
                  MaoMenuItem(
                    value: 'practice',
                    label: '去练习此题',
                    icon: Icons.play_arrow_outlined,
                  ),
                  MaoMenuItem(
                    value: 'copy',
                    label: '复制笔记 Markdown',
                    icon: Icons.copy_outlined,
                  ),
                  MaoMenuItem(
                    value: 'delete',
                    label: '删除笔记',
                    icon: Icons.delete_outline,
                    danger: true,
                  ),
                ],
              );
              if (!context.mounted) return;
              if (act == 'edit') {
                onEdit();
              } else if (act == 'practice') {
                onPractice();
              } else if (act == 'copy') {
                await Clipboard.setData(ClipboardData(text: record.content));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制笔记内容')),
                  );
                }
              } else if (act == 'delete') {
                onDelete();
              }
            }
          : null,
      child: MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wide)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 5, child: questionPane),
                const SizedBox(width: MaoSpace.md),
                Expanded(flex: 6, child: notePane),
              ],
            )
          else ...[
            questionPane,
            const SizedBox(height: MaoSpace.sm),
            notePane,
          ],
          const SizedBox(height: MaoSpace.sm),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var s = 1; s <= 5; s++)
                    InkWell(
                      onTap: () => onRate(s),
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          s <= record.stars
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          size: 18,
                          color: s <= record.stars
                              ? const Color(0xFFF59E0B)
                              : ac.textTertiary,
                        ),
                      ),
                    ),
                  if (record.updatedAt != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      '${record.updatedAt!.month}/${record.updatedAt!.day}',
                      style: MaoType.microStyle.copyWith(
                        color: ac.textTertiary,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!record.isArchivedQuestion)
                    MJButton(
                      dense: true,
                      expand: false,
                      kind: MJButtonKind.ghost,
                      label: '重做',
                      icon: Icons.play_arrow_rounded,
                      onPressed: onPractice,
                    ),
                  MJButton(
                    dense: true,
                    expand: false,
                    kind: MJButtonKind.secondary,
                    label: '编辑',
                    icon: Icons.edit_outlined,
                    onPressed: onEdit,
                  ),
                  IconButton(
                    icon: Icon(Icons.delete_outline,
                        size: 18, color: ac.textTertiary),
                    tooltip: '删除笔记',
                    visualDensity: VisualDensity.compact,
                    onPressed: onDelete,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// 合并相近学科对话框：由 State 自身持有并及时释放 [TextEditingController]，避免延时 dispose。
class _MergeSubjectsDialog extends StatefulWidget {
  const _MergeSubjectsDialog({
    required this.subjectsProvider,
    required this.mergesProvider,
    required this.onUndoMerge,
    required this.onConfirmMerge,
  });

  final List<String> Function() subjectsProvider;
  final Map<String, String> Function() mergesProvider;
  final Future<void> Function(String source) onUndoMerge;
  final Future<void> Function(List<String> sources, String target) onConfirmMerge;

  @override
  State<_MergeSubjectsDialog> createState() => _MergeSubjectsDialogState();
}

class _MergeSubjectsDialogState extends State<_MergeSubjectsDialog> {
  final Set<String> _picked = {};
  final TextEditingController _targetCtrl = TextEditingController();

  @override
  void dispose() {
    _targetCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final liveSubjects = widget.subjectsProvider();
    final merges = widget.mergesProvider();
    _picked.retainAll(liveSubjects);

    return AlertDialog(
      title: const Text('合并相近学科'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (liveSubjects.length >= 2) ...[
                Text(
                  '勾选要合并到一起的学科（至少选 2 个）：',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                ),
                const SizedBox(height: MaoSpace.xs),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final s in liveSubjects)
                      FilterChip(
                        label: Text(s),
                        selected: _picked.contains(s),
                        onSelected: (v) => setState(() {
                          if (v) {
                            _picked.add(s);
                            if (_targetCtrl.text.trim().isEmpty) {
                              _targetCtrl.text = s;
                            }
                          } else {
                            _picked.remove(s);
                          }
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: MaoSpace.sm),
                TextField(
                  controller: _targetCtrl,
                  decoration: const InputDecoration(
                    labelText: '合并后的目标学科名',
                    hintText: '例如：内科学',
                  ),
                ),
              ],
              if (merges.isNotEmpty) ...[
                const SizedBox(height: MaoSpace.md),
                Text(
                  '已生效的合并规则（点 × 撤销）：',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                ),
                const SizedBox(height: MaoSpace.xs),
                for (final entry in merges.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${entry.key}  →  ${entry.value}',
                            style: MaoType.captionStyle
                                .copyWith(color: ac.textPrimary),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 16),
                          visualDensity: VisualDensity.compact,
                          tooltip: '撤销合并',
                          onPressed: () async {
                            await widget.onUndoMerge(entry.key);
                            if (mounted) setState(() {});
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (liveSubjects.length >= 2)
          FilledButton(
            onPressed: _picked.length < 2
                ? null
                : () async {
                    final target = _targetCtrl.text.trim();
                    if (target.isEmpty) return;
                    final sources = _picked.toList();
                    Navigator.pop(context);
                    await widget.onConfirmMerge(sources, target);
                  },
            child: const Text('确认合并'),
          ),
      ],
    );
  }
}
