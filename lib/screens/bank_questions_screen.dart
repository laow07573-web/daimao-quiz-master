import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/question.dart';
import '../models/question_bank.dart';
import '../services/app_state.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/math_text_renderer.dart';
import '../utils/question_image_tokens.dart';
import '../utils/responsive.dart';
import '../utils/text_direction_helper.dart';
import '../widgets/ai_response_widget.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/question_edit_dialog.dart';

/// 题库内容预览 + 逐题编辑（v1.30 第 4 项）。
///
/// 从题库页长按菜单进来：这里既能通读整库题目（题干/选项/答案/解析/配图），
/// 也能就地改题——改的是数据库里的题，不是副本。
class BankQuestionsScreen extends StatefulWidget {
  final QuestionBank bank;

  const BankQuestionsScreen({super.key, required this.bank});

  @override
  State<BankQuestionsScreen> createState() => _BankQuestionsScreenState();
}

class _BankQuestionsScreenState extends State<BankQuestionsScreen> {
  List<Question>? _questions;
  List<String> _chapters = [];
  String? _chapterFilter; // null = 全部
  String? _loadError;
  String _keyword = '';
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final Set<int> _expanded = {};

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
    if (mounted && _loadError != null) {
      setState(() => _loadError = null);
    }
    try {
      final appState = context.read<AppState>();
      final list = await appState.getBankQuestions(widget.bank.id!);
      var chapters = const <String>[];
      try {
        chapters = await appState.getBankChapters(widget.bank.id!);
      } catch (_) {
        // 章节筛选查询失败不阻塞题目正文显示
        chapters = const <String>[];
      }
      if (!mounted) return;
      setState(() {
        _questions = list;
        _chapters = chapters;
        _loadError = null;
        // 重置章节筛选，防止旧选项悬空
        if (_chapterFilter != null && !chapters.contains(_chapterFilter)) {
          _chapterFilter = null;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = '加载题目失败：$e');
    }
  }

  List<Question> get _filtered {
    final all = _questions ?? const <Question>[];
    var result = all;
    // 章节筛选
    if (_chapterFilter != null) {
      result = result.where((q) => q.chapter == _chapterFilter).toList();
    }
    final kw = _keyword.trim();
    if (kw.isEmpty) return result;
    final lower = kw.toLowerCase();
    return result.where((q) {
      return q.title.toLowerCase().contains(lower) ||
          q.correctAnswer.toLowerCase().contains(lower) ||
          (q.analysis ?? '').toLowerCase().contains(lower);
    }).toList();
  }

  Future<void> _edit(Question q) async {
    final appState = context.read<AppState>();
    await showMaoDialog<void>(
      context: context,
      builder: (ctx) => QuestionEditDialog(
        question: q,
        onDelete: () => _delete(q),
        onSave: (r) async {
          await appState.saveQuestionEdits(
            q,
            title: r.title,
            answer: r.answer,
            type: r.type,
            analysis: r.analysis,
            images: r.images,
            resetRecords: r.resetRecords,
          );
          await _load();
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已保存'), duration: Duration(seconds: 1)),
          );
        },
      ),
    );
  }

  Future<void> _delete(Question q) async {
    final appState = context.read<AppState>();
    final ok = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这道题？'),
        content: Text(
          '题目将从「${widget.bank.name}」中永久删除，'
          '连同它的作答记录与复习计划。此操作不可恢复。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
                foregroundColor: AppThemeColors.of(context).danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await appState.deleteQuestionById(q.id!);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final maxW = isWideLayout(context)
        ? 1040.0
        : (isTablet(context) ? 720.0 : kContentMaxWidth);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            _searchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_searchCtrl.text.isNotEmpty) {
            _searchCtrl.clear();
            setState(() => _keyword = '');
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
        title: Text(widget.bank.name, overflow: TextOverflow.ellipsis),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: TextField(
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  onChanged: (v) => setState(() => _keyword = v),
                  style: TextStyle(fontSize: MaoType.body, color: ac.textPrimary),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜题干 / 答案 / 解析',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: _keyword.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _keyword = '');
                            },
                          ),
                    filled: true,
                    fillColor: ac.surfaceAlt,
                    border: const OutlineInputBorder(
                      borderRadius: MaoRadius.smallBorder,
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      body: ResponsivePage(
        maxWidth: maxW,
        child: _loadError != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(MaoSpace.lg),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_loadError!,
                          textAlign: TextAlign.center,
                          style: MaoType.bodyStyle
                              .copyWith(color: ac.textSecondary)),
                      const SizedBox(height: MaoSpace.md),
                      MJButton(label: '重试', onPressed: _load),
                    ],
                  ),
                ),
              )
            : _questions == null
                ? const Center(
                    child: MaoLinearIndeterminate(width: 96, height: 2),
                  )
                : Column(
                children: [
                  // F5 章节筛选 chip 行（无章节时不占空间）
                  if (_chapters.isNotEmpty)
                    SizedBox(
                      height: 46,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 6),
                        children: [
                          MJChip(
                            dense: true,
                            label: '全部',
                            selected: _chapterFilter == null,
                            onTap: () =>
                                setState(() => _chapterFilter = null),
                          ),
                          for (final ch in _chapters)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: MJChip(
                                dense: true,
                                label: ch,
                                selected: _chapterFilter == ch,
                                onTap: () => setState(
                                    () => _chapterFilter = ch),
                              ),
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: Builder(builder: (context) {
                      final filtered = _filtered;
                      if (filtered.isEmpty) {
                        return Center(
                          child: Text(
                            _keyword.isEmpty && _chapterFilter == null
                                ? '这个题库还没有题目'
                                : '没有匹配的题目',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                color: ac.textSecondary),
                          ),
                        );
                      }
                      return ListView.builder(
                        padding: const EdgeInsets.all(16),
                        itemCount: filtered.length,
                        itemBuilder: (context, i) {
                          final q = filtered[i];
                          final expanded = _expanded.contains(q.id);
                          return _QuestionCard(
                            index: i + 1,
                            question: q,
                            expanded: expanded,
                            onToggle: () => setState(() {
                              if (expanded) {
                                _expanded.remove(q.id);
                              } else {
                                _expanded.add(q.id!);
                              }
                            }),
                            onEdit: () => _edit(q),
                            onDelete: () => _delete(q),
                          );
                        },
                      );
                    }),
                  ),
                ],
              ),
      ),
        ),
      ),
    );
  }
}

