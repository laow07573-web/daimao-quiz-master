import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// 猫卷设计令牌「Mao Des 2.0 · 精密暗色」
//
// 设计取向：Linear / Vercel 式的精密与克制。
//   · 画布分层靠「明度差 + 1px 发丝描边」表达，不用大阴影
//   · 圆角收紧，控件方正利落
//   · 字阶紧凑、大字号带负字距；数字一律等宽（tabular figures）对齐
//   · 动效短促干脆（120/180/260ms）
//
// 唯一取值来源：页面与组件禁止再写散落的字面量（如 `fontSize: 12.5`、
// `EdgeInsets.all(13)`、各不相同的 `BorderRadius.circular(N)`），一律引用
// `MaoType` / `MaoSpace` / `MaoRadius` / `MaoShadow` / `MaoMotion` / `MaoLine`。

// ============================================================
// 1. 字阶（7 级，基准 14）
// ============================================================

/// 字阶：字号从大到小，正文基准 14。
///
/// 大字号（display/h1/h2）带轻微负字距——这是"精密"观感的关键：
/// 字号越大，字距越紧，视觉上更整、更像工程界面而非网页。
class MaoType {
  const MaoType._();

  /// 超大数字（仪表盘数值、正确率）
  static const double display = 56;

  /// 首屏巨字（瑞士版式的"标题极大"）——只用于首页问候与页面头的视觉主角
  static const double hero = 72;

  /// 页面级标题
  static const double h1 = 30;

  /// 区块标题
  static const double h2 = 20;

  /// 卡片标题 / 列表主文字（比正文高一级：与 body 同为 14 时层级只剩字重）
  static const double h3 = 15;

  /// 正文（主力字号）
  static const double body = 13.5;

  /// 次要说明
  static const double caption = 11;

  /// 标签 / 极小文字
  static const double micro = 10;

  /// 正文行高（1.7 倍，长读舒适；瑞士版式正文小、行距松）
  static const double bodyHeight = 1.7;

  /// 标题行高
  static const double titleHeight = 1.25;

  /// 大数字行高（紧凑）
  static const double displayHeight = 1.0;

  // ---- 字距（负值收紧）----

  /// 超大数字字距
  static const double displaySpacing = -2.4;

  /// 页面标题字距
  static const double h1Spacing = -1.2;

  /// 区块标题字距
  static const double h2Spacing = -0.4;

  /// 标签类文字的疏字距（全大写英文/小标题用）
  static const double labelSpacing = 1.4;

  // ---- 等宽数字：所有统计数值必须用它，保证数位对齐 ----

  /// 等宽数字特性（0/1/2 宽度一致，数值列不跳动）
  static const List<FontFeature> tabular = [FontFeature.tabularFigures()];

  // ---- 常用组合（省去页面反复拼 TextStyle）----

  /// 超大数字（等宽）
  static const TextStyle displayStyle = TextStyle(
      fontSize: display,
      fontWeight: FontWeight.w600,
      height: displayHeight,
      letterSpacing: displaySpacing,
      fontFeatures: tabular);

  /// 页面标题
  static const TextStyle h1Style = TextStyle(
      fontSize: h1,
      fontWeight: FontWeight.w600,
      height: 1.06,
      letterSpacing: h1Spacing);

  /// 首页巨字（瑞士版式的视觉主角，左对齐、负字距）
  static const TextStyle heroStyle = TextStyle(
      fontSize: hero,
      fontWeight: FontWeight.w600,
      height: 0.98,
      letterSpacing: -3.2);

  /// 区块标题
  static const TextStyle h2Style = TextStyle(
      fontSize: h2,
      fontWeight: FontWeight.w600,
      height: titleHeight,
      letterSpacing: h2Spacing);

  /// 卡片标题
  static const TextStyle h3Style =
      TextStyle(fontSize: h3, fontWeight: FontWeight.w600, height: titleHeight);

  /// 正文
  static const TextStyle bodyStyle = TextStyle(
      fontSize: body, fontWeight: FontWeight.w400, height: bodyHeight);

