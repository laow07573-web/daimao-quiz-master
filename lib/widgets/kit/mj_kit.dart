/// 猫卷组件库（Mao Des 2.0 · 精密暗色）
///
/// 全站唯一视觉零件来源。所有页面只允许用这里的组件拼装，
/// 不得再自行拼 Container + BoxDecoration 造"卡片"。
///
/// 设计约束（贯穿本文件的四条规则）：
///   1. 层级靠 1px 发丝描边 + 面板明度差，**不用大阴影**
///   2. 圆角一律取自 [MaoRadius]，控件方正
///   3. 一切统计数值用等宽数字（[MaoNumber]），保证数位对齐
///   4. 交互反馈短促（[MaoMotion.fast]），不用弹跳
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models/quiz_session.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';

// ════════════════════════════════════════════════════════════
// 表面 / 卡片
// ════════════════════════════════════════════════════════════

/// 平面面板——取代 Card，是全站承载内容的唯一容器。
///
/// 瑞士国际主义约束：**平涂、直角、只有 1px 细线**。
/// 没有阴影、没有圆角、没有渐变；层级由细线与墨色块（ink block）表达。
/// [tone] 控制面板层级：
///   · base（默认）surface 底，用于常规区块
///   · alt   surfaceAlt 底，用于斑马行/次级面板
///   · plain 透明底仅细线
/// [accentEdge] 为 true 时左侧画一条 4px 强调红竖条（用于「当前」项）。
class MJSurface extends StatefulWidget {
  const MJSurface({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(MaoSpace.md),
    this.tone = MJTone.base,
    this.accentEdge = false,
    this.radius,
    this.onTap,
    this.hoverable,
    this.semanticLabel,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final MJTone tone;
  final bool accentEdge;
  final double? radius;
  final VoidCallback? onTap;
  /// 桌面 hover 反馈；不传时只要有 [onTap] 即默认开启。
  final bool? hoverable;

  /// 供测试与调试标识面板
  final String? semanticLabel;

  @override
  State<MJSurface> createState() => _MJSurfaceState();
}

class _MJSurfaceState extends State<MJSurface> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final interactive = widget.onTap != null;
    final allowHover = widget.hoverable ?? interactive;
    final hovered = interactive && allowHover && _hovered;

    final Color bg;
    switch (widget.tone) {
      case MJTone.base:
        bg = hovered ? ac.surfaceAlt : ac.surface;
      case MJTone.alt:
        bg = ac.surfaceAlt;
      case MJTone.plain:
        bg = Colors.transparent;
    }

    // 悬停：细线转墨色（平涂，不做位移/缩放）
    final borderColor = hovered ? ac.textPrimary : ac.border;

    Widget content = widget.child;
    if (widget.accentEdge) {
      // 左侧 4px 红竖条：用 Stack + Positioned 拉满高度，**不能**用
      // Row(crossAxisAlignment: stretch)——在 Column/滚动区域里高度无界时
      // Row 无法 stretch，会抛 RenderFlex / CustomPaint 尺寸断言。
      content = Stack(
        children: [
          Padding(
            padding: widget.padding,
            child: Padding(
              padding: const EdgeInsets.only(left: 4),
              child: widget.child,
            ),
          ),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 4,
            child: ColoredBox(color: ac.accent),
          ),
        ],
      );
    } else {
      content = Padding(padding: widget.padding, child: content);
    }

    final effectiveRadius =
        widget.radius ?? (ac.isTelemetry ? 20.0 : 0.0);
    final radius =
        effectiveRadius > 0 ? BorderRadius.circular(effectiveRadius) : null;

    Widget panel = AnimatedContainer(
      duration: MaoMotion.effective(context, MaoMotion.stateChange),
      curve: MaoMotion.press,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: radius,
        border: Border.all(color: borderColor, width: MaoLine.width),
      ),
      child: radius != null
          ? ClipRRect(borderRadius: radius, child: content)
          : content,
    );

    if (interactive) {
      // 瑞士版式：不用 Material 水波纹——平涂界面里涟漪会破坏「印刷」感。
      // 反馈只有两件事：细线转墨色、底色抬一档（都在 DecoratedBox 上完成）。
      panel = MaoPressScale(
        scale: 0.985,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: panel,
          ),
        ),
      );
    }

    if (widget.semanticLabel != null) {
      panel =
          Semantics(label: widget.semanticLabel, container: true, child: panel);
    }
    return panel;
  }
}

/// 面板层级
enum MJTone { base, alt, plain }

// ════════════════════════════════════════════════════════════
// 区块标题
// ════════════════════════════════════════════════════════════

/// 桌面端页面头（瑞士版式）：编号 + 巨字标题 + 元信息 + 一条贯穿内容区的细线。
///
/// 宽屏 shell 页面不挂 AppBar（左侧导航承担导航与品牌），用这条标题带
/// 建立页面层级；左侧编号（01/02/…）是国际主义版式的定点元素，
/// 与右侧元信息一起构成"网格上的小字"。
class MaoPageHeader extends StatelessWidget {
  const MaoPageHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.index,
    this.meta,
    this.actions = const [],
  });

  final String title;
  final String? subtitle;

  /// 页面编号，如 `01`；为空则不画编号
  final String? index;

  /// 右上角元信息（日期、版本、年份等小字）
  final String? meta;

  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final micro = MaoType.microStyle.copyWith(
      color: ac.textSecondary,
      letterSpacing: MaoType.labelSpacing,
      fontWeight: FontWeight.w600,
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: MaoDesktop.gap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (index != null) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 10, right: MaoSpace.lg),
                  child: Text(index!, style: micro.copyWith(color: ac.accent)),
                ),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: MaoType.h1Style.copyWith(
                          color: ac.textPrimary,
                          fontSize: 44,
                          letterSpacing: -2,
                        ),
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: MaoSpace.sm),
                      Text(subtitle!,
                          style: MaoType.captionStyle
                              .copyWith(color: ac.textSecondary)),
                    ],
                  ],
                ),
              ),
              if (meta != null) ...[
                const SizedBox(width: MaoSpace.lg),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(meta!, style: micro),
                ),
              ],
              ...actions,
            ],
          ),
          const SizedBox(height: MaoSpace.lg),
          Container(height: MaoLine.width, color: ac.textPrimary),
        ],
      ),
    );
  }
}

/// 区块标题：编号/眉题 + 标题 + 可选尾部动作 + 细线。
///
/// 瑞士版式里"分组"靠细线与编号，不靠色块与竖条：
/// 眉题用小号疏字距大写，标题左对齐，细线贯通整行。
class MJSectionHeader extends StatelessWidget {
  const MJSectionHeader({
    super.key,
    required this.title,
    this.trailing,
    this.subtitle,
    this.index,
    this.bar = false,
  });

  final String title;
  final Widget? trailing;
  final String? subtitle;

  /// 区块编号，如 `01`
  final String? index;

