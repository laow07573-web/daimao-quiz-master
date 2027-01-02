import 'package:flutter/material.dart';

import '../services/guide_service.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/kit/mj_kit.dart';
import 'bank_manage_screen.dart';
import 'error_book_screen.dart';
import 'import_screen.dart';
import 'sequential_setup_screen.dart';
import 'settings_screen.dart';

/// 新版新手引导（推倒重做，彻底弃用旧版高亮打洞遮罩）：
/// 以「交互式全功能导览中心」的形式，按模块清晰说明猫卷每一个功能是干什么的、
/// 适合什么场景，并支持点击按钮一键直达对应页面立即体验。
class GuideHubScreen extends StatefulWidget {
  const GuideHubScreen({
    super.key,
    this.isFirstRun = false,
  });

  /// 首次启动自动进入时为 true，底部提供「开始使用猫卷」主按钮并落已看标记。
  final bool isFirstRun;

  @override
  State<GuideHubScreen> createState() => _GuideHubScreenState();
}

enum _GuideCategory {
  all('全部功能'),
  setup('配置与导入'),
  practice('刷题与工具'),
  review('复习与统计'),
  sync('同步与安全');

  final String label;
  const _GuideCategory(this.label);
}

enum _GuideActionKind {
  openAiSettings,
  openImport,
  openBanks,
  openSequential,
  openQuizSettings,
  openErrorBook,
  switchStatsTab,
  openSyncSettings,
}

class _GuideFeaturePoint {
  final String title;
  final String detail;
  const _GuideFeaturePoint(this.title, this.detail);
}

class _GuideModuleSpec {
  final String id;
  final String index;
  final String title;
  final String summary;
  final IconData icon;
  final _GuideCategory category;
  final List<_GuideFeaturePoint> points;
  final String actionLabel;
  final _GuideActionKind actionKind;

  const _GuideModuleSpec({
    required this.id,
    required this.index,
    required this.title,
    required this.summary,
    required this.icon,
    required this.category,
    required this.points,
    required this.actionLabel,
    required this.actionKind,
  });
}