  /// 次要说明
  static const TextStyle captionStyle =
      TextStyle(fontSize: caption, fontWeight: FontWeight.w400, height: 1.5);

  /// 标签
  static const TextStyle microStyle =
      TextStyle(fontSize: micro, fontWeight: FontWeight.w500, height: 1.4);

  /// 小标题式标签（疏字距，用于分组眉题「本周战绩」等）
  static const TextStyle eyebrowStyle = TextStyle(
      fontSize: micro,
      fontWeight: FontWeight.w600,
      height: 1.3,
      letterSpacing: labelSpacing);

  /// 统计数值（等宽，随字号传入）
  static TextStyle number(double size, {FontWeight weight = FontWeight.w600}) =>
      TextStyle(
          fontSize: size,
          fontWeight: weight,
          height: 1.15,
          letterSpacing: -0.3,
          fontFeatures: tabular);
}

// ============================================================
// 2. 间距（4pt 栅格）
// ============================================================

/// 间距栅格：一切外边距/内边距/间隔只允许取这 7 档。
class MaoSpace {
  const MaoSpace._();

  static const double xxs = 4;
  static const double xs = 8;
  static const double sm = 12;
  static const double md = 16;
  static const double lg = 20;
  static const double xl = 24;
  static const double xxl = 32;

  /// 页面左右边距
  static const double page = md;

  /// 卡片内边距
  static const double card = md;

  /// 区块之间的纵向间距
  static const double section = md;

  /// 列表条目之间的间距
  static const double item = sm;

  /// 发丝间隔（分隔线两侧的最小呼吸）
  static const double hair = 2;

  // 常用 EdgeInsets 预设
  static const EdgeInsets pagePadding = EdgeInsets.all(page);
  static const EdgeInsets cardPadding = EdgeInsets.all(card);
  static const EdgeInsets cardPaddingLoose =
      EdgeInsets.symmetric(horizontal: md, vertical: lg);
}

/// 桌面（宽屏）版式常量：只在窗口宽度 ≥ 840dp 的形态里使用。
///
/// 桌面与手机的差别不是"把手机拉宽"，而是**可用空间的分层方式变了**：
/// 手机靠滚动逐屏呈现，桌面可以一屏内并置导航与内容。所以这里单独定义
/// 一组常量，而不是在页面里散写 `1200`、`16` 这类字面量。
class MaoDesktop {
  const MaoDesktop._();

  /// 左侧导航宽度：232 = 2 个网格栏 + 1 个槽（88×2+24≈200，留 32 内边）。
  static const double railWidth = 232;

  /// 内容区最大宽度：12 栏 × 88 + 11 槽 × 24 = 1320。
  static const double contentMaxWidth = 1320;

  /// 页面左右内边距
  static const double pageGutter = 48;

  /// 卡片/网格间距（= 网格槽宽，保证所有间距都落在网格线上）
  static const double gap = 24;

  /// 题库网格单格最大宽度：决定宽屏列数（1320 下 4 列）。
  static const double gridTileMaxWidth = 396;

  /// 题库网格单格高度
  static const double gridTileHeight = 104;
}

/// 书架工作台（v1.31 首页）：顶部导航 + 左侧书架 + 流式主区。
/// 与 [MaoDesktop] 的 232/1320 旧桌面版式并存，只在首页工作台使用。
class MaoWorkbench {
  const MaoWorkbench._();

  /// 顶部导航高度
  static const double topBarHeight = 64;

  /// 左侧书架宽度（窄桌面收窄）
  static const double shelfWidth = 288;
  static const double shelfWidthCompact = 236;

  /// 主区最大宽度：1920 下仍留出纸面呼吸，不无限拉宽
  static const double maxWidth = 1760;

  /// 页面左右边距
  static const double gutter = 32;
  static const double compactGutter = 24;

  /// 书架与主区之间的槽宽
  static const double gap = 32;