  /// 兼容旧调用；瑞士版式不再使用左侧强调竖条
  final bool bar;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 编号与标题同排（早期版本用 end 对齐，窄屏副标题换行后编号会掉到
          // 第二行旁边，看起来像副标题的行号）。
          Row(
            crossAxisAlignment: ac.isTelemetry
                ? CrossAxisAlignment.center
                : CrossAxisAlignment.baseline,
            textBaseline: ac.isTelemetry ? null : TextBaseline.alphabetic,
            children: [
              if (ac.isTelemetry) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: ac.accent,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
              ] else if (index != null) ...[
                Text(index!,
                    style: MaoType.microStyle.copyWith(
                        color: ac.accent,
                        fontWeight: FontWeight.w600,
                        letterSpacing: MaoType.labelSpacing)),
                const SizedBox(width: MaoSpace.sm),
              ],
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(title,
                      style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
          if (subtitle != null) ...[
            const SizedBox(height: MaoSpace.xxs),
            Text(subtitle!,
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
          ],
          const SizedBox(height: MaoSpace.xs),
          Container(height: MaoLine.width, color: ac.border),
        ],
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 数字 / 指标
// ════════════════════════════════════════════════════════════

/// 等宽数字文本——一切统计数值必须用它（数位对齐是精密感的来源）。
class MaoNumber extends StatelessWidget {
  const MaoNumber(
    this.text, {
    super.key,
    this.size = MaoType.h1,
    this.weight = FontWeight.w600,
    this.color,
    this.suffix,
  });

  final String text;
  final double size;
  final FontWeight weight;
  final Color? color;

  /// 单位后缀（如「道」「%」），用小一号字重减轻
  final String? suffix;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final c = color ?? ac.textPrimary;
    // 后缀下限 micro=11：小字号 CJK 发虚是排版毛刺的来源
    final suffixSize = size * 0.5 < MaoType.micro ? MaoType.micro : size * 0.5;
    return Text.rich(
      TextSpan(children: [
        TextSpan(text: text, style: MaoType.number(size, weight: weight)),
        if (suffix != null)
          TextSpan(
            text: suffix,
            style: MaoType.number(suffixSize, weight: FontWeight.w500)
                .copyWith(letterSpacing: 0),
          ),
      ]),
      style: TextStyle(color: c),
    );
  }
}

/// 滚动落位的等宽数字——仪表读数变化时短滚一次落定（无过冲、宽度不跳）。
/// 进场从 0 数上来（仪表上电语感），数值更新从当前值落位；
/// 系统「减弱动态效果」时直接落位不演。
class MaoAnimatedNumber extends StatelessWidget {
  const MaoAnimatedNumber(
    this.value, {
    super.key,
    this.size = MaoType.h1,
    this.weight = FontWeight.w600,
    this.color,
    this.suffix,
    this.decimals = 0,
    this.duration = MaoMotion.readout,
  });

  final num value;
  final double size;
  final FontWeight weight;
  final Color? color;
  final String? suffix;

  /// 小数位（百分比一类带小数的读数用）
  final int decimals;

  /// 滚动时长，默认 [MaoMotion.readout]
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: value.toDouble()),
      // 读数滚动：游标制动曲线（快启长刹、无过冲）
      duration: MaoMotion.effective(context, duration),
      curve: MaoMotion.vernierCurve,
      builder: (context, v, _) => MaoNumber(
        decimals > 0 ? v.toStringAsFixed(decimals) : '${v.round()}',
        size: size,
        weight: weight,
        color: color,
        suffix: suffix,
      ),
    );
  }
}

/// 指标块：一个数值 + 一个标签，用于仪表盘。
class MJStatBlock extends StatelessWidget {
  const MJStatBlock({
    super.key,
    required this.value,
    required this.label,
    this.suffix,
    this.valueColor,
    this.compact = false,
  });

  final String value;
  final String label;
  final String? suffix;
  final Color? valueColor;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        MaoNumber(value,
            size: compact ? MaoType.h1 : MaoType.display,
            weight: FontWeight.w700,
            color: valueColor,
            suffix: suffix),
        SizedBox(height: compact ? MaoSpace.xxs : MaoSpace.xs),
        Text(label,
            style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 按钮
// ════════════════════════════════════════════════════════════

/// 按钮层级：primary 实心强调 / secondary 描边 / ghost 无边框 / danger 危险
enum MJButtonKind { primary, secondary, ghost, danger }

/// 按压反馈：按下缩到 [scale]，松手回弹。
///
/// 2026-10-10 动效评审的结论之一：全站只有 Material 水波、**没有任何按压缩放**，
/// 而 `MaoMotion.press` 曲线早就定义好了却零引用——"设计了却没接上"正是缺失
/// 行为的可靠信号。按压反馈是所有动效里性价比最高的一处：它把"手指真的碰到了
/// 东西"这件事变成触觉之外的视觉确认。
///
/// 用 [Listener] 而不是 GestureDetector：[Listener] 不参与手势竞技场，
/// 不会和子级已有的识别器竞争。这一点很关键——按钮内部是 `InkWell`、
/// 选项行内部也是 `InkWell`，外层再插一个 GestureDetector 极易把点击抢走。
class MaoPressScale extends StatefulWidget {
  const MaoPressScale({
    super.key,
    required this.child,
    this.scale = 0.97,
    this.enabled = true,
  });

  final Widget child;

  /// 按下时的缩放。0.95–0.98 是体感"轻按"的区间，别更小。
  final double scale;

  /// 禁用态（例如无 onPressed 的按钮）不做反馈
  final bool enabled;

  @override
  State<MaoPressScale> createState() => _MaoPressScaleState();
}

class _MaoPressScaleState extends State<MaoPressScale> {
  bool _down = false;

  @override
  void didUpdateWidget(covariant MaoPressScale oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _down) {
      _down = false;
    }
  }

  void _set(bool value) {
    if (!mounted || _down == value) return;
    setState(() => _down = value);
  }

  @override
  Widget build(BuildContext context) {
    // 尊重系统「减弱动态效果」：不做缩放，但也不影响任何功能
    final active = widget.enabled && !MaoMotion.reduced(context);
    return Listener(
      onPointerDown: active ? (_) => _set(true) : null,
      onPointerUp: active ? (_) => _set(false) : null,
      onPointerCancel: active ? (_) => _set(false) : null,
      child: AnimatedScale(
        scale: (active && _down) ? widget.scale : 1,
        duration: MaoMotion.effective(context, MaoMotion.tap),
        curve: MaoMotion.press,
        child: widget.child,
      ),
    );
  }
}

/// 统一按钮：44 高、8 圆角、可选前置图标。
class MJButton extends StatelessWidget {
  const MJButton({
    super.key,
    required this.label,
    this.onPressed,
    this.kind = MJButtonKind.primary,
    this.icon,
    this.expand = false,
    this.dense = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final MJButtonKind kind;
  final IconData? icon;
  final bool expand;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final h = dense ? 36.0 : 44.0;

    Color bg, fg;
    BorderSide side = BorderSide.none;
    switch (kind) {
      case MJButtonKind.primary:
        // 瑞士版式：主按钮是"墨块"——反白实底，红色只留给标记与选中态
        bg = ac.textPrimary;
        fg = ac.background;
      case MJButtonKind.secondary:
        bg = Colors.transparent;
        fg = ac.textPrimary;
        side = BorderSide(color: ac.textPrimary, width: MaoLine.width);
      case MJButtonKind.ghost:
        bg = Colors.transparent;
        fg = ac.textPrimary;
      case MJButtonKind.danger:
        bg = ac.danger;
        // 实底（强调/危险）上的前景一律取 onAccent，不写死白色
        fg = ac.onAccent;
    }

    final disabled = onPressed == null;
    final btnRadius =
        ac.isTelemetry ? BorderRadius.circular(999) : MaoRadius.controlBorder;
    final child = Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (icon != null) ...[
          Icon(icon,
              size: dense ? 15 : 17, color: disabled ? ac.textTertiary : fg),
          const SizedBox(width: MaoSpace.xs),
        ],
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: MaoType.h3Style.copyWith(
              color: disabled ? ac.textTertiary : fg,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );

    final inner = Container(
      height: h,
      decoration: BoxDecoration(
        borderRadius: btnRadius,
        border: side == BorderSide.none ? null : Border.fromBorderSide(side),
      ),
      padding:
          EdgeInsets.symmetric(horizontal: dense ? MaoSpace.sm : MaoSpace.md),
      alignment: expand ? Alignment.center : null,
      child: expand ? child : Align(widthFactor: 1.0, child: child),
    );

    return MaoPressScale(
      enabled: !disabled,
      scale: 0.98,
      child: Material(
        color: disabled ? ac.surfaceAlt : bg,
        borderRadius: btnRadius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          borderRadius: btnRadius,
          // 按压水波取前景色的透明层：实底按钮上是提亮，描边/幽灵按钮上不再隐形
          splashColor: fg.withOpacity(0.06),
          highlightColor: fg.withOpacity(0.04),
          // 桌面鼠标悬停也要有回应；InkWell 的 hover 由 Material 负责淡入。
          hoverColor: fg.withOpacity(0.07),
          focusColor: fg.withOpacity(0.05),
          child: inner,
        ),
      ),
    );
  }
}

/// 图标按钮：32×32 方形热区 + 发丝悬停底。
class MJIconButton extends StatelessWidget {
  const MJIconButton({
    super.key,
    required this.icon,
    this.onPressed,
    this.tooltip,
    this.size = 18,
    this.active = false,
    this.activeColor,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final double size;
  final bool active;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final on = active;
    final color = on ? (activeColor ?? ac.accent) : ac.textSecondary;
    final btnRadius =
        ac.isTelemetry ? BorderRadius.circular(10) : MaoRadius.smallBorder;

    Widget btn = MaoPressScale(
      enabled: onPressed != null,
      scale: 0.94,
      child: SizedBox(
        width: 34,
        height: 34,
        child: Material(
          color: Colors.transparent,
          borderRadius: btnRadius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            borderRadius: btnRadius,
            splashColor: ac.accent.withOpacity(0.08),
            child: AnimatedContainer(
              duration: MaoMotion.effective(context, MaoMotion.stateChange),
              curve: MaoMotion.standard,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: on ? ac.accentSoft : Colors.transparent,
                borderRadius: btnRadius,
              ),
              child: Icon(icon, size: size, color: color),
            ),
          ),
        ),
      ),
    );
    if (tooltip != null) {
      btn = Tooltip(message: tooltip!, child: btn);
    }
    return btn;
  }
}