class _QuestionCard extends StatelessWidget {
  final int index;
  final Question question;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _QuestionCard({
    required this.index,
    required this.question,
    required this.expanded,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final analysis = question.analysis?.trim() ?? '';
    return GestureDetector(
      onSecondaryTapUp: isDesktopPlatform(context)
          ? (d) async {
              final act = await showMaoContextMenu<String>(
                context: context,
                globalPosition: d.globalPosition,
                items: const [
                  MaoMenuItem(
                    value: 'edit',
                    label: '编辑题目',
                    icon: Icons.edit_outlined,
                  ),
                  MaoMenuItem(
                    value: 'copy',
                    label: '复制题干',
                    icon: Icons.copy_outlined,
                  ),
                  MaoMenuItem(
                    value: 'delete',
                    label: '删除题目',
                    icon: Icons.delete_outline,
                    danger: true,
                  ),
                ],
              );
              if (!context.mounted) return;
              if (act == 'edit') {
                onEdit();
              } else if (act == 'copy') {
                await Clipboard.setData(ClipboardData(text: question.title));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制题干')),
                  );
                }
              } else if (act == 'delete') {
                onDelete();
              }
            }
          : null,
      child: Container(
      margin: const EdgeInsets.only(bottom: MaoSpace.sm),
      decoration: BoxDecoration(
        color: ac.surface,
        borderRadius: MaoRadius.cardBorder,
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: ac.accent.withOpacity(0.12),
                  borderRadius: MaoRadius.chipBorder,
                ),
                child: Text(
                  question.typeLabel,
                  style: TextStyle(
                      fontSize: MaoType.caption,
                      color: ac.accent,
                      fontWeight: FontWeight.w500),
                ),
              ),
              const SizedBox(width: 6),
              Text('第 $index 题',
                  style: TextStyle(
                      fontSize: MaoType.caption, color: ac.textSecondary)),
              const Spacer(),
              // 引导锚点只挂第一张：卡片是列表项，每张都挂会撞同一个 id
              if (index == 1)
                GuideAnchor(
                  id: GuideAnchorIds.banksQuestionEdit,
                  child: TextButton.icon(
                    onPressed: onEdit,
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('编辑'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      foregroundColor: ac.accent,
                    ),
                  ),
                )
              else
                TextButton.icon(
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: ac.accent,
                  ),
                ),
            ],
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: onToggle,
              behavior: HitTestBehavior.opaque,
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 4),
                MathTextRenderer.buildText(
                  stripImageTokens(question.title),
                  textDirection: detectTextDirection(question.title),
                  maxLines: expanded ? null : 3,
                  overflow:
                      expanded ? TextOverflow.clip : TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: MaoType.body,
                      height: 1.45,
                      color: ac.textPrimary),
                ),
                if (question.images.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 64,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: question.images.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 6),
                      itemBuilder: (_, i) => ClipRRect(
                        borderRadius: MaoRadius.smallBorder,
                        child: Image.memory(
                          question.images[i].content,
                          width: 64,
                          height: 64,
                          cacheWidth: 128,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                  ),
                ],
                MJCollapse(
                  expanded: expanded,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (question.options.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        for (final opt in question.options)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: MathTextRenderer.buildText(
                              stripImageTokens(opt),
                              textDirection: detectTextDirection(opt),
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary),
                            ),
                          ),
                      ],
                      const SizedBox(height: 6),
                      MathTextRenderer.buildText(
                        '答案：${question.correctAnswer}',
                        textDirection:
                            detectTextDirection(question.correctAnswer),
                        style: TextStyle(
                            fontSize: MaoType.body,
                            fontWeight: FontWeight.w600,
                            color: ac.textPrimary),
                      ),
                      if (analysis.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Builder(builder: (_) {
                          final cleaned = stripImageTokens(analysis).trimLeft();
                          final startsBlock = cleaned.startsWith('#') ||
                              cleaned.startsWith('```') ||
                              cleaned.startsWith('|') ||
                              cleaned.startsWith(r'\[') ||
                              cleaned.startsWith(r'$$') ||
                              cleaned.startsWith(r'\begin{');
                          return AiResponseWidget(
                            text: startsBlock
                                ? '**解析：**\n$cleaned'
                                : '**解析：**$cleaned',
                            fontSize: MaoType.body,
                            color: ac.textSecondary,
                          );
                        }),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      expanded ? '收起' : '展开详情',
                      style: TextStyle(
                          fontSize: MaoType.caption, color: ac.accent),
                    ),
                    const SizedBox(width: 2),
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0.0,
                      duration: MaoMotion.effective(context, MaoMotion.tap),
                      curve: MaoMotion.standard,
                      child: Icon(Icons.keyboard_arrow_down_rounded,
                          size: 16, color: ac.accent),
                    ),
                  ],
                ),
              ],
            ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