  /// 宽屏主区断点（低于此值书架/主区上下堆叠；扣除左右 2×24dp 留白后，
  /// 850 对应窗口 ≥ 900dp 即进入左右并排，覆盖半屏桌面与平板横屏）
  static const double stackBreakpoint = 850;
}

/// 12 栏模块化网格：瑞士国际主义的地基。
///
/// 内容区宽 [contentMaxWidth]（1320）→ 每栏
/// `(1320 − 11×24) / 12 = 88`。页面里任何"两栏并置""三栏并置"
/// 都应取 [span] 而不是随手 `Expanded(flex:)`——flex 会让
/// 栏宽随窗口漂移，而网格要求栏宽恒定、只改变留白。
class MaoGrid {
  const MaoGrid._();

  /// 栏数
  static const int columns = 12;

  /// 槽宽（栏与栏之间）
  static const double gutter = MaoDesktop.gap;

  /// 单栏宽度（内容宽 1320 时 = 88）
  static double columnWidth(double contentWidth) =>
      (contentWidth - gutter * (columns - 1)) / columns;

  /// 跨 [n] 栏的宽度（含中间槽）
  static double span(double contentWidth, int n) =>
      columnWidth(contentWidth) * n + gutter * (n - 1);

  /// 内容区左右外边距（窄屏退化为常规页边距）
  static EdgeInsets pagePadding(bool wide) => EdgeInsets.symmetric(
        horizontal: wide ? MaoDesktop.pageGutter : MaoSpace.md,
      );
}

// ============================================================
// 3. 圆角（收紧，精密感）
// ============================================================

/// 圆角体系：瑞士国际主义 = 无圆角。所有面板、按钮、标签都是直角；
/// 需要"圆"的地方只有状态点与头像，直接写 `BorderRadius.circular(999)`。
/// 保留这组常量是为了让调用点不必改动——取值统一为 0。
class MaoRadius {
  const MaoRadius._();

  /// 标签、小徽标
  static const double chip = 0;

  /// 小控件（缩略图、进度条槽、色板）
  static const double small = 0;

  /// 按钮、输入框
  static const double control = 0;

  /// 卡片
  static const double card = 0;

  /// 大容器、弹窗、底部弹层
  static const double large = 0;

  /// 胶囊（999 视为全圆）
  static const double pill = 999;

  static const BorderRadius chipBorder =
      BorderRadius.all(Radius.circular(chip));
  static const BorderRadius smallBorder =
      BorderRadius.all(Radius.circular(small));
  static const BorderRadius controlBorder =
      BorderRadius.all(Radius.circular(control));
  static const BorderRadius cardBorder =
      BorderRadius.all(Radius.circular(card));
  static const BorderRadius largeBorder =
      BorderRadius.all(Radius.circular(large));
}

// ============================================================
// 4. 层次（发丝描边为主，阴影极轻）
// ============================================================

/// 遮罩：引导 / 模态背后的压暗层。
///
/// 用中性黑而不是画布色——画布色在浅色主题里等于「白色蒙版」，
/// 压暗几乎看不见；而互动式引导恰恰要靠「洞内外的明暗差」把目标托出来。
class MaoScrim {
  MaoScrim._();

  /// 互动式引导遮罩（约 70% 黑，明暗主题通用：暗色下四周沉到近纯黑，
  /// 高亮洞成为屏幕上唯一亮着的地方）
  static const Color guide = Color(0xB3000000);

  /// 模态弹层/对话框/侧边抽屉统一压暗遮罩（约 42% 黑）
  static const Color modal = Color(0x6B000000);
}

/// 层次模型：瑞士版式**只用平涂与细线**——没有阴影、没有渐变。
/// 层级靠 1px 细线 + 墨色块（ink block）表达。浮层用粗边框，
/// 这里的阴影全部置空，调用点保留不变（画上去也是透明的）。
class MaoShadow {
  const MaoShadow._();

  /// L1 卡片：瑞士版式无阴影
  static const List<BoxShadow> level1 = [];

  /// L2 悬浮元素 / 底部栏
  static const List<BoxShadow> level2 = [];

