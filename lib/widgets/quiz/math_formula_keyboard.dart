import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../kit/mj_kit.dart';

/// 占位槽位字符：结构化模板（分式、积分上下限、求和、极限等）插入后，
/// 自动高亮选中第一个槽位，点「跳槽」可依次跳转到下一待填槽位。
const String kMathSlotChar = '□';

/// 计算题专属多页滑动数学公式键盘：
/// - 3 页横向滑动切换（数字运算 / 代数函数 / 微积分与希腊字母）
/// - 全部采用直觉可读数学符号模板（零反斜杠 LaTeX 源码），如 `∫_(□)^(□) □ dx`、`∑_(□)^(□) □`、`lim_(□→□) □`、`(□)/(□)`
/// - 顶部内置实时公式预览（直接渲染真堆叠分式与上下限，无 `$` / `square` 泄露）
class MathFormulaKeyboard extends StatefulWidget {
  const MathFormulaKeyboard({
    super.key,
    required this.controller,
    this.onSubmit,
    this.onSwitchSystemKeyboard,
  });

  final TextEditingController controller;
  final VoidCallback? onSubmit;
  final VoidCallback? onSwitchSystemKeyboard;

  /// 向 [controller] 光标处插入 [template]；若模板含 [kMathSlotChar]，
  /// 自动选中首个槽位，方便用户直接覆盖填写。
  static void insertTemplate(
    TextEditingController controller,
    String template,
  ) {
    final value = controller.value;
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;

    // 若当前选中的不是占位槽位且有选中文本，把选中内容填进第一个槽位（如选中 x 点 \sqrt{□} -> \sqrt{x}）
    var inserted = template;
    final selectedText = start < end ? text.substring(start, end) : '';
    if (selectedText.isNotEmpty &&
        selectedText != kMathSlotChar &&
        inserted.contains(kMathSlotChar)) {
      inserted = inserted.replaceFirst(kMathSlotChar, selectedText);
    }

    final nextText = text.replaceRange(start, end, inserted);
    final slotIdx = inserted.indexOf(kMathSlotChar);
    final nextSelection = slotIdx >= 0
        ? TextSelection(
            baseOffset: start + slotIdx,
            extentOffset: start + slotIdx + kMathSlotChar.length,
          )
        : TextSelection.collapsed(offset: start + inserted.length);

    controller.value = TextEditingValue(
      text: nextText,
      selection: nextSelection,
    );
  }

  /// 光标跳到下一个 [kMathSlotChar] 占位槽位并高亮选中（支持回环）。
  /// 若存在占位槽位返回 true，否则返回 false。
  static bool jumpToNextSlot(TextEditingController controller) {
    final text = controller.text;
    if (!text.contains(kMathSlotChar)) return false;
    final sel = controller.selection;
    final from = sel.isValid ? sel.end.clamp(0, text.length) : 0;
    var idx = text.indexOf(kMathSlotChar, from);
    if (idx < 0) {
      idx = text.indexOf(kMathSlotChar);
    }
    if (idx < 0) return false;
    controller.selection = TextSelection(
      baseOffset: idx,
      extentOffset: idx + kMathSlotChar.length,
    );
    return true;
  }

  /// 智能退格：有选区删选区，否则删光标前一字符。
  static void backspace(TextEditingController controller) {
    final value = controller.value;
    final text = value.text;
    if (text.isEmpty) return;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    if (start < end) {
      controller.value = TextEditingValue(
        text: text.replaceRange(start, end, ''),
        selection: TextSelection.collapsed(offset: start),
      );
      return;
    }
    if (start == 0) return;
    controller.value = TextEditingValue(
      text: text.replaceRange(start - 1, start, ''),
      selection: TextSelection.collapsed(offset: start - 1),
    );
  }

  @override
  State<MathFormulaKeyboard> createState() => _MathFormulaKeyboardState();
}

class _MathFormulaKeyboardState extends State<MathFormulaKeyboard> {
  final PageController _pageController = PageController();
  int _pageIndex = 0;

