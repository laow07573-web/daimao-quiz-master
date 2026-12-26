import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/question.dart';
import '../../models/question_note.dart';
import '../../services/theme_service.dart';
import '../../utils/cloze_parser.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../../utils/question_image_tokens.dart';
import '../../utils/responsive.dart';
import '../kit/mj_kit.dart';
import '../markdown_note_view.dart';

/// 侧滑笔记本保存结果：Markdown 正文 + 重要度星级（0~5）。
class QuestionNoteResult {
  const QuestionNoteResult({required this.content, required this.stars});

  final String content;
  final int stars;
}

/// 答题页 / 我的笔记共用的右侧滑入「Markdown 题目笔记本」抽屉：
/// - 完整原题信息卡（题型 / 题库 / 章节 / 知识点 / 材料 / 完整题干 / 全部选项 / 参考答案与解析）；
/// - 作答前打开时答案默认折叠防剧透，点击可随时展开；
/// - 支持一键「插入原题」将完整原题 Markdown 块插入笔记正文，方便直接在题干/选项上划重点；
/// - 支持编辑 / 预览双模式切换（加粗、斜体、高亮、5 色文字、标题、列表、引用、行内代码、行内公式）；
/// - 内置 1~5 星重要度评分条（再次点击当前星级可归零）；
/// - 按题持久化落库（并自动保存完整原题快照），收起或点击保存时自动写入。
Future<QuestionNoteResult?> showQuestionNoteDrawer({
  required BuildContext context,
  required Question question,
  required String initialNote,
  int initialStars = 0,
  String? bankName,
  String? bankSubject,
  bool revealAnswerByDefault = true,
  String? defaultAnswerImagePath,
  String? defaultUserAnswer,
  String? defaultGradeSummary,
  bool? defaultIsCorrect,
  required Future<void> Function(String note, int stars) onSave,
}) {
  return showGeneralDialog<QuestionNoteResult>(
    context: context,
    barrierDismissible: false,
    barrierLabel: '关闭题目笔记',
    barrierColor: MaoScrim.modal,
    transitionDuration: MaoMotion.effective(context, MaoMotion.sheetEnter),
    pageBuilder: (dialogCtx, _, __) {
      return _QuestionNoteSlidePanel(
        question: question,
        initialNote: initialNote,
        initialStars: initialStars.clamp(0, 5),
        bankName: bankName,
        bankSubject: bankSubject,
        revealAnswerByDefault: revealAnswerByDefault,
        defaultAnswerImagePath: defaultAnswerImagePath,
        defaultUserAnswer: defaultUserAnswer,
        defaultGradeSummary: defaultGradeSummary,
        defaultIsCorrect: defaultIsCorrect,
        onSave: onSave,
      );
    },
    transitionBuilder: (ctx, animation, __, child) {
      final window = MaoMotion.effective(ctx, MaoMotion.sheetEnter);
      if (window == Duration.zero) return child;
      final exit = MaoMotion.effective(ctx, MaoMotion.sheetExit);
      return _NoteDrawerSlideTransition(
        animation: animation,
        window: window,
        exit: exit,
        child: child,
      );
    },
  );
}

class _NoteDrawerSlideTransition extends StatefulWidget {
  const _NoteDrawerSlideTransition({
    required this.animation,
    required this.window,
    required this.exit,
    required this.child,
  });

  final Animation<double> animation;
  final Duration window;
  final Duration exit;
  final Widget child;

  @override
  State<_NoteDrawerSlideTransition> createState() =>
      _NoteDrawerSlideTransitionState();
}