  /// L3 弹窗 / 浮层（用边框代替投影）
  static const List<BoxShadow> level3 = [];

  /// 描边宽度（hairline）。线宽只有一个出处：[MaoLine.width]。
  /// @deprecated 直接用 MaoLine.width；调用点迁移完后删掉这个别名。
  static const double hairline = MaoLine.width;
}

// ============================================================
// 5. 发丝线与分隔
// ============================================================

/// 线：精密界面里 1px 承担了大部分分隔工作。
class MaoLine {
  const MaoLine._();

  /// 标准发丝线宽度
  static const double width = 1;

  /// 进度条 / 指示条高度
  static const double barHeight = 3;

  /// 强调侧条宽度（区块标题左侧竖条）
  static const double accentBarWidth = 2;
}

// ============================================================
// 6. 动效（短促干脆）
// ============================================================

/// 动效时长与曲线：精密界面的动作应"快而不飘"，像仪表指针——
/// 只在状态真的变化时动，动就一次落定。三档时长各有适用面：
/// [fast] 状态色变 / [normal] 组件过渡 / [slow] 转场落位；
/// 出场一律用 [exit]（快于进场，层是"落定"不是"飘走"）。
/// 全站禁止散落时长字面量，一律引用本类。
class MaoMotion {
  const MaoMotion._();

  // ════════════════════════════════════════════════════════════
  // 时长：按「运动语义」分层，而不是按大小命名
  // ════════════════════════════════════════════════════════════
  //
  // 2026-10-09 重新设计。旧命名（fast/normal/slow）只表达"多长"，
  // 用起来全凭感觉：180ms 到底是微交互还是内容切换？没人说得清，
  // 于是同一个交互在不同页面用不同时长。
  //
  // 现在按**层级**命名：运动的"块"越大、离手指越远，时长越长。
  // 选时长时先问自己「这是哪一层」，而不是「我想要多快」。
  //
  //   L0 手指直接反馈  → tap          （几乎无延迟）
  //   L1 元素状态变化  → stateChange  （颜色/描边/开关）
  //   L2 页面内换内容  → contentSwap  （列表/排行/标签内容）
  //   L3 浮层与整块    → overlay      （弹层/对话框/大块淡入）
  //   P1 一级页面      → primaryPage  （底部导航 Tab）
  //   P2 二级及以下    → nestedPage   （从一级页面 push 进去）
  //   OUT 任何层退出    → exit         （必须快于它的进场）

  /// L0 直接反馈：按压、悬停、印章压实。手指下的回应必须几乎无延迟。
  static const Duration tap = Duration(milliseconds: 80);

  /// 桌面悬停反馈：严格落在 90–120ms 区间，仅用于颜色/透明度/描边过渡。
  static const Duration hover = Duration(milliseconds: 100);

  /// L1 状态变化：颜色、描边、开关、选中态、勾叉印记。
  static const Duration stateChange = Duration(milliseconds: 130);

  /// L1.5 游标滑移：分段控件滑块、顶栏/底栏游标跨项滑动（Mao Motion 3.0）。
  static const Duration vernier = Duration(milliseconds: 200);

  /// L2 内容替换：同一页内换内容（列表换数据、排行换维度、切题）。
  static const Duration contentSwap = Duration(milliseconds: 180);

  /// L2.5 落墨裁切：发丝线展开、4px 红边生长、批注栏揭露（Mao Motion 3.0）。
  static const Duration inkWipe = Duration(milliseconds: 240);

  /// L3 容器进出：底部弹层、对话框、整块淡入。
  static const Duration overlay = Duration(milliseconds: 260);

  /// 出场：任何层的退出都快于自己的进场（层是「落定」不是「飘走」）。
  static const Duration exit = Duration(milliseconds: 130);

  /// 读数滚动（首页/概览/结算数字）：快启长刹，让数字有清晰的制动感。
  static const Duration readout = Duration(milliseconds: 580);

  /// 灵动档：启动编排 / 结算仪式 / 柱状生长。
  static const Duration flourish = Duration(milliseconds: 540);

