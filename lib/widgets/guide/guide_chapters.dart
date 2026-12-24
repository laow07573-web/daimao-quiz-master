import 'package:flutter/material.dart';

import 'guide_chapter.dart';
import 'guide_step.dart';

export 'guide_chapter.dart';
export 'guide_step.dart';

/// 引导锚点 id（与 `GuideAnchor(id: ...)` 一一对应）
///
/// 集中定义：步骤文案与锚点挂载点分处不同文件，靠常量对齐。
/// 写错 id 的后果是「这一步没有洞」——由 `GuideTour` 的兜底处理收住，不会崩。
class GuideAnchorIds {
  GuideAnchorIds._();

  // ---- 主壳 / 一级页 ----
  /// 底部导航 / 侧边导航（两种宽屏形态共用同一 id）
  static const String shellNav = 'shell.nav';

  static const String homeShelf = 'home.shelf';
  static const String homeAction = 'home.action';
  static const String banksToolbar = 'banks.toolbar';
  static const String seqTitle = 'seq.title';

  /// 开始页「导入题库」入口
  static const String quickImport = 'quick.import';

  /// 开始页「定向爆破」（开始刷题）主行动
  static const String quickPrimary = 'quick.primary';

  /// 开始页「错题本」入口
  static const String quickErrorBook = 'quick.errorbook';

  /// 开始页「管理题库」入口
  static const String quickBanks = 'quick.banks';

  /// 开始页「循序渐进」入口
  static const String quickSequential = 'quick.seq';

  /// 统计页顶部概览区
  static const String statsOverview = 'stats.overview';

  /// 统计页·年度坚持热力图
  static const String statsHeatmap = 'stats.heatmap';

  /// 统计页·近一年趋势
  static const String statsTrend = 'stats.trend';

  /// 统计页·正确率排行
  static const String statsRank = 'stats.rank';

  /// 统计页·历史记录
  static const String statsHistory = 'stats.history';

  /// 我的页「设置」入口
  static const String profileSettings = 'profile.settings';

  /// 我的页「新手引导」入口
  static const String profileGuide = 'profile.guide';

  // ---- 答题页 ----
  /// 选项区（点选项即提交单选题）
  static const String quizOptions = 'quiz.options';

  /// 提交答案按钮（多选 / 填空 / 简答）
  static const String quizSubmit = 'quiz.submit';

  /// 判定结果与解析卡
  static const String quizResult = 'quiz.result';

  /// 下一题
  static const String quizNext = 'quiz.next';

  /// 右上角「结束」→ 小结
  static const String quizEnd = 'quiz.end';

  // ---- 题库管理 ----
  /// 分组芯片条
  static const String banksGroups = 'banks.groups';

  /// 新建分组
  static const String banksNewGroup = 'banks.newgroup';

  /// 题库卡片（长按拖拽 / 长按弹菜单）
  static const String banksCard = 'banks.card';

  /// 长按菜单里的「预览 / 编辑题目」
  static const String banksMenuEdit = 'banks.menu.edit';

  /// 题目列表里的「编辑」
  static const String banksQuestionEdit = 'banks.q.edit';

  // ---- 循序渐进 ----
  /// 题库选择 chip
  static const String seqBank = 'seq.bank';

  /// 刷题区间输入
  static const String seqRange = 'seq.range';

  /// 从上次继续开关
  static const String seqResume = 'seq.resume';

  /// 开始刷题按钮
  static const String seqStart = 'seq.start';

  // ---- 导入 ----
  /// 「一键导入示例题库」
  static const String importSample = 'import.sample';

  /// AI 智能解析（选择文件）
  static const String importAi = 'import.ai';

  /// 按模板导入卡片
  static const String importTemplate = 'import.template';

  /// 模板卡里的下载按钮组（Excel / CSV / Word）
  static const String importTemplateBtns = 'import.template.buttons';

  /// 导入完成后的「放入哪个分组」弹窗
  static const String importGroupSheet = 'import.group';

  // ---- 二级页返回（这些页的左上角返回恒存在，用于 awaitAction 收尾）----
  static const String errorbookBack = 'errorbook.back';
  static const String settingsBack = 'settings.back';

  // ---- 设置中心的分组入口（四组恒存在）----
  static const String settingsAi = 'settings.ai';
  static const String settingsAppearance = 'settings.appearance';
  static const String settingsSync = 'settings.sync';
  static const String settingsAdvanced = 'settings.advanced';