class _NoteDrawerSlideTransitionState
    extends State<_NoteDrawerSlideTransition> {
  static final CurveTween _enterCurveTween =
      CurveTween(curve: MaoMotion.fluidOut);

  late bool _isReverse;
  late Animation<Offset> _pos;

  @override
  void initState() {
    super.initState();
    _isReverse = widget.animation.status == AnimationStatus.reverse;
    widget.animation.addStatusListener(_onStatus);
    _rebuildAnim();
  }

  void _onStatus(AnimationStatus status) {
    final next = status == AnimationStatus.reverse;
    if (next == _isReverse || !mounted) return;
    setState(() {
      _isReverse = next;
      _rebuildAnim();
    });
  }

  void _rebuildAnim() {
    final curveTween = _isReverse
        ? CurveTween(
            curve: MaoExitCurve(
              window: widget.window,
              motion: widget.exit,
              curve: MaoMotion.exitCurve,
            ),
          )
        : _enterCurveTween;
    _pos = widget.animation.drive(
      Tween<Offset>(begin: const Offset(1.0, 0.0), end: Offset.zero)
          .chain(curveTween),
    );
  }

  @override
  void didUpdateWidget(covariant _NoteDrawerSlideTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    final animChanged = oldWidget.animation != widget.animation;
    if (animChanged) {
      oldWidget.animation.removeStatusListener(_onStatus);
      widget.animation.addStatusListener(_onStatus);
      _isReverse = widget.animation.status == AnimationStatus.reverse;
    }
    if (animChanged ||
        oldWidget.window != widget.window ||
        oldWidget.exit != widget.exit) {
      _rebuildAnim();
    }
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_onStatus);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SlideTransition(
      position: _pos,
      child: RepaintBoundary(child: widget.child),
    );
  }
}

class _QuestionNoteSlidePanel extends StatefulWidget {
  const _QuestionNoteSlidePanel({
    required this.question,
    required this.initialNote,
    required this.initialStars,
    this.bankName,
    this.bankSubject,
    required this.revealAnswerByDefault,
    this.defaultAnswerImagePath,
    this.defaultUserAnswer,
    this.defaultGradeSummary,
    this.defaultIsCorrect,
    required this.onSave,
  });

  final Question question;
  final String initialNote;
  final int initialStars;
  final String? bankName;
  final String? bankSubject;
  final bool revealAnswerByDefault;
  final String? defaultAnswerImagePath;
  final String? defaultUserAnswer;
  final String? defaultGradeSummary;
  final bool? defaultIsCorrect;
  final Future<void> Function(String note, int stars) onSave;

  @override
  State<_QuestionNoteSlidePanel> createState() =>
      _QuestionNoteSlidePanelState();
}

enum _NoteMode { edit, preview }

class _QuestionNoteSlidePanelState extends State<_QuestionNoteSlidePanel> {
  static const List<(String label, String hex, Color color)> _palette = [
    ('红', '#E53935', Color(0xFFE53935)),
    ('蓝', '#1E88E5', Color(0xFF1E88E5)),
    ('绿', '#2E7D32', Color(0xFF2E7D32)),
    ('橙', '#EF6C00', Color(0xFFEF6C00)),
    ('紫', '#8E24AA', Color(0xFF8E24AA)),
  ];

  late final TextEditingController _controller;
  late final String _seedText;
  final FocusNode _focusNode = FocusNode();
  late int _stars = widget.initialStars.clamp(0, 5);
  _NoteMode _mode = _NoteMode.edit;
  bool _saving = false;
  bool _saved = false;
  bool _questionExpanded = false;
  late bool _showAnswerInCard = widget.revealAnswerByDefault;

  bool get _hasDefaultAnswerAttachment =>
      (widget.defaultAnswerImagePath?.trim().isNotEmpty ?? false) ||
      (widget.defaultUserAnswer?.trim().isNotEmpty ?? false);

  String _buildDefaultAnswerMarkdownBlock() {
    final buf = StringBuffer();
    final statusTag = widget.defaultIsCorrect == null
        ? ''
        : (widget.defaultIsCorrect! ? '（正确）' : '（待巩固）');
    buf.writeln('### 我的作答$statusTag');
    final imgPath = widget.defaultAnswerImagePath?.trim();
    if (imgPath != null && imgPath.isNotEmpty) {
      buf.writeln();
      buf.writeln('![作答草稿]($imgPath)');
    }
    final ans = widget.defaultUserAnswer?.trim();
    if (ans != null && ans.isNotEmpty && ans != '[口述自评]') {
      buf.writeln();
      buf.writeln('**作答内容：** $ans');
    }
    final grade = widget.defaultGradeSummary?.trim();
    if (grade != null && grade.isNotEmpty) {
      buf.writeln();
      for (final line in grade.split('\n')) {
        buf.writeln('> $line');
      }
    }
    return buf.toString().trimRight();
  }