  static const _pageTitles = ['数字运算', '代数函数', '微积分·符号'];

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void didUpdateWidget(covariant MathFormulaKeyboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    _pageController.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  void _goPage(int index) {
    setState(() => _pageIndex = index);
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  void _tapKey(_MathKeySpec key) {
    HapticFeedback.selectionClick();
    switch (key.action) {
      case _MathKeyAction.insert:
        MathFormulaKeyboard.insertTemplate(widget.controller, key.template);
      case _MathKeyAction.backspace:
        MathFormulaKeyboard.backspace(widget.controller);
      case _MathKeyAction.nextSlot:
        MathFormulaKeyboard.jumpToNextSlot(widget.controller);
      case _MathKeyAction.clear:
        widget.controller.clear();
      case _MathKeyAction.submit:
        widget.onSubmit?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final raw = widget.controller.text.trim();
    final hasSlot = raw.contains(kMathSlotChar);

    return Container(
      decoration: BoxDecoration(
        color: ac.surfaceAlt,
        border: Border.all(color: ac.border, width: MaoLine.width),
        borderRadius: BorderRadius.circular(
            ac.isTelemetry ? 16 : MaoRadius.control),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 实时公式预览栏（平滑展开收起）
          MJCollapse(
            expanded: raw.isNotEmpty,
            duration: MaoMotion.stateChange,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                  horizontal: MaoSpace.sm, vertical: MaoSpace.xs),
              decoration: BoxDecoration(
                color: ac.card,
                border: Border(
                  bottom: BorderSide(color: ac.border, width: MaoLine.width),
                ),
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(ac.isTelemetry ? 16 : MaoRadius.control),
                ),
              ),
              child: Row(
                children: [
                  Text(
                    '预览',
                    style: MaoType.microStyle.copyWith(color: ac.textTertiary),
                  ),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Text.rich(
                        TextSpan(
                          children: MathTextRenderer.buildFormulaSpans(
                            raw,
                            MaoType.bodyStyle.copyWith(
                              color: ac.textPrimary,
                              fontSize: 16,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 分页指示栏（可滚动防 360dp 溢出，选中态平滑动画）
          Padding(
            padding: const EdgeInsets.fromLTRB(
                MaoSpace.xs, MaoSpace.xs, MaoSpace.xs, 2),
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < _pageTitles.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: InkWell(
                              onTap: () => _goPage(i),
                              borderRadius: BorderRadius.circular(
                                  ac.isTelemetry ? 999 : MaoRadius.small),
                              child: AnimatedContainer(
                                duration: MaoMotion.effective(
                                    context, MaoMotion.stateChange),
                                curve: MaoMotion.standard,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                decoration: BoxDecoration(
                                  color: _pageIndex == i ? ac.accent : ac.card,
                                  borderRadius: BorderRadius.circular(
                                      ac.isTelemetry ? 999 : MaoRadius.small),
                                  border: Border.all(
                                    color:
                                        _pageIndex == i ? ac.accent : ac.border,
                                    width: MaoLine.width,
                                  ),
                                ),
                                child: Text(
                                  _pageTitles[i],
                                  style: MaoType.microStyle.copyWith(
                                    color: _pageIndex == i
                                        ? ac.onAccent
                                        : ac.textSecondary,
                                    fontWeight: _pageIndex == i
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (hasSlot) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    onTap: () =>
                        MathFormulaKeyboard.jumpToNextSlot(widget.controller),
                    borderRadius: BorderRadius.circular(
                        ac.isTelemetry ? 999 : MaoRadius.small),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 4),
                      decoration: BoxDecoration(
                        color: ac.info.withOpacity(0.12),
                        borderRadius: BorderRadius.circular(
                            ac.isTelemetry ? 999 : MaoRadius.small),
                        border: Border.all(color: ac.info.withOpacity(0.5)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '跳槽',
                            style: MaoType.microStyle.copyWith(
                              color: ac.info,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.keyboard_tab_rounded,
                            size: 13,
                            color: ac.info,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (widget.onSwitchSystemKeyboard != null)
                  SizedBox(
                    width: 34,
                    height: 34,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      icon: Icon(Icons.keyboard_alt_outlined,
                          size: 18, color: ac.textSecondary),
                      tooltip: '切换系统键盘',
                      onPressed: widget.onSwitchSystemKeyboard,
                    ),
                  ),
              ],
            ),
          ),

          // 三页左右滑动按键区
          SizedBox(
            height: 204,
            child: PageView(
              controller: _pageController,
              onPageChanged: (i) => setState(() => _pageIndex = i),
              children: [
                _buildKeyGrid(_page1Keys, ac),
                _buildKeyGrid(_page2Keys, ac),
                _buildKeyGrid(_page3Keys, ac),
              ],
            ),
          ),

          // 左右滑动提示点
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < _pageTitles.length; i++)
                  AnimatedContainer(
                    duration: MaoMotion.effective(context, MaoMotion.stateChange),
                    curve: MaoMotion.standard,
                    width: _pageIndex == i ? 16 : 6,
                    height: 4,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    decoration: BoxDecoration(
                      color: _pageIndex == i ? ac.accent : ac.border,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildKeyGrid(List<List<_MathKeySpec>> rows, AppThemeColors ac) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
      child: Column(
        children: [
          for (final row in rows)
            Expanded(
              child: Row(
                children: [
                  for (final key in row)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.all(2.5),
                        child: Material(
                          color: key.accent
                              ? ac.accent
                              : (key.muted ? ac.surface : ac.card),
                          borderRadius: BorderRadius.circular(6),
                          child: InkWell(
                            onTap: () => _tapKey(key),
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: key.accent ? ac.accent : ac.border,
                                  width: MaoLine.width,
                                ),
                              ),
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 2),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: _buildKeyCap(key, ac),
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
        ],
      ),
    );
  }

  /// 使用原生 Flutter Icon / 排版组件渲染键帽，彻底杜绝 Android/Windows 缺字豆腐块。
  Widget _buildKeyCap(_MathKeySpec key, AppThemeColors ac) {
    final fg = key.accent ? ac.onAccent : ac.textPrimary;
    final subStyle = MaoType.microStyle.copyWith(
      fontSize: 9,
      height: 1.0,
      color: fg.withOpacity(0.85),
    );
    switch (key.capKind) {
      case _MathCapKind.backspace:
        return Icon(Icons.backspace_outlined, size: 18, color: fg);
      case _MathCapKind.nextSlot:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '跳槽',
              style: MaoType.microStyle.copyWith(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.keyboard_tab_rounded, size: 14, color: fg),
          ],
        );
      case _MathCapKind.fraction:
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('a', style: subStyle.copyWith(fontSize: 10)),
            Container(
              width: 14,
              height: 1.1,
              margin: const EdgeInsets.symmetric(vertical: 1.5),
              color: fg,
            ),
            Text('b', style: subStyle.copyWith(fontSize: 10)),
          ],
        );
      case _MathCapKind.power:
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('x',
                style: MaoType.bodyStyle
                    .copyWith(fontSize: 15, fontWeight: FontWeight.w500, color: fg)),
            Transform.translate(
              offset: const Offset(0, -1),
              child: Text('n', style: subStyle),
            ),
          ],
        );
      case _MathCapKind.exp:
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('e',
                style: MaoType.bodyStyle
                    .copyWith(fontSize: 15, fontWeight: FontWeight.w500, color: fg)),
            Transform.translate(
              offset: const Offset(0, -1),
              child: Text('x', style: subStyle),
            ),
          ],
        );
      case _MathCapKind.subscript:
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text('a',
                style: MaoType.bodyStyle
                    .copyWith(fontSize: 15, fontWeight: FontWeight.w500, color: fg)),
            Transform.translate(
              offset: const Offset(0, 1),
              child: Text('n', style: subStyle),
            ),
          ],
        );
      case _MathCapKind.defIntegral:
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text('∫',
                style: MaoType.bodyStyle.copyWith(
                    fontSize: 18, fontWeight: FontWeight.w700, color: fg)),
            const SizedBox(width: 1),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('b', style: subStyle),
                const SizedBox(height: 1),
                Text('a', style: subStyle),
              ],
            ),
          ],
        );
      case _MathCapKind.summation:
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text('∑',
                style: MaoType.bodyStyle.copyWith(
                    fontSize: 17, fontWeight: FontWeight.w700, color: fg)),
            const SizedBox(width: 1),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('b', style: subStyle),
                const SizedBox(height: 1),
                Text('a', style: subStyle),
              ],
            ),
          ],
        );
      case _MathCapKind.text:
        return Text(
          key.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: MaoType.bodyStyle.copyWith(
            fontSize: key.label.length > 3 ? 12 : 15,
            fontWeight:
                key.accent || key.bold ? FontWeight.w700 : FontWeight.w500,
            color: fg,
          ),
        );
    }
  }

  // Page 1：数字与四则/常用运算
  static const List<List<_MathKeySpec>> _page1Keys = [
    [
      _MathKeySpec('7', '7', bold: true),
      _MathKeySpec('8', '8', bold: true),
      _MathKeySpec('9', '9', bold: true),
      _MathKeySpec('÷', '÷', muted: true),
      _MathKeySpec('', '',
          action: _MathKeyAction.backspace,
          capKind: _MathCapKind.backspace,
          muted: true),
    ],
    [
      _MathKeySpec('4', '4', bold: true),
      _MathKeySpec('5', '5', bold: true),
      _MathKeySpec('6', '6', bold: true),
      _MathKeySpec('×', '×', muted: true),
      _MathKeySpec('a/b', '(□)/(□)',
          capKind: _MathCapKind.fraction, muted: true),
    ],
    [
      _MathKeySpec('1', '1', bold: true),
      _MathKeySpec('2', '2', bold: true),
      _MathKeySpec('3', '3', bold: true),
      _MathKeySpec('−', '-', muted: true),
      _MathKeySpec('x^n', '^(□)', capKind: _MathCapKind.power, muted: true),
    ],
    [
      _MathKeySpec('0', '0', bold: true),
      _MathKeySpec('.', '.', bold: true),
      _MathKeySpec('( )', '(□)', muted: true),
      _MathKeySpec('+', '+', muted: true),
      _MathKeySpec('=', '=', accent: true),
    ],
  ];

  // Page 2：代数、变量与初等函数
  static const List<List<_MathKeySpec>> _page2Keys = [
    [
      _MathKeySpec('x', 'x', bold: true),
      _MathKeySpec('y', 'y', bold: true),
      _MathKeySpec('t', 't', bold: true),
      _MathKeySpec('n', 'n', bold: true),
      _MathKeySpec('π', 'π', muted: true),
    ],
    [
      _MathKeySpec('√x', '√(□)', muted: true),
      _MathKeySpec('e^x', 'e^(□)', capKind: _MathCapKind.exp, muted: true),
      _MathKeySpec('ln', 'ln(□)', muted: true),
      _MathKeySpec('log', 'log_(□)(□)', muted: true),
      _MathKeySpec('a_n', '_(□)', capKind: _MathCapKind.subscript, muted: true),
    ],
    [
      _MathKeySpec('sin', 'sin(□)', muted: true),
      _MathKeySpec('cos', 'cos(□)', muted: true),
      _MathKeySpec('tan', 'tan(□)', muted: true),
      _MathKeySpec('|x|', '|□|', muted: true),
      _MathKeySpec('∞', '∞', muted: true),
    ],
    [
      _MathKeySpec('±', '±', muted: true),
      _MathKeySpec('≤', '≤', muted: true),
      _MathKeySpec('≥', '≥', muted: true),
      _MathKeySpec('跳槽', '',
          action: _MathKeyAction.nextSlot,
          capKind: _MathCapKind.nextSlot,
          muted: true),
      _MathKeySpec('清空', '', action: _MathKeyAction.clear, muted: true),
    ],
  ];

  // Page 3：微积分（含上下限积分/求和/极限槽位）与希腊字母
  static const List<List<_MathKeySpec>> _page3Keys = [
    [
      _MathKeySpec('∫', '∫_(□)^(□) □ dx',
          capKind: _MathCapKind.defIntegral, bold: true),
      _MathKeySpec('∫', '∫ □ dx', bold: true),
      _MathKeySpec('∑', '∑_(□)^(□) □',
          capKind: _MathCapKind.summation, bold: true),
      _MathKeySpec('lim', 'lim_(□→□) □', bold: true),
      _MathKeySpec('', '',
          action: _MathKeyAction.backspace,
          capKind: _MathCapKind.backspace,
          muted: true),
    ],
    [
      _MathKeySpec('d/dx', 'd/dx(□)', muted: true),
      _MathKeySpec('∂/∂x', '∂/∂x(□)', muted: true),
      _MathKeySpec('dx', ' dx', muted: true),
      _MathKeySpec('dt', ' dt', muted: true),
      _MathKeySpec('+C', '+C', muted: true),
    ],
    [
      _MathKeySpec('α', 'α'),
      _MathKeySpec('β', 'β'),
      _MathKeySpec('γ', 'γ'),
      _MathKeySpec('θ', 'θ'),
      _MathKeySpec('λ', 'λ'),
    ],
    [
      _MathKeySpec('μ', 'μ'),
      _MathKeySpec('σ', 'σ'),
      _MathKeySpec('Δ', 'Δ'),
      _MathKeySpec('Ω', 'Ω'),
      _MathKeySpec('跳槽', '',
          action: _MathKeyAction.nextSlot,
          capKind: _MathCapKind.nextSlot,
          accent: true),
    ],
  ];
}

enum _MathKeyAction { insert, backspace, nextSlot, clear, submit }

enum _MathCapKind {
  text,
  backspace,
  nextSlot,
  fraction,
  power,
  exp,
  subscript,
  defIntegral,
  summation,
}

class _MathKeySpec {
  final String label;
  final String template;
  final _MathKeyAction action;
  final _MathCapKind capKind;
  final bool bold;
  final bool muted;
  final bool accent;

  const _MathKeySpec(
    this.label,
    this.template, {
    this.action = _MathKeyAction.insert,
    this.capKind = _MathCapKind.text,
    this.bold = false,
    this.muted = false,
    this.accent = false,
  });
}
