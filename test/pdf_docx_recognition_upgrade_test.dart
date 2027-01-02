import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:xml/xml.dart';

import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_image.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/doc_parser_service.dart';
import 'package:flashcard_app/utils/math_symbol_normalizer.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/utils/omml_converter.dart';
import 'package:flashcard_app/utils/pdf_figure_detector.dart';
import 'package:flashcard_app/utils/pdf_layout.dart';
import 'package:flashcard_app/utils/question_image_tokens.dart';
import 'package:flashcard_app/widgets/kit/mj_rich_question_text.dart';

void main() {
  late Directory tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('mj_pdf_docx_upgrade_');
  });

  tearDown(() {
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  Uint8List makeTransparentFormulaPng(int w, int h) {
    final im = img.Image(width: w, height: h, numChannels: 4);
    img.fill(im, color: img.ColorRgba8(255, 255, 255, 0));
    img.fillRect(
      im,
      x1: 2,
      y1: h ~/ 2 - 2,
      x2: w - 3,
      y2: h ~/ 2 + 2,
      color: img.ColorRgba8(0, 0, 0, 255),
    );
    return Uint8List.fromList(img.encodePng(im));
  }

  File writeDocx(
    String name, {
    required String documentXml,
    String? relsXml,
    Map<String, Uint8List> media = const {},
    List<String> emptyDirs = const [],
  }) {
    final archive = Archive();
    final docBytes = utf8.encode(documentXml);
    archive.addFile(ArchiveFile('word/document.xml', docBytes.length, docBytes));
    if (relsXml != null) {
      final relsBytes = utf8.encode(relsXml);
      archive.addFile(ArchiveFile(
          'word/_rels/document.xml.rels', relsBytes.length, relsBytes));
    }
    for (final dir in emptyDirs) {
      archive.addFile(ArchiveFile(dir, 0, const <int>[])..isFile = false);
    }
    media.forEach((path, bytes) {
      archive.addFile(ArchiveFile(path, bytes.length, bytes));
    });
    final encoded = ZipEncoder().encode(archive)!;
    final f = File('${tmpDir.path}/$name');
    f.writeAsBytesSync(encoded);
    return f;
  }

  group('1. OMML 公式转换器', () {
    XmlElement parseOMath(String inner) {
      final doc = XmlDocument.parse(
        '<m:oMath xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">$inner</m:oMath>',
      );
      return doc.rootElement;
    }

    test('简单表达式保持纯文本（不加 \$ 定界符）', () {
      expect(
        OmmlConverter.convertOmmlElement(
          parseOMath('<m:r><m:t>x+1</m:t></m:r>'),
        ),
        'x+1',
      );
    });

    test('分式 / 根式 / 上下标 / 积分 / 矩阵转换为 LaTeX', () {
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:f><m:num><m:r><m:t>1</m:t></m:r></m:num>'
          '<m:den><m:r><m:t>x+1</m:t></m:r></m:den></m:f>',
        )),
        r'$\frac{1}{x+1}$',
      );
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:rad><m:radPr><m:degHide m:val="1"/></m:radPr>'
          '<m:deg/><m:e><m:r><m:t>3</m:t></m:r></m:e></m:rad>',
        )),
        r'$\sqrt{3}$',
      );
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:sSup><m:e><m:r><m:t>x</m:t></m:r></m:e>'
          '<m:sup><m:r><m:t>2</m:t></m:r></m:sup></m:sSup>',
        )),
        r'$x^2$',
      );
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:sSub><m:e><m:r><m:t>Z</m:t></m:r></m:e>'
          '<m:sub><m:r><m:t>1</m:t></m:r></m:sub></m:sSub>',
        )),
        r'$Z_1$',
      );
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:nary><m:naryPr/>'
          '<m:sub><m:r><m:t>0</m:t></m:r></m:sub>'
          '<m:sup><m:r><m:t>1</m:t></m:r></m:sup>'
          '<m:e><m:r><m:t>x dx</m:t></m:r></m:e></m:nary>',
        )),
        r'$∫_0^1 x dx$',
      );
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:m>'
          '<m:mr><m:e><m:r><m:t>1</m:t></m:r></m:e><m:e><m:r><m:t>2</m:t></m:r></m:e></m:mr>'
          '<m:mr><m:e><m:r><m:t>3</m:t></m:r></m:e><m:e><m:r><m:t>4</m:t></m:r></m:e></m:mr>'
          '</m:m>',
        )),
        r'$\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}$',
      );
    });
  });

  group('2. DOCX 内嵌图片提取 + 透明公式白底合成', () {
    test('提取 blip 与 imagedata，跳过 mc:Fallback / 空目录 / 外部引用', () async {
      final png1 = makeTransparentFormulaPng(60, 24);
      final png2 = makeTransparentFormulaPng(40, 20);
      const rels = '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/eq1.png"/>
  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/eq2.png"/>
  <Relationship Id="rIdExt" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="https://evil.example/a.png" TargetMode="External"/>
  <Relationship Id="rIdWmf" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/old.wmf"/>
</Relationships>''';
      const docXml = '''<?xml version="1.0" encoding="UTF-8"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            xmlns:v="urn:schemas-microsoft-com:vml"
            xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006"
            xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">
  <w:body>
    <w:p>
      <w:r><w:t>1. 计算 </w:t></w:r>
      <mc:AlternateContent>
        <mc:Choice><w:drawing><a:blip r:embed="rId1"/></w:drawing></mc:Choice>
        <mc:Fallback><w:pict><v:imagedata r:id="rId1"/></w:pict></mc:Fallback>
      </mc:AlternateContent>
      <w:r><w:t> 和 </w:t></w:r>
      <w:pict><v:imagedata r:id="rId2"/></w:pict>
      <w:r><w:t> </w:t></w:r>
      <w:drawing><a:blip r:embed="rIdExt"/></w:drawing>
      <w:drawing><a:blip r:embed="rIdWmf"/></w:drawing>
    </w:p>
    <w:p><w:r><w:t>答案：2</w:t></w:r><w:drawing><a:blip r:embed="rId2"/></w:drawing></w:p>
  </w:body>
</w:document>''';

      final f = writeDocx(
        'mixed_imgs.docx',
        documentXml: docXml,
        relsXml: rels,
        emptyDirs: const ['word/media/'],
        media: {
          'word/media/eq1.png': png1,
          'word/media/eq2.png': png2,
          'word/media/old.wmf': Uint8List.fromList([0xD7, 0xCD, 0xC6, 0x9A]),
        },
      );

      final res = await DocParserService.extractDocument(f.path);
      expect(res.imagePool, hasLength(3), reason: 'Fallback/External/WMF 不应入池');
      expect(res.rawText, contains('{{img:0}}'));
      expect(res.rawText, contains('{{img:1}}'));
      expect(res.rawText, contains('{{img:2}}'));
      expect(res.unsupportedImageCount, 1, reason: 'WMF 应计入跳过数');
      expect(res.hasMathLayoutWarning, isTrue);
      expect(res.imagePool[2]!.anchor, endsWith(':ans'));

      // 透明背景黑字 PNG 应已合成为纯白不透明 PNG
      final decoded = img.decodeImage(res.imagePool[0]!.content)!;
      final corner = decoded.getPixel(0, 0);
      expect(res.imagePool[0]!.mime, 'image/png');
      expect(corner.r, 255);
      expect(corner.g, 255);
      expect(corner.b, 255);
      expect(corner.a, 255);
    });
  });

  group('3. PDF 栅格图区检测（防腰斩 + 去漂浮标注 + 防粘边 + 行内公式）', () {
    const pageBox = (left: 0.0, top: 800.0, right: 600.0, bottom: 0.0);

    bool isQStart(String t) => AIService.isQuestionStart(t);

    test('模拟电路图内漂浮标注 U/V2/Z/V1/V/W 被过滤且整图不被横切半截', () {
      // 1:1 简化光栅图 600×800 便于精准坐标验证
      final raster = img.Image(width: 600, height: 800, numChannels: 3);
      img.fill(raster, color: img.ColorRgb8(255, 255, 255));

      // 上方题干正文像素（PDF y=700..686 → px y=100..114）
      img.fillRect(raster,
          x1: 60, y1: 102, x2: 420, y2: 112, color: img.ColorRgb8(0, 0, 0));
      // 电路图外框与中间连线（PDF y=620..420 → px y=180..380）
      img.drawRect(raster,
          x1: 200,
          y1: 180,
          x2: 400,
          y2: 380,
          color: img.ColorRgb8(0, 0, 0),
          thickness: 3);
      img.drawLine(raster,
          x1: 200,
          y1: 280,
          x2: 400,
          y2: 280,
          color: img.ColorRgb8(0, 0, 0),
          thickness: 3);
      // 模拟图内漂浮字母自身的黑像素
      img.fillRect(raster,
          x1: 220, y1: 210, x2: 240, y2: 222, color: img.ColorRgb8(0, 0, 0));
      img.fillRect(raster,
          x1: 220, y1: 295, x2: 240, y2: 307, color: img.ColorRgb8(0, 0, 0));
      // 下方解答正文像素（PDF y=360..346 → px y=440..454）
      img.fillRect(raster,
          x1: 60, y1: 442, x2: 360, y2: 452, color: img.ColorRgb8(0, 0, 0));

      final items = [
        const PdfTextItem('22. 图中，设三相负载是对称的，电压表读数是多少？',
            (left: 60, top: 700, right: 420, bottom: 686)),
        // 漂浮标注横穿电路图中部
        const PdfTextItem('U', (left: 220, top: 590, right: 232, bottom: 578)),
        const PdfTextItem('V2', (left: 260, top: 580, right: 278, bottom: 568)),
        const PdfTextItem('Z', (left: 310, top: 580, right: 322, bottom: 568)),
        const PdfTextItem('V1', (left: 350, top: 580, right: 368, bottom: 568)),
        const PdfTextItem('V', (left: 220, top: 505, right: 232, bottom: 493)),
        const PdfTextItem('W', (left: 220, top: 470, right: 232, bottom: 458)),
        const PdfTextItem('Z', (left: 300, top: 470, right: 312, bottom: 458)),
        const PdfTextItem('Z', (left: 350, top: 470, right: 362, bottom: 458)),
        const PdfTextItem('解：如图所示电压表 V1 的读数为相电压。',
            (left: 60, top: 360, right: 360, bottom: 346)),
      ];

      final det = detectPdfFiguresFromRaster(
        pageRaster: raster,
        textItems: items,
        pageBox: pageBox,
        startsNewQuestion: isQStart,
      );
      expect(det.proseLines, hasLength(2), reason: '仅保留题干与解答两行正文');
      expect(det.proseLines[0].text, startsWith('22.'));
      expect(det.proseLines[1].text, startsWith('解：'));
      expect(det.droppedDiagramLabels.map((l) => l.text).join(' '),
          contains('V2 Z V1'));
      expect(det.figures, hasLength(1), reason: '整张电路图不应被标注切半');
      // 完整图高度应接近 200pt（180..380）
      expect(boxHeight(det.figures.single), greaterThan(180));
    });

    test('纯白底上的孤立短答案 660V / A 不会被误删', () {
      final raster = img.Image(width: 600, height: 800, numChannels: 3);
      img.fill(raster, color: img.ColorRgb8(255, 255, 255));
      final items = [
        const PdfTextItem('22. 电压表读数是多少？',
            (left: 60, top: 700, right: 300, bottom: 686)),
        const PdfTextItem('660V', (left: 60, top: 500, right: 100, bottom: 486)),
        const PdfTextItem('A', (left: 60, top: 420, right: 74, bottom: 406)),
      ];
      final det = detectPdfFiguresFromRaster(
        pageRaster: raster,
        textItems: items,
        pageBox: pageBox,
        startsNewQuestion: isQStart,
      );
      expect(det.droppedDiagramLabels, isEmpty);
      expect(det.proseLines.map((l) => l.text), containsAll(['660V', 'A']));
    });

    test('防粘边 + 行内公式墨迹检测', () {
      final raster = img.Image(width: 600, height: 800, numChannels: 3);
      img.fill(raster, color: img.ColorRgb8(255, 255, 255));
      // 行内公式墨迹放在第 1 行两段文字中间空隙（x=180..215, y=100..114）
      img.fillRect(raster,
          x1: 185, y1: 102, x2: 205, y2: 112, color: img.ColorRgb8(0, 0, 0));
      // 紧贴上行底边的 1px 残影粘边（y=114）
      img.drawLine(raster,
          x1: 100, y1: 114, x2: 150, y2: 114, color: img.ColorRgb8(0, 0, 0));
      // 真正的公式图在空隙内部（y=150..210）
      img.fillRect(raster,
          x1: 150, y1: 150, x2: 260, y2: 210, color: img.ColorRgb8(0, 0, 0));

      final items = [
        const PdfTextItem('所以电压为',
            (left: 60, top: 700, right: 160, bottom: 686)),
        const PdfTextItem('V。', (left: 220, top: 700, right: 250, bottom: 686)),
        const PdfTextItem('23. 下一题的题干内容在这里。',
            (left: 60, top: 520, right: 320, bottom: 506)),
      ];
      final det = detectPdfFiguresFromRaster(
        pageRaster: raster,
        textItems: items,
        pageBox: pageBox,
        startsNewQuestion: isQStart,
      );
      expect(det.inlineGraphicLineCount, 1);
      expect(det.figures, hasLength(1));
      // 顶部应已剥离 y=114 粘边，紧贴 y=150（PDF y=650）
      expect(det.figures.single.top, lessThan(660));
    });
  });

  group('4. 防跨题串图（assemblePageFlow + materializeQuestionImages）', () {
    test('解答引导行后的公式图不偷挂给下一题（即使下一题写「图中」）', () {
      PdfBox lineBox(double top) =>
          (left: 50.0, top: top, right: 500.0, bottom: top - 14.0);
      final lines = [
        PdfTextLine('所以电流为', lineBox(700)),
        PdfTextLine('22. 图中，设三相负载是对称的', lineBox(520)),
      ];
      final fig = (left: 100.0, top: 670.0, right: 260.0, bottom: 550.0);
      final flow = assemblePageFlow(
        lines: lines,
        figures: [fig],
        startsNewQuestion: AIService.isQuestionStart,
      );
      final fItem = flow.whereType<PdfFlowFigureItem>().single;
      expect(fItem.attachToNext, isFalse);
    });

    test('单调区间与漂移校准拦截跨题错挂，解答图 :ans 不被「上图」搬走且落入 analysis', () {
      QuestionImage mkImg(int pos, String anchor) => QuestionImage(
            position: pos,
            width: 100,
            height: 40,
            anchor: anchor,
            content: Uint8List.fromList([1, 2, 3]),
          );
      Question mkQ(String title, {String? analysis}) => Question(
            bankId: 1,
            title: title,
            options: const [],
            correctAnswer: 'A',
            analysis: analysis,
            createdAt: '2026-12-28T00:00:00.000',
          );

      // 场景 A：解答图 :ans 在上一题末尾，下一题首行写「上图」，不应被搬走
      final rAns = materializeQuestionImages(
        questions: [
          mkQ('21. 题干\n{{img:0}}'),
          mkQ('22. 如上图所示'),
        ],
        pool: {0: mkImg(0, '66:620.0:0:ans')},
      );
      expect(rAns.questions[0].images, hasLength(1));
      expect(rAns.questions[1].images, isEmpty);

      // 场景 B：AI 丢了槽位 1（anchor 指向第 1 题 :ans），但槽位 0 与槽位 2 都在题 0 与题 2，
      // 唯一确定属于题 1 的情况下应落入 analysis 而非 title
      final rMono = materializeQuestionImages(
        questions: [
          mkQ('Q0 {{img:0}}'),
          mkQ('Q1', analysis: '解：'),
          mkQ('Q2 {{img:2}}'),
        ],
        pool: {
          0: mkImg(0, '1:700.0:0'),
          1: mkImg(1, '1:500.0:1:ans'),
          2: mkImg(2, '1:300.0:2'),
        },
      );
      expect(rMono.orphans, isEmpty);
      expect(rMono.questions[1].title, 'Q1');
      expect(rMono.questions[1].analysis, contains('{{img:0}}'));
      expect(rMono.questions[1].images, hasLength(1));

      // 场景 C：存在非零漂移且区间跨两题有歧义 → 进 orphans，绝不盲挂
      final rDrift = materializeQuestionImages(
        questions: [mkQ('Q0 {{img:0}}'), mkQ('Q1'), mkQ('Q2')],
        pool: {
          0: mkImg(0, '1:700.0:2'), // expected=2 实际在 Q0（drift=-2）
          1: mkImg(1, '1:500.0:3'),
        },
      );
      expect(rDrift.orphans.keys, {1});
    });
  });

  group('5. 数学公式质量检测', () {
    test('检出第 13 页残缺等式 + 豆腐块乱码', () {
      const sample = '''
90. 三相负载对称是指（ ）。
A. 1＝ 2＝ 3 □□□□□□ B. 1＝ 2＝ 3 □□
C. ︱ 1︱＝︱ 2︱＝︱ 3︱ D. 1＝ 2＝ 3
91. 电流关系是 0= A+ B+ C
''';
      final report = MathSymbolNormalizer.analyzeDocumentQuality(sample);
      expect(report.hasWarning, isTrue);
      expect(report.tofuCount, greaterThanOrEqualTo(6));
      expect(report.brokenFormulaCount, greaterThanOrEqualTo(3));
      expect(report.warningReason, contains('整页视觉'));
      expect(report.warningReason, contains('在线 OCR'));
    });
  });

  group('6. 独立视觉模型直通整页视觉切题', () {
    test('开启独立视觉模型时命中 visionApiEndpoint / visionModel / visionApiKey',
        () async {
      Uri? hitUri;
      String? hitAuth;
      String? hitModel;
      final client = MockClient((req) async {
        hitUri = req.url;
        hitAuth = req.headers['Authorization'];
        hitModel = (jsonDecode(req.body) as Map)['model'] as String?;
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content':
                      '{"questions":[{"title":"求极限","options":[],"correct_answer":"1","question_type":"calc"}]}'
                }
              }
            ],
            'usage': {'total_tokens': 10},
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final settings = AppSettings(
        apiKey: 'sk-main-text',
        apiEndpoint: 'https://api.deepseek.com/v1/chat/completions',
        model: 'deepseek-chat',
        useIndependentVisionModel: true,
        visionApiEndpoint: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
        visionApiKey: 'sk-vision-only',
        visionModel: 'qwen-vl-plus',
      );
      final res = await AIService(settings, client: client)
          .parseQuestionsFromPageImages(
              [Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2])], 0, null);
      expect(res.questions, hasLength(1));
      expect(hitUri?.host, 'dashscope.aliyuncs.com');
      expect(hitAuth, 'Bearer sk-vision-only');
      expect(hitModel, 'qwen-vl-plus');
    });
  });

  group('7. MjRichQuestionText 紧凑公式图渲染', () {
    testWidgets('小尺寸公式图不拉伸为 width: double.infinity，且同行 Wrap 正常显示',
        (tester) async {
      final png = makeTransparentFormulaPng(150, 25);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: MjRichQuestionText(
            text: '若函数{{img:0}}满足条件',
            images: [
              QuestionImage(
                position: 0,
                mime: 'image/png',
                width: 150,
                height: 25,
                content: png,
              ),
            ],
          ),
        ),
      ));
      expect(find.byType(Image), findsOneWidget);
      final image = tester.widget<Image>(find.byType(Image));
      expect(image.width, isNull);
      expect(find.byType(Wrap), findsOneWidget);
      expect(find.textContaining('若函数'), findsOneWidget);
      expect(find.textContaining('满足条件'), findsOneWidget);
    });
  });

  group('8. 双组代码审查修复回归', () {
    test('OMML: degHide 空属性为 true、深层嵌套不栈溢出、平衡包裹与 sPre/eqArr', () {
      XmlElement parseOMath(String inner) => XmlDocument.parse(
            '<m:oMath xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">$inner</m:oMath>',
          ).rootElement;

      // <m:degHide/> 无 m:val 属性 → 按 OOXML CT_OnOff 视为 true
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:rad><m:radPr><m:degHide/></m:radPr>'
          '<m:deg><m:r><m:t>2</m:t></m:r></m:deg>'
          '<m:e><m:r><m:t>x</m:t></m:r></m:e></m:rad>',
        )),
        r'$\sqrt{x}$',
      );

      // 外层包裹不因 {x+1}^{2n} 首尾字符巧合而跳过包裹
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:sSup><m:e><m:r><m:t>e</m:t></m:r></m:e>'
          '<m:sup><m:sSup><m:e><m:r><m:t>x+1</m:t></m:r></m:e>'
          '<m:sup><m:r><m:t>2n</m:t></m:r></m:sup></m:sSup></m:sup></m:sSup>',
        )),
        r'$e^{{x+1}^{2n}}$',
      );

      // <m:sPre> 核素上下标与 <m:eqArr> 多行公式不粘连
      expect(
        OmmlConverter.convertOmmlElement(parseOMath(
          '<m:sPre><m:sub><m:r><m:t>6</m:t></m:r></m:sub>'
          '<m:sup><m:r><m:t>14</m:t></m:r></m:sup>'
          '<m:e><m:r><m:t>C</m:t></m:r></m:e></m:sPre>',
        )),
        r'${}_6^{14}C$',
      );

      // 深度嵌套 <m:e> 不触发 StackOverflowError
      final nested = '${'<m:e>' * 200}<m:r><m:t>z</m:t></m:r>${'</m:e>' * 200}';
      expect(() => OmmlConverter.convertOmmlElement(parseOMath(nested)),
          returnsNormally);

      // MathTextRenderer 使用堆叠 WidgetSpan 渲染 \hat / \dot（避免 MiSans 缺失组合变音符）
      final hatSpans = MathTextRenderer.buildInlineSpans(
        r'$\hat{x} + \dot{y}$',
        const TextStyle(fontSize: 15),
      );
      final hatText = hatSpans.whereType<TextSpan>().map((s) => s.text).join();
      expect(hatText, isNot(contains('hat')));
      expect(hatText, isNot(contains('dot')));
      expect(hatText, isNot(contains('\u0302')));
      expect(hatText, isNot(contains('\u0307')));
      expect(hatSpans.whereType<WidgetSpan>().length, equals(2));

      final cjkSubSpans = MathTextRenderer.buildInlineSpans(
        r'线电压 $U_线$ 与相电压',
        const TextStyle(fontSize: 15),
      );
      final cjkText =
          cjkSubSpans.whereType<TextSpan>().map((s) => s.text).join();
      expect(cjkText, isNot(contains(r'$')));
    });

    test('DOCX: 2 通道灰度+透明 PNG 合成不变黑块，且 ./media/ 与普通 id 共存 r:id 正常提取',
        () async {
      final grayAlpha = img.Image(width: 40, height: 24, numChannels: 2);
      for (var y = 0; y < 24; y++) {
        for (var x = 0; x < 40; x++) {
          grayAlpha.setPixel(x, y, img.ColorRgba8(0, 0, 0, 0));
        }
      }
      img.fillRect(grayAlpha,
          x1: 8, y1: 10, x2: 32, y2: 14, color: img.ColorRgba8(0, 0, 0, 255));
      final gaPng = Uint8List.fromList(img.encodePng(grayAlpha));

      const rels = '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId7" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="./media/ga.png"/>
</Relationships>''';
      const docXml = '''<?xml version="1.0" encoding="UTF-8"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            xmlns:v="urn:schemas-microsoft-com:vml">
  <w:body>
    <w:p>
      <w:r><w:t>1. 题干</w:t></w:r>
      <w:pict><v:imagedata id="_x0000_i1025" r:id="rId7"/></w:pict>
    </w:p>
  </w:body>
</w:document>''';

      final f = writeDocx(
        'gray_alpha_vml.docx',
        documentXml: docXml,
        relsXml: rels,
        media: {'word/media/ga.png': gaPng},
      );
      final res = await DocParserService.extractDocument(f.path);
      expect(res.imagePool, hasLength(1));
      final outImg = img.decodeImage(res.imagePool[0]!.content)!;
      final corner = outImg.getPixel(0, 0);
      expect(corner.r, 255);
      expect(corner.g, 255);
      expect(corner.b, 255);
    });

    test('PDF 栅格检测：浅蓝 PPT 底不误判全页墨迹，页顶图不跨页偷挂，多行答案保护', () {
      const pageBox = (left: 0.0, top: 800.0, right: 600.0, bottom: 0.0);
      final tinted = img.Image(width: 600, height: 800, numChannels: 3);
      img.fill(tinted, color: img.ColorRgb8(232, 240, 248)); // 浅蓝 PPT 背景
      img.fillRect(tinted,
          x1: 120, y1: 200, x2: 280, y2: 320, color: img.ColorRgb8(20, 40, 80));

      final det = detectPdfFiguresFromRaster(
        pageRaster: tinted,
        textItems: const [
          PdfTextItem('1. 第一题标题文字在这里。',
              (left: 50, top: 700, right: 300, bottom: 686)),
          PdfTextItem('660V', (left: 50, top: 650, right: 90, bottom: 636)),
        ],
        pageBox: pageBox,
        startsNewQuestion: AIService.isQuestionStart,
      );
      expect(det.figures, hasLength(1));
      expect(det.droppedDiagramLabels, isEmpty);

      // 页顶图（above == null）离下一题较远 → 不跨页偷挂
      PdfBox lb(double top) =>
          (left: 50.0, top: top, right: 400.0, bottom: top - 14.0);
      final flowTop = assemblePageFlow(
        lines: [PdfTextLine('2. 下一题', lb(400))],
        figures: const [(left: 100, top: 760, right: 300, bottom: 600)],
        startsNewQuestion: AIService.isQuestionStart,
      );
      expect(flowTop.whereType<PdfFlowFigureItem>().single.attachToNext,
          isFalse);

      // 多行答案第 2 行后的图不偷挂到下一题
      final flowAns = assemblePageFlow(
        lines: [
          PdfTextLine('解：由三相电路可知，', lb(700)),
          PdfTextLine('线电压与相电压关系为：', lb(676)),
          PdfTextLine('22. 下一题', lb(460)),
        ],
        figures: const [(left: 100, top: 640, right: 300, bottom: 500)],
        startsNewQuestion: AIService.isQuestionStart,
      );
      expect(flowAns.whereType<PdfFlowFigureItem>().single.attachToNext,
          isFalse);
    });

    test('materializeQuestionImages: 单侧失败分块 lo==hi 与幻觉 {{img:999}} 不乱挂', () {
      QuestionImage mkImg(int pos, String anchor) => QuestionImage(
            position: pos,
            width: 100,
            height: 40,
            anchor: anchor,
            content: Uint8List.fromList([1, 2, 3]),
          );
      Question mkQ(String title) => Question(
            bankId: 1,
            title: title,
            options: const [],
            correctAnswer: 'A',
            createdAt: '2026-12-28T00:00:00.000',
          );

      // 首块失败：槽位 5 落在 Q0（expected=2 → drift=-2），槽位 0 为孤儿图不应被 lo==hi 盲挂到 Q0
      final r = materializeQuestionImages(
        questions: [mkQ('Q0 {{img:5}} {{img:999}}'), mkQ('Q1')],
        pool: {
          0: mkImg(0, '1:700.0:0'),
          5: mkImg(5, '2:500.0:2'),
        },
      );
      expect(r.orphans.keys, {0});

      // 上图所示：Q1 已有自身图片时不再误偷 Q0 尾巴图
      final rAbove = materializeQuestionImages(
        questions: [
          mkQ('Q0 如图\n{{img:0}}'),
          mkQ('Q1 如上图所示\n{{img:1}}'),
        ],
        pool: {
          0: mkImg(0, '1:700.0:0'),
          1: mkImg(1, '1:500.0:1'),
        },
      );
      expect(rAbove.questions[0].images, hasLength(1));
      expect(rAbove.questions[1].images, hasLength(1));
    });

    test('数学质量检测不误报 P0=A+B / 单 ■ / 0=0=0，且支持 DOCX 准确指引', () {
      const clean = '''
1. 已知功率 P0 = A + B，初值 U0 = A + B + C ■
2. 零矩阵满足 0 = 0 = 0
''';
      final report =
          MathSymbolNormalizer.analyzeDocumentQuality(clean, isPdf: false);
      expect(report.hasWarning, isFalse);

      final docxWarn = MathSymbolNormalizer.analyzeDocumentQuality(
        'text',
        unsupportedMediaCount: 2,
        isPdf: false,
      );
      expect(docxWarn.hasWarning, isTrue);
      expect(docxWarn.warningReason, contains('在线 OCR'));
      expect(docxWarn.warningReason, contains('另存为 PDF'));
    });
  });
}
