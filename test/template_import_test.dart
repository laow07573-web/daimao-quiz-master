import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/template_import_service.dart';

void main() {
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('mj_tmpl_test');
  });

  tearDownAll(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  File write(String name, List<int> bytes) {
    final f = File('${tmp.path}/$name');
    f.writeAsBytesSync(bytes);
    return f;
  }

  group('模板生成 → 解析 往返', () {
    test('知识点列紧跟题干：模板里就能直接填标签', () {
      final h = TemplateImportService.headers;
      expect(h.indexOf('题干'), 1);
      expect(h.indexOf('知识点'), 2);
      expect(h.indexOf('选项A'), 3);
      expect(h.indexOf('答案'), 9);
      expect(h.indexOf('图片'), 11);
    });

    test('CSV 往返：3 题，题型/选项/答案都对', () async {
      final f = write('t.csv', TemplateImportService.buildCsvBytes());
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);
      final q1 = r.questions[0];
      expect(q1.questionType, 'single_choice');
      expect(q1.options.length, 4);
      expect(q1.correctAnswer, 'A');
      expect(q1.analysis, isNotNull);
      expect(q1.knowledgePoint, '葡萄球菌');
      final q2 = r.questions[1];
      expect(q2.questionType, 'multi_choice');
      expect(q2.correctAnswer, 'A,B,C,D');
      expect(q2.knowledgePoint, '细菌致病性');
      final q3 = r.questions[2];
      expect(q3.questionType, 'true_false');
      expect(q3.options, isEmpty);
      expect(q3.correctAnswer, '对');
    });

    test('自定义表头带「知识点」列：导入即有标签', () async {
      final f = write(
          'kp.csv',
          utf8.encode('题型,题干,选项A,选项B,答案,知识点\n'
              '单选题,炎症的核心是？,变质,渗出,A,病理/炎症\n'));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.single.knowledgePoint, '病理/炎症');
    });

    test('XLSX 往返：示例题全部可读（inlineStr 写法）', () async {
      final f = write('t.xlsx', TemplateImportService.buildXlsxBytes());
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);
      expect(r.questions[0].title, contains('血琼脂'));
      expect(r.questions[0].knowledgePoint, '葡萄球菌');
      expect(r.questions[1].correctAnswer, 'A,B,C,D');
      expect(r.questions[2].correctAnswer, '对');
    });

    test('DOCX 往返：示例题全部可读，选项与答案按段落规则解析', () async {
      final f = write('t.docx', TemplateImportService.buildDocxBytes());
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(r.questions.length, TemplateImportService.sampleCount);
      expect(r.questions[0].options.length, 3);
      expect(r.questions[0].correctAnswer, 'A');
      expect(r.questions[0].knowledgePoint, '细菌细胞壁');
      expect(r.questions[1].questionType, 'multi_choice');
      expect(r.questions[2].correctAnswer, '错');
    });
  });

  group('第三方 Excel 写法（sharedStrings）也能读', () {
    test(
        'sharedStrings + 数字列宽',
        () async {
      // 手工拼一个 Excel 风格的 xlsx：字符串走 sharedStrings，而不是 inlineStr
      String esc(String s) => s
          .replaceAll('&', '&amp;')
          .replaceAll('<', '&lt;')
          .replaceAll('>', '&gt;');
      final rows = <List<String>>[
        ['题型', '题干', '选项A', '选项B', '答案', '解析'],
        ['单选题', '题干一', '甲', '乙', 'B', '解析一'],
      ];
      final strings = <String>[];
      final sheet = StringBuffer()
        ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
        ..write('<worksheet xmlns="http://schemas.openxmlformats.org/'
            'spreadsheetml/2006/main"><sheetData>');
      for (var r = 0; r < rows.length; r++) {
        sheet.write('<row r="${r + 1}">');
        for (var c = 0; c < rows[r].length; c++) {
          final col = String.fromCharCode(65 + c);
          final idx = strings.length;
          strings.add(rows[r][c]);
          sheet.write(
              '<c r="$col${r + 1}" t="s"><v>$idx</v></c>');
        }
        sheet.write('</row>');
      }
      sheet.write('</sheetData></worksheet>');

      final shared = StringBuffer()
        ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
        ..write('<sst xmlns="http://schemas.openxmlformats.org/'
            'spreadsheetml/2006/main" count="${strings.length}" '
            'uniqueCount="${strings.length}">');
      for (final s in strings) {
        shared.write('<si><t>${esc(s)}</t></si>');
      }
      shared.write('</sst>');

      final archive = Archive();
      void add(String name, String content) {
        final bytes = utf8.encode(content);
        archive.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      add('[Content_Types].xml',
          '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>');
      add('xl/workbook.xml', '<workbook/>');
      add('xl/sharedStrings.xml', shared.toString());
      add('xl/worksheets/sheet1.xml', sheet.toString());

      final f = write('sheet.xlsx', ZipEncoder().encode(archive)!);
      final parsed = await TemplateImportService.parseFile(f.path);
      expect(parsed.errors, isEmpty);
      expect(parsed.questions.length, 1);
      expect(parsed.questions.single.title, '题干一');
      expect(parsed.questions.single.options, ['甲', '乙']);
      expect(parsed.questions.single.correctAnswer, 'B');
      expect(parsed.questions.single.analysis, '解析一');
      // 表头没有「知识点」列：不能把别的列误当标签
      expect(parsed.questions.single.knowledgePoint, isNull);
    });
  });

  group('容错', () {
    test('只有表头的 CSV：报错且 0 题', () async {
      final f = write('empty.csv', utf8.encode('题型,题干,答案\n'));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.questions, isEmpty);
      expect(r.errors, isNotEmpty);
    });

    test('无表头但按固定列序：仍能解析', () async {
      final f = write('nohdr.csv',
          utf8.encode('单选题,没有表头的题干,甲,乙,,,,,A\n'));
      final r = await TemplateImportService.parseFile(f.path);
      // 第 1 行不是表头（不含「题干」列名），按固定列序从第 1 行读
      expect(r.questions, isNotEmpty);
      expect(r.questions.first.correctAnswer, 'A');
    });

    test('非 UTF-8 的 CSV：明确报错，不塞一库乱码', () async {
      // GBK 编码的「你好」：中文 Excel 默认就这么存 CSV
      final f = write('gbk.csv', <int>[0xC4, 0xE3, 0xBA, 0xC3]);
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.questions, isEmpty);
      expect(r.errors.single, contains('UTF-8'));
    });

    test('不支持的扩展名：给出明确错误', () async {      final f = write('t.txt', utf8.encode('随便'));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.questions, isEmpty);
      expect(r.errors.single, contains('不支持的文件类型'));
    });

    test('isTemplateFile 只认三种', () {
      expect(TemplateImportService.isTemplateFile('a.xlsx'), isTrue);
      expect(TemplateImportService.isTemplateFile('a.CSV'), isTrue);
      expect(TemplateImportService.isTemplateFile('a.docx'), isTrue);
      expect(TemplateImportService.isTemplateFile('a.pdf'), isFalse);
    });

    test('答案归一：大小写/分隔符/连续字母/判断题写法', () {
      // 通过 CSV 走一遍归一逻辑（私有方法不直接测）
      const csv = '题型,题干,选项A,选项B,选项C,答案\n'
          '多选题,归一,甲,乙,丙, b 、 c \n'
          '判断题,归一2,,,, 正确 \n'
          '多选题,连续字母,甲,乙,丙, ABC \n';
      final f = write('norm.csv', utf8.encode(csv));
      return TemplateImportService.parseFile(f.path).then((r) {
        expect(r.questions.length, 3);
        expect(r.questions[0].correctAnswer, 'B,C');
        expect(r.questions[1].correctAnswer, '对');
        // 代码审查修复：连续字母串要拆成 A,B,C，否则判分侧解析出空集合 → 永远判错
        expect(r.questions[2].correctAnswer, 'A,B,C');
      });
    });
  });

  group('题型覆盖', () {
    test('七种题型都能识别，主观题答案不被改写成对/错', () async {
      const csv = '题型,题干,选项A,选项B,答案\n'
          '单选题,题1,甲,乙,A\n'
          '多选题,题2,甲,乙,AB\n'
          '判断题,题3,,,正确\n'
          '填空题,题4,,,胸腺；骨髓\n'
          '名词解释,题5,,,指一段定义\n'
          '简答题,题6,,,一段简述\n'
          '问答题,题7,,,一段问答\n';
      final f = write('types.csv', utf8.encode(csv));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(
        r.questions.map((q) => q.questionType).toList(),
        [
          'single_choice',
          'multi_choice',
          'true_false',
          'fill_blank',
          'ming_jie',
          'jian_da',
          'jie_da',
        ],
      );
      expect(r.questions[2].correctAnswer, '对');
      expect(r.questions[3].correctAnswer, '胸腺；骨髓');
      expect(r.questions[4].correctAnswer, '指一段定义');
      // 归一后的答案要能真的判对
      expect(QuizService.judgeAnswer(r.questions[3], '胸腺；骨髓'), isTrue);
      expect(QuizService.judgeAnswer(r.questions[4], '指一段定义'), isTrue);
      expect(QuizService.judgeAnswer(r.questions[5], '一段简述'), isTrue);
    });

    test('没写题型时按选项与答案推断', () async {
      const csv = '题型,题干,选项A,选项B,答案\n'
          ',有选项的题,甲,乙,B\n'
          ',没有选项默认判断题,,,对\n'
          ',没有选项的填空,,,肺炎链球菌\n';
      final f = write('infer.csv', utf8.encode(csv));
      final r = await TemplateImportService.parseFile(f.path);
      expect(r.errors, isEmpty);
      expect(
        r.questions.map((q) => q.questionType).toList(),
        ['single_choice', 'true_false', 'fill_blank'],
      );
    });
  });

  test('生成的文件是合法 zip（能被 ZipDecoder 打开）', () {
    for (final bytes in [
      TemplateImportService.buildXlsxBytes(),
      TemplateImportService.buildDocxBytes(),
    ]) {
      final archive = ZipDecoder().decodeBytes(bytes, verify: false);
      expect(archive.files.where((f) => f.isFile), isNotEmpty);
    }
    // docx 里 document.xml 能解析成 XML
    final docx = ZipDecoder().decodeBytes(
        TemplateImportService.buildDocxBytes(),
        verify: false);
    final doc = docx.files.firstWhere((f) => f.name == 'word/document.xml');
    final xml = XmlDocument.parse(utf8.decode(doc.content as List<int>));
    // 命名空间带 w: 前缀，findAllElements('p') 匹配不到，按 local name 数
    final paragraphs = xml.descendants
        .whereType<XmlElement>()
        .where((e) => e.name.local == 'p');
    expect(paragraphs.length, greaterThan(3));
  });
}