const List<_GuideModuleSpec> _kGuideModules = [
  _GuideModuleSpec(
    id: 'ai_key',
    index: '01',
    title: 'AI 接口配置与零抽成说明',
    summary: '给 AI 拆题、解析追问装上引擎；纯模板/JSON 刷题不填 Key 也能用。',
    icon: Icons.key_outlined,
    category: _GuideCategory.setup,
    points: [
      _GuideFeaturePoint(
        '怎么获取 API Key',
        '前往 DeepSeek（platform.deepseek.com）、智谱 GLM（有免费模型）或硅基流动等开放平台创建 sk- 开头的密钥并复制。',
      ),
      _GuideFeaturePoint(
        '猫卷一键预设与测通',
        '进入「我的 → 设置 → AI 接口」，选好服务商预设会自动填入地址与模型；粘贴 Key 后直接点「测试连接」验证。',
      ),
      _GuideFeaturePoint(
        '零中间抽成 & 自定义提示词',
        '猫卷没有在中间进行任何抽成，所有请求由你的设备直连模型服务商（哪怕用 Ollama 跑本地大模型也没关系）；还可在「AI 接口 → 自定义 AI 解析提示词」里按自己习惯定制讲解口吻，留空即用官方默认提示词。',
      ),
    ],
    actionLabel: '去配置 AI 接口',
    actionKind: _GuideActionKind.openAiSettings,
  ),
  _GuideModuleSpec(
    id: 'import_bank',
    index: '02',
    title: '导入题库：三种入库方式',
    summary: '把真题卷、模板表或同学分享的题库变成可交互的本地题库。',
    icon: Icons.upload_file_outlined,
    category: _GuideCategory.setup,
    points: [
      _GuideFeaturePoint(
        'AI 智能解析（PDF / DOCX）',
        '导入试卷或讲义文档，自动提取题干、选项、答案、解析与配图，已专门适配医学/药学常见 B 型配伍共用选项题，且支持后台解析不中断。Word（DOCX）自动提取内嵌图片、透明公式自动白底适配并转换原生数学公式（OMML）；PDF 支持矢量电路图完整裁切（过滤图内漂浮标注不腰斩）、针对混排公式/乱码 PDF 切换「标准提取 / 整页视觉 / 在线 OCR」三种模式，以及自定义页范围（适用于标准提取与整页视觉；在线 OCR 会上传整份文档，可在「设置 → 高级 → 在线解析」启用 DeepSeek 官方 OCR / Kimi / 智谱 BigModel / 自定义通道）。',
      ),
      _GuideFeaturePoint(
        '模板导入（Excel / CSV / Word）',
        '页面内可直接下载官方模板，按列填好后纯本地离线解析，完全不消耗 API 额度。',
      ),
      _GuideFeaturePoint(
        'JSON 直接入库与示例题库',
        '导入由猫卷导出的 JSON 题库可连同配图、图遮框秒建库（不推荐自制 JSON）；新手也可先点「一键导入示例题库」，一次体验全部 10 种题型与配图/图遮/病例串题。',
      ),
    ],
    actionLabel: '去导入题库',
    actionKind: _GuideActionKind.openImport,
  ),
  _GuideModuleSpec(
    id: 'shelf_manage',
    index: '03',
    title: '首页书架与题库分组管理',
    summary: '按学科把几十份题库理得清清楚楚，长按就能改题、排序、导出分享。',
    icon: Icons.library_books_outlined,
    category: _GuideCategory.setup,
    points: [
      _GuideFeaturePoint(
        '首页书架秒切题库',
        '首页顶部书架展示你的题库卡片，轻点即可切换当前活跃题库，下方直接展示待复习与今日刷题入口。',
      ),
      _GuideFeaturePoint(
        '分组与拖拽排序',
        '在「题库管理」中新建学科分组（如专业课、英语、期末复习），支持把多个题库归入分组并长按调整顺序。',
      ),
      _GuideFeaturePoint(
        '预览改题与导出 JSON',
        '长按任意题库可进入题目清单逐题修订题干/答案/解析/配图，或一键导出猫卷 JSON 分享给同学。',
      ),
    ],
    actionLabel: '去管理题库',
    actionKind: _GuideActionKind.openBanks,
  ),
  _GuideModuleSpec(
    id: 'quiz_modes',
    index: '04',
    title: '三大刷题模式：怎么刷最顺手',
    summary: '碎片速刷、系统按序过题、背题模式各有对应入口，支持自定义出题顺序。',
    icon: Icons.play_circle_outline_rounded,
    category: _GuideCategory.practice,
    points: [
      _GuideFeaturePoint(
        '定向爆破（题型筛选 + 原序 / 智能排序 + 打乱选项）',
        '在「开始」页勾选一个或多个题库后，打开「定向爆破」即可在「发起刷题」弹窗内多选要刷的题型，切换「按原题库顺序」或「智能排序」，并按需开启「打乱选项排序」（自动保护互引选项与尾项「以上都对」，解析卡片附原/现字母对照）；对正常刷题、练习、背题模式全部生效，并自动记住偏好。',
      ),
      _GuideFeaturePoint(
        '循序渐进（原顺序精刷 + 断点续刷）',
        '严格按题库入库题号推进，支持自定义刷题区间（如第 51–100 题）、只刷未做/错题，并可开启「从上次继续」记住进度。',
      ),
      _GuideFeaturePoint(
        '背题模式',
        '答题页右上角小眼睛按钮可随时切换背题模式，直接高亮正确答案与解析，适合考前速过记忆。',
      ),
    ],
    actionLabel: '去循序渐进',
    actionKind: _GuideActionKind.openSequential,
  ),
  _GuideModuleSpec(
    id: 'question_tools',
    index: '05',
    title: '全题型交互与答题页辅助工具',
    summary: '从括号别名填空、口述自评到数学公式键盘、侧滑笔记本一应俱全。',
    icon: Icons.edit_note_rounded,
    category: _GuideCategory.practice,
    points: [
      _GuideFeaturePoint(
        '全题型智能判分',
        '支持单选/多选/判断、填空（带括号别名如「供者（献血者）」答括号内外都算对）、挖空（Cloze）、图遮、简答口述采分点核对（切题返回保留勾选）、材料串题。',
      ),
      _GuideFeaturePoint(
        '计算题滑动数学键盘、多模态草稿判分与跳题',
        '计算题内置 3 页滑动数学键盘（支持分式、积分、矩阵与 PUA 乱码自动净化）；复杂推导题不再走 0/1 精确比对，支持「草稿算完核对」、拍照/草稿多模态判分（可在设置切换即时判分或结算统一判分，并可启用独立视觉模型先识图再判分）或一键「跳过本题」（不计入复习曲线与错题本）。',
      ),
      _GuideFeaturePoint(
        '全屏手写批注 & 统一解析入口 & 多语言自动排版',
        '手机与桌面端均可直接在题目下方空白区域手写草稿；本地解析与 AI 解析合并为单一「查看解析」按钮（优先展示本地解析，无本地解析自动调 AI）；阿拉伯语/希伯来语等 RTL 题库自动右向左排版。',
      ),
      _GuideFeaturePoint(
        'Markdown 侧滑笔记 + 作答图附带 + Obsidian 导出',
        '右上角点笔记本图标（桌面端按 N 键）可滑出 Markdown 笔记本，自动保存原题快照并默认附带本次作答内容与草稿/拍照图片，支持图片预览、加粗/高亮/改色/公式与 1~5 星评级，导出 Obsidian 时自动打包本地附件。',
      ),
    ],
    actionLabel: '去调刷题开关',
    actionKind: _GuideActionKind.openQuizSettings,
  ),
  _GuideModuleSpec(
    id: 'fsrs_review',
    index: '06',
    title: 'FSRS 错题本、近 24h 速刷与双解析',
    summary: '科学遗忘曲线排期复习 + 近 24h 错题不受排期限制考前速刷，本地解析独立呈现不花钱。',
    icon: Icons.auto_graph_rounded,
    category: _GuideCategory.review,
    points: [
      _GuideFeaturePoint(
        'FSRS 自动排期',
        '做错或主动收藏的题自动进入错题本；系统按 FSRS 记忆曲线计算下次复习时间，答对拉长间隔、答错缩短间隔，避免盲目从头刷。',
      ),
      _GuideFeaturePoint(
        '近 24 小时错题速刷（考前冲刺）',
        '错题本新增「近24h错题」页签，不受 FSRS 排期限制，按题库分组展示近 24 小时答错的题目、错次与订正状态；支持「重刷本库」「一键重刷」「仍未订正」筛选，以及导出近 24 小时错题（DOCX / JSON）。',
      ),
      _GuideFeaturePoint(
        '高频错题与薄弱知识点回炉',
        '错题本自动归纳高频错题与薄弱知识点排行，支持按知识点或跨多题库合并重刷。',
      ),
      _GuideFeaturePoint(
        '本地解析独立展示 + AI 追问',
        '题库自带的本地解析会独立展示，绝不被 AI 解析覆盖；需要深挖思路时点「查看 AI 解析」并可进入多轮对话追问。',
      ),
    ],
    actionLabel: '去错题本',
    actionKind: _GuideActionKind.openErrorBook,
  ),
  _GuideModuleSpec(
    id: 'stats_rhythm',
    index: '07',
    title: '年度统计、假期模式与每日提醒',
    summary: '做题有数，学习有度——记录你的真实节奏，休假也不必焦虑断卡。',
    icon: Icons.bar_chart_rounded,
    category: _GuideCategory.review,
    points: [
      _GuideFeaturePoint(
        '统计页全景',
        '底部「统计」页提供周/月/全量刷题量、正确率、学习时长、年度坚持热力图、趋势曲线与历史记录。',
      ),
      _GuideFeaturePoint(
        '假期模式与连击保护',
        '在「设置 → 同步与提醒」开启假期区间后，假期内免提醒且冻结连击，安心休息不断卡。',
      ),
    ],
    actionLabel: '查看统计页',
    actionKind: _GuideActionKind.switchStatsTab,
  ),
  _GuideModuleSpec(
    id: 'sync_backup',
    index: '08',
    title: '局域网双端同步、加密备份与反馈',
    summary: '免登录纯离线，同 Wi-Fi 电脑手机直连同步，附标准错误码便于排障。',
    icon: Icons.sync_lock_outlined,
    category: _GuideCategory.sync,
    points: [
      _GuideFeaturePoint(
        '局域网双端直连同步',
        'Windows 与 Android 连同一 Wi-Fi，扫码或输识别码即可双向合并题库与进度；若校园网拦广播，可直接填对端二维码显示的 IP:端口 手动直连。',
      ),
      _GuideFeaturePoint(
        '标准同步错误码（SYNC-E01 ~ E13）',
        '同步失败会显示明确错误码与排查建议（如防火墙拦截、代理/VPN 影响、识别码不匹配），一眼知道卡在哪一步。',
      ),
      _GuideFeaturePoint(
        'AES-GCM 加密备份、Obsidian 导出与检查更新',
        '「我的」页现已提供「我的笔记」与「备份与恢复」直达入口：笔记自动按学科→题型归类，支持 5 星排序、合并相近学科，并可一键导出为 Obsidian 仓库（ZIP 或桌面端直写文件夹）。应用会在非刷题/非导入时段静默检查新版本（非强制，支持忽略指定版本），也可随时在「设置 → 检查更新」手动检测。',
      ),
    ],
    actionLabel: '去同步与备份设置',
    actionKind: _GuideActionKind.openSyncSettings,
  ),
];

