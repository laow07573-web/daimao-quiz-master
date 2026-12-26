import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../models/question.dart';
import '../models/question_image.dart';
import '../utils/bounded_zip_reader.dart';
import '../utils/cloze_parser.dart';
import '../utils/image_occlusion.dart';
import '../utils/image_safety.dart';
import '../utils/question_image_tokens.dart';
import 'bank_file_service.dart';

/// 模板格式：Excel / CSV / Word。
enum TemplateFormat { xlsx, csv, docx }

/// 模板解析结果：题目 + 逐条错误（不抛异常，尽量把能解析的都给出）
class TemplateParseResult {
  final List<Question> questions;
  final List<String> errors;

  const TemplateParseResult(this.questions, this.errors);
}

/// 模板导入：生成模板文件 + 按规则解析（**不调用 AI**，无需 API Key）。
///
/// 覆盖全部 10 种题型与高级字段：
/// - 基础题型：单选题 / 多选题 / 判断题 / 填空题
/// - P1 主观三层秒评：名词解释 / 简答题 / 问答题
/// - P2 进阶题型：挖空题（Cloze 遮罩闪卡 `{{c1::答案::提示}}`）+ 复合材料/病例串题（背景材料 + 材料组号）
/// - P3 进阶题型：计算题（离线数值/单位等价 + 草稿纸）+ 图片遮挡题（归一化遮挡框）
/// - 章节（chapter）+ 知识点（knowledge_point）+ 配图（`{{img:文件名}}` / 图片列 / Word 内嵌图）
class TemplateImportService {
  /// 表头（顺序即模板列顺序）。
  /// 前 12 列（0..11）保持与历史版本完全一致，末尾追加章节、背景材料、材料组号、遮挡框，
  /// 保证老模板与新模板 100% 向前向后兼容。
  static const List<String> headers = [
    '题型',
    '题干',
    '知识点',
    '选项A',
    '选项B',
    '选项C',
    '选项D',
    '选项E',
    '选项F',
    '答案',
    '解析',
    '图片',
    '章节',
    '背景材料',
    '材料组号',
    '遮挡框',
  ];

  /// 模板示例行（共 14 题）：完整覆盖全部 10 种题型 + 复合材料病例串题 + 章节 + 遮挡框
  /// + LaTeX 二维矩阵多步计算题 + 阿拉伯语 RTL 自动排版示例。
  /// 注：前 3 题保持单选/多选/判断结构，保证历史回归契约与用户熟悉度。
  static const List<List<String>> _samples = [
    [
      '单选题',
      '血琼脂平板上呈灰白色、表面粗糙、有β溶血环的革兰阳性球菌最可能是？',
      '葡萄球菌',
      '金黄色葡萄球菌',
      '表皮葡萄球菌',
      '化脓性链球菌',
      '肺炎链球菌',
      '',
      '',
      'A',
      '金黄色葡萄球菌在血琼脂上灰白、粗糙、β溶血；化脓性链球菌为A群，菌落细小。',
      '',
      '第一章 细菌学基础',
      '',
      '',
      '',
    ],
    [
      '多选题',
      '细菌的致病性取决于哪些因素？',
      '细菌致病性',
      '毒力',
      '侵入数量',
      '侵入门户',
      '机体免疫力',
      '',
      '',
      'A,B,C,D',
      '四个选项均影响致病性。多选答案可写 A,B,C,D 或 ABCD。',
      '',
      '第一章 细菌学基础',
      '',
      '',
      '',
    ],
    [
      '判断题',
      '革兰阳性菌细胞壁的主要成分是肽聚糖。',
      '细菌细胞壁',
      '',
      '',
      '',
      '',
      '',
      '',
      '对',
      '革兰阳性菌肽聚糖层厚，占细胞壁干重50%以上。答案写「对/错」或「√/×」。',
      '',
      '第一章 细菌学基础',
      '',
      '',
      '',
    ],
    [
      '填空题',
      '霍乱弧菌的典型菌落是____，常用培养基是____。',
      '弧菌',
      '',
      '',
      '',
      '',
      '',
      '',
      '黄色；TCBS',
      '多个空按顺序用「；」分隔，导入后会按空逐一比对，也支持数值等价与括号别名（如「杜勒小体（Döhle 小体）」答主体、别名或全写均判对）。',
      '',
      '第二章 肠道杆菌与弧菌',
      '',
      '',
      '',
    ],
    [
      '挖空题',
      '免疫球蛋白中分子量最大、最早产生的是 {{c1::IgM::五聚体}}，唯一能通过胎盘的是 {{c2::IgG::抗感染主力}}。',
      '免疫球蛋白',
      '',
      '',
      '',
      '',
      '',
      '',
      'IgM；IgG',
      '挖空遮罩闪卡（Cloze）：题干用 {{c1::答案}} 或 {{c1::答案::提示}} 包裹；答案列留空也会自动从题干提取。',
      '',
      '第三章 免疫学基础',
      '',
      '',
      '',
    ],
    [
      '计算题',
      '将 0.3 mol NaCl 溶于水配成 400 mL 溶液，求该溶液的物质的量浓度。',
      '溶液浓度',
      '',
      '',
      '',
      '',
      '',
      '',
      '0.75 mol/L',
      'c = n / V = 0.3 / 0.4 = 0.75 mol/L。计算题离线支持分数（3/4）、百分数、科学计数法与常见单位等价判分，并自动提供草稿纸。',
      '',
      '第四章 医学化学',
      '',
      '',
      '',
    ],
    [
      '名词解释',
      '机会致病菌',
      '正常菌群',
      '',
      '',
      '',
      '',
      '',
      '',
      '1. 正常情况下寄居于人体体表或腔道且不致病；2. 当机体免疫力下降、菌群失调或寄居部位改变时可引起感染的微生物。',
      '名解/简答/问答支持三层秒评（0ms 采分点自动拆解 + 口述自评 + AI 流式精批），建议用「1. 2.」分点写标准答案。',
      '',
      '第一章 细菌学基础',
      '',
      '',
      '',
    ],
    [
      '简答题',
      '简述革兰阴性菌细胞壁的结构特点。',
      '细菌细胞壁',
      '',
      '',
      '',
      '',
      '',
      '',
      '1. 肽聚糖层较薄，仅 1～2 层且无五肽交联桥；2. 具有外膜结构，由脂蛋白、脂质双层与脂多糖组成；3. 外膜中的脂多糖（LPS）即内毒素，是主要致病物质。',
      '按「1. 2. 3.」或「；」分段即可被本地评分器自动拆分为可勾选采分点。',
      '',
      '第一章 细菌学基础',
      '',
      '',
      '',
    ],
    [
      '单选题',
      '（病例第 1 问）该患者最可能的诊断是？',
      '慢阻肺',
      '支气管哮喘',
      '慢性阻塞性肺疾病（COPD）',
      '支气管扩张',
      '肺结核',
      '',
      '',
      'B',
      '长期吸烟/反复咳痰史 + 桶状胸 + 过清音 + 呼气相延长符合 COPD 典型表现。',
      '',
      '第五章 呼吸系统病例',
      '患者男，62 岁，反复咳嗽、咳痰 15 年，活动后气促 3 年，加重 3 天。查体：桶状胸，双肺叩诊过清音，呼吸音减弱，呼气相延长。',
      'CASE-01',
      '',
    ],
    [
      '多选题',
      '（病例第 2 问）为明确诊断并评估严重程度，首选哪些检查？',
      '慢阻肺',
      '肺功能检查（支气管舒张试验）',
      '胸部 X 线或 CT',
      '动脉血气分析',
      '骨髓穿刺',
      '',
      '',
      'A,B,C',
      '同属「材料组号 = CASE-01」的后续小题可留空「背景材料」，导入时会自动继承首题材料并成组连贯出题。',
      '',
      '第五章 呼吸系统病例',
      '',
      'CASE-01',
      '',
    ],
    [
      '图片遮挡题',
      '点击遮罩回忆心脏解剖示意图中的两个关键部位（配图放入同目录并在图片列填写文件名即可显示底图）。',
      '心脏解剖',
      '',
      '',
      '',
      '',
      '',
      '',
      '左心室；二尖瓣',
      '遮挡框使用归一化坐标（0~1），支持简写「x,y,w,h:标签; ...」或标准 JSON；也可导入后在答题页直接手绘框选遮挡区域。',
      '',
      '第六章 解剖图谱',
      '',
      '',
      '0.22,0.52,0.24,0.14:左心室; 0.48,0.44,0.20,0.12:二尖瓣',
    ],
    [
      '问答题',
      '论述休克微循环缺血期与淤血期的关键机制差异。',
      '休克病理生理',
      '',
      '',
      '',
      '',
      '',
      '',
      '1. 缺血期以微动脉、后微动脉及毛细血管前括约肌收缩为主，真毛细血管网关闭，少灌少流、灌少于流；2. 淤血期因局部酸中毒及代谢产物蓄积，前阻力血管舒张而后阻力血管仍收缩，呈多灌少流、灌大于流；3. 缺血期组织灌流不足但尚有代偿能力，淤血期易致静脉淤血、回心血量锐减并向 DIC 演进。',
      '问答题（jie_da）与名解/简答共用三层秒评（0ms 采分点 + 口述核对 + AI 精批），也支持草稿/拍照多模态判分。',
      '',
      '第七章 病理生理学',
      '',
      '',
      '',
    ],
    [
      '计算题',
      r'已知 2 阶实对称矩阵 $A = \begin{pmatrix} 2 & 1 \\ 1 & 2 \end{pmatrix}$，求 $A$ 的特征值与正交相似对角化矩阵 $\Lambda$。',
      '实对称矩阵对角化',
      '',
      '',
      '',
      '',
      '',
      '',
      '1. 特征方程 '
          r'$|\lambda E - A| = \begin{vmatrix} \lambda - 2 & -1 \\ -1 & \lambda - 2 \end{vmatrix} = (\lambda - 1)(\lambda - 3) = 0$'
          '，得特征值 '
          r'$\lambda_1 = 1, \lambda_2 = 3$'
          '；\n'
          r'2. 单位正交特征向量构成正交矩阵 $Q = \frac{1}{\sqrt{2}} \begin{pmatrix} 1 & 1 \\ -1 & 1 \end{pmatrix}$；'
          '\n'
          r'3. 正交相似对角化结果 $\Lambda = Q^T A Q = \begin{pmatrix} 1 & 0 \\ 0 & 3 \end{pmatrix}$。',
      '含 LaTeX 二维矩阵、多行步骤或证明的复杂计算题，刷题时自动路由主观采分自评，并支持草稿纸/拍照多模态判分与「跳过本题」。',
      '',
      '第八章 高等数学与线性代数',
      '',
      '',
      '',
    ],
    [
      '单选题',
      'ستقلع الرحلة الأخيرة في (ساعة) 21:00. ما التعبير العربي الصحيح؟',
      '阿拉伯语时间表达',
      'الساعة الحادية والعشرين',
      'الساعة العاشرة',
      'الساعة التاسعة',
      'الساعة الثامنة',
      '',
      '',
      'A',
      '包含阿拉伯语、希伯来语或波斯语等字符的题干与选项会自动启用 RTL 右向左排版，并修正混排时间/数字（如 21:00）语序。',
      '',
      '第九章 多语言 RTL 示例',
      '',
      '',
      '',
    ],
  ];