  /// 一级 Tab 切换：与游标同步落位，短于二级页。
  static const Duration tabSwitch = Duration(milliseconds: 190);

  /// 骨架扫光周期：单向斜掠扫光，比整体呼吸更静谧精密。
  static const Duration skeleton = Duration(milliseconds: 1200);

  /// 页面层级过渡时长（2026-10-09 用户定义 + 要求）。
  ///
  /// 用户定义：
  /// - **一级页面** = 进入应用后不需要操作、或只操作一步就能切换到的页面
  ///   （即底部导航的四个 Tab）；一级与一级之间的切换要求「在较短的等待时间中
  ///   用极为流畅的动画作为过渡」。
  /// - **二级及以下** = 在一级页面上再操作一步才能看到的页面，以此类推。
  ///   二级及以下的过渡「不需要在太短的时间内完成」，时长取一级的
  ///   **1.5~2.5 倍**。
  ///
  /// 取值：[primaryPage] = 160ms（短、干脆）；[nestedPage] = 320ms
  /// （= primaryPage × 2.0，落在 1.5~2.5 倍区间内）。改这两个值前先确认
  /// 倍数关系仍成立，否则就违反了用户定的层级节奏。
  static const Duration primaryPage = Duration(milliseconds: 160);
  static const Duration nestedPage = Duration(milliseconds: 320);

  /// 轻提示（SnackBar）的停留时长。
  ///
  /// 2026-10-09 用户要求：「圈出的提示需要在 2s 内消散」——框架默认 4 秒太长，
  /// 一条「先勾选要刷的题库」挡住视线又不解决问题。
  ///
  /// 取 1.5s 而不是 2s：`duration` 只是**停留**时间，从出现到彻底移出画面还要
  /// 加入场与退场动画（各约 250ms）。实测 duration=2s 时总存活 2650ms，超出
  /// 用户要求；1.5s 时约 2.0s 正好落在「2 秒内消散」。
  /// 另外切页面时会主动清掉（见 MainShell._select 与开始页的导航辅助）。
  static const Duration toast = Duration(milliseconds: 1500);

  /// 兼容别名（迁移期保留，新代码请用上面的语义名）
  static const Duration fast = stateChange;
  static const Duration normal = contentSwap;
  static const Duration slow = overlay;

  /// 按页面层级取转场时长：1 = 一级（Tab 之间），≥2 = 二级及以下。
  ///
  /// 三级及以下刻意**不再递增**：每深一层就更慢会让人越点越拖，
  /// 用户只约束了「二级及以下 = 一级的 1.5~2.5 倍」，这里统一取 nestedPage。
  static Duration pageForDepth(int depth) =>
      depth <= 1 ? primaryPage : nestedPage;

  /// 列表/卡片进场的错落节拍（配 [staggerMax] 限量使用）
  static const Duration stagger = Duration(milliseconds: 36);

  /// 错落进场的条目上限：超过直接显示，防长列表变开幕典礼
  static const int staggerMax = 8;

  // ════════════════════════════════════════════════════════════
  // 曲线：只有三条 + 一条出场，选曲线仍然先问「这是哪一层」
  // ════════════════════════════════════════════════════════════

  /// 机械微动：起速干脆、瞬间落定，用于按压/印章/勾叉（Mao Motion 3.0）
  static const Curve mechanical = Cubic(0.20, 0.00, 0.00, 1.00);

  /// 游标制动：快启长刹、零过冲，用于游标滑块/Tab/数字滚停（Mao Motion 3.0）
  static const Curve vernierCurve = Cubic(0.16, 1.00, 0.30, 1.00);

  /// L0 按压回弹：松手用比按下更柔和的指数衰减尾段（iOS/ColorOS 指尖释放手感）
  static const Duration pressRelease = Duration(milliseconds: 220);

  /// 底部弹层进出场（非对称：进场舒展、出场利落）
  static const Duration sheetEnter = Duration(milliseconds: 300);
  static const Duration sheetExit = Duration(milliseconds: 170);