// ════════════════════════════════════════════════════════════
// 标签 / 徽章 / 分段控件
// ════════════════════════════════════════════════════════════

/// 标签语义色
enum MJTagTone { neutral, accent, success, danger, warning }

/// 小标签：4 圆角、极小字号、描边或浅底。
class MJTag extends StatelessWidget {
  const MJTag(this.text,
      {super.key, this.tone = MJTagTone.neutral, this.filled = true});

  final String text;
  final MJTagTone tone;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    late Color fg, bg;
    switch (tone) {
      case MJTagTone.neutral:
        fg = ac.textSecondary;
        bg = ac.surfaceAlt;
      case MJTagTone.accent:
        // 瑞士版：强调标签用实红块 + 纸白字（深色/浅色都够对比），
        // 描边模式则退成透明底 + 红色细线。
        fg = filled ? ac.onAccent : ac.accent;
        bg = ac.accent;
      case MJTagTone.success:
        fg = ac.success;
        bg = ac.successSoft;
      case MJTagTone.danger:
        fg = ac.danger;
        bg = ac.dangerSoft;
      case MJTagTone.warning:
        fg = ac.warning;
        bg = ac.warningSoft;
    }
    final tagRadius =
        ac.isTelemetry ? BorderRadius.circular(999) : MaoRadius.chipBorder;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: MaoSpace.xs, vertical: 3),
      decoration: BoxDecoration(
        color: filled ? bg : Colors.transparent,
        borderRadius: tagRadius,
        border:
            filled ? null : Border.all(color: ac.border, width: MaoLine.width),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: MaoType.microStyle.copyWith(color: fg, height: 1.1),
      ),
    );
  }
}

/// 分段控件：取代周期切换 chips 与主题单选组。
///
/// 精密风格的分段控件是"凹槽 + 滑块"：容器画发丝描边，
/// 选中项用实色底，未选中透明。
class MJSegmentedControl<T> extends StatefulWidget {
  const MJSegmentedControl({
    super.key,
    required this.segments,
    required this.value,
    required this.onChanged,
    this.dense = false,
  });

  /// 段定义：(值, 显示文字)
  final List<(T, String)> segments;
  final T value;
  final ValueChanged<T> onChanged;
  final bool dense;

  @override
  State<MJSegmentedControl<T>> createState() => _MJSegmentedControlState<T>();
}

class _MJSegmentedControlState<T> extends State<MJSegmentedControl<T>> {
  final GlobalKey _rowKey = GlobalKey();
  late List<GlobalKey> _itemKeys;
  Rect? _thumbRect;
  double? _lastMaxWidth;

