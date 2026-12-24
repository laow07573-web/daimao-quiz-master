import '../models/question.dart';
import '../models/question_image.dart';
import '../utils/image_occlusion.dart';
import 'sample_bank_images.dart';

/// 内置全题型示例题库（一键导入按钮用）
///
/// 面向新用户与功能演示：无需文件、无需 API Key，一键即可完整体验猫卷当前支持的
/// 全部 10 种题型（单选 / 多选 / 判断 / 填空 / 挖空 / 图遮 / 计算 / 名解 / 简答 / 问答）
/// 以及内联配图、图片遮挡框、LaTeX 二维矩阵、阿拉伯语 RTL 自动排版和复合材料病例串题。
const String sampleBankName = '示例题库·全题型试验场';
const String sampleBankSubject = '全题型试验';
const int sampleQuestionCount = 19;

/// 生成全题型试验题目（绑定到指定题库，共 19 题 / 4 章节）
List<Question> sampleQuestions({
  required int bankId,
  required String createdAt,
}) {
  const caseMaterial =
      '【病例背景】患者，男，62 岁，因「反复胸骨后压榨性疼痛 3 个月，加重伴大汗 2 小时」急诊入院。'
      '既往高血压病史 10 年、吸烟史 30 年。查体：BP 148/92 mmHg，心率 104 次/分，'
      '双肺底可闻及少许湿啰音。急查心电图示 V1–V4 导联 ST 段弓背向上抬高 0.3 mV，'
      '心肌肌钙蛋白 I（cTnI）显著升高。';

  return [
    // ── 第1章 客观题与多语言排版（6 题）──────────────────────────────────
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: '间隔重复记忆原理',
      title: '在猫卷内置的 FSRS 间隔重复算法中，以下哪项最能准确描述「复习间隔」随记忆巩固的变化趋势？',
      options: const [
        '每次答对后复习间隔固定增加 1 天',
        '每次有效回忆后稳定性提升，下次复习间隔按指数级拉长',
        '无论答对还是答错，复习间隔始终保持 7 天不变',
        '题库题目越多，单题复习间隔越短',
      ],
      correctAnswer: 'B',
      analysis:
          'FSRS 会根据每次回忆的难易度动态更新记忆稳定性（Stability），有效回忆会拉长下次复习间隔，答错则触发遗忘重置并缩短间隔。',
      questionType: 'single_choice',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: '正态分布与内联配图',
      title: '观察下方标准正态分布示意图：\n{{img:0}}\n'
          r'图中已标出 $\pm 1\sigma$ 与 $\pm 2\sigma$ 覆盖比例，据此结合 68-95-99.7 经验法则，'
          r'$P(\mu - 3\sigma < X < \mu + 3\sigma)$ 约为多少？',
      options: const [
        '68.3%',
        '90.0%',
        '95.4%',
        '99.7%',
      ],
      correctAnswer: 'D',
      analysis:
          r'由正态分布经验法则（68-95-99.7 法则）：$\pm 1\sigma$ 覆盖约 68.3%，'
          r'$\pm 2\sigma$ 覆盖约 95.4%，$\pm 3\sigma$ 覆盖约 99.7%。'
          '本题同时验证内联图片 {{img:0}} 与 LaTeX 公式渲染。',
      questionType: 'single_choice',
      images: [
        QuestionImage(
          position: 0,
          mime: 'image/png',
          width: sampleNormalDistWidth,
          height: sampleNormalDistHeight,
          content: sampleNormalDistPngBytes,
        ),
      ],
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: 'RTL 自动排版（阿拉伯语）',
      title: 'ستقلع الرحلة الأخيرة في (ساعة) 21:00. أي تعبير عربي يطابق هذا الوقت؟',
      options: const [
        'الساعة الحادية والعشرين',
        'الساعة التاسعة صباحاً',
        'الساعة الثانية عشرة',
        'الساعة السابعة مساءً',
      ],
      correctAnswer: 'A',
      analysis:
          '21:00 对应 24 小时制的第 21 时，即阿拉伯语「الساعة الحادية والعشرين」（21 点）。'
          '本题用于体验猫卷对阿拉伯语/希伯来语等 RTL 语言与数字混排的自动右向左排版方向识别。',
      questionType: 'single_choice',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: 'HTTP 幂等方法',
      title: '在 RESTful API 设计中，以下哪些 HTTP 请求方法在语义上属于「幂等（Idempotent）」方法？（多选，5 选项测试）',
      options: const [
        'GET',
        'POST',
        'PUT',
        'DELETE',
        'PATCH（非幂等增量更新场景）',
      ],
      correctAnswer: 'A,C,D',
      analysis:
          'GET、PUT、DELETE 在 RFC 9110 中均定义为幂等方法：重复执行多次与执行一次产生的服务端资源状态一致；POST 与增量式 PATCH 通常不具备幂等性。',
      questionType: 'multi_choice',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: '算法时间复杂度',
      title: r'在已按升序排列的长度为 $n$ 的数组中执行二分查找，其最坏时间复杂度为 $O(\log n)$。',
      options: const ['对', '错'],
      correctAnswer: '对',
      analysis:
          r'正确。二分查找每轮将搜索区间减半，最多比较 $\lfloor \log_2 n \rfloor + 1$ 次，故最坏时间复杂度为 $O(\log n)$。',
      questionType: 'true_false',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第1章 客观题与多语言排版',
      knowledgePoint: '细胞呼吸基础',
      title: '真核细胞进行无氧呼吸（糖酵解）的主要场所是线粒体基质。',
      options: const ['对', '错'],
      correctAnswer: '错',
      analysis: '错误。糖酵解及无氧呼吸全过程均发生在细胞质基质中；线粒体基质是有氧呼吸第二阶段（三羧酸循环）的场所。',
      questionType: 'true_false',
      createdAt: createdAt,
    ),

    // ── 第2章 填空、挖空与图片遮挡（4 题）────────────────────────────────
    Question(
      bankId: bankId,
      chapter: '第2章 填空、挖空与图片遮挡',
      knowledgePoint: '基础化学式（大小写保留）',
      title: '生理盐水是指质量分数为 0.9% 的 ______ 溶液（请填写标准化学式，测试大小写原样保留）。',
      options: const [],
      correctAnswer: 'NaCl',
      analysis: '0.9% 的氯化钠（NaCl）水溶液渗透压与人体血浆基本相等，临床上称为生理盐水。',
      questionType: 'fill_blank',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第2章 填空、挖空与图片遮挡',
      knowledgePoint: '血液循环路径',
      title: '人体血液循环根据路径与功能不同，可分为 ______ 和 ______ 两大部分。',
      options: const [],
      correctAnswer: '体循环；肺循环',
      analysis: '体循环由左心室出发经主动脉流向全身再回右心房；肺循环由右心室出发经肺动脉至肺泡毛细血管换气后回左心房。',
      questionType: 'fill_blank',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第2章 填空、挖空与图片遮挡',
      knowledgePoint: '免疫球蛋白特性（挖空闪卡）',
      title:
          '五类免疫球蛋白中，分子量最大、呈五聚体结构且在初次免疫应答中最早出现的是 {{c1::IgM::五聚体提示}}；'
          '唯一能通过胎盘为新生儿提供被动免疫的是 {{c2::IgG::血清含量最高}}；'
          '参与黏膜局部免疫的主要是分泌型 {{c3::sIgA}}。',
      options: const [],
      correctAnswer: 'IgM；IgG；sIgA',
      analysis: '记忆口诀：「初应最早 IgM，过胎盘独 IgG，黏膜防线 sIgA」。点击每个遮罩块即可逐个揭开自测。',
      questionType: 'cloze',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第2章 填空、挖空与图片遮挡',
      knowledgePoint: '神经反射弧结构（图遮题）',
      title: '请结合下方神经反射弧示意图，依次回忆并点击揭开 4 处被遮挡的结构名称。',
      options: const [],
      correctAnswer: '传入神经；神经中枢；传出神经；效应器',
      analysis: '完整反射弧由 5 个环节依次构成：感受器 → 传入神经 → 神经中枢 → 传出神经 → 效应器。任一环节受损，反射均无法完成。',
      questionType: 'image_occlusion',
      images: [
        QuestionImage(
          position: 0,
          mime: 'image/png',
          width: sampleReflexArcWidth,
          height: sampleReflexArcHeight,
          content: sampleReflexArcPngBytes,
        ),
      ],
      occlusionJson: OcclusionBox.encodeList(const [
        OcclusionBox(
          id: 'occ_1',
          x: 0.3969,
          y: 0.3842,
          w: 0.2094,
          h: 0.1,
          label: '传入神经',
        ),
        OcclusionBox(
          id: 'occ_2',
          x: 0.7094,
          y: 0.3842,
          w: 0.2094,
          h: 0.1,
          label: '神经中枢',
        ),
        OcclusionBox(
          id: 'occ_3',
          x: 0.7094,
          y: 0.7263,
          w: 0.2094,
          h: 0.1,
          label: '传出神经',
        ),
        OcclusionBox(
          id: 'occ_4',
          x: 0.3969,
          y: 0.7263,
          w: 0.2094,
          h: 0.1,
          label: '效应器',
        ),
      ]),
      createdAt: createdAt,
    ),

    // ── 第3章 计算、高数矩阵与主观题（6 题）──────────────────────────────
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '物质的量浓度计算',
      title:
          r'将 $0.5\text{ mol}$ 葡萄糖完全溶于水并定容至 $200\text{ mL}$，求所得溶液的物质的量浓度 $c$（单位：$\text{mol/L}$）。',
      options: const [],
      correctAnswer: '2.5 mol/L',
      analysis:
          r'根据公式 $c = \frac{n}{V}$，其中 $V = 200\text{ mL} = 0.2\text{ L}$，'
          r'故 $c = \frac{0.5\text{ mol}}{0.2\text{ L}} = 2.5\text{ mol/L}$。可同时测试草稿纸与数值判分器。',
      questionType: 'calc',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '条件概率与百分比等价',
      title: '某次模拟测验共有 40 道题，其中答对 30 道，求本次测验的正确率（可填百分数或小数，如 75% 或 0.75）。',
      options: const [],
      correctAnswer: '75%',
      analysis: r'正确率 $= \frac{30}{40} = 0.75 = 75\%$。测试计算题判分器对百分数与小数的等价识别能力。',
      questionType: 'calc',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '实对称矩阵对角化（高数/线代）',
      title: r'已知 2 阶实对称矩阵 $A = \begin{pmatrix} 2 & 1 \\ 1 & 2 \end{pmatrix}$，'
          r'求 $A$ 的特征值与正交相似对角化矩阵 $\Lambda$（建议先点「草稿纸」演算，再点「草稿算完，直接核对解答」）。',
      options: const [],
      correctAnswer:
          r'1. 特征方程 $|\lambda E - A| = \begin{vmatrix} \lambda - 2 & -1 \\ -1 & \lambda - 2 \end{vmatrix} = (\lambda - 1)(\lambda - 3) = 0$，得特征值 $\lambda_1 = 1,\ \lambda_2 = 3$；'
          '\n'
          r'2. 对应单位正交特征向量构成正交矩阵 $Q = \frac{1}{\sqrt{2}}\begin{pmatrix} 1 & 1 \\ -1 & 1 \end{pmatrix}$；'
          '\n'
          r'3. 正交相似对角化结果 $\Lambda = Q^T A Q = \begin{pmatrix} 1 & 0 \\ 0 & 3 \end{pmatrix}$。',
      analysis: r'实对称矩阵不同特征值对应的特征向量天然正交，单位化后直接拼成正交矩阵 $Q$ 即可。'
          '本题用于体验二维矩阵公式渲染与复杂推导题免打字对照自评。',
      questionType: 'calc',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '生理学核心概念',
      title: '内环境稳态（Homeostasis）',
      options: const [],
      correctAnswer:
          '1. 内环境指细胞直接生存的细胞外液（血浆、组织液、淋巴液等）；'
          '2. 稳态指在神经与体液调节下，内环境的理化性质（温度、pH、渗透压、化学成分等）维持相对动态平衡的状态；'
          '3. 稳态是机体进行正常生命活动的必要条件。',
      analysis: '名解答题模板：定义范围（是什么）+ 核心机制（动态平衡而非静止不变）+ 生理意义（必要条件）。',
      questionType: 'ming_jie',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '临床电解质参考值与危害',
      title: '简述正常成人血清钾浓度参考范围，以及高钾血症最主要的致死风险及心电图典型表现。',
      options: const [],
      correctAnswer:
          '1. 正常成人血清钾参考范围为 3.5~5.5 mmol/L；'
          '2. 高钾血症（>5.5 mmol/L）最主要的致死风险是抑制心肌传导与自律性，诱发严重心律失常甚至心搏骤停；'
          '3. 典型心电图表现为 T 波高尖呈帐篷状、PR 间期延长、QRS 波群增宽。',
      analysis: '本题包含小数数值区间（3.5~5.5 mmol/L）与分点要点，用于验证主观题判分器对数值和核心关键词的命中效果。',
      questionType: 'jian_da',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第3章 计算、高数矩阵与主观题',
      knowledgePoint: '系统架构与数据一致性',
      title:
          '在本地优先（Local-First）的学习类应用中，请论述为何通常优先采用 SQLite 本地数据库存储题库与复习记录，并说明导入大批量题目时如何兼顾性能与数据安全。',
      options: const [],
      correctAnswer:
          '1. 离线可用与零延迟：SQLite 直接读写本地文件，无网络依赖，刷题切题响应快且保护用户隐私；'
          '2. 结构化查询与索引：支持按题库、章节、错题状态与下次复习时间建立复合索引，高效支撑 FSRS 调度；'
          '3. 批量导入性能与安全：使用单事务（Transaction）批量提交并开启 WAL 模式减少磁盘同步开销；导入前对字段做清洗与参数校验，异常时自动回滚保证原子性。',
      analysis: '解答/论述题建议按「核心优势 → 查询能力 → 工程落地（事务/WAL/回滚）」三层展开。',
      questionType: 'jie_da',
      createdAt: createdAt,
    ),

    // ── 第4章 病例串题（复合材料，3 题同组）─────────────────────────────
    Question(
      bankId: bankId,
      chapter: '第4章 病例串题（复合材料）',
      knowledgePoint: '急性心肌梗死诊治',
      material: caseMaterial,
      groupKey: 'sample_case_ami_001',
      groupOrder: 1,
      title: '根据患者病史、心电图及心肌标志物结果，最可能的初步诊断是？',
      options: const [
        '稳定型心绞痛',
        '急性前壁 ST 段抬高型心肌梗死（STEMI）',
        '急性心包炎',
        '主动脉夹层',
      ],
      correctAnswer: 'B',
      analysis:
          '胸骨后压榨性痛持续 >30 分钟不缓解 + V1–V4（前壁）导联 ST 段弓背向上抬高 + cTnI 升高，符合急性前壁 STEMI 诊断标准。',
      questionType: 'single_choice',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第4章 病例串题（复合材料）',
      knowledgePoint: '急性心肌梗死诊治',
      material: caseMaterial,
      groupKey: 'sample_case_ami_001',
      groupOrder: 2,
      title: '针对该患者急诊初期的规范处理措施，以下哪些选项正确？（多选）',
      options: const [
        '持续心电监护与吸氧（若 SpO2 < 90%）',
        '嚼服负荷剂量阿司匹林并联合 P2Y12 受体拮抗剂双抗血小板',
        '尽早评估并启动急诊冠脉介入治疗（直接 PCI）以开通梗死相关血管',
        '立即让患者下床快走以促进侧支循环建立',
      ],
      correctAnswer: 'A,B,C',
      analysis: '急性 STEMI 需绝对卧床休息、监护、双抗血小板，并遵循「时间就是心肌」原则尽早行再灌注治疗（优先直接 PCI）；严禁剧烈活动。',
      questionType: 'multi_choice',
      createdAt: createdAt,
    ),
    Question(
      bankId: bankId,
      chapter: '第4章 病例串题（复合材料）',
      knowledgePoint: '急性心肌梗死诊治',
      material: caseMaterial,
      groupKey: 'sample_case_ami_001',
      groupOrder: 3,
      title: '简述该患者发病 24 小时内需重点警惕的最常见致死性并发症及监测要点。',
      options: const [],
      correctAnswer:
          '1. 发病 24 小时内最常见的致死性并发症是恶性室性心律失常（如室性心动过速、心室颤动）；'
          '2. 监测要点：持续心电监护、密切观察频发/多源/成对室早及 R-on-T 现象，备好除颤仪并及时纠正低钾、低镁等电解质紊乱。',
      analysis: '此小题演示复合材料题中可混排客观题与主观题，共享同一段顶置病例背景。',
      questionType: 'jian_da',
      createdAt: createdAt,
    ),
  ];
}