  /// 错题本筛选芯片（全部 / 错题 / 收藏）——仅「有数据」时存在
  static const String errorbookFilter = 'errorbook.filter';

  /// 「开始刷题」弹窗里的最终确认按钮「开始」（弹层锚点）
  static const String sheetConfirm = 'sheet.confirm';
}

const List<GuideChapter> kGuideChapters = [
  GuideChapter(
    id: 'intro',
    title: '从书架开始',
    subtitle: '找到第一本题库，开始或接着刷题',
    icon: Icons.explore_outlined,
    autoPlay: true,
    steps: [
      GuideStep(
        title: '第一次用猫卷',
        tab: 0,
        body: '先看看书架和练习入口。以后想重看，可以到「我的」打开「新手引导」。',
      ),
      GuideStep(
        title: '你的题库都在书架上',
        body: '导入一本题库后，在书架选中它，就能查看这本题库的练习进度。',
        tab: 0,
        anchorId: GuideAnchorIds.homeShelf,
      ),
      GuideStep(
        title: '从这里开始练习',
        body: '第一次用，点「导入第一本题库」，再选「一键导入示例题库」，就有 19 道全题型试验题可试。已有题库时，这里可以开始一轮或继续上次刷题。',
        tab: 0,
        anchorId: GuideAnchorIds.homeAction,
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'import',
    title: '导入第一本题库',
    subtitle: '用示例试刷，或导入自己的文件',
    icon: Icons.file_upload_outlined,
    steps: [
      GuideStep(
        title: '打开「导入题库」',
        body: '点高亮入口，看看哪种方式适合手头的资料。',
        tab: 1,
        anchorId: GuideAnchorIds.quickImport,
        awaitAction: true,
      ),
      GuideStep(
        title: '导入已有文件',
        body: '猫卷 JSON 题库可以直接入库。普通 DOCX 或 PDF 需要先到「我的 → 设置 → AI 接口」配置密钥，解析后可在预览中校对。',
        tab: 1,
        anchorId: GuideAnchorIds.importAi,
      ),
      GuideStep(
        title: '按模板整理题目',
        body: '点 Excel、CSV 或 Word 下载模板，照着填好后点「选择模板文件」。模板可以离线导入。',
        tab: 1,
        anchorId: GuideAnchorIds.importTemplateBtns,
      ),
      GuideStep(
        title: '先用示例试一轮',
        body: '点「一键导入示例题库」可添加 19 道全题型试验题（覆盖单选、多选、判断、填空、挖空、图遮、计算矩阵、主观题与病例串题），无需文件和密钥。导入完成后，回到首页选中它就能练习。',
        tab: 1,
        anchorId: GuideAnchorIds.importSample,
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'quiz',
    title: '开始一轮刷题',
    subtitle: '选择题库、练习模式和题数',
    icon: Icons.play_circle_outline,
    steps: [
      GuideStep(
        title: '先选练习范围',
        body: '在「管理题库」勾选这次要刷的题库。如果只想练一本，也可以在首页书架选中它，再点「开始一轮刷题」。',
        tab: 1,
        anchorId: GuideAnchorIds.quickBanks,
      ),
      GuideStep(
        title: '设置这一轮',
        body: '选好题库后，打开「定向爆破」，选择题数、题型筛选、出题顺序（按原题库顺序 / 智能排序）和模式，再点「开始」。刷题时，单选题点选项即可提交，多选题选好后点「确认提交」。',
        tab: 1,
        anchorId: GuideAnchorIds.quickPrimary,
      ),
      GuideStep(
        title: '答错的题去哪里找',
        body: '作答后可以查看解析（默认采用高等教育权威教辅体例）。复杂计算/推导题可上传草稿或拍照走多模态判分（在「设置 → AI 接口」可开启独立视觉模型，或切换「结算统一判分」），暂时跳过则不计入复习曲线与错题本。',
        tab: 1,
        anchorId: GuideAnchorIds.quickErrorBook,
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'banks',
    title: '整理练习题库',
    subtitle: '分组、勾选题库和编辑题目',
    icon: Icons.folder_outlined,
    steps: [
      GuideStep(
        title: '打开「管理题库」',
        body: '点高亮入口，进入题库列表。',
        tab: 1,
        anchorId: GuideAnchorIds.quickBanks,
        awaitAction: true,
      ),
      GuideStep(
        title: '按科目建立分组',
        body: '用右上角的「新建分组」给分组取名。有题库后，长按题库并拖到分组上，就能按科目整理。',
        tab: 1,
        anchorId: GuideAnchorIds.banksToolbar,
      ),
      GuideStep(
        title: '选择或编辑题库',
        body: '勾选题库可把它加入练习范围。要改题干或答案，打开题库菜单，选「预览 / 编辑题目」。书架为空时，可点右上角的加号导入。',
        tab: 1,
        anchorId: GuideAnchorIds.banksCard,
        fallbackAnchorIds: [GuideAnchorIds.banksToolbar],
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'sequential',
    title: '按题号刷题',
    subtitle: '分段练习，接着上次的进度刷',
    icon: Icons.format_list_numbered,
    steps: [
      GuideStep(
        title: '打开「循序渐进」',
        body: '点这里按题目入库的顺序练习。',
        tab: 1,
        anchorId: GuideAnchorIds.quickSequential,
        awaitAction: true,
      ),
      GuideStep(
        title: '选择题库和区间',
        body: '选中一本题库，填写起止题号。想练前十题，就填 1 到 10。如果还没有题库，可以返回「开始」导入一本。',
        tab: 1,
        anchorId: GuideAnchorIds.seqRange,
        fallbackAnchorIds: [GuideAnchorIds.seqTitle],
      ),
      GuideStep(
        title: '接着上次刷',
        body: '有进度时可选「从上次继续」。确认题号范围后，点「开始刷题」。',
        tab: 1,
        anchorId: GuideAnchorIds.seqStart,
        fallbackAnchorIds: [GuideAnchorIds.seqTitle],
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'stats',
    title: '安排下一次复习',
    subtitle: '看练习记录，找到该复习的错题',
    icon: Icons.insights_outlined,
    steps: [
      GuideStep(
        title: '回顾练习量和正确率',
        body: '「统计」汇总实际作答。完成一轮练习后，再回来查看题量和正确率的变化。',
        tab: 2,
        anchorId: GuideAnchorIds.statsOverview,
      ),
      GuideStep(
        title: '找到薄弱的部分',
        body: '在「正确率排行」查看各题库或知识点的表现。可以先复习答过多次、正确率仍偏低的内容。',
        tab: 2,
        anchorId: GuideAnchorIds.statsRank,
      ),
      GuideStep(
        title: '打开错题本',
        body: '点高亮入口，查看待复习的错题和收藏。',
        tab: 1,
        anchorId: GuideAnchorIds.quickErrorBook,
        awaitAction: true,
      ),
      GuideStep(
        title: '查看待复习题目',
        body: '到期的错题会出现在这里；切到「近24h错题」还能按题库分组一键重刷最近答错的题（不受排期限制）。',
        tab: 1,
        anchorId: GuideAnchorIds.errorbookFilter,
        fallbackAnchorIds: [GuideAnchorIds.errorbookBack],
        nextLabel: '完成',
      ),
    ],
  ),
  GuideChapter(
    id: 'settings',
    title: '配置与备份',
    subtitle: '设置 AI 接口、提醒和数据备份',
    icon: Icons.settings_outlined,
    steps: [
      GuideStep(
        title: '打开「设置」',
        body: '点高亮入口进入设置中心。',
        tab: 3,
        anchorId: GuideAnchorIds.profileSettings,
        awaitAction: true,
      ),
      GuideStep(
        title: '需要 AI 解析时再配置',
        body: '打开「AI 接口」填写密钥、选择模型，也可自定义解析提示词（留空用官方默认）。示例题、模板和 JSON 题库都能直接使用。',
        tab: 3,
        anchorId: GuideAnchorIds.settingsAi,
      ),
      GuideStep(
        title: '调整阅读外观',
        body: '在「外观」选择主题和深浅模式，找到适合自己阅读的配色。',
        tab: 3,
        anchorId: GuideAnchorIds.settingsAppearance,
      ),
      GuideStep(
        title: '设置提醒、备份与笔记导出',
        body: '在「同步与提醒」设置每日提醒与局域网同步；也可从「我的 → 我的笔记」按学科/题型管理 Markdown 笔记并导出 Obsidian 仓库，或从「备份与恢复」加密导出全量进度。',
        tab: 3,
        anchorId: GuideAnchorIds.settingsSync,
        nextLabel: '完成',
      ),
    ],
  ),
];