class _GuideHubScreenState extends State<GuideHubScreen> {
  _GuideCategory _category = _GuideCategory.all;
  Set<String> _readIds = const {};
  String? _expandedId = _kGuideModules.first.id;

  @override
  void initState() {
    super.initState();
    _loadReadState();
  }

  Future<void> _loadReadState() async {
    final seen = await GuideService.instance.seenChapters();
    if (!mounted) return;
    setState(() => _readIds = seen);
  }

  Future<void> _markRead(String id) async {
    if (_readIds.contains(id)) return;
    setState(() => _readIds = {..._readIds, id});
    await GuideService.instance.markChapterSeen(id);
  }

  Future<void> _finishFirstRun() async {
    await GuideService.instance.markSeen();
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _runAction(_GuideModuleSpec spec) async {
    await _markRead(spec.id);
    if (widget.isFirstRun) {
      await GuideService.instance.markSeen();
    }
    if (!mounted) return;
    switch (spec.actionKind) {
      case _GuideActionKind.openAiSettings:
        await Navigator.of(context).push(
          MaterialPageRoute(
              builder: (_) => const SettingsScreen(group: SettingsGroup.ai)),
        );
      case _GuideActionKind.openImport:
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ImportScreen()),
        );
      case _GuideActionKind.openBanks:
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const BankManageScreen()),
        );
      case _GuideActionKind.openSequential:
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const SequentialSetupScreen()),
        );
      case _GuideActionKind.openQuizSettings:
        await Navigator.of(context).push(
          MaterialPageRoute(
              builder: (_) =>
                  const SettingsScreen(group: SettingsGroup.advanced)),
        );
      case _GuideActionKind.openErrorBook:
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ErrorBookScreen()),
        );
      case _GuideActionKind.switchStatsTab:
        Navigator.of(context).pop(2);
      case _GuideActionKind.openSyncSettings:
        await Navigator.of(context).push(
          MaterialPageRoute(
              builder: (_) => const SettingsScreen(group: SettingsGroup.sync)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final shown = _category == _GuideCategory.all
        ? _kGuideModules
        : _kGuideModules.where((m) => m.category == _category).toList();
    final readCount =
        _kGuideModules.where((m) => _readIds.contains(m.id)).length;

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && widget.isFirstRun) {
          GuideService.instance.markSeen();
        }
      },
      child: Scaffold(
        backgroundColor: ac.background,
        appBar: AppBar(
          title: Text(
            widget.isFirstRun ? '欢迎使用猫卷 · 功能导览' : '全功能使用导览',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          titleTextStyle: MaoType.h2Style.copyWith(
            color: ac.textPrimary,
            fontWeight: FontWeight.w600,
          ),
          actions: [
            if (widget.isFirstRun)
              TextButton(
                onPressed: _finishFirstRun,
                child: Text(
                  '跳过',
                  style: TextStyle(color: ac.textSecondary),
                ),
              ),
          ],
        ),
        body: ResponsivePage(
          child: Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(MaoSpace.md),
                  children: [
                    // 顶部总览卡
                    MJSurface(
                      accentEdge: true,
                      padding: const EdgeInsets.all(MaoSpace.md),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '做题有数，学习有度。',
                                  style: MaoType.h3Style.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: ac.textPrimary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: MaoSpace.sm),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: ac.accentSoft,
                                  borderRadius: ac.isTelemetry
                                      ? BorderRadius.circular(999)
                                      : MaoRadius.controlBorder,
                                ),
                                child: Text(
                                  '已阅 $readCount / ${_kGuideModules.length}',
                                  style: MaoType.microStyle.copyWith(
                                    color: ac.accent,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: MaoSpace.xs),
                          Text(
                            '猫卷 2.0 已把全部 8 大模块讲清楚：点开任意卡片即可看懂「这个功能是干什么的、怎么用」，并可一键直达对应页面体验。',
                            style: MaoType.captionStyle.copyWith(
                              height: 1.6,
                              color: ac.textSecondary,
                            ),
                          ),
                          const SizedBox(height: MaoSpace.sm),
                          MJProgress(
                            value: _kGuideModules.isEmpty
                                ? 0
                                : readCount / _kGuideModules.length,
                            color: ac.accent,
                            height: 3,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: MaoSpace.md),

                    // 分类筛选条（统一使用 MJChip）
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final cat in _GuideCategory.values)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: MJChip(
                                label: cat.label,
                                selected: _category == cat,
                                onTap: () => setState(() => _category = cat),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: MaoSpace.md),

                    // 模块导览卡片列表（切换分类带平滑淡入）
                    MJSwitchFade(
                      switchKey: _category,
                      animateSize: false,
                      slideDistance: 6,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final spec in shown) ...[
                            _GuideModuleCard(
                              spec: spec,
                              expanded: _expandedId == spec.id,
                              read: _readIds.contains(spec.id),
                              onToggle: () {
                                final opening = _expandedId != spec.id;
                                setState(() =>
                                    _expandedId = opening ? spec.id : null);
                                if (opening) _markRead(spec.id);
                              },
                              onAction: () => _runAction(spec),
                            ),
                            const SizedBox(height: MaoSpace.sm),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: MaoSpace.lg),
                  ],
                ),
              ),
              if (widget.isFirstRun)
                SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(
                        MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.md),
                    decoration: BoxDecoration(
                      color: ac.surface,
                      border: Border(
                        top: BorderSide(color: ac.border, width: MaoLine.width),
                      ),
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 360),
                        child: MJButton(
                          label: '开始使用猫卷',
                          icon: Icons.arrow_forward_rounded,
                          expand: true,
                          onPressed: _finishFirstRun,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GuideModuleCard extends StatelessWidget {
  const _GuideModuleCard({
    required this.spec,
    required this.expanded,
    required this.read,
    required this.onToggle,
    required this.onAction,
  });

  final _GuideModuleSpec spec;
  final bool expanded;
  final bool read;
  final VoidCallback onToggle;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final innerRadius =
        ac.isTelemetry ? BorderRadius.circular(14) : MaoRadius.smallBorder;
    final dur = MaoMotion.effective(context, MaoMotion.stateChange);
    return MJSurface(
      padding: EdgeInsets.zero,
      child: Material(
        color: Colors.transparent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: onToggle,
              borderRadius: ac.isTelemetry
                  ? BorderRadius.circular(20)
                  : MaoRadius.cardBorder,
              child: Padding(
                padding: const EdgeInsets.all(MaoSpace.md),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AnimatedContainer(
                      duration: dur,
                      curve: MaoMotion.standard,
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: expanded || read ? ac.accentSoft : ac.surfaceAlt,
                        borderRadius: ac.isTelemetry
                            ? BorderRadius.circular(12)
                            : MaoRadius.controlBorder,
                      ),
                      child: Icon(
                        spec.icon,
                        size: 21,
                        color: expanded || read ? ac.accent : ac.textSecondary,
                      ),
                    ),
                    const SizedBox(width: MaoSpace.sm + 2),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 3),
                                child: Text(
                                  spec.index,
                                  style: MaoType.number(
                                    MaoType.caption,
                                    weight: FontWeight.w700,
                                  ).copyWith(color: ac.accent),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  spec.title,
                                  style: MaoType.bodyStyle.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: ac.textPrimary,
                                  ),
                                ),
                              ),
                              if (read) ...[
                                const SizedBox(width: 6),
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Icon(Icons.check_circle,
                                      size: 15, color: ac.success),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            spec.summary,
                            style: MaoType.captionStyle.copyWith(
                              height: 1.5,
                              color: ac.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0.0,
                      duration: dur,
                      curve: MaoMotion.standard,
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: ac.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            MJCollapse(
              expanded: expanded,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Divider(height: 1, color: ac.border),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final pt in spec.points) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: MaoSpace.xs),
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            decoration: BoxDecoration(
                              color: ac.surfaceAlt,
                              borderRadius: innerRadius,
                              border: Border.all(
                                  color: ac.border, width: MaoLine.width),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  pt.title,
                                  style: MaoType.captionStyle.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: ac.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  pt.detail,
                                  style: MaoType.captionStyle.copyWith(
                                    height: 1.55,
                                    color: ac.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: MaoSpace.xs),
                        Align(
                          alignment: Alignment.centerRight,
                          child: MJButton(
                            label: spec.actionLabel,
                            icon: Icons.open_in_new_rounded,
                            dense: true,
                            onPressed: onAction,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