  @override
  void initState() {
    super.initState();
    var seed = widget.initialNote;
    final imgPath = widget.defaultAnswerImagePath?.trim();
    final hasImgAlready =
        imgPath != null && imgPath.isNotEmpty && seed.contains(imgPath);
    if (_hasDefaultAnswerAttachment && !hasImgAlready) {
      if (seed.trim().isEmpty) {
        seed = '${_buildDefaultAnswerMarkdownBlock()}\n\n';
      } else if (imgPath != null && imgPath.isNotEmpty) {
        seed = '${seed.trimRight()}\n\n${_buildDefaultAnswerMarkdownBlock()}\n\n';
      }
    }
    _seedText = seed.trim();
    _controller = TextEditingController(text: seed);
  }

  void _insertDefaultAnswerBlock() {
    if (!_hasDefaultAnswerAttachment) return;
    if (_mode != _NoteMode.edit) {
      setState(() => _mode = _NoteMode.edit);
    }
    final block = _buildDefaultAnswerMarkdownBlock();
    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final prefix = start > 0 && !text.substring(0, start).endsWith('\n\n')
        ? (text.substring(0, start).endsWith('\n') ? '\n' : '\n\n')
        : '';
    final insertion = '$prefix$block\n\n';
    _controller.value = TextEditingValue(
      text: text.replaceRange(start, end, insertion),
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    _focusNode.requestFocus();
    setState(() {});
  }

  Animation<double>? _routeAnim;
  bool _focusScheduled = false;

  void _onRouteAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        mounted &&
        _mode == _NoteMode.edit &&
        !_closing) {
      _focusNode.requestFocus();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_focusScheduled) return;
    _focusScheduled = true;
    final anim = ModalRoute.of(context)?.animation;
    if (anim != null && !anim.isCompleted) {
      _routeAnim = anim;
      anim.addStatusListener(_onRouteAnimStatus);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _mode == _NoteMode.edit && !_closing) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _routeAnim?.removeStatusListener(_onRouteAnimStatus);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _saveAndClose() async {
    if (_saving || _closing) return;
    _closing = true;
    final text = _controller.text.trim();
    final stars = text.isEmpty ? 0 : _stars;
    setState(() => _saving = true);
    try {
      await widget.onSave(text, stars);
      _saved = true;
      if (mounted) {
        Navigator.of(context).pop(
          QuestionNoteResult(content: text, stars: stars),
        );
      }
    } catch (e) {
      _closing = false;
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存笔记失败：$e')),
      );
    }
  }

  bool _closing = false;

  Future<void> _autoSaveIfDirty() async {
    if (_saved || _saving) return;
    final text = _controller.text.trim();
    final stars = text.isEmpty ? 0 : _stars;
    if (text == _seedText && stars == widget.initialStars) {
      return;
    }
    _saved = true;
    await widget.onSave(text, stars);
  }

  Future<void> _closeWithAutoSave() async {
    if (_closing || _saving) return;
    _closing = true;
    final wasSavedBefore = _saved;
    try {
      await _autoSaveIfDirty();
    } catch (e) {
      _saved = false;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('自动保存笔记失败：$e')),
        );
      }
      _closing = false;
      return;
    }
    if (!mounted) return;
    final text = _controller.text.trim();
    final stars = text.isEmpty ? 0 : _stars;
    if (!wasSavedBefore && _saved) {
      Navigator.of(context).pop(
        QuestionNoteResult(content: text, stars: stars),
      );
    } else {
      Navigator.of(context).pop();
    }
  }

  /// 将完整原题 Markdown 块一键插入光标处，便于划重点批注。
  void _insertFullQuestion() {
    if (_mode != _NoteMode.edit) {
      setState(() => _mode = _NoteMode.edit);
    }
    final snap = QuestionNoteSnapshot.fromQuestion(
      widget.question,
      bankName: (widget.bankName != null && widget.bankName!.trim().isNotEmpty)
          ? widget.bankName!.trim()
          : '题库 #${widget.question.bankId}',
      bankSubject: widget.bankSubject,
    );
    final block = snap.toMarkdownBlock(
      includeAnswer: _showAnswerInCard || widget.revealAnswerByDefault,
    );
    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final prefix = start > 0 && !text.substring(0, start).endsWith('\n\n')
        ? (text.substring(0, start).endsWith('\n') ? '\n' : '\n\n')
        : '';
    final suffix = end < text.length && !text.substring(end).startsWith('\n')
        ? '\n\n'
        : '\n\n';
    final insertion = '$prefix$block$suffix';
    final nextText = text.replaceRange(start, end, insertion);
    final nextOffset = start + insertion.length;
    _controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextOffset),
    );
    _focusNode.requestFocus();
    setState(() {});
  }

  /// 将选中文本用前后缀包裹；无选中时插入占位文本并自动选中它，方便直接覆盖输入。
  void _wrapSelection(String prefix, String suffix, String placeholder) {
    if (_mode != _NoteMode.edit) {
      setState(() => _mode = _NoteMode.edit);
    }
    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final selected = start < end ? text.substring(start, end) : '';
    final inner = selected.isEmpty ? placeholder : selected;
    final insertion = '$prefix$inner$suffix';
    final nextText = text.replaceRange(start, end, insertion);
    final selStart = start + prefix.length;
    final selEnd = selStart + inner.length;
    _controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection(baseOffset: selStart, extentOffset: selEnd),
    );
    _focusNode.requestFocus();
    setState(() {});
  }

  /// 在当前行首插入块级前缀（标题 / 列表 / 引用）。
  void _insertLinePrefix(String prefix) {
    if (_mode != _NoteMode.edit) {
      setState(() => _mode = _NoteMode.edit);
    }
    final value = _controller.value;
    final text = value.text;
    final cursor = value.selection.isValid
        ? value.selection.start.clamp(0, text.length)
        : text.length;
    final lineStart = cursor == 0 ? 0 : text.lastIndexOf('\n', cursor - 1) + 1;
    final nextText = text.replaceRange(lineStart, lineStart, prefix);
    final nextCursor = cursor + prefix.length;
    _controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextCursor),
    );
    _focusNode.requestFocus();
    setState(() {});
  }

  Widget _toolbarButton({
    required AppThemeColors ac,
    required String label,
    required String tooltip,
    required VoidCallback onTap,
    FontWeight fontWeight = FontWeight.w600,
    FontStyle fontStyle = FontStyle.normal,
    Color? bgColor,
    Color? fgColor,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: MaoRadius.chipBorder,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: bgColor ?? ac.surfaceAlt,
            borderRadius: MaoRadius.chipBorder,
            border: Border.all(color: ac.border, width: MaoLine.width),
          ),
          child: Text(
            label,
            style: MaoType.captionStyle.copyWith(
              color: fgColor ?? ac.textPrimary,
              fontWeight: fontWeight,
              fontStyle: fontStyle,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMarkdownToolbar(AppThemeColors ac) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: MaoSpace.md, vertical: 6),
      decoration: BoxDecoration(
        color: ac.surface,
        border: Border(
          bottom: BorderSide(color: ac.border, width: MaoLine.width),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _toolbarButton(
              ac: ac,
              label: '插入原题',
              tooltip: '把完整原题（材料/题干/选项/答案解析）插入笔记正文',
              bgColor: ac.accentSoft,
              fgColor: ac.accent,
              onTap: _insertFullQuestion,
            ),
            if (_hasDefaultAnswerAttachment) ...[
              const SizedBox(width: 6),
              _toolbarButton(
                ac: ac,
                label: '附本作答',
                tooltip: '插入本次作答草稿图与作答记录',
                bgColor: ac.infoSoft,
                fgColor: ac.info,
                onTap: _insertDefaultAnswerBlock,
              ),
            ],
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: 'B',
              tooltip: '加粗 **文字**',
              fontWeight: FontWeight.w800,
              onTap: () => _wrapSelection('**', '**', '加粗内容'),
            ),
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: 'I',
              tooltip: '斜体 *文字*',
              fontStyle: FontStyle.italic,
              onTap: () => _wrapSelection('*', '*', '斜体内容'),
            ),
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: '高亮',
              tooltip: '荧光高亮 ==文字==（兼容 Obsidian）',
              bgColor: isDark
                  ? const Color(0xFF5C4B12)
                  : const Color(0xFFFFF176).withOpacity(0.8),
              fgColor:
                  isDark ? const Color(0xFFFFF3B0) : const Color(0xFF2A2100),
              onTap: () => _wrapSelection('==', '==', '重点内容'),
            ),
            const SizedBox(width: 8),
            // 5 色字体颜色圆点
            for (final (name, hex, color) in _palette) ...[
              Tooltip(
                message: '$name色文字',
                child: InkWell(
                  onTap: () => _wrapSelection(
                    '<span style="color:$hex">',
                    '</span>',
                    '$name色重点',
                  ),
                  customBorder: const CircleBorder(),
                  child: Container(
                    width: 24,
                    height: 24,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: ac.border,
                        width: MaoLine.width,
                      ),
                    ),
                    child: Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 5),
            ],
            const SizedBox(width: 4),
            _toolbarButton(
              ac: ac,
              label: 'H2',
              tooltip: '二级标题 ## ',
              onTap: () => _insertLinePrefix('## '),
            ),
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: '列表',
              tooltip: '无序列表 - ',
              onTap: () => _insertLinePrefix('- '),
            ),
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: '引用',
              tooltip: '引用块 > ',
              onTap: () => _insertLinePrefix('> '),
            ),
            const SizedBox(width: 6),
            _toolbarButton(
              ac: ac,
              label: '`代码`',
              tooltip: '行内代码',
              onTap: () => _wrapSelection('`', '`', '公式或关键词'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStarBar(AppThemeColors ac) {
    final label = switch (_stars) {
      0 => '未评级',
      1 => '★1 一般',
      2 => '★2 留意',
      3 => '★3 重要',
      4 => '★4 重点',
      _ => '★5 核心必背',
    };
    return Container(
      padding: const EdgeInsets.fromLTRB(
        MaoSpace.md,
        6,
        MaoSpace.md,
        6,
      ),
      decoration: BoxDecoration(
        color: ac.surfaceAlt.withOpacity(0.5),
        border: Border(
          bottom: BorderSide(color: ac.border, width: MaoLine.width),
        ),
      ),
      child: Row(
        children: [
          Text(
            '重要度',
            style: MaoType.microStyle.copyWith(color: ac.textSecondary),
          ),
          const SizedBox(width: MaoSpace.xs),
          for (var i = 1; i <= 5; i++)
            InkWell(
              onTap: () => setState(() => _stars = _stars == i ? 0 : i),
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Icon(
                  i <= _stars ? Icons.star_rounded : Icons.star_border_rounded,
                  size: 20,
                  color: i <= _stars
                      ? const Color(0xFFF59E0B)
                      : ac.textTertiary,
                ),
              ),
            ),
          const SizedBox(width: MaoSpace.xs),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MaoType.microStyle.copyWith(
                color: _stars >= 4 ? const Color(0xFFD97706) : ac.textTertiary,
                fontWeight: _stars >= 4 ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 可展开「完整原题信息卡」：记录并展示题型/题库/章节/知识点/材料/完整题干/选项/答案/解析。
  Widget _buildQuestionContextCard(AppThemeColors ac, Size size) {
    final q = widget.question;
    final cleanStem = ClozeParser.stripSyntax(stripImageTokens(q.title)).trim();
    final bankLabel = (widget.bankName ?? '').trim();
    final chapter = (q.chapter ?? '').trim();
    final kp = (q.knowledgePoint ?? '').trim();
    final source = (q.source ?? '').trim();
    final analysis = (q.analysis ?? '').trim();
    final imgCount = q.images.length;

    final summaryHints = <String>[
      if (q.hasMaterial) '含材料',
      if (q.options.isNotEmpty) '共 ${q.options.length} 个选项',
      if (analysis.isNotEmpty) '含解析',
      if (imgCount > 0) '含 $imgCount 图',
    ];

    final maxExpandedHeight = math.min(size.height * 0.36, 250.0);

    return Container(
      margin: const EdgeInsets.fromLTRB(MaoSpace.md, MaoSpace.sm, MaoSpace.md, 0),
      decoration: BoxDecoration(
        color: ac.surfaceAlt,
        border: Border.all(color: ac.border, width: MaoLine.width),
        borderRadius: BorderRadius.circular(MaoRadius.small),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 头部元信息 + 展开/收起
          InkWell(
            onTap: () => setState(() => _questionExpanded = !_questionExpanded),
            borderRadius: BorderRadius.vertical(
              top: const Radius.circular(MaoRadius.small),
              bottom: _questionExpanded
                  ? Radius.zero
                  : const Radius.circular(MaoRadius.small),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.sm, MaoSpace.xs, MaoSpace.xs, MaoSpace.xs),
              child: Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        MJTag(q.typeLabel, tone: MJTagTone.neutral),
                        if (bankLabel.isNotEmpty)
                          Text(
                            bankLabel,
                            style: MaoType.microStyle
                                .copyWith(color: ac.textSecondary),
                          ),
                        if (chapter.isNotEmpty)
                          MJTag(chapter, filled: false),
                        if (kp.isNotEmpty) MJTag(kp, filled: false),
                      ],
                    ),
                  ),
                  Text(
                    _questionExpanded ? '收起' : '展开原题',
                    style: MaoType.microStyle.copyWith(
                      color: ac.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  AnimatedRotation(
                    turns: _questionExpanded ? 0.5 : 0.0,
                    duration: MaoMotion.effective(context, MaoMotion.tap),
                    curve: MaoMotion.standard,
                    child: Icon(
                      Icons.expand_more,
                      size: 16,
                      color: ac.accent,
                    ),
                  ),
                ],
              ),
            ),
          ),

          MJCollapse(
            expanded: !_questionExpanded,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.sm, 0, MaoSpace.sm, MaoSpace.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MathTextRenderer.buildText(
                    cleanStem,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.captionStyle.copyWith(
                      color: ac.textPrimary,
                      height: 1.45,
                    ),
                  ),
                  if (summaryHints.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      summaryHints.join(' · '),
                      style: MaoType.microStyle.copyWith(
                        color: ac.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          MJCollapse(
            expanded: _questionExpanded,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxExpandedHeight),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                    MaoSpace.sm, 0, MaoSpace.sm, MaoSpace.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Divider(height: 1, thickness: MaoLine.width, color: ac.border),
                    const SizedBox(height: MaoSpace.xs),
                    if (source.isNotEmpty || imgCount > 0) ...[
                      Text(
                        [
                          if (source.isNotEmpty) '来源：$source',
                          if (imgCount > 0) '原题含 $imgCount 张配图',
                        ].join(' · '),
                        style: MaoType.microStyle
                            .copyWith(color: ac.textTertiary),
                      ),
                      const SizedBox(height: 6),
                    ],
                    if (q.hasMaterial) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(MaoSpace.xs),
                        decoration: BoxDecoration(
                          color: ac.card,
                          borderRadius: BorderRadius.circular(MaoRadius.small),
                          border: Border.all(
                              color: ac.border, width: MaoLine.width),
                        ),
                        child: MathTextRenderer.buildText(
                          '材料：${stripImageTokens(q.material!).trim()}',
                          style: MaoType.captionStyle.copyWith(
                            color: ac.textSecondary,
                            height: 1.5,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                    ],
                    MathTextRenderer.buildText(
                      cleanStem,
                      style: MaoType.captionStyle.copyWith(
                        color: ac.textPrimary,
                        fontWeight: FontWeight.w600,
                        height: 1.5,
                      ),
                    ),
                    if (q.options.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      for (var i = 0; i < q.options.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: MathTextRenderer.buildText(
                            '${String.fromCharCode(65 + i)}. ${stripImageTokens(q.options[i]).trim()}',
                            style: MaoType.captionStyle.copyWith(
                              color: _showAnswerInCard &&
                                      q.correctAnswer
                                          .toUpperCase()
                                          .contains(String.fromCharCode(65 + i))
                                  ? ac.success
                                  : ac.textSecondary,
                              fontWeight: _showAnswerInCard &&
                                      q.correctAnswer
                                          .toUpperCase()
                                          .contains(String.fromCharCode(65 + i))
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              height: 1.4,
                            ),
                          ),
                        ),
                    ],
                    const SizedBox(height: 6),
                    if (!_showAnswerInCard)
                      InkWell(
                        onTap: () => setState(() => _showAnswerInCard = true),
                        borderRadius: BorderRadius.circular(MaoRadius.small),
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: MaoSpace.xs, vertical: 6),
                          decoration: BoxDecoration(
                            color: ac.card,
                            borderRadius:
                                BorderRadius.circular(MaoRadius.small),
                            border: Border.all(
                                color: ac.border, width: MaoLine.width),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.visibility_outlined,
                                  size: 14, color: ac.accent),
                              const SizedBox(width: 4),
                              Text(
                                '点击查看参考答案与解析（防剧透）',
                                style: MaoType.microStyle.copyWith(
                                  color: ac.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else ...[
                      Text.rich(
                        TextSpan(
                          style: MaoType.captionStyle.copyWith(
                            color: ac.success,
                            fontWeight: FontWeight.w600,
                            height: 1.45,
                          ),
                          children: [
                            const TextSpan(text: '参考答案：'),
                            if (q.correctAnswer.trim().isEmpty)
                              const TextSpan(text: '（未填写）')
                            else if (q.isCalc &&
                                !MathTextRenderer.containsMath(
                                    q.correctAnswer))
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
                      if (analysis.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        MathTextRenderer.buildText(
                          '题库解析：${stripImageTokens(analysis)}',
                          style: MaoType.captionStyle.copyWith(
                            color: ac.textSecondary,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final size = MediaQuery.sizeOf(context);
    final panelWidth =
        math.min(size.width * 0.9, isWideLayout(context) ? 540.0 : 460.0);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _closeWithAutoSave,
        const SingleActivator(LogicalKeyboardKey.keyS, control: true):
            _closeWithAutoSave,
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): () =>
            _wrapSelection('**', '**', '加粗'),
        const SingleActivator(LogicalKeyboardKey.keyI, control: true): () =>
            _wrapSelection('*', '*', '斜体'),
        const SingleActivator(LogicalKeyboardKey.keyH,
            control: true, shift: true): () =>
            _wrapSelection('==', '==', '高亮'),
        const SingleActivator(LogicalKeyboardKey.keyP, control: true): () =>
            setState(() => _mode =
                _mode == _NoteMode.edit ? _NoteMode.preview : _NoteMode.edit),
      },
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _closeWithAutoSave();
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _closeWithAutoSave,
                child: const SizedBox.expand(),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: ac.surface,
                  border: Border(
                    left: BorderSide(color: ac.border, width: MaoLine.width),
                  ),
                ),
                child: Material(
                  color: Colors.transparent,
                  elevation: 0,
                  child: SizedBox(
                width: panelWidth,
                height: size.height,
            child: SafeArea(
              child: Padding(
                padding: EdgeInsets.only(bottom: bottomInset),
                child: LayoutBuilder(
                  builder: (context, avail) {
                    final editorTight = avail.maxHeight < 460;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                    // 顶栏
                    Container(
                      padding: const EdgeInsets.fromLTRB(
                          MaoSpace.md, MaoSpace.sm, MaoSpace.xs, MaoSpace.sm),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom:
                              BorderSide(color: ac.border, width: MaoLine.width),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.sticky_note_2_outlined,
                              size: 20, color: ac.accent),
                          const SizedBox(width: MaoSpace.xs),
                          Expanded(
                            child: Text(
                              '本题笔记',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MaoType.h3Style.copyWith(
                                color: ac.textPrimary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          MJSegmentedControl<_NoteMode>(
                            dense: true,
                            value: _mode,
                            segments: const [
                              (_NoteMode.edit, '编辑'),
                              (_NoteMode.preview, '预览'),
                            ],
                            onChanged: (v) => setState(() => _mode = v),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            icon: const Icon(Icons.close, size: 20),
                            tooltip: '收起并保存',
                            onPressed: _saveAndClose,
                          ),
                        ],
                      ),
                    ),

                    // 5 星重要度评分条
                    _buildStarBar(ac),

                    // Markdown 格式工具栏（含「插入原题」）
                    _buildMarkdownToolbar(ac),

                    // 可展开完整原题信息卡（键盘遮挡空间极窄时自动折叠防垂直溢出）
                    if (!editorTight)
                      _buildQuestionContextCard(
                        ac,
                        Size(size.width, avail.maxHeight),
                      ),

                    // 编辑区 / Markdown 预览区（平滑切换）
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.all(MaoSpace.md),
                        child: MJSwitchFade(
                          switchKey: _mode,
                          animateSize: false,
                          slideDistance: 6,
                          child: _mode == _NoteMode.edit
                            ? TextField(
                                controller: _controller,
                                focusNode: _focusNode,
                                maxLines: null,
                                expands: true,
                                textAlignVertical: TextAlignVertical.top,
                                style: MaoType.bodyStyle.copyWith(
                                  color: ac.textPrimary,
                                  height: 1.65,
                                ),
                                decoration: InputDecoration(
                                  hintText:
                                      '支持 Markdown（兼容 Obsidian）与 \$公式\$：\n**加粗**  *斜体*  ==荧光高亮==\n<span style="color:#E53935">彩色重点</span>\n## 标题  - 列表  > 引用  `代码`\n\n点「插入原题」可将完整题目信息写入笔记。',
                                  hintStyle: MaoType.captionStyle.copyWith(
                                    color: ac.textTertiary,
                                    height: 1.65,
                                  ),
                                  filled: true,
                                  fillColor: ac.card,
                                  contentPadding:
                                      const EdgeInsets.all(MaoSpace.sm + 2),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                        MaoRadius.control),
                                    borderSide: BorderSide(color: ac.border),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                        MaoRadius.control),
                                    borderSide: BorderSide(color: ac.border),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                        MaoRadius.control),
                                    borderSide: BorderSide(
                                        color: ac.accent, width: 1.5),
                                  ),
                                ),
                              )
                            : Container(
                                padding: const EdgeInsets.all(MaoSpace.sm + 2),
                                decoration: BoxDecoration(
                                  color: ac.card,
                                  borderRadius:
                                      BorderRadius.circular(MaoRadius.control),
                                  border: Border.all(
                                    color: ac.border,
                                    width: MaoLine.width,
                                  ),
                                ),
                                child: _controller.text.trim().isEmpty
                                    ? Center(
                                        child: Text(
                                          '还没有内容，切回「编辑」写点 Markdown 笔记吧',
                                          style: MaoType.captionStyle.copyWith(
                                              color: ac.textTertiary),
                                        ),
                                      )
                                    : SingleChildScrollView(
                                        child: MarkdownNoteView(
                                          text: _controller.text,
                                          fontSize: MaoType.body,
                                        ),
                                      ),
                              ),
                        ),
                      ),
                    ),

                    // 底栏：字数统计 + 自动快照提示 + 清空 + 保存按钮（局部监听控制器避免每敲一字重建整抽屉）
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _controller,
                      builder: (context, val, _) {
                        final txt = val.text;
                        return Container(
                          padding: const EdgeInsets.fromLTRB(MaoSpace.md,
                              MaoSpace.xs, MaoSpace.md, MaoSpace.sm),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(
                                  color: ac.border, width: MaoLine.width),
                            ),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${txt.trim().length} 字 · 已记完整原题',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: MaoType.microStyle
                                      .copyWith(color: ac.textTertiary),
                                ),
                              ),
                              if (txt.isNotEmpty) ...[
                                const SizedBox(width: MaoSpace.xs),
                                TextButton(
                                  onPressed: _saving
                                      ? null
                                      : () => setState(() {
                                            _controller.clear();
                                            _stars = 0;
                                          }),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6),
                                  ),
                                  child: Text(
                                    '清空',
                                    style: MaoType.captionStyle
                                        .copyWith(color: ac.textSecondary),
                                  ),
                                ),
                              ],
                              const SizedBox(width: MaoSpace.xs),
                              MJButton(
                                label: _saving ? '保存中...' : '保存笔记',
                                icon: Icons.check_sharp,
                                dense: true,
                                onPressed: _saving ? null : _saveAndClose,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                );
                  },
                ),
              ),
            ),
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