  /// 模板内置填写指南（同时用于 Excel 第二工作表「填写说明」与导入页速查弹窗）。
  static const List<List<String>> guideRows = [
    ['字段 / 题型', '写法说明', '示例'],
    ['单选题 / 多选题', '填写「选项A~F」，答案填字母（多选用逗号或连续字母）', '答案：A 或 A,C 或 AC'],
    ['判断题', '选项留空，答案填「对/错」「正确/错误」「√/×」「T/F」均可', '答案：对'],
    ['填空题', '题干用 ____ 占位，多空答案按顺序用「；」分隔，支持数值等价与括号别名（答主体、别名或全写均判对）', '答案：杜勒小体（Döhle 小体）；TCBS'],
    ['挖空题（Cloze）', '题干中用 {{c1::答案}} 或 {{c1::答案::提示}} 标出遮罩空；答案列可留空自动提取', '{{c1::IgM::五聚体}}'],
    ['计算题（Calc）', '简单计算支持数值/分数/百分数/科学计数法/π/√ 与单位等价离线判分；含 LaTeX 矩阵/多步推导的复杂计算题自动走主观采分、草稿/拍照多模态判分与「跳过本题」', r'0.75 mol/L 或 \begin{pmatrix}1&0\\0&3\end{pmatrix}'],
    ['名词解释 / 简答 / 问答', '支持三层秒评（0ms 采分点 + 口述核对 + AI 精批），也支持多模态作答判分；建议用「1. 2.」分点写答案', '1. 要点一；2. 要点二'],
    ['复合材料 / 病例串题', '填写「背景材料」并给同组小题填相同「材料组号」；后续小题材料列可留空自动继承', '材料组号：CASE-01'],
    ['图片遮挡题', '在「图片」列或题干写 {{img:文件名}}，并在「遮挡框」列填归一化坐标（0~1）', '0.2,0.5,0.25,0.14:左心室'],
    ['多语言（RTL 自动排版）', '题干或选项包含阿拉伯语、希伯来语、波斯语时自动切换 RTL 方向，无需额外字段', '21:00 -> الساعة الحادية والعشرين'],
    ['Word 模板多行续写', 'Word 的【题干】【材料】【答案】【解析】支持直接换行写多段内容，遇到下一个【标签】、选项或空行前会自动续接', '【答案】1. 第一步\n2. 第二步'],
    ['章节 / 知识点', '用于循序渐进按章节分段闯关与错题本薄弱知识点雷达，均选填', '章节：第一章 / 知识点：葡萄球菌'],
    ['配图（通用）', '图片放模板同目录或同级 images/ 文件夹，正文写 {{img:文件名}} 或填图片列', '{{img:heart.png}}'],
  ];

  // ======================== 生成模板 ========================