  @override
  void initState() {
    super.initState();
    _itemKeys = List.generate(widget.segments.length, (_) => GlobalKey());
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant MJSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.segments.length != widget.segments.length) {
      _itemKeys = List.generate(widget.segments.length, (_) => GlobalKey());
    }
    if (oldWidget.value != widget.value ||
        oldWidget.segments.length != widget.segments.length ||
        oldWidget.dense != widget.dense ||
        !_sameLabels(oldWidget.segments, widget.segments)) {
      _scheduleMeasure();
    }
  }

  bool _sameLabels(List<(T, String)> a, List<(T, String)> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].$2 != b[i].$2) return false;
    }
    return true;
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _measureSelected();
    });
  }

  void _measureSelected() {
    final idx = widget.segments.indexWhere((s) => s.$1 == widget.value);
    if (idx < 0 || idx >= _itemKeys.length) return;
    final rowBox = _rowKey.currentContext?.findRenderObject() as RenderBox?;
    final itemBox =
        _itemKeys[idx].currentContext?.findRenderObject() as RenderBox?;
    if (rowBox == null || itemBox == null || !rowBox.hasSize || !itemBox.hasSize) {
      return;
    }
    final offset = itemBox.localToGlobal(Offset.zero, ancestor: rowBox);
    final next = offset & itemBox.size;
    if (_thumbRect == null ||
        (_thumbRect!.left - next.left).abs() > 0.5 ||
        (_thumbRect!.width - next.width).abs() > 0.5 ||
        (_thumbRect!.height - next.height).abs() > 0.5) {
      setState(() => _thumbRect = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final vernier = MaoMotion.effective(context, MaoMotion.vernier);
    final stateDur = MaoMotion.effective(context, MaoMotion.stateChange);
    final outerRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    final innerRadius =
        ac.isTelemetry ? BorderRadius.circular(12) : MaoRadius.smallBorder;

    return LayoutBuilder(
      builder: (context, constraints) {
        if (_lastMaxWidth != null &&
            (_lastMaxWidth! - constraints.maxWidth).abs() > 0.5) {
          _scheduleMeasure();
        }
        _lastMaxWidth = constraints.maxWidth;
        return Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: ac.surfaceAlt,
            borderRadius: outerRadius,
            border: Border.all(color: ac.border, width: MaoLine.width),
          ),
          child: Stack(
            children: [
              if (_thumbRect != null)
                AnimatedPositioned(
                  duration: vernier,
                  curve: MaoMotion.vernierCurve,
                  left: _thumbRect!.left,
                  top: _thumbRect!.top,
                  width: _thumbRect!.width,
                  height: _thumbRect!.height,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: ac.accent,
                        borderRadius: innerRadius,
                      ),
                    ),
                  ),
                ),
              Row(
                key: _rowKey,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < widget.segments.length; i++)
                    Flexible(
                      child: Material(
                        key: _itemKeys[i],
                        color: _thumbRect == null &&
                                widget.segments[i].$1 == widget.value
                            ? ac.accent
                            : Colors.transparent,
                        borderRadius: innerRadius,
                        child: InkWell(
                          onTap: () => widget.onChanged(widget.segments[i].$1),
                          borderRadius: innerRadius,
                          splashColor: ac.accent.withOpacity(0.06),
                          highlightColor: ac.accent.withOpacity(0.04),
                          child: Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal:
                                  widget.dense ? MaoSpace.xs + 2 : MaoSpace.sm,
                              vertical: widget.dense
                                  ? MaoSpace.xs - 2
                                  : MaoSpace.xs,
                            ),
                            child: AnimatedDefaultTextStyle(
                              duration: stateDur,
                              curve: MaoMotion.standard,
                              style: MaoType.captionStyle.copyWith(
                                color: widget.segments[i].$1 == widget.value
                                    ? ac.onAccent
                                    : ac.textSecondary,
                                fontWeight:
                                    widget.segments[i].$1 == widget.value
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  widget.segments[i].$2,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

// ════════════════════════════════════════════════════════════
// 列表行
// ════════════════════════════════════════════════════════════

/// 内容切换过渡：旧内容立即移除，新内容淡入并轻微上移。
///
/// 与 `AnimatedSwitcher` 的关键区别：**不做交叉淡入**——AnimatedSwitcher 会让
/// 新旧两份 child 同时存在一段时间，内容（尤其高度不同的列表）会叠在一起，
/// 真机反馈「切换存在重叠画面」就是这么来的。这里用随 [switchKey] 变化的
/// TweenAnimationBuilder：切换即整块换新，只演一次入场，不存在重叠帧。
///
/// 2026-10-09 重新设计时补强了两点：
/// - **高度变化也平滑**（[animateSize]）：此前大家宁可用会重叠的
///   AnimatedSwitcher，图的就是它的高度过渡；现在这里用 AnimatedSize
///   补上，不必再为了高度去牺牲"不重叠"。
/// - **时长走层级令牌**（[duration]，默认 [MaoMotion.contentSwap] = L2 内容替换），
///   并且尊重系统「减弱动态效果」。
class MJSwitchFade extends StatefulWidget {
  const MJSwitchFade({
    super.key,
    required this.switchKey,
    required this.child,
    this.slideDistance = 8,
    this.axis = Axis.vertical,
    this.scaleFrom,
    this.duration = MaoMotion.contentSwap,
    this.animateSize = true,
  });

  /// 变化即触发重演（例如当前维度 / 数据条数）。
  final Object switchKey;
  final Widget child;

  /// 入场位移距离（px）。语义是「从哪里落位过来」：
  /// 垂直 = 从下方落定；水平 = 从侧边推入（切题那种方向感）。
  final double slideDistance;

  /// 位移方向：内容替换默认垂直；有前后顺序的切换（切题/翻页）用水平。
  final Axis axis;

  /// 可选的缩放入场起点（如 0.98）：用于「判定结果块」这类需要一点重量感的切换。
  /// 为 null 时不缩放。
  final double? scaleFrom;

  /// 过渡时长：默认 L2 内容替换层；整块浮层级的切换传 [MaoMotion.overlay]。
  final Duration duration;

  /// 是否平滑高度变化（切换前后内容高度不同时用得上）。
  final bool animateSize;

  @override
  State<MJSwitchFade> createState() => _MJSwitchFadeState();
}

class _MJSwitchFadeState extends State<MJSwitchFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _ctrl,
    curve: MaoMotion.standard,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final eff = MaoMotion.effective(context, widget.duration);
    _ctrl.duration = eff;
    if (eff == Duration.zero) {
      _ctrl.value = 1.0;
    } else if (!_ctrl.isAnimating && _ctrl.value == 0.0) {
      _ctrl.forward(from: 0.0);
    }
  }

  @override
  void didUpdateWidget(covariant MJSwitchFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    final eff = MaoMotion.effective(context, widget.duration);
    _ctrl.duration = eff;
    if (oldWidget.switchKey != widget.switchKey) {
      if (eff == Duration.zero) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final motion = MaoMotion.effective(context, widget.duration);
    final child = KeyedSubtree(
      key: ValueKey(widget.switchKey),
      child: RepaintBoundary(child: widget.child),
    );
    final beginOffset = widget.axis == Axis.vertical
        ? Offset(0, widget.slideDistance)
        : Offset(widget.slideDistance, 0);

    Widget out = AnimatedBuilder(
      animation: _curved,
      child: child,
      builder: (context, cached) {
        final v = _curved.value;
        final dx = beginOffset.dx * (1 - v);
        final dy = beginOffset.dy * (1 - v);
        return Transform.translate(offset: Offset(dx, dy), child: cached);
      },
    );
    if (widget.scaleFrom != null) {
      out = ScaleTransition(
        scale: Tween<double>(begin: widget.scaleFrom!, end: 1.0)
            .animate(_curved),
        child: out,
      );
    }
    out = FadeTransition(
      opacity: _curved,
      child: out,
    );
    if (!widget.animateSize) return out;
    // ClipRect 裁住高度动画过程中的溢出（旧内容比新内容高时）
    return ClipRect(
      child: AnimatedSize(
        duration: motion,
        curve: MaoMotion.standard,
        alignment: Alignment.topCenter,
        child: out,
      ),
    );
  }
}

/// 统一折叠/展开揭露原语：平滑过渡高度 + 淡入淡出，全程尊重「减弱动态效果」。
class MJCollapse extends StatelessWidget {
  const MJCollapse({
    super.key,
    required this.expanded,
    required this.child,
    this.duration = MaoMotion.contentSwap,
    this.alignment = Alignment.topCenter,
  });

  final bool expanded;
  final Widget child;
  final Duration duration;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final eff = MaoMotion.effective(context, duration);
    // 减弱动态效果（时长为 0）时绕开 AnimatedSize，避免 Flutter SDK 的
    // RenderAnimatedSize 在 performLayout 内以 Duration.zero 自触发 markNeedsLayout。
    if (eff == Duration.zero) {
      return expanded ? child : const SizedBox.shrink();
    }
    return ClipRect(
      child: AnimatedSize(
        duration: eff,
        curve: MaoMotion.standard,
        alignment: alignment,
        child: AnimatedOpacity(
          opacity: expanded ? 1.0 : 0.0,
          duration: eff,
          curve: MaoMotion.standard,
          child: expanded ? child : const SizedBox(width: double.infinity),
        ),
      ),
    );
  }
}

/// 设置/导航类列表行：左图标 + 标题/副标题 + 右箭头或自定义尾部。
class MJListRow extends StatelessWidget {
  const MJListRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.onTap,
    this.chevron = false,
    this.dense = false,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool chevron;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final row = Row(
      children: [
        if (leading != null) ...[
          leading!,
          const SizedBox(width: MaoSpace.sm),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(title,
                  style: MaoType.h3Style.copyWith(color: ac.textPrimary)),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(subtitle!,
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary)),
              ],
            ],
          ),
        ),
        if (trailing != null) trailing!,
        if (chevron) ...[
          const SizedBox(width: MaoSpace.xs),
          Icon(Icons.chevron_right_sharp, size: 18, color: ac.textTertiary),
        ],
      ],
    );

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        splashColor: ac.accent.withOpacity(0.05),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: MaoSpace.md,
            vertical: dense ? MaoSpace.xs : MaoSpace.sm,
          ),
          child: row,
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 进度 / 空态 / 骨架 / 分隔
// ════════════════════════════════════════════════════════════

/// 细进度条（3px），带 0..1 值。
class MJProgress extends StatelessWidget {
  const MJProgress({
    super.key,
    required this.value,
    this.color,
    this.backgroundColor,
    this.height = MaoLine.barHeight,
    this.duration = MaoMotion.inkWipe,
  });

  final double value;
  final Color? color;
  final Color? backgroundColor;
  final double height;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final target = value.clamp(0.0, 1.0);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: target),
      duration: MaoMotion.effective(context, duration),
      curve: MaoMotion.vernierCurve,
      builder: (context, v, _) => SizedBox(
        height: height,
        child: LinearProgressIndicator(
          value: v,
          minHeight: height,
          backgroundColor: backgroundColor ?? ac.surfaceAlt,
          valueColor: AlwaysStoppedAnimation(color ?? ac.accent),
        ),
      ),
    );
  }
}

