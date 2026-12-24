import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flashcard_app/models/ink_annotation.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_image.dart';
import 'package:flashcard_app/services/backup_crypto.dart';
import 'package:flashcard_app/services/doc_parser_service.dart';
import 'package:flashcard_app/services/hitokoto_service.dart';
import 'package:flashcard_app/services/sync/sync_code.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/cloze_parser.dart';
import 'package:flashcard_app/utils/doc_boxes.dart';
import 'package:flashcard_app/utils/format_utils.dart';
import 'package:flashcard_app/utils/pdf_layout.dart';
import 'package:flashcard_app/utils/question_image_tokens.dart';
import 'package:flashcard_app/utils/subjective_grader.dart';
import 'package:flashcard_app/widgets/annotation_controller.dart';

void main() {
  group('P2/P3 代码审查回归测试', () {
    test('SyncAuthGate: 签名拒绝计入速率限制且失败表/nonce 表有上界', () {
      final gate = SyncAuthGate()..deviceCode = 'ABCD-2345';
      // 同一 IP 连续签名伪造 5 次后应触发锁定
      for (var i = 0; i < 5; i++) {
        gate.recordSignatureFailure('192.168.1.99');
      }
      final res = gate.authorize(
        presented: 'ABCD-2345',
        sourceIp: '192.168.1.99',
      );
      expect(res.ok, isFalse);
      expect(res.reason, 'too many failures');

      // 超过 256 个不同源 IP 的失败与超过 4096 个 nonce 均正常有界淘汰不崩溃
      for (var i = 0; i < 400; i++) {
        gate.recordSignatureFailure('10.0.${i ~/ 256}.${i % 256}');
      }
      for (var i = 0; i < 4200; i++) {
        expect(gate.acceptNonce('n-$i'), isTrue);
      }
      // 最新的 nonce 仍在缓存中，重放应被拒绝
      expect(gate.acceptNonce('n-4199'), isFalse);
    });

    test('BackupCrypto: 中文口令 UTF-8 快路径与旧口令兼容均正常', () {
      final plain = Uint8List.fromList(utf8.encode('SQLite format 3\x00test'));
      const pwd = '猫卷口令2026';
      final sealed = BackupCrypto.encrypt(plain, pwd);
      final decrypted = BackupCrypto.decrypt(sealed, pwd);
      expect(decrypted, equals(plain));
      expect(BackupCrypto.decrypt(sealed, '错误口令'), isNull);
    });

    test('DocParserService: 【答案】/【解析】不串位、多行解析保留、填空保留大小写', () async {
      final lines = [
        '1. 食盐的主要化学成分是（ ）。',
        '【答案】NaCl',
        '【解析】氯化钠是食盐的主要成分。',
        '第二行解析内容也要保留。',
        '2. 下列哪项正确？',
        'A. 选项一',
        'B. 选项二',
        '正确选项在下方给出，不是答案行',
        '参考答案：B',
        '解析：选 B 的原因。',
      ];
      final xmlBody = lines
          .map((l) => '<w:p><w:r><w:t>$l</w:t></w:r></w:p>')
          .join();
      final xml =
          '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
          '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
          '<w:body>$xmlBody</w:body></w:document>';
      final archive = Archive()
        ..addFile(ArchiveFile('word/document.xml', utf8.encode(xml).length,
            utf8.encode(xml)));
      final tmpDir = await Directory.systemTemp.createTemp('mj_doc_p2_');
      try {
        final docxFile = File('${tmpDir.path}/sample.docx');
        await docxFile.writeAsBytes(ZipEncoder().encode(archive)!);
        final qs = await DocParserService.parseFileInIsolate(docxFile.path, 1);
        expect(qs.length, 2);

        // 第 1 题：填空题保留 NaCl 大小写，【答案】不被吞进解析，多行解析完整保留
        expect(qs[0].correctAnswer, 'NaCl');
        expect(qs[0].analysis, contains('氯化钠是食盐的主要成分'));
        expect(qs[0].analysis, contains('第二行解析内容也要保留'));
        expect(qs[0].analysis, isNot(startsWith('解析')));
        expect(qs[0].analysis, isNot(contains('【解析】')));

        // 第 2 题：含「正确」开头的普通句不误判为答案行，参考答案 B 正确提取
        expect(qs[1].correctAnswer, 'B');
        expect(qs[1].analysis, '选 B 的原因。');
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    test('AnnotationController: 长笔迹增量计算与落笔结果一致', () {
      final c = AnnotationController();
      c.beginStroke(const Offset(0.05, 0.5), 0.1, timeMs: 0);
      for (var i = 1; i <= 120; i++) {
        final p = 0.1 + 0.9 * (i / 120);
        c.extendStroke(
          Offset(0.05 + i * 0.006, 0.5 + (i.isEven ? 0.01 : -0.01)),
          p,
          timeMs: i * 8,
        );
      }
      final live = c.liveStroke!;
      expect(live.widths, isNotNull);
      expect(live.widths!.length, live.pointCount);
      c.endStroke();
      final committed = c.strokes.single;
      expect(committed.widths, isNotNull);
      expect(committed.widths!.length, committed.pointCount);
      for (var i = 0; i < committed.pointCount; i++) {
        expect(live.widths![i], closeTo(committed.widths![i], 1e-6));
      }
    });

    test('ThemeService: 主题对象命中缓存并在切换时失效', () async {
      SharedPreferences.setMockInitialValues({});
      final svc = ThemeService();
      final light1 = svc.themeData;
      final light2 = svc.themeData;
      final dark1 = svc.darkThemeData;
      expect(identical(light1, light2), isTrue);

      await svc.switchTo(AppTheme.sage);
      expect(identical(light1, svc.themeData), isFalse);
      expect(identical(dark1, svc.darkThemeData), isFalse);

      final sageLight = svc.themeData;
      await svc.switchUiStyle(AppUiStyle.warmPaper);
      expect(identical(sageLight, svc.themeData), isFalse);
    });

    test('relativeDayLabel: 自然日 UTC 差值在跨年跨月边界准确', () {
      final dec31 = DateTime(2026, 12, 31, 23, 59);
      final jan1 = DateTime(2027, 1, 1, 0, 1);
      expect(relativeDayLabel(jan1, now: dec31), '明天');
      expect(relativeDayLabel(dec31, now: jan1), '已到期1天');
      expect(relativeDayLabel(DateTime(2026, 12, 31, 0, 5), now: dec31), '今天');
      expect(relativeDayLabel(DateTime(2027, 1, 3, 12, 0), now: dec31), '3天后');
    });

    test('SubjectiveGrader: 小数范围与小数开头的要点不被误拆或吞字', () {
      final pts1 = SubjectiveGrader.splitKeyPoints(
          '正常成人血钾浓度为 3.5~5.5 mmol/L，高于 5.5 mmol/L 为高钾血症');
      expect(pts1.length, 1);
      expect(pts1.first, contains('3.5~5.5'));

      final pts2 = SubjectiveGrader.splitKeyPoints('3.5 mmol/L 为血钾下限；5.5 mmol/L 为上限');
      expect(pts2.length, 2);
      expect(pts2[0], startsWith('3.5'));
      expect(pts2[1], startsWith('5.5'));

      final pts3 = SubjectiveGrader.splitKeyPoints('1. 要点一 2. 要点二');
      expect(pts3, ['要点一', '要点二']);
    });

    test('question_image_tokens: {{图N}} 不重复挂图、连续上图全搬移、超大槽位不崩溃', () {
      final img0 = QuestionImage(
          position: 0, width: 100, height: 80, anchor: '1:100.0:0', content: Uint8List.fromList([1, 2]));
      final img1 = QuestionImage(
          position: 1, width: 100, height: 80, anchor: '1:200.0:1', content: Uint8List.fromList([3, 4]));
      final img2 = QuestionImage(
          position: 2, width: 100, height: 80, anchor: '1:300.0:2', content: Uint8List.fromList([5, 6]));

      final q0 = Question(
          bankId: 1, title: '题0\n{{图0}}', options: const [], correctAnswer: 'A', createdAt: '');
      final q1 = Question(
          bankId: 1, title: '如上图所示，题1\n{{img:1}}', options: const [], correctAnswer: 'A', createdAt: '');
      final q2 = Question(
          bankId: 1, title: '如前图所示，题2 {{img:2}}', options: const [], correctAnswer: 'A', createdAt: '');

      final res = materializeQuestionImages(
        questions: [q0, q1, q2],
        pool: {0: img0, 1: img1, 2: img2},
      );
      expect(res.orphans, isEmpty);
      // img0 搬到 q1，img1 搬到 q2（连续上图均生效），且 img0 不会因为 {{图0}} 被重复附挂到 q0
      expect(res.questions[0].images, isEmpty);
      expect(res.questions[1].images.length, 1);
      expect(res.questions[1].images.first.content, equals(img0.content));
      expect(res.questions[2].images.length, 2);
      expect(res.questions[2].images[0].content, equals(img1.content));
      expect(res.questions[2].images[1].content, equals(img2.content));

      // 超大整数槽位不抛异常
      expect(
        () => splitByImageTokens('前缀{{img:99999999999999999999999999}}后缀'),
        returnsNormally,
      );
      expect(imageSlotsIn('{{img:99999999999999999999999999}}'), isEmpty);
    });

    test('InkStroke.decodeList: 越界枚举/奇数坐标/单条损坏不影响其他笔迹', () {
      final raw = jsonEncode({
        'v': 1,
        'strokes': [
          // 越界 penType + 奇数坐标
          {'pts': [0.1, 0.2, 0.3, 0.4, 0.9], 'c': 0xFF000000, 'w': 2.0, 'p': 99},
          // 损坏条目（非 Map）
          'corrupted',
          // 正常条目
          {'pts': [0.5, 0.5, 0.6, 0.6], 'c': 0xFFE53935, 'w': 3.0, 'p': 0},
        ],
      });
      final decoded = InkStroke.decodeList(raw);
      expect(decoded.length, 2);
      expect(decoded[0].penType, PenType.normal);
      expect(decoded[0].pts.length, 4);
      expect(decoded[1].penType, PenType.fine);
    });

    test('pdf_layout 与 doc_boxes: 防除零与附属行唯一 ID', () {
      const zeroPage = (left: 0.0, top: 0.0, right: 0.0, bottom: 0.0);
      const box = (left: 10.0, top: 20.0, right: 30.0, bottom: 10.0);
      final px = pdfBoxToPixels(box, zeroPage, fullWidth: 100, fullHeight: 100);
      expect(px.width, 0);
      expect(px.height, 0);

      final back = pixelsToPdfBox(0, 0, 10, 10, box, fullWidth: 0, fullHeight: 0);
      expect(back.left.isFinite, isTrue);

      final boxes = buildPageBoxes(
        page: 1,
        lines: const [
          PdfTextLine('1. 题干', (left: 10, top: 100, right: 200, bottom: 90)),
          PdfTextLine('答案：A', (left: 10, top: 80, right: 200, bottom: 70)),
          PdfTextLine('参考答案：A', (left: 10, top: 65, right: 200, bottom: 55)),
          PdfTextLine('解析：第一条', (left: 10, top: 50, right: 200, bottom: 40)),
          PdfTextLine('【解析】第二条', (left: 10, top: 35, right: 200, bottom: 25)),
        ],
        pageWidth: 595,
        pageHeight: 842,
        isQuestionStart: (l) => l.startsWith('1.'),
      );
      final ids = boxes.map((b) => b.id).toSet();
      expect(ids.length, boxes.length);
    });

    test('ClozeParser: 支持 LaTeX 单层/两层花括号并忽略图片占位符', () {
      const text = r'水的化学式是 {{c1::H_{2}O}}，概率为 {{c2::\frac{1}{2}::分数}}，幂次 {{c3::\frac{a^{2}}{b}}}，配图 {{img:0}}';
      final answers = ClozeParser.extractAnswers(text);
      expect(answers, [r'H_{2}O', r'\frac{1}{2}', r'\frac{a^{2}}{b}']);
      final segs = ClozeParser.parse(text);
      final blanks = segs.where((s) => s.isBlank).toList();
      expect(blanks[1].hint, '分数');
      expect(ClozeParser.stripSyntax(text), contains('{{img:0}}'));
    });

    test('HitokotoService.sanitizeQuote: 剥离控制字符并拒绝超长异常文本', () {
      expect(HitokotoService.sanitizeQuote('  学如逆水行舟\n\r\t不进则退  '), '学如逆水行舟 不进则退');
      expect(HitokotoService.sanitizeQuote(12345), isNull);
      expect(HitokotoService.sanitizeQuote('   \x00\x07  '), isNull);
      expect(HitokotoService.sanitizeQuote('字' * 81), isNull);
      expect(HitokotoService.sanitizeQuote('字' * 80), '字' * 80);
    });
  });
}