  /// 对话框进出场
  static const Duration dialogEnter = Duration(milliseconds: 240);
  static const Duration dialogExit = Duration(milliseconds: 140);

  /// 落墨揭露：稳健推进、利落收尾，用于发丝线/红边/页面叠层（Mao Motion 3.0）
  static const Curve inkCurve = Cubic(0.22, 1.00, 0.36, 1.00);

  /// 丝滑减速曲线（Mao Motion 4.2）：软化起速避免首帧掉帧瞬移感，零过冲、长刹丝滑。
  static const Curve fluidOut = Cubic(0.28, 0.94, 0.42, 1.00);

  /// 标准曲线：进入/落定（L0~L2 默认）
  static const Curve standard = inkCurve;

  /// 灵动曲线：起步更快、尾段更长，用于 Tab/大块内容/数字；
  /// 零过冲，避免瑞士版式出现弹簧感。
  static const Curve lively = vernierCurve;

  /// 强调曲线：M3 同款三拐点、零过冲（L3 浮层与页面转场）
  static const Curve emphasized = Curves.easeInOutCubicEmphasized;

  /// 按压缩放反馈曲线（仅配 ≤3% 的缩放微反馈）
  static const Curve press = mechanical;

  /// 出场曲线：加速离场。
  /// 与 [standard] 的「快速起步、缓慢落定」相反——退出应该越走越快，
  /// 否则观感上像是"舍不得走"。
  static const Curve exitCurve = Cubic(0.40, 0.00, 1.00, 1.00);

  /// 系统是否开启了「减弱动态效果」
  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// 尊重系统「减弱动态效果」：开启时返回零时长（照常 setState，只是不演）
  static Duration effective(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}

/// 真实弹簧物理预设（Mao Motion 4.0）：
/// 供跟手拖拽回弹、卡片松手落定等连续手势驱动使用，模拟 iOS / ColorOS 惯性阻尼手感。
class MaoSpring {
  const MaoSpring._();

  /// 利落回弹：高频快稳（阻尼略低于临界但不明显晃动），用于按钮/卡片归位
  static const SpringDescription snappy =
      SpringDescription(mass: 1, stiffness: 520, damping: 32);

  /// 丝滑跟手：标准页面/弹层阻尼
  static const SpringDescription fluid =
      SpringDescription(mass: 1, stiffness: 360, damping: 27);

  /// 舒缓落定：大面积容器与沉降
  static const SpringDescription gentle =
      SpringDescription(mass: 1, stiffness: 260, damping: 25);

  /// 敏捷响应：Tab / 游标 / 拖拽越界回弹
  static const SpringDescription responsive =
      SpringDescription(mass: 1, stiffness: 440, damping: 29);
}

/// 统一触感反馈（仅 iOS / Android 生效，桌面端与测试环境安全静默）。
class MaoHaptics {
  const MaoHaptics._();

  static bool get _supported =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  static void selection() {
    if (!_supported) return;
    try {
      HapticFeedback.selectionClick();
    } catch (_) {}
  }

  static void light() {
    if (!_supported) return;
    try {
      HapticFeedback.lightImpact();
    } catch (_) {}
  }

  static void medium() {
    if (!_supported) return;
    try {
      HapticFeedback.mediumImpact();
    } catch (_) {}
  }

  static void heavy() {
    if (!_supported) return;
    try {
      HapticFeedback.heavyImpact();
    } catch (_) {}
  }
}

/// 全局弹性滚动行为：
/// 移动端启用 iOS/ColorOS 式无水波/无拉伸伪影的柔和回弹物理；桌面端保持克制 Clamping。
class MaoScrollBehavior extends MaterialScrollBehavior {
  const MaoScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    final platform = Theme.of(context).platform;
    if (platform == TargetPlatform.android || platform == TargetPlatform.iOS) {
      return const BouncingScrollPhysics(
        decelerationRate: ScrollDecelerationRate.fast,
      );
    }
    return const ClampingScrollPhysics();
  }

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) =>
      child;
}