/// 空态：图标 + 标题 + 说明 + 可选动作。
class MJEmptyState extends StatelessWidget {
  const MJEmptyState({
    super.key,
    required this.title,
    this.description,
    this.icon = Icons.inbox_rounded,
    this.action,
  });

  final String title;
  final String? description;
  final IconData icon;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(MaoSpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ac.isWarmPaper)
              MaoPaperCatMark(size: 54, color: ac.textSecondary, accent: ac.accent)
            else
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: ac.surfaceAlt,
                  borderRadius: ac.isTelemetry
                      ? BorderRadius.circular(14)
                      : MaoRadius.controlBorder,
                  border: Border.all(color: ac.border, width: MaoLine.width),
                ),
                child: Icon(icon, size: 20, color: ac.textTertiary),
              ),
            const SizedBox(height: MaoSpace.md),
            Text(title,
                textAlign: TextAlign.center,
                style: MaoType.h3Style.copyWith(color: ac.textPrimary)),
            if (description != null) ...[
              const SizedBox(height: MaoSpace.xs),
              Text(description!,
                  textAlign: TextAlign.center,
                  style:
                      MaoType.captionStyle.copyWith(color: ac.textSecondary)),
            ],
            if (action != null) ...[
              const SizedBox(height: MaoSpace.lg),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

/// 骨架条：加载占位。
class MJSkeleton extends StatefulWidget {
  const MJSkeleton({super.key, this.height = 12, this.width, this.radius});

  final double height;
  final double? width;
  final double? radius;

  @override
  State<MJSkeleton> createState() => _MJSkeletonState();
}

class _MJSkeletonState extends State<MJSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: MaoMotion.skeleton,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 时长归令牌；减弱动效时静止显示占位底，不做扫光循环
    _c.duration = MaoMotion.effective(context, MaoMotion.skeleton);
    if (MaoMotion.reduced(context)) {
      _c.stop();
      _c.value = 0.5;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final reduced = MaoMotion.reduced(context);
    final r = widget.radius ?? (ac.isTelemetry ? 6.0 : 0.0);
    final child = reduced
        ? ColoredBox(color: ac.surfaceAlt)
        : RepaintBoundary(
            child: CustomPaint(
              painter: _MaoSkeletonSweepPainter(
                animation: _c,
                base: ac.surfaceAlt,
                highlight: Color.lerp(ac.surfaceAlt, ac.border, 0.55)!,
              ),
            ),
          );
    return SizedBox(
      height: widget.height,
      width: widget.width,
      child: r > 0
          ? ClipRRect(borderRadius: BorderRadius.circular(r), child: child)
          : child,
    );
  }
}

/// 发丝分隔线。
class MJDivider extends StatelessWidget {
  const MJDivider({super.key, this.indent = 0, this.label});