  /// CSV（UTF-8 + BOM，Excel 双击打开不乱码）
  static List<int> buildCsvBytes() {
    final buf = StringBuffer();
    buf.writeln(_csvRow(headers));
    for (final row in _samples) {
      buf.writeln(_csvRow(row));
    }
    return <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(buf.toString())];
  }

  static String _csvRow(List<String> cells) => cells.map((c) {
        if (c.contains(',') || c.contains('"') || c.contains('\n')) {
          return '"${c.replaceAll('"', '""')}"';
        }
        return c;
      }).join(',');

  static String _buildSheetXml(List<List<String>> rows) {
    final sheet = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..write('<worksheet xmlns="http://schemas.openxmlformats.org/'
          'spreadsheetml/2006/main"><sheetData>');
    for (var r = 0; r < rows.length; r++) {
      sheet.write('<row r="${r + 1}">');
      for (var c = 0; c < rows[r].length; c++) {
        final ref = '${_colName(c)}${r + 1}';
        final v = rows[r][c];
        if (v.isEmpty) continue;
        sheet.write('<c r="$ref" t="inlineStr"><is><t xml:space="preserve">'
            '${_escapeXml(v)}</t></is></c>');
      }
      sheet.write('</row>');
    }
    sheet.write('</sheetData></worksheet>');
    return sheet.toString();
  }

  /// Excel (.xlsx)：双 sheet（sheet1「题目」+ sheet2「填写说明」），inlineStr 零依赖。
  static List<int> buildXlsxBytes() {
    final dataSheetXml = _buildSheetXml(<List<String>>[headers, ..._samples]);
    final guideSheetXml = _buildSheetXml(guideRows);

    const contentTypes =
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '</Types>';
    const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>';
    const workbook = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets>'
        '<sheet name="题目" sheetId="1" r:id="rId1"/>'
        '<sheet name="填写说明" sheetId="2" r:id="rId2"/>'
        '</sheets></workbook>';
    const wbRels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>'
        '</Relationships>';

    final archive = Archive();
    void add(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    add('[Content_Types].xml', contentTypes);
    add('_rels/.rels', rels);
    add('xl/workbook.xml', workbook);
    add('xl/_rels/workbook.xml.rels', wbRels);
    add('xl/worksheets/sheet1.xml', dataSheetXml);
    add('xl/worksheets/sheet2.xml', guideSheetXml);
    return ZipEncoder().encode(archive)!;
  }

  /// Word (.docx)：纯段落模板，段落格式即解析规则，支持全部 10 种题型与高级标签。
  static List<int> buildDocxBytes() {
    final paras = <String>[
      '猫卷 · 题库导入模板（全题型版）',
      '用法：一题一块，题与题之间空一行。'
          '【题型】支持：单选题 / 多选题 / 判断题 / 填空题 / 挖空题 / 计算题 / 名词解释 / 简答题 / 问答题 / 图片遮挡题。',
      '高级标签（均为选填）：【章节】用于循序渐进按章闯关；【知识点】用于错题雷达；'
          '【材料】与【组号】用于 A3/A4 病例串题与阅读理解（同组号后续小题可省略【材料】自动共享）；'
          '【遮挡框】用于图片遮挡题，写「x,y,w,h:标签; ...」（0~1 归一化坐标）或 JSON。',
      '配图：把图片放在本模板同一文件夹（或 images 文件夹），在题干/选项/解析/材料里写 {{img:文件名}}，'
          '或直接在 Word 正文中粘贴图片；也可用「图片：a.png|b.png」贴在题末。',
      '',
      '【题型】单选题',
      '【章节】第一章 细菌学基础',
      '【题干】革兰阳性菌细胞壁的主要成分是？',
      '【知识点】细菌细胞壁',
      'A. 肽聚糖',
      'B. 脂多糖',
      'C. 外膜',
      '【答案】A',
      '【解析】革兰阳性菌肽聚糖层厚；脂多糖与外膜是革兰阴性菌的特征。',
      '',
      '【题型】多选题',
      '【章节】第一章 细菌学基础',
      '【题干】影响细菌致病性的因素包括？',
      '【知识点】细菌致病性',
      'A. 毒力',
      'B. 侵入数量',
      'C. 侵入门户',
      'D. 机体免疫力',
      '【答案】A,B,C,D',
      '【解析】四项均影响致病性。',
      '',
      '【题型】判断题',
      '【章节】第一章 细菌学基础',
      '【题干】细菌的芽孢是繁殖体。',
      '【知识点】细菌细胞壁',
      '【答案】错',
      '【解析】芽孢是休眠体，不是繁殖体。',
      '',
      '【题型】填空题',
      '【章节】第二章 肠道杆菌与弧菌',
      '【题干】霍乱弧菌的典型菌落是____，常用培养基是____。',
      '【知识点】弧菌',
      '【答案】黄色；TCBS',
      '【解析】多个空按顺序用「；」分隔，也支持数值等价判分。',
      '',
      '【题型】挖空题',
      '【章节】第三章 免疫学基础',
      '【题干】免疫球蛋白中分子量最大的是 {{c1::IgM::五聚体}}，唯一能通过胎盘的是 {{c2::IgG::抗感染主力}}。',
      '【知识点】免疫球蛋白',
      '【答案】IgM；IgG',
      '【解析】Cloze 挖空遮罩闪卡支持 {{c1::答案}} 与 {{c1::答案::提示}}，【答案】留空也会自动提取。',
      '',
      '【题型】计算题',
      '【章节】第四章 医学化学',
      '【题干】将 0.3 mol NaCl 溶于水配成 400 mL 溶液，求物质的量浓度。',
      '【知识点】溶液浓度',
      '【答案】0.75 mol/L',
      '【解析】离线自动等价判分（3/4、0.75、75% 与常见单位换算），并自动开启草稿纸联动。',
      '',
      '【题型】名词解释',
      '【章节】第一章 细菌学基础',
      '【题干】机会致病菌',
      '【知识点】正常菌群',
      '【答案】1. 正常情况下寄居人体不致病；2. 当免疫力下降、菌群失调或寄居部位改变时引起感染的微生物。',
      '【解析】名解/简答/问答支持三层秒评（0ms 采分点自评 + 口述核对 + AI 流式精批），推荐按「1. 2.」分点。',
      '',
      '【题型】简答题',
      '【章节】第一章 细菌学基础',
      '【题干】简述革兰阴性菌细胞壁的结构特点。',
      '【知识点】细菌细胞壁',
      '【答案】1. 肽聚糖层较薄，无五肽交联桥；2. 具有由脂蛋白、脂质双层和脂多糖构成的外膜；3. 脂多糖（LPS）即内毒素，是主要致病物质。',
      '【解析】按序号或分号分点书写，答题页会自动拆为可逐条勾选的采分点。',
      '',
      '【题型】单选题',
      '【章节】第五章 呼吸系统病例',
      '【组号】CASE-01',
      '【材料】患者男，62 岁，反复咳嗽、咳痰 15 年，活动后气促 3 年，加重 3 天。查体：桶状胸，双肺叩诊过清音，呼气相延长。',
      '【题干】（病例第 1 问）该患者最可能的诊断是？',
      '【知识点】慢阻肺',
      'A. 支气管哮喘',
      'B. 慢性阻塞性肺疾病（COPD）',
      'C. 支气管扩张',
      'D. 肺结核',
      '【答案】B',
      '【解析】同【组号】的小题在刷题时会自动聚拢成串并共享上方病例材料。',
      '',
      '【题型】多选题',
      '【章节】第五章 呼吸系统病例',
      '【组号】CASE-01',
      '【题干】（病例第 2 问）为明确诊断并评估严重程度，首选哪些检查？',
      '【知识点】慢阻肺',
      'A. 肺功能检查（支气管舒张试验）',
      'B. 胸部 X 线或 CT',
      'C. 动脉血气分析',
      'D. 骨髓穿刺',
      '【答案】A,B,C',
      '【解析】同组号后续小题无需重复粘贴【材料】，导入时自动继承。',
      '',
      '【题型】图片遮挡题',
      '【章节】第六章 解剖图谱',
      '【题干】点击遮罩回忆心脏解剖示意图中的两个关键部位（可将原图直接粘贴到此行，或在下方写「图片：文件名」）。',
      '【知识点】心脏解剖',
      '【遮挡框】0.22,0.52,0.24,0.14:左心室; 0.48,0.44,0.20,0.12:二尖瓣',
      '【答案】左心室；二尖瓣',
      '【解析】遮挡框支持归一化简写「x,y,w,h:标签」或 JSON；也可导入后在答题页直接手绘框选。',
      '',
      '【题型】问答题',
      '【章节】第七章 病理生理学',
      '【题干】论述休克微循环缺血期与淤血期的关键机制差异。',
      '【知识点】休克病理生理',
      '【答案】1. 缺血期以微动脉、后微动脉及毛细血管前括约肌收缩为主，真毛细血管网关闭，少灌少流、灌少于流；',
      '2. 淤血期因局部酸中毒及代谢产物蓄积，前阻力血管舒张而后阻力血管仍收缩，呈多灌少流、灌大于流；',
      '3. 缺血期尚有代偿能力，淤血期易致静脉淤血并向 DIC 演进。',
      '【解析】问答题（jie_da）与名解/简答共用三层秒评（0ms 采分点 + 口述核对 + AI 精批），也支持多模态判分。',
      '',
      '【题型】计算题',
      '【章节】第八章 高等数学与线性代数',
      r'【题干】已知 2 阶实对称矩阵 $A = \begin{pmatrix} 2 & 1 \\ 1 & 2 \end{pmatrix}$，求 $A$ 的特征值与正交相似对角化矩阵 $\Lambda$。',
      '【知识点】实对称矩阵对角化',
      r'【答案】1. 特征方程 $|\lambda E - A| = \begin{vmatrix} \lambda - 2 & -1 \\ -1 & \lambda - 2 \end{vmatrix} = (\lambda - 1)(\lambda - 3) = 0$，得特征值 $\lambda_1 = 1, \lambda_2 = 3$；',
      r'2. 单位正交特征向量构成正交矩阵 $Q = \frac{1}{\sqrt{2}} \begin{pmatrix} 1 & 1 \\ -1 & 1 \end{pmatrix}$；',
      r'3. 正交相似对角化结果 $\Lambda = Q^T A Q = \begin{pmatrix} 1 & 0 \\ 0 & 3 \end{pmatrix}$。',
      '【解析】Word 模板的【题干】【材料】【答案】【解析】现已支持直接多行续写；',
      '含 LaTeX 二维矩阵或多步推导的复杂计算题自动走主观采分、草稿/拍照多模态判分与「跳过本题」。',
      '',
      '【题型】单选题',
      '【章节】第九章 多语言 RTL 示例',
      '【题干】ستقلع الرحلة الأخيرة في (ساعة) 21:00. ما التعبير العربي الصحيح؟',
      '【知识点】阿拉伯语时间表达',
      'A. الساعة الحادية والعشرين',
      'B. الساعة العاشرة',
      'C. الساعة التاسعة',
      'D. الساعة الثامنة',
      '【答案】A',
      '【解析】包含阿拉伯语、希伯来语或波斯语的题干与选项会自动启用 RTL 右向左排版，并修正混排时间/数字（如 21:00）语序。',
    ];
    final doc = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..write('<w:document xmlns:w="http://schemas.openxmlformats.org/'
          'wordprocessingml/2006/main"><w:body>');
    for (final p in paras) {
      doc.write('<w:p><w:r><w:t xml:space="preserve">'
          '${_escapeXml(p)}</w:t></w:r></w:p>');
    }
    doc.write('</w:body></w:document>');

    const contentTypes =
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
        '</Types>';
    const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
        '</Relationships>';

    final archive = Archive();
    void add(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    add('[Content_Types].xml', contentTypes);
    add('_rels/.rels', rels);
    add('word/document.xml', doc.toString());
    return ZipEncoder().encode(archive)!;
  }

  /// 生成标准 JSON 示例模板（含全题型、复合材料嵌套写法、Cloze、Calc、图片遮挡框），
  /// 生成的文件可直接走「选择文件 → JSON 直接入库」完整往返导入。
  static List<int> buildJsonTemplateBytes() {
    final parsed = _parseRows([headers, ..._samples]);
    final items = <Map<String, dynamic>>[];
    final emittedGroups = <String>{};
    for (final q in parsed.questions) {
      final gk = q.groupKey?.trim();
      if (gk != null && gk.isNotEmpty) {
        if (!emittedGroups.add(gk)) continue;
        final subs = parsed.questions.where((x) => x.groupKey == gk).toList();
        items.add({
          'material': subs.first.material,
          'group_key': gk,
          if (subs.first.chapter != null) 'chapter': subs.first.chapter,
          if (subs.first.knowledgePoint != null)
            'knowledge_point': subs.first.knowledgePoint,
          'sub_questions': [
            for (final s in subs)
              {
                'question_type': s.questionType,
                'title': s.title,
                if (s.options.isNotEmpty) 'options': s.options,
                'correct_answer': s.correctAnswer,
                if (s.analysis != null) 'analysis': s.analysis,
                if (s.knowledgePoint != null)
                  'knowledge_point': s.knowledgePoint,
              },
          ],
        });
        continue;
      }
      final boxes = q.occlusionBoxes;
      items.add({
        'question_type': q.questionType,
        'title': q.title,
        if (q.options.isNotEmpty) 'options': q.options,
        'correct_answer': q.correctAnswer,
        if (q.analysis != null) 'analysis': q.analysis,
        if (q.knowledgePoint != null) 'knowledge_point': q.knowledgePoint,
        if (q.chapter != null) 'chapter': q.chapter,
        if (boxes.isNotEmpty)
          'occlusions': [for (final b in boxes) b.toMap()],
      });
    }
    final payload = const JsonEncoder.withIndent('  ').convert({
      'format': BankFileService.formatMarker,
      'name': '猫卷全题型示例模板',
      'count': parsed.questions.length,
      'questions': items,
    });
    return utf8.encode(payload);
  }

  /// 模板建议文件名
  static String fileNameOf(TemplateFormat f) => switch (f) {
        TemplateFormat.xlsx => '猫卷题库模板.xlsx',
        TemplateFormat.csv => '猫卷题库模板.csv',
        TemplateFormat.docx => '猫卷题库模板.docx',
      };

  static const String jsonTemplateFileName = '猫卷题库模板.json';

  static List<int> bytesOf(TemplateFormat f) => switch (f) {
        TemplateFormat.xlsx => buildXlsxBytes(),
        TemplateFormat.csv => buildCsvBytes(),
        TemplateFormat.docx => buildDocxBytes(),
      };

  // ======================== 解析模板 ========================

  /// 按扩展名分派解析。不抛异常：解析不了的写进 errors。
  static Future<TemplateParseResult> parseFile(String path,
      {String? bankName}) async {
    final lower = path.toLowerCase();
    try {
      final file = File(path);
      if (await file.exists() && await file.length() > _maxTemplateFileBytes) {
        return const TemplateParseResult([], ['模板文件过大（超过 50MB 上限），请拆分后再导入']);
      }
      if (lower.endsWith('.csv')) {
        final text = await _readTextFile(path);
        return _attachTemplateImages(
            _parseCsv(text, bankName: bankName), path);
      }
      if (lower.endsWith('.xlsx')) {
        final bytes = await file.readAsBytes();
        final rows = _readXlsxRows(bytes);
        return _attachTemplateImages(_parseRows(rows, source: bankName), path);
      }
      if (lower.endsWith('.docx')) {
        final bytes = await file.readAsBytes();
        final content = _readDocxContent(bytes);
        return _attachTemplateImages(
            _parseDocxParagraphs(content.paragraphs), path,
            inlineMedia: content.media);
      }
      return const TemplateParseResult(
          [], ['不支持的文件类型：只支持 .xlsx / .csv / .docx 模板']);
    } on FormatException catch (e) {
      return TemplateParseResult([], ['解析失败：${e.message}']);
    } catch (e) {
      return TemplateParseResult(const [], ['解析失败：$e']);
    }
  }

  // ======================== 模板配图 ========================

  /// 模板里的插图标记：`{{img:文件名}}`，可出现在题干、选项、解析、材料任意位置。
  static final RegExp _imageRefPattern = RegExp(r'\{\{img:([^{}]+)\}\}');

  static const int _maxImageBytes = 512 * 1024;
  static const int _maxImageEdge = 1280;

  /// 「图片」列 / 「图片：」行里的文件名拆分（多个用 | , ; 、 换行分隔）
  static List<String> splitImageNames(String raw) {
    return raw
        .split(RegExp(r'[|,;、\n]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// Word 里直接粘贴的图片在解析时会被换成 `{{img:media:文件名}}`，
  /// 图片字节从 docx 包里读，这里用同一个前缀区分。
  static const String _inlineMediaPrefix = 'media:';

  /// 把题干/选项/解析/材料里的 `{{img:文件名}}` 换成真图片，并挂到题目上。
  static Future<TemplateParseResult> _attachTemplateImages(
      TemplateParseResult result, String templatePath,
      {Map<String, Uint8List> inlineMedia = const {}}) async {
    if (result.questions.isEmpty) return result;
    final dir = File(templatePath).parent;
    final errors = List<String>.of(result.errors);

    final order = <String>[];
    void scan(String? text) {
      if (text == null) return;
      for (final m in _imageRefPattern.allMatches(text)) {
        final name = m.group(1)!.trim();
        if (name.isNotEmpty && !order.contains(name)) order.add(name);
      }
    }

    for (final q in result.questions) {
      scan(q.title);
      for (final o in q.options) {
        scan(o);
      }
      scan(q.analysis);
      scan(q.material);
    }
    if (order.isEmpty) return result;

    final pool = <int, QuestionImage>{};
    final slotOf = <String, int>{};
    for (var i = 0; i < order.length; i++) {
      final name = order[i];
      final inline = name.startsWith(_inlineMediaPrefix)
          ? inlineMedia[name.substring(_inlineMediaPrefix.length)]
          : null;
      final prepared = name.startsWith(_inlineMediaPrefix)
          ? (inline == null ? null : _prepareImageBytes(inline, name))
          : await _prepareTemplateImage(_resolveImageFile(dir, name));
      if (prepared == null) {
        errors.add(name.startsWith(_inlineMediaPrefix)
            ? '不支持的图片格式：$name'
            : '图片未找到、格式不支持或无法读取：$name（请把图片与模板放在同一文件夹）');
        continue;
      }
      slotOf[name] = i;
      pool[i] = QuestionImage(
        position: i,
        mime: prepared.mime,
        width: prepared.width,
        height: prepared.height,
        anchor: 'template:$name',
        content: prepared.bytes,
      );
    }
    if (pool.isEmpty) {
      final stripped = [
        for (final q in result.questions)
          q.copyWith(
            title: _stripImageRefs(q.title),
            options: q.options.map(_stripImageRefs).toList(),
            analysis: q.analysis == null ? null : _stripImageRefs(q.analysis!),
            material: q.material == null ? null : _stripImageRefs(q.material!),
          ),
      ];
      return TemplateParseResult(stripped, errors);
    }

    String rewrite(String text) {
      return text.replaceAllMapped(_imageRefPattern, (m) {
        final slot = slotOf[m.group(1)!.trim()];
        return slot == null ? '' : '{{img:$slot}}';
      });
    }

    final rewritten = [
      for (final q in result.questions)
        q.copyWith(
          title: rewrite(q.title),
          options: q.options.map(rewrite).toList(),
          analysis: q.analysis == null ? null : rewrite(q.analysis!),
          material: q.material == null ? null : rewrite(q.material!),
        ),
    ];
    final materialized =
        materializeQuestionImages(questions: rewritten, pool: pool);
    materialized.orphans.forEach((_, image) {
      errors.add('图片没能挂到题目上：${image.anchor ?? ''}');
    });
    return TemplateParseResult(materialized.questions, errors);
  }

  static String _stripImageRefs(String text) =>
      text.replaceAll(_imageRefPattern, '');

  static const int _maxTemplateFileBytes = 50 * 1024 * 1024;
  static const int _maxZipEntries = 2000;
  static const int _maxZipTotalBytes = 100 * 1024 * 1024;
  static const int _maxZipXmlBytes = 20 * 1024 * 1024;
  static const int _maxXlsxColumns = 256;

  /// 按文件名找图片：仅允许模板目录或模板目录下 `images/` 内的相对路径。
  /// 严格禁止绝对路径、盘符、UNC 路径与目录穿越，防止外部模板读取任意本地图片或触发 SMB 外连。
  static File? _resolveImageFile(Directory dir, String name) {
    final clean = name.replaceAll('\\', '/').trim();
    if (clean.isEmpty ||
        clean.contains('..') ||
        clean.contains(':') ||
        clean.startsWith('/') ||
        p.isAbsolute(clean)) {
      return null;
    }
    final baseDir = _canonicalDir(dir.path);
    final sep = Platform.pathSeparator;
    final relative = clean.replaceAll('/', sep);
    final candidates = <File>[
      File('${dir.path}$sep$relative'),
      File('${dir.path}$sep${'images'}$sep$relative'),
    ];
    for (final f in candidates) {
      if (!f.existsSync()) continue;
      final resolved = _canonicalFile(f);
      if (resolved != null && _isInsideDir(baseDir, resolved)) {
        return f;
      }
    }
    return null;
  }

  static String _canonicalDir(String dirPath) {
    try {
      return p.canonicalize(Directory(dirPath).resolveSymbolicLinksSync());
    } catch (_) {
      return p.canonicalize(dirPath);
    }
  }

  static String? _canonicalFile(File f) {
    try {
      return p.canonicalize(f.resolveSymbolicLinksSync());
    } catch (_) {
      return null;
    }
  }

  static bool _isInsideDir(String baseDir, String targetFile) {
    final base = Platform.isWindows ? baseDir.toLowerCase() : baseDir;
    final target = Platform.isWindows ? targetFile.toLowerCase() : targetFile;
    if (target == base) return false;
    final prefix = base.endsWith(Platform.pathSeparator)
        ? base
        : '$base${Platform.pathSeparator}';
    return target.startsWith(prefix);
  }

  /// 读磁盘图 + 取宽高；超出上限（长边 >1280 或 >512KB）时压成 JPEG
  static Future<
      ({Uint8List bytes, String mime, int width, int height})?> _prepareTemplateImage(
      File? file) async {
    if (file == null) return null;
    Uint8List raw;
    try {
      if (await file.length() > ImageSafety.maxRawImageBytes) return null;
      raw = await file.readAsBytes();
    } catch (_) {
      return null;
    }
    return _prepareImageBytes(raw, file.path);
  }

  /// 内存图 → 可入库的字节。
  static ({Uint8List bytes, String mime, int width, int height})?
      _prepareImageBytes(Uint8List raw, String name) {
    final inspection = ImageSafety.inspect(raw);
    if (inspection == null) return null;
    final decoded = img.decodeImage(raw);
    if (decoded == null) return null;
    final nativeMime = _nativeMimeOf(raw);
    var bytes = raw;
    var mime = nativeMime ?? 'image/jpeg';
    var width = decoded.width;
    var height = decoded.height;
    final edge = math.max(width, height);
    final needsTranscode = nativeMime == null;
    if (needsTranscode ||
        bytes.length > _maxImageBytes ||
        edge > _maxImageEdge) {
      var im = decoded;
      if (edge > _maxImageEdge) {
        final s = _maxImageEdge / edge;
        im = img.copyResize(im,
            width: math.max(1, (im.width * s).round()),
            height: math.max(1, (im.height * s).round()),
            interpolation: img.Interpolation.linear);
      }
      var out = Uint8List.fromList(img.encodeJpg(im, quality: 85));
      while (out.length > _maxImageBytes && im.width > 128 && im.height > 128) {
        im = img.copyResize(im,
            width: math.max(1, (im.width * 0.8).round()),
            height: math.max(1, (im.height * 0.8).round()),
            interpolation: img.Interpolation.linear);
        out = Uint8List.fromList(img.encodeJpg(im, quality: 75));
      }
      bytes = out;
      mime = 'image/jpeg';
      width = im.width;
      height = im.height;
    }
    return (bytes: bytes, mime: mime, width: width, height: height);
  }

  static String? _nativeMimeOf(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return 'image/gif';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    return null;
  }

  /// 读文本：只接受 UTF-8（自动去 BOM）。
  static Future<String> _readTextFile(String path) async {
    final bytes = await File(path).readAsBytes();
    var start = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      start = 3;
    }
    try {
      return utf8.decode(bytes.sublist(start));
    } on FormatException {
      throw const FormatException(
          'CSV 不是 UTF-8 编码（可能是 GBK）。请用 Excel「另存为 → CSV UTF-8」，或直接改用 .xlsx 模板');
    }
  }

  static TemplateParseResult _parseCsv(String text, {String? bankName}) {
    final rows = <List<String>>[];
    final cell = StringBuffer();
    var row = <String>[];
    var inQuotes = false;
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      if (inQuotes) {
        if (ch == '"') {
          if (i + 1 < text.length && text[i + 1] == '"') {
            cell.write('"');
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          cell.write(ch);
        }
        continue;
      }
      if (ch == '"') {
        inQuotes = true;
      } else if (ch == ',') {
        row.add(cell.toString().trim());
        cell.clear();
      } else if (ch == '\n') {
        row.add(cell.toString().trim());
        cell.clear();
        rows.add(row);
        row = <String>[];
      } else if (ch != '\r') {
        cell.write(ch);
      }
    }
    if (cell.isNotEmpty || row.isNotEmpty) {
      row.add(cell.toString().trim());
      rows.add(row);
    }
    return _parseRows(rows, source: bankName);
  }

  /// 解析图片遮挡框单元格：同时兼容标准 JSON 数组与人类简写
  /// `0.22,0.52,0.24,0.14:左心室; 0.48,0.44,0.20,0.12:二尖瓣`。
  static String? parseOcclusionSpec(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('[')) {
      final decoded = OcclusionBox.decodeList(s);
      return OcclusionBox.encodeList(decoded);
    }
    final parts = s
        .split(RegExp(r'[;；|\n]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty);
    final boxes = <OcclusionBox>[];
    var idx = 0;
    for (final part in parts) {
      var coordPart = part;
      var label = '';
      final colonIdx = part.indexOf(RegExp(r'[:：]'));
      if (colonIdx > 0) {
        coordPart = part.substring(0, colonIdx).trim();
        label = part.substring(colonIdx + 1).trim();
      }
      final nums = coordPart
          .split(RegExp(r'[,，\s]+'))
          .where((e) => e.isNotEmpty)
          .map(double.tryParse)
          .toList();
      if (nums.length < 4 ||
          nums.take(4).any((v) => v == null || !v.isFinite)) {
        continue;
      }
      final x = nums[0]!;
      final y = nums[1]!;
      final w = nums[2]!;
      final h = nums[3]!;
      if (w <= 0 || h <= 0) continue;
      final clampedX = x.clamp(0.0, 0.99);
      final clampedY = y.clamp(0.0, 0.99);
      final rawIdx = nums.length >= 5 ? nums[4] : null;
      final imageIdx =
          (rawIdx != null && rawIdx.isFinite) ? rawIdx.round() : 0;
      boxes.add(OcclusionBox(
        id: 'occ_${++idx}',
        x: clampedX,
        y: clampedY,
        w: w.clamp(0.01, 1.0 - clampedX),
        h: h.clamp(0.01, 1.0 - clampedY),
        label: label,
        imageIndex: imageIdx < 0 ? 0 : imageIdx,
      ));
    }
    return OcclusionBox.encodeList(boxes);
  }

  /// 表格行 → 题目。首行是表头时按表头映射列；否则按固定列序。
  static TemplateParseResult _parseRows(List<List<String>> rows,
      {String? source}) {
    final questions = <Question>[];
    final errors = <String>[];
    if (rows.isEmpty) {
      return const TemplateParseResult([], ['表格是空的']);
    }
    var headerIndex = -1;
    for (var i = 0; i < rows.length && i < 5; i++) {
      if (rows[i].contains('题干')) {
        headerIndex = i;
        break;
      }
    }
    final header = headerIndex >= 0 ? rows[headerIndex] : const <String>[];
    int colOfAny(List<String> names, int fallback) {
      if (header.isEmpty) return fallback;
      for (final name in names) {
        final i = header.indexOf(name);
        if (i >= 0) return i;
      }
      return -1;
    }

    final cType = colOfAny(['题型'], 0);
    final cTitle = colOfAny(['题干'], 1);
    final newFixedLayout = header.isEmpty &&
        rows.skip(headerIndex + 1).any((r) => r.length >= 12);
    final cKp = header.isEmpty
        ? (newFixedLayout ? 2 : -1)
        : header.indexOf('知识点');
    final cAnswer = colOfAny(['答案'], newFixedLayout ? 9 : 8);
    final cAnalysis = colOfAny(['解析'], newFixedLayout ? 10 : 9);
    final cImage = colOfAny(['图片'], newFixedLayout ? 11 : 10);
    final cChapter = colOfAny(['章节', '所属章节'], newFixedLayout ? 12 : -1);
    final cMaterial =
        colOfAny(['背景材料', '材料', '病例', '共用材料'], newFixedLayout ? 13 : -1);
    final cGroupKey =
        colOfAny(['材料组号', '组号', '题组', 'group_key'], newFixedLayout ? 14 : -1);
    final cOcclusion =
        colOfAny(['遮挡框', '图片遮挡', 'occlusion_json'], newFixedLayout ? 15 : -1);

    final optionCols = <int>[];
    if (header.isEmpty) {
      final start = newFixedLayout ? 3 : 2;
      for (var i = start; i <= start + 5; i++) {
        optionCols.add(i);
      }
    } else {
      for (var i = 0; i < header.length; i++) {
        if (header[i].trim().startsWith('选项')) optionCols.add(i);
      }
    }

    final groupMaterial = <String, String>{};
    final groupOrderCounter = <String, int>{};

    for (var r = headerIndex + 1; r < rows.length; r++) {
      final row = rows[r];
      String cell(int i) => i >= 0 && i < row.length ? row[i].trim() : '';
      final title = cell(cTitle);
      if (title.isEmpty) continue;
      final options = <String>[];
      for (final i in optionCols) {
        final v = cell(i);
        if (v.isNotEmpty) options.add(v);
      }
      final rawType = cell(cType);
      final rawAnswer = cell(cAnswer);
      final occlusionJson = parseOcclusionSpec(cell(cOcclusion));
      final questionType = _normalizeType(
        rawType,
        options.length,
        answer: rawAnswer,
        title: title,
        hasOcclusion: occlusionJson != null,
      );
      final imageRefs = splitImageNames(cell(cImage));
      final titleWithImages = imageRefs.isEmpty
          ? title
          : '$title\n${imageRefs.map((n) => '{{img:$n}}').join('\n')}';

      final chapter = cell(cChapter);
      final rawGroupKey = cell(cGroupKey);
      var material = cell(cMaterial);
      int? groupOrder;
      if (rawGroupKey.isNotEmpty) {
        if (material.isNotEmpty) {
          groupMaterial[rawGroupKey] = material;
        } else if (groupMaterial.containsKey(rawGroupKey)) {
          material = groupMaterial[rawGroupKey]!;
        }
        groupOrder = (groupOrderCounter[rawGroupKey] ?? 0) + 1;
        groupOrderCounter[rawGroupKey] = groupOrder;
      }

      var normalizedAnswer =
          _normalizeAnswer(rawAnswer, options.length, type: questionType);
      if (questionType == 'cloze' &&
          normalizedAnswer.isEmpty &&
          ClozeParser.hasClozeSyntax(title)) {
        normalizedAnswer = ClozeParser.extractAnswers(title).join('；');
      } else if (questionType == 'image_occlusion' &&
          normalizedAnswer.isEmpty &&
          occlusionJson != null) {
        final labels = OcclusionBox.decodeList(occlusionJson)
            .map((b) => b.label)
            .where((l) => l.isNotEmpty)
            .toList();
        if (labels.isNotEmpty) normalizedAnswer = labels.join('；');
      }

      questions.add(Question(
        bankId: 0,
        title: titleWithImages,
        options: options,
        correctAnswer: normalizedAnswer,
        analysis: cell(cAnalysis).isEmpty ? null : cell(cAnalysis),
        questionType: questionType,
        source: source,
        knowledgePoint: cell(cKp).isEmpty ? null : cell(cKp),
        chapter: chapter.isEmpty ? null : chapter,
        material: material.isEmpty ? null : material,
        groupKey: rawGroupKey.isEmpty ? null : rawGroupKey,
        groupOrder: groupOrder,
        occlusionJson: occlusionJson,
        createdAt: DateTime.now().toIso8601String(),
      ));
    }
    if (questions.isEmpty) {
      errors.add('没有解析出题目：请确认表头含「题干」「答案」，且每题填了题干');
    }
    return TemplateParseResult(questions, errors);
  }

  /// Word 段落 → 题目：按【题型】【章节】【组号】【材料】【题干】【知识点】【遮挡框】【答案】【解析】与「A. xxx」规则扫。
  static TemplateParseResult _parseDocxParagraphs(List<String> paragraphs) {
    final questions = <Question>[];
    final errors = <String>[];
    String? type;
    String? title;
    String? answer;
    String? analysis;
    String? knowledgePoint;
    String? chapter;
    String? material;
    String? groupKey;
    String? occlusionRaw;
    String? activeField;
    final options = <String>[];
    final imageRefs = <String>[];

    final groupMaterial = <String, String>{};
    final groupOrderCounter = <String, int>{};

    void reset() {
      type = null;
      title = null;
      answer = null;
      analysis = null;
      knowledgePoint = null;
      chapter = null;
      material = null;
      groupKey = null;
      occlusionRaw = null;
      activeField = null;
      options.clear();
      imageRefs.clear();
    }

    void flush() {
      if (title == null || title!.trim().isEmpty) {
        reset();
        return;
      }
      var text = title!.trim();
      if (imageRefs.isNotEmpty) {
        text = '$text\n${imageRefs.map((n) => '{{img:$n}}').join('\n')}';
      }
      final occlusionJson = parseOcclusionSpec(occlusionRaw ?? '');
      final docType = _normalizeType(
        type ?? '',
        options.length,
        answer: answer ?? '',
        title: title!,
        hasOcclusion: occlusionJson != null,
      );

      final gk = (groupKey ?? '').trim();
      var mat = (material ?? '').trim();
      int? groupOrder;
      if (gk.isNotEmpty) {
        if (mat.isNotEmpty) {
          groupMaterial[gk] = mat;
        } else if (groupMaterial.containsKey(gk)) {
          mat = groupMaterial[gk]!;
        }
        groupOrder = (groupOrderCounter[gk] ?? 0) + 1;
        groupOrderCounter[gk] = groupOrder;
      }

      var normalizedAnswer =
          _normalizeAnswer(answer ?? '', options.length, type: docType);
      if (docType == 'cloze' &&
          normalizedAnswer.isEmpty &&
          ClozeParser.hasClozeSyntax(title!)) {
        normalizedAnswer = ClozeParser.extractAnswers(title!).join('；');
      } else if (docType == 'image_occlusion' &&
          normalizedAnswer.isEmpty &&
          occlusionJson != null) {
        final labels = OcclusionBox.decodeList(occlusionJson)
            .map((b) => b.label)
            .where((l) => l.isNotEmpty)
            .toList();
        if (labels.isNotEmpty) normalizedAnswer = labels.join('；');
      }

      questions.add(Question(
        bankId: 0,
        title: text,
        options: List<String>.of(options),
        correctAnswer: normalizedAnswer,
        analysis: (analysis ?? '').trim().isEmpty ? null : analysis!.trim(),
        questionType: docType,
        knowledgePoint: (knowledgePoint ?? '').trim().isEmpty
            ? null
            : knowledgePoint!.trim(),
        chapter: (chapter ?? '').trim().isEmpty ? null : chapter!.trim(),
        material: mat.isEmpty ? null : mat,
        groupKey: gk.isEmpty ? null : gk,
        groupOrder: groupOrder,
        occlusionJson: occlusionJson,
        createdAt: DateTime.now().toIso8601String(),
      ));
      reset();
    }

    for (final raw in paragraphs) {
      final line = raw.trim();
      if (line.isEmpty) {
        flush();
        continue;
      }
      if (line.startsWith('【题型】')) {
        if (title != null) flush();
        type = line.substring(4).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【章节】')) {
        chapter = line.substring(4).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【组号】')) {
        groupKey = line.substring(4).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【材料组号】')) {
        groupKey = line.substring(6).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【背景材料】')) {
        material = line.substring(6).trim();
        activeField = 'material';
        continue;
      }
      if (line.startsWith('【材料】') || line.startsWith('【病例】')) {
        material = line.substring(4).trim();
        activeField = 'material';
        continue;
      }
      if (line.startsWith('【题干】')) {
        if (title != null) flush();
        title = line.substring(4).trim();
        activeField = 'title';
        continue;
      }
      if (line.startsWith('【答案】')) {
        answer = line.substring(4).trim();
        activeField = 'answer';
        continue;
      }
      if (line.startsWith('【知识点】')) {
        knowledgePoint = line.substring(5).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【遮挡框】')) {
        occlusionRaw = line.substring(5).trim();
        activeField = null;
        continue;
      }
      if (line.startsWith('【解析】')) {
        analysis = line.substring(4).trim();
        activeField = 'analysis';
        continue;
      }
      if (line.startsWith('图片：') || line.startsWith('图片:')) {
        imageRefs.addAll(splitImageNames(line.substring(3)));
        activeField = null;
        continue;
      }
      final m = RegExp(r'^([A-Za-z])[.、．:：]\s*(.+)$').firstMatch(line);
      if (m != null &&
          title != null &&
          answer == null &&
          analysis == null &&
          (activeField == null || activeField == 'title')) {
        options.add(m.group(2)!.trim());
        activeField = null;
        continue;
      }
      switch (activeField) {
        case 'title':
          title = (title == null || title!.isEmpty) ? line : '$title\n$line';
          break;
        case 'material':
          material =
              (material == null || material!.isEmpty) ? line : '$material\n$line';
          break;
        case 'answer':
          answer = (answer == null || answer!.isEmpty) ? line : '$answer\n$line';
          break;
        case 'analysis':
          analysis =
              (analysis == null || analysis!.isEmpty) ? line : '$analysis\n$line';
          break;
      }
    }
    flush();
    if (questions.isEmpty) {
      errors.add('没有解析出题目：请按模板用【题型】【题干】【答案】开头，选项写成「A. 内容」');
    }
    return TemplateParseResult(questions, errors);
  }

  /// 题型归一：覆盖 App 实际支持的全部 10 种题型。
  /// 没写题型时按「遮挡框 / Cloze 语法 / 有没有选项 / 答案长什么样」兜底推断。
  static String _normalizeType(
    String raw,
    int optionCount, {
    String answer = '',
    String title = '',
    bool hasOcclusion = false,
  }) {
    final t = raw.trim();
    final lower = t.toLowerCase();
    if (t.contains('图片遮挡') || t.contains('图遮') || lower.contains('occlusion')) {
      return 'image_occlusion';
    }
    if (t.contains('挖空') ||
        t.contains('遮罩') ||
        t.contains('闪卡') ||
        lower.contains('cloze')) {
      return 'cloze';
    }
    if (t.contains('计算') || t.contains('推导') || lower.contains('calc')) {
      return 'calc';
    }
    if (t.contains('多选') || t.contains('多项') || t.contains('不定项')) {
      return 'multi_choice';
    }
    if (t.contains('判断') || t.contains('是非')) return 'true_false';
    if (t.contains('填空') || t.contains('补全')) return 'fill_blank';
    if (t.contains('名解') || t.contains('名词解释') || t.contains('名词')) {
      return 'ming_jie';
    }
    if (t.contains('简答') || t.contains('简述')) return 'jian_da';
    if (t.contains('问答') || t.contains('解答')) return 'jie_da';
    if (t.contains('单选') || t.contains('单项') || t.contains('选择')) {
      return 'single_choice';
    }
    if (hasOcclusion) return 'image_occlusion';
    if (title.isNotEmpty && ClozeParser.hasClozeSyntax(title)) return 'cloze';
    if (optionCount >= 2) {
      final choiceAns = _normalizeAnswer(answer, optionCount, type: 'multi_choice');
      final letters = choiceAns
          .split(',')
          .where((s) => RegExp(r'^[A-Z]$').hasMatch(s))
          .toSet();
      if (letters.length >= 2) return 'multi_choice';
      return 'single_choice';
    }
    if (_looksTrueFalse(answer)) return 'true_false';
    return 'fill_blank';
  }

  static bool _looksTrueFalse(String raw) {
    const trues = ['对', '正确', '是', 'true', 't', '√', '✓'];
    const falses = ['错', '错误', '否', 'false', 'f', '×', '✗'];
    final a = raw.trim().toLowerCase();
    return trues.contains(a) || falses.contains(a);
  }

  /// 答案归一：判断题统一成「对/错」，选择题去空格转大写；
  /// 填空/挖空/计算/图遮/名解/简答/问答保留原文（只 trim）。
  static String _normalizeAnswer(String raw, int optionCount,
      {String type = ''}) {
    final a = raw.trim();
    if (a.isEmpty) return '';
    final preserveRaw = type == 'fill_blank' ||
        type == 'cloze' ||
        type == 'calc' ||
        type == 'image_occlusion' ||
        type == 'ming_jie' ||
        type == 'jian_da' ||
        type == 'jie_da';
    if (preserveRaw) return a;
    if (type == 'true_false' || (type.isEmpty && optionCount == 0)) {
      const trues = ['对', '正确', '是', 'true', 't', '√', '✓'];
      const falses = ['错', '错误', '否', 'false', 'f', '×', '✗'];
      final lower = a.toLowerCase();
      if (trues.contains(lower)) return '对';
      if (falses.contains(lower)) return '错';
    }
    if (optionCount == 0) return a;
    final parts = a
        .toUpperCase()
        .replaceAll(RegExp(r'[\s,，、;；|]'), ',')
        .split(',')
        .where((s) => s.isNotEmpty)
        .toList();
    final letters = <String>[];
    for (final part in parts) {
      if (RegExp(r'^[A-Z]{2,}$').hasMatch(part)) {
        letters.addAll(part.split(''));
      } else {
        letters.add(part);
      }
    }
    return letters.join(',');
  }

  // ======================== xlsx / docx 读取 ========================

  /// 校验 ZIP 归档的条目数与声明解压总字节数，拦截压缩炸弹（OOM 防护）。
  static Archive _decodeZipSafely(List<int> bytes) {
    if (bytes.length > _maxTemplateFileBytes) {
      throw const FormatException('压缩包超过 50MB 上限');
    }
    final archive = ZipDecoder().decodeBytes(bytes, verify: false);
    if (archive.files.length > _maxZipEntries) {
      throw const FormatException('压缩包条目过多，可能存在异常结构');
    }
    var totalDeclared = 0;
    for (final f in archive.files) {
      if (!f.isFile) continue;
      if (f.size < 0 || f.size > _maxZipTotalBytes) {
        throw const FormatException('压缩包内单文件解压体积超限');
      }
      totalDeclared += f.size;
      if (totalDeclared > _maxZipTotalBytes) {
        throw const FormatException('压缩包解压总体积超过 100MB 上限');
      }
    }
    return archive;
  }

  static List<int> _readArchiveBytes(ArchiveFile file, int maxBytes) =>
      readArchiveFileBounded(file, maxBytes, label: '模板 XML');

  /// 读第一个 sheet 的单元格文本（支持 sharedStrings 与 inlineStr）
  static List<List<String>> _readXlsxRows(List<int> bytes) {
    final archive = _decodeZipSafely(bytes);
    ArchiveFile? shared;
    ArchiveFile? sheet;
    for (final f in archive.files) {
      if (!f.isFile) continue;
      if (f.name == 'xl/sharedStrings.xml') shared = f;
      if (f.name == 'xl/worksheets/sheet1.xml') {
        sheet = f;
      } else if (sheet == null &&
          f.name.startsWith('xl/worksheets/') &&
          f.name.endsWith('.xml')) {
        sheet = f;
      }
    }
    final sharedList = <String>[];
    if (shared != null) {
      final doc = XmlDocument.parse(
          _decode(_readArchiveBytes(shared, _maxZipXmlBytes)));
      for (final si in doc.findAllElements('si')) {
        // 忽略 Excel 日文/中文输入法注音节点 <rPh>，避免把拼音/假名拼进正文
        final sb = StringBuffer();
        for (final node in si.descendants.whereType<XmlElement>()) {
          if (node.name.local != 't') continue;
          var inRph = false;
          XmlNode? p = node.parent;
          while (p is XmlElement) {
            if (p.name.local == 'rPh') {
              inRph = true;
              break;
            }
            if (identical(p, si)) break;
            p = p.parent;
          }
          if (!inRph) sb.write(node.innerText);
        }
        sharedList.add(sb.toString());
      }
    }
    if (sheet == null) return const [];
    final doc =
        XmlDocument.parse(_decode(_readArchiveBytes(sheet, _maxZipXmlBytes)));
    final rows = <List<String>>[];
    for (final row in doc.findAllElements('row')) {
      final cells = <int, String>{};
      for (final c in row.findAllElements('c')) {
        final ref = c.getAttribute('r') ?? '';
        final col = _colIndex(ref);
        if (col < 0 || col >= _maxXlsxColumns) continue;
        final type = c.getAttribute('t');
        String value = '';
        if (type == 'inlineStr') {
          value = c.findAllElements('t').map((e) => e.innerText).join();
        } else if (type == 'b') {
          final v = c.findElements('v').isEmpty
              ? ''
              : c.findElements('v').first.innerText.trim();
          value = v == '1' ? 'TRUE' : (v == '0' ? 'FALSE' : v);
        } else if (type == 's') {
          final v = c.findElements('v').isEmpty
              ? ''
              : c.findElements('v').first.innerText;
          final idx = int.tryParse(v.trim());
          if (idx != null && idx >= 0 && idx < sharedList.length) {
            value = sharedList[idx];
          }
        } else {
          final vs = c.findElements('v');
          value = vs.isEmpty ? '' : vs.first.innerText;
          final strs = c.findAllElements('t');
          if (value.isEmpty && strs.isNotEmpty) {
            value = strs.map((e) => e.innerText).join();
          }
        }
        cells[col] = value.trim();
      }
      if (cells.isEmpty) continue;
      final maxCol = cells.keys.reduce((a, b) => a > b ? a : b);
      rows.add([for (var i = 0; i <= maxCol; i++) cells[i] ?? '']);
    }
    return rows;
  }

  /// 读 docx：段落文本（w:p → 按文档顺序拼接 w:t）+ 内嵌图片（word/media/*）
  static ({List<String> paragraphs, Map<String, Uint8List> media})
      _readDocxContent(List<int> bytes) {
    final archive = _decodeZipSafely(bytes);
    ArchiveFile? docFile;
    ArchiveFile? relsFile;
    final media = <String, Uint8List>{};
    var mediaTotalBytes = 0;
    for (final f in archive.files) {
      if (!f.isFile) continue;
      if (f.name == 'word/document.xml') {
        docFile = f;
      } else if (f.name == 'word/_rels/document.xml.rels') {
        relsFile = f;
      } else if (f.name.startsWith('word/media/')) {
        final name = f.name.substring('word/media/'.length);
        final content = _readArchiveBytes(f, _maxZipXmlBytes);
        mediaTotalBytes += content.length;
        if (mediaTotalBytes > _maxZipTotalBytes) {
          throw const FormatException('文档内嵌媒体总体积超限');
        }
        media[name] = Uint8List.fromList(content);
      }
    }
    if (docFile == null) {
      return (paragraphs: const <String>[], media: const {});
    }

    final relTarget = <String, String>{};
    if (relsFile != null) {
      final rels = XmlDocument.parse(
          _decode(_readArchiveBytes(relsFile, _maxZipXmlBytes)));
      for (final rel in rels.descendants.whereType<XmlElement>()) {
        if (rel.name.local != 'Relationship') continue;
        if (!(rel.getAttribute('Type') ?? '').contains('/image')) continue;
        final id = rel.getAttribute('Id');
        final target = rel.getAttribute('Target');
        if (id != null && target != null) {
          relTarget[id] = target.split('/').last;
        }
      }
    }

    final doc = XmlDocument.parse(
        _decode(_readArchiveBytes(docFile, _maxZipXmlBytes)));
    final paragraphs = <String>[];
    for (final p in doc.descendants.whereType<XmlElement>()) {
      if (p.name.local != 'p') continue;
      final buf = StringBuffer();
      for (final e in p.descendants.whereType<XmlElement>()) {
        final local = e.name.local;
        if (local == 't') {
          buf.write(e.innerText);
          continue;
        }
        if (local != 'blip' && local != 'imagedata') continue;
        String? embed;
        for (final attr in e.attributes) {
          if (attr.name.local == 'embed' || attr.name.local == 'id') {
            embed = attr.value;
            break;
          }
        }
        final name = embed == null ? null : relTarget[embed];
        if (name == null || !media.containsKey(name)) continue;
        buf.write('{{img:$_inlineMediaPrefix$name}}');
      }
      paragraphs.add(buf.toString());
    }
    return (paragraphs: paragraphs, media: media);
  }

  static String _decode(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  /// "AB12" → 27（0 基）；非法返回 -1
  static int _colIndex(String ref) {
    var col = -1;
    for (final code in ref.codeUnits) {
      if (code >= 65 && code <= 90) {
        col = (col + 1) * 26 + (code - 65);
      } else if (code >= 97 && code <= 122) {
        col = (col + 1) * 26 + (code - 97);
      } else {
        break;
      }
    }
    return col;
  }

  /// 0 基列号 → A/AA
  static String _colName(int index) {
    var n = index;
    final sb = StringBuffer();
    while (n >= 0) {
      sb.write(String.fromCharCode(65 + n % 26));
      n = n ~/ 26 - 1;
    }
    return String.fromCharCodes(sb.toString().codeUnits.reversed);
  }

  static String _escapeXml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  /// 供测试/调试：模板示例题数量
  static int get sampleCount => _samples.length;

  /// 供导入页预估：文件是否是模板可解析类型
  static bool isTemplateFile(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.xlsx') ||
        lower.endsWith('.csv') ||
        lower.endsWith('.docx');
  }

  /// 供外部生成后写盘
  static Future<File> writeTemplate(TemplateFormat f, String dirPath) async {
    final file = File('$dirPath/${fileNameOf(f)}');
    await file.writeAsBytes(Uint8List.fromList(bytesOf(f)), flush: true);
    return file;
  }

  /// 写出 JSON 全题型示例模板
  static Future<File> writeJsonTemplate(String dirPath) async {
    final file = File('$dirPath/$jsonTemplateFileName');
    await file.writeAsBytes(
      Uint8List.fromList(buildJsonTemplateBytes()),
      flush: true,
    );
    return file;
  }
}