  final double indent;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    if (label == null) {
      return Padding(
        padding: EdgeInsets.only(left: indent),
        child: Container(height: MaoLine.width, color: ac.border),
      );
    }
    return Row(
      children: [
        Expanded(child: Container(height: MaoLine.width, color: ac.border)),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: MaoSpace.sm),
          child: Text(label!,
              style: MaoType.microStyle.copyWith(color: ac.textTertiary)),
        ),
        Expanded(child: Container(height: MaoLine.width, color: ac.border)),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════
// 可选块 / 浮层 / 工具栏
// ════════════════════════════════════════════════════════════

/// 可点选的标签（筛选项、周期切换等）。
///
/// 与 [MJTag] 的区别：MJTag 是只读徽标，MJChip 有选中态与点击反馈。
class MJChip extends StatelessWidget {
  const MJChip({
    super.key,
    required this.label,
    required this.selected,
    this.onTap,
    this.dense = false,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final stateDur = MaoMotion.effective(context, MaoMotion.stateChange);
    final chipRadius =
        ac.isTelemetry ? BorderRadius.circular(999) : MaoRadius.chipBorder;
    return MaoPressScale(
      enabled: onTap != null,
      scale: 0.96,
      child: Material(
        color: Colors.transparent,
        borderRadius: chipRadius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: chipRadius,
          splashColor: ac.accent.withOpacity(0.08),
          child: AnimatedContainer(
            duration: stateDur,
            curve: MaoMotion.standard,
            padding: EdgeInsets.symmetric(
              horizontal: dense ? MaoSpace.xs + 2 : MaoSpace.sm,
              vertical: dense ? 4 : 6,
            ),
            decoration: BoxDecoration(
              color: selected ? ac.accent : ac.surface,
              borderRadius: chipRadius,
              border: Border.all(
                color: selected ? ac.accent : ac.border,
                width: MaoLine.width,
              ),
            ),
            child: AnimatedDefaultTextStyle(
              duration: stateDur,
              curve: MaoMotion.standard,
              style: MaoType.microStyle.copyWith(
                color: selected ? ac.onAccent : ac.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部弹层容器：顶部 12 圆角 + 发丝边 + 可选标题。
///
/// 全站统一入口，取代各处手写的 showModalBottomSheet + Container + Decoration。
class MJSheet extends StatelessWidget {
  const MJSheet({
    super.key,
    required this.child,
    this.title,
    this.trailing,
  });

  final Widget child;
  final String? title;
  final Widget? trailing;

  /// 显示底部弹层（自动限宽居中，平板/宽屏不拉满）
  static Future<T?> show<T>(
    BuildContext context, {
    required Widget child,
    String? title,
    Widget? trailing,
    double maxWidth = 480,
  }) {
    // 弹层进出场统一：默认 250/200ms 不走 MaoMotion——自带 controller
    // 压到「进 MaoMotion.slow / 出 MaoMotion.exit」，与全站节奏一致。
    final enter = MaoMotion.effective(context, MaoMotion.slow);
    final exit = MaoMotion.effective(context, MaoMotion.exit);
    final controller = AnimationController(
      // 静态入口没有 State 提供 vsync：借 Navigator（SDK 自建弹层 controller
      // 同款做法，见 BottomSheet.createAnimationController）
      vsync: Navigator.of(context, rootNavigator: true),
      duration: enter,
      reverseDuration: exit,
    );
    // 外部传入的 controller 路由不代管回收，且 popped Future 早于出场动画
    // 结束就返回——因此等出场落定（dismissed）后再 dispose。
    var disposed = false;
    void disposeOnce() {
      if (disposed) return;
      disposed = true;
      controller.dispose();
    }

    controller.addStatusListener((status) {
      if (status == AnimationStatus.dismissed) {
        // 状态回调正遍历监听表，dispose 挪到微任务执行
        Future<void>.microtask(disposeOnce);
      }
    });
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      constraints: BoxConstraints(maxWidth: maxWidth),
      transitionAnimationController: controller,
      // 2026-10-08 真机 BUG 修复：主题里 bottomSheetTheme.showDragHandle = true，
      // 而这里把弹层背景设成了透明（真正的底色由 MJSheet 自己的 Container 画）。
      // Flutter 的拖拽手柄是渲染在「我们的 Container 之上」的，于是手柄那一横条
      // 处在一片透明区域里 —— 真机表现为弹层顶部有一条能看见下层页面的透明带。
      // MJSheet 自带标题栏，不需要框架手柄；显式关掉，让 Container 铺满整层。
      showDragHandle: false,
      builder: (_) => MJSheet(title: title, trailing: trailing, child: child),
    ).whenComplete(() {
      // 安全兜底：若路由被 removeRoute/pushAndRemoveUntil 或 Duration.zero 直接撤掉、
      // 未经历 dismissed 状态，延迟到退场窗口后回收，避免 Ticker/Controller 泄漏。
      if (!disposed) {
        Future<void>.delayed(
          exit + const Duration(milliseconds: 60),
          disposeOnce,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final size = MediaQuery.sizeOf(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final sheetRadius = BorderRadius.vertical(
      top: Radius.circular(ac.isTelemetry ? 24 : MaoRadius.large),
    );
    return Container(
      constraints: BoxConstraints(maxHeight: size.height * 0.9),
      decoration: BoxDecoration(
        color: ac.surface,
        borderRadius: sheetRadius,
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      child: SafeArea(
        top: false,
        child: AnimatedPadding(
          duration: MaoMotion.effective(context, MaoMotion.tap),
          curve: Curves.easeOut,
          padding: EdgeInsets.only(bottom: bottomInset),
          child: Padding(
            padding: const EdgeInsets.all(MaoSpace.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (title != null) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(title!,
                            style: MaoType.h2Style
                                .copyWith(color: ac.textPrimary)),
                      ),
                      if (trailing != null) trailing!,
                    ],
                  ),
                  const SizedBox(height: MaoSpace.md),
                ],
                Flexible(
                  child: SingleChildScrollView(
                    child: child,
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

/// 统一带丝滑淡入 + 微缩放动效的通用对话框入口（供既有 `AlertDialog` 一行迁移）。
Future<T?> showMaoDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  String? barrierLabel,
  bool useRootNavigator = true,
}) {
  final window = MaoMotion.effective(context, MaoMotion.normal);
  final exit = MaoMotion.effective(context, MaoMotion.exit);
  return showGeneralDialog<T>(
    context: context,
    useRootNavigator: useRootNavigator,
    barrierDismissible: barrierDismissible,
    barrierLabel: barrierLabel ?? '关闭对话框',
    barrierColor: Colors.black54,
    transitionDuration: window,
    transitionBuilder: (context, animation, secondary, child) {
      if (window == Duration.zero) return child;
      final isReverse = animation.status == AnimationStatus.reverse;
      final curve = isReverse
          ? MaoExitCurve(window: window, motion: exit)
          : MaoMotion.standard;
      final opacity = animation.drive(CurveTween(curve: curve));
      final scale = animation.drive(
        Tween<double>(begin: 0.96, end: 1.0).chain(CurveTween(curve: curve)),
      );
      return FadeTransition(
        opacity: opacity,
        child: ScaleTransition(
          scale: scale,
          child: child,
        ),
      );
    },
    pageBuilder: (dialogCtx, _, __) => builder(dialogCtx),
  );
}

/// 对话框容器：12 圆角 + 发丝边（与 [MJSheet] 同一视觉语言）。
class MJDialog extends StatelessWidget {
  const MJDialog({
    super.key,
    required this.title,
    required this.content,
    this.actions = const [],
  });

  final String title;
  final Widget content;
  final List<Widget> actions;

  static Future<T?> show<T>(
    BuildContext context, {
    required String title,
    required Widget content,
    List<Widget> actions = const [],
  }) {
    // 弹窗进出场统一：默认 200ms zoom 不走 MaoMotion——改「淡入 + 0.98→1
    // 微放大」落定，进 MaoMotion.normal / 出 MaoMotion.exit。
    final window = MaoMotion.effective(context, MaoMotion.normal);
    final exit = MaoMotion.effective(context, MaoMotion.exit);
    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: title,
      transitionDuration: window,
      transitionBuilder: (context, animation, secondary, child) {
        // 用无状态 CurveTween 替代在 transitionBuilder 内反复 new CurvedAnimation，
        // 避免每帧向 route.animation 注册不释放的状态监听器。
        final isReverse = animation.status == AnimationStatus.reverse;
        final curve = isReverse
            ? (window == Duration.zero
                ? MaoMotion.standard
                : MaoExitCurve(window: window, motion: exit))
            : MaoMotion.standard;
        final opacity = animation.drive(CurveTween(curve: curve));
        final scale = animation.drive(
          Tween<double>(begin: 0.98, end: 1).chain(CurveTween(curve: curve)),
        );
        return FadeTransition(
          opacity: opacity,
          child: ScaleTransition(
            scale: scale,
            child: child,
          ),
        );
      },
      pageBuilder: (dialogCtx, animation, secondary) =>
          MJDialog(title: title, content: content, actions: actions),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Dialog(
      backgroundColor: ac.surface,
      elevation: 0,
      insetPadding: const EdgeInsets.all(MaoSpace.lg),
      shape: RoundedRectangleBorder(
        borderRadius: ac.isTelemetry
            ? BorderRadius.circular(24)
            : MaoRadius.largeBorder,
        side: BorderSide(color: ac.border, width: MaoLine.width),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(MaoSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title,
                  style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
              const SizedBox(height: MaoSpace.sm),
              Flexible(
                child: SingleChildScrollView(child: content),
              ),
              if (actions.isNotEmpty) ...[
                const SizedBox(height: MaoSpace.lg),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: MaoSpace.xs,
                  runSpacing: MaoSpace.xs,
                  children: actions,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 横向工具栏（批注工具条等）：发丝边容器 + 可滚动内容。
class MJToolbar extends StatelessWidget {
  const MJToolbar({
    super.key,
    required this.children,
    this.padding,
  });

  final List<Widget> children;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: ac.surface,
        border: Border.all(color: ac.border, width: MaoLine.width),
        borderRadius: ac.isTelemetry
            ? BorderRadius.circular(14)
            : MaoRadius.controlBorder,
      ),
      padding: padding ??
          const EdgeInsets.symmetric(
              horizontal: MaoSpace.xs, vertical: MaoSpace.xs - 2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 断点续刷
// ════════════════════════════════════════════════════════════

/// 断点续刷卡：有未完成会话时出现在「首页」与「开始」页顶部。
///
/// 首页是用户回来第一眼看到的屏幕，「上次刷到一半」的入口必须在这里；
/// 「开始」页则是主动去做题时才进。两处必须长得一样，所以收进组件库，
/// 而不是各页自己拼一份（此前首页漏掉这个入口就是因为只写在了开始页）。
class MJResumeCard extends StatelessWidget {
  const MJResumeCard(
      {super.key, required this.session, required this.answered, this.onTap});

  /// 未完成会话。
  final QuizSession session;

  /// 该会话已作答题数。
  final int answered;

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final modeLabel = switch (session.mode) {
      'error_review' => '错题复习',
      'kp_review' => '知识点复习',
      'recent_24h_review' => '近 24h 错题速刷',
      'sequential' => '循序渐进',
      _ => '刷题',
    };
    return MJSurface(
      accentEdge: true,
      onTap: onTap,
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Row(
        children: [
          Icon(Icons.play_circle_outline, color: ac.accent, size: 22),
          const SizedBox(width: MaoSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('继续上次刷题',
                    style: MaoType.h3Style.copyWith(
                        fontWeight: FontWeight.w600, color: ac.textPrimary)),
                const SizedBox(height: 2),
                Text(
                  '已答 $answered/${session.totalQuestions} 题 · $modeLabel',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right_sharp, size: 16, color: ac.textTertiary),
        ],
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════
// 后台导入任务
// ════════════════════════════════════════════════════════════

/// 后台导入任务的 UI 层控制位。
///
/// 「取消」现在会同时置 [AppState.cancelActiveImport] 的令牌：解析侧停止
/// 后续请求/页，任务会很快走到终态并释放导入互斥。本类只负责 UI 语义
/// （进度卡隐藏、完成提示与解析结果丢弃）——首页/开始页/导入页/主壳共读
/// 这一位，新任务开始时必须复位。
class MJImportTask {
  const MJImportTask._();

  /// 用户已放弃当前导入任务：进度卡隐藏、完成提示与解析结果直接丢弃。
  static bool discarded = false;
}

/// 后台导入任务卡：首页/开始页/导入页共用同一张脸
/// （进度 + 阶段文案 + 取消），不再各画一套。
class MJTaskCard extends StatelessWidget {
  const MJTaskCard({
    super.key,
    required this.progress,
    required this.status,
    this.onCancel,
  });

  /// 任务进度 0..1
  final double progress;

  /// `AppState.importStatus` 原文（阶段文案由它映射，不依赖应用层改动）
  final String status;

  /// 取消（放弃本次导入结果）；null 表示此入口不可取消
  final VoidCallback? onCancel;

  /// 文档解析的三阶段管线：PDF 先抽图文，再 AI 解析，最后待预览确认。
  /// 阶段文案直接呈现这条管线，用户能预判「进行到哪、下一步是什么」。
  static const List<String> _stages = [
    '1/3 提取图文',
    '2/3 AI 解析',
    '3/3 待预览',
  ];

  /// 从状态原文映射当前阶段；-1 = 非文档解析流程（JSON/示例直导入），
  /// 只显状态原文。
  static int _stageOf(String status) {
    if (status.contains('解析完成') || status.contains('预览')) return 2;
    if (status.contains('解析失败')) return -1;
    if (status.contains('提取')) return 0;
    if (status.contains('解析') || status.contains('AI')) return 1;
    return -1;
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final pct = progress.clamp(0.0, 1.0);
    final stage = _stageOf(status);
    return MJSurface(
      accentEdge: true,
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 24,
                child: MaoLinearIndeterminate(height: 3),
              ),
              const SizedBox(width: MaoSpace.xs),
              Expanded(
                child: Text('正在导入题库，可先去做别的',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.h3Style.copyWith(
                        fontWeight: FontWeight.w600, color: ac.textPrimary)),
              ),
              MaoNumber('${(pct * 100).toInt()}',
                  size: MaoType.h3, weight: FontWeight.w600),
              Text('%',
                  style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
            ],
          ),
          const SizedBox(height: MaoSpace.xs),
          MJProgress(value: pct),
          const SizedBox(height: MaoSpace.xs),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (stage >= 0) ...[
                      _TaskStageLine(current: stage),
                      const SizedBox(height: MaoSpace.xxs),
                    ],
                    Text(status,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary)),
                  ],
                ),
              ),
              if (onCancel != null) ...[
                const SizedBox(width: MaoSpace.xs),
                MJButton(
                  label: '取消',
                  kind: MJButtonKind.ghost,
                  dense: true,
                  onPressed: onCancel,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// 三阶段管线指示：当前阶段用强调色，其余弱化（只报进度，不报装饰）。
class _TaskStageLine extends StatelessWidget {
  const _TaskStageLine({required this.current});

  final int current;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final spans = <TextSpan>[];
    for (var i = 0; i < MJTaskCard._stages.length; i++) {
      if (i > 0) {
        spans.add(TextSpan(
            text: ' → ',
            style: MaoType.microStyle.copyWith(color: ac.textTertiary)));
      }
      spans.add(TextSpan(
        text: MJTaskCard._stages[i],
        style: MaoType.microStyle.copyWith(
          color: i == current ? ac.accent : ac.textTertiary,
          fontWeight: i == current ? FontWeight.w600 : FontWeight.w500,
        ),
      ));
    }
    return Text.rich(TextSpan(children: spans),
        maxLines: 1, overflow: TextOverflow.ellipsis);
  }
}

// ════════════════════════════════════════════════════════════
// Mao Motion 3.0 · 活字落墨原语（Ink Wipe / Vernier / Stamp）
// ════════════════════════════════════════════════════════════

class _MaoSkeletonSweepPainter extends CustomPainter {
  _MaoSkeletonSweepPainter({
    required this.animation,
    required this.base,
    required this.highlight,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color base;
  final Color highlight;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = base);

    final t = animation.value;
    final bandW = math.max(28.0, size.width * 0.34);
    final cx = -bandW + (size.width + bandW * 2) * t;
    final shaderRect = Rect.fromLTWH(cx - bandW / 2, 0, bandW, size.height);
    final paint = Paint()
      ..shader = LinearGradient(
        colors: [
          highlight.withOpacity(0),
          highlight,
          highlight.withOpacity(0),
        ],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(shaderRect);
    canvas.save();
    canvas.clipRect(rect);
    canvas.drawRect(shaderRect, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MaoSkeletonSweepPainter oldDelegate) =>
      oldDelegate.base != base || oldDelegate.highlight != highlight;
}

/// 精密游标等待条：替代 Material 圆形旋转圈。
/// 1px 浅底轨道 + 强调红游标块平滑往复扫过；减弱动态时静止居中。
class MaoLinearIndeterminate extends StatefulWidget {
  const MaoLinearIndeterminate({
    super.key,
    this.width,
    this.height = 2,
    this.color,
    this.trackColor,
  });

  final double? width;
  final double height;
  final Color? color;
  final Color? trackColor;

  @override
  State<MaoLinearIndeterminate> createState() => _MaoLinearIndeterminateState();
}

class _MaoLinearIndeterminateState extends State<MaoLinearIndeterminate>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: MaoMotion.skeleton,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _c.duration = MaoMotion.effective(context, MaoMotion.skeleton);
    if (MaoMotion.reduced(context)) {
      _c.stop();
      _c.value = 0.5;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _MaoIndeterminatePainter(
            animation: _c,
            color: widget.color ?? ac.accent,
            trackColor: widget.trackColor ?? ac.border,
            reduced: MaoMotion.reduced(context),
          ),
        ),
      ),
    );
  }
}

class _MaoIndeterminatePainter extends CustomPainter {
  _MaoIndeterminatePainter({
    required this.animation,
    required this.color,
    required this.trackColor,
    required this.reduced,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color color;
  final Color trackColor;
  final bool reduced;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = trackColor);
    final barW = math.max(6.0, size.width * 0.30);
    final double x;
    if (reduced) {
      x = (size.width - barW) / 2;
    } else {
      // 三角波 + 游标缓动：往复掠过，两端轻刹
      final raw = animation.value * 2;
      final pingPong = raw <= 1 ? raw : 2 - raw;
      final eased = Curves.easeInOutCubic.transform(pingPong.clamp(0.0, 1.0));
      x = eased * (size.width - barW);
    }
    canvas.drawRect(
      Rect.fromLTWH(x, 0, barW, size.height),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_MaoIndeterminatePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.reduced != reduced;
}

/// 落墨细线 / 红边生长原语（Ink Wipe）：
/// 按 [axis] 从 0 揭露到 1；当 [reveal] 为 false 时收起为 0。
/// 减弱动态时直接处于终态。
class MaoInkLine extends StatelessWidget {
  const MaoInkLine({
    super.key,
    this.axis = Axis.horizontal,
    this.thickness = MaoLine.width,
    this.color,
    this.alignment = Alignment.centerLeft,
    this.duration = MaoMotion.inkWipe,
    this.reveal = true,
  });

  final Axis axis;
  final double thickness;
  final Color? color;
  final AlignmentGeometry alignment;
  final Duration duration;
  final bool reveal;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final target = reveal ? 1.0 : 0.0;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: reveal ? 0.0 : 1.0, end: target),
      duration: MaoMotion.effective(context, duration),
      curve: MaoMotion.inkCurve,
      builder: (context, t, _) {
        final v = t.clamp(0.0, 1.0);
        return Align(
          alignment: alignment,
          child: FractionallySizedBox(
            widthFactor: axis == Axis.horizontal ? v : null,
            heightFactor: axis == Axis.vertical ? v : null,
            child: SizedBox(
              width: axis == Axis.vertical ? thickness : double.infinity,
              height: axis == Axis.horizontal ? thickness : double.infinity,
              child: ColoredBox(color: color ?? ac.textPrimary),
            ),
          ),
        );
      },
    );
  }
}

/// 批改勾/叉路径绘制（Stamp Check）：
/// 用 PathMetric 顺序画出利落折线勾或交叉叉，替代瞬间出现的静态图标。
class MaoStampMark extends StatelessWidget {
  const MaoStampMark({
    super.key,
    required this.isCheck,
    required this.color,
    this.size = 13,
    this.strokeWidth = 1.9,
    this.duration = MaoMotion.stateChange,
  });

  /// true = 勾（✓），false = 叉（×）
  final bool isCheck;
  final Color color;
  final double size;
  final double strokeWidth;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final reduced = MaoMotion.reduced(context);
    return TweenAnimationBuilder<double>(
      key: ValueKey(isCheck),
      tween: Tween<double>(begin: reduced ? 1.0 : 0.0, end: 1.0),
      duration: MaoMotion.effective(context, duration),
      curve: MaoMotion.mechanical,
      builder: (context, t, _) => SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _MaoStampMarkPainter(
            isCheck: isCheck,
            progress: t.clamp(0.0, 1.0),
            color: color,
            strokeWidth: strokeWidth,
          ),
        ),
      ),
    );
  }
}

class _MaoStampMarkPainter extends CustomPainter {
  const _MaoStampMarkPainter({
    required this.isCheck,
    required this.progress,
    required this.color,
    required this.strokeWidth,
  });

  final bool isCheck;
  final double progress;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0 || size.isEmpty) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.square
      ..strokeJoin = StrokeJoin.miter;

    if (isCheck) {
      final path = Path()
        ..moveTo(size.width * 0.16, size.height * 0.52)
        ..lineTo(size.width * 0.42, size.height * 0.78)
        ..lineTo(size.width * 0.86, size.height * 0.24);
      _drawPartial(canvas, path, progress, paint);
    } else {
      final p1 = Path()
        ..moveTo(size.width * 0.22, size.height * 0.22)
        ..lineTo(size.width * 0.78, size.height * 0.78);
      final p2 = Path()
        ..moveTo(size.width * 0.78, size.height * 0.22)
        ..lineTo(size.width * 0.22, size.height * 0.78);
      final t1 = (progress / 0.55).clamp(0.0, 1.0);
      final t2 = ((progress - 0.35) / 0.65).clamp(0.0, 1.0);
      if (t1 > 0) _drawPartial(canvas, p1, t1, paint);
      if (t2 > 0) _drawPartial(canvas, p2, t2, paint);
    }
  }

  void _drawPartial(Canvas canvas, Path path, double t, Paint paint) {
    for (final metric in path.computeMetrics()) {
      final len = metric.length * t;
      if (len > 0) {
        canvas.drawPath(metric.extractPath(0, len), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_MaoStampMarkPainter old) =>
      old.isCheck != isCheck ||
      old.progress != progress ||
      old.color != color ||
      old.strokeWidth != strokeWidth;
}

/// 克制水平阻尼微震（错题作答顿挫感）：
/// 当 [shakeKey] 变为非空且与上次不同时触发一次 ±[amplitude]px 衰减震动。
/// 减弱动态时不震动。
class MaoShake extends StatefulWidget {
  const MaoShake({
    super.key,
    required this.shakeKey,
    required this.child,
    this.amplitude = 4.0,
    this.duration = const Duration(milliseconds: 180),
  });

  final Object? shakeKey;
  final Widget child;
  final double amplitude;
  final Duration duration;

  @override
  State<MaoShake> createState() => _MaoShakeState();
}

class _MaoShakeState extends State<MaoShake>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.duration,
  );

  @override
  void didUpdateWidget(covariant MaoShake oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.shakeKey != null && widget.shakeKey != oldWidget.shakeKey) {
      if (MaoMotion.reduced(context)) return;
      _c.duration = MaoMotion.effective(context, widget.duration);
      _c.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      child: widget.child,
      builder: (context, child) {
        final t = _c.value;
        if (t <= 0 || t >= 1) return child!;
        // 2 个周期的衰减正弦波，收尾自然归零
        final dx = math.sin(t * math.pi * 4) * (1 - t) * widget.amplitude;
        return Transform.translate(offset: Offset(dx, 0), child: child);
      },
    );
  }
}

/// AI 流式输出末尾闪烁方块光标（印刷终端质感）。
class MaoBlinkCursor extends StatefulWidget {
  const MaoBlinkCursor({
    super.key,
    this.width = 6,
    this.height = 13,
    this.color,
  });

  final double width;
  final double height;
  final Color? color;

  @override
  State<MaoBlinkCursor> createState() => _MaoBlinkCursorState();
}

class _MaoBlinkCursorState extends State<MaoBlinkCursor>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 520),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MaoMotion.reduced(context)) {
      _c.stop();
      _c.value = 1;
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return FadeTransition(
      opacity: Tween<double>(begin: 0.2, end: 1.0).animate(_c),
      child: Container(
        width: widget.width,
        height: widget.height,
        color: widget.color ?? ac.accent,
      ),
    );
  }
}

/// 温暖纸品风格专属：单色细线猫卷纸页简笔画（空态/纸品装饰用）。
/// 保持 0 圆角几何语感与 1.4px 细线笔触，不破坏整体克制基调。
class MaoPaperCatMark extends StatelessWidget {
  const MaoPaperCatMark({
    super.key,
    this.size = 54,
    required this.color,
    required this.accent,
  });

  final double size;
  final Color color;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _MaoPaperCatPainter(color: color, accent: accent),
      ),
    );
  }
}

class _MaoPaperCatPainter extends CustomPainter {
  const _MaoPaperCatPainter({required this.color, required this.accent});

  final Color color;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 54.0;
    canvas.save();
    canvas.scale(s);

    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.square
      ..strokeJoin = StrokeJoin.miter;

    // 纸页轮廓 + 猫耳顶边 + 右下折角
    final sheet = Path()
      ..moveTo(10, 14)
      ..lineTo(10, 6)
      ..lineTo(20, 13)
      ..lineTo(34, 13)
      ..lineTo(44, 6)
      ..lineTo(44, 38)
      ..lineTo(36, 46)
      ..lineTo(10, 46)
      ..close();
    canvas.drawPath(sheet, line);

    // 折角线
    final fold = Path()
      ..moveTo(36, 46)
      ..lineTo(36, 38)
      ..lineTo(44, 38);
    canvas.drawPath(fold, line);

    // 眯眼两条横线 + 小尖嘴
    canvas.drawLine(const Offset(18, 22), const Offset(23, 22), line);
    canvas.drawLine(const Offset(31, 22), const Offset(36, 22), line);
    final mouth = Path()
      ..moveTo(25, 26)
      ..lineTo(27, 28)
      ..lineTo(29, 26);
    canvas.drawPath(mouth, line);

    // 卷面两道轻横线 + 一点朱砂标记点
    final softLine = Paint()
      ..color = color.withOpacity(0.45)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.square;
    canvas.drawLine(const Offset(16, 34), const Offset(31, 34), softLine);
    canvas.drawLine(const Offset(16, 39), const Offset(26, 39), softLine);
    canvas.drawRect(
      const Rect.fromLTWH(38, 10, 3, 3),
      Paint()..color = accent,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(_MaoPaperCatPainter old) =>
      old.color != color || old.accent != accent;
}
