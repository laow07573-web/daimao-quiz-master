import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:flashcard_app/services/template_import_service.dart';

/// 模板配图：文本里的 `{{img:文件名}}`、表格「图片」列、Word「图片：」行
void main() {
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('mj_tmpl_img_test');
    // 一张 40×20 的真 PNG（分辨率要能对上）
    File('${tmp.path}/fig.png')
        .writeAsBytesSync(img.encodePng(img.Image(width: 40, height: 20)));
    File('${tmp.path}/fig.bmp')
        .writeAsBytesSync(img.encodeBmp(img.Image(width: 40, height: 20)));
    File('${tmp.path}/fig2.png')
        .writeAsBytesSync(img.encodePng(img.Image(width: 24, height: 16)));
    Directory('${tmp.path}/images').createSync();
    File('${tmp.path}/images/sub.png')
        .writeAsBytesSync(img.encodePng(img.Image(width: 12, height: 8)));
  });

  tearDownAll(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  File writeCsv(String name, List<List<String>> rows) {
    final text = rows
        .map((r) => r
            .map((c) => c.contains(',') ? '"${c.replaceAll('"', '""')}"' : c)
            .join(','))
        .join('\n');
    final f = File('${tmp.path}/$name');
    f.writeAsStringSync(text);
    return f;
  }

  List<String> header() => TemplateImportService.headers;

  test('题干/解析里的 {{img:文件名}} 原位插图，并换成题内槽位', () async {
    final f = writeCsv('inline.csv', [
      header(),
      [
        '单选题',
        '看图 {{img:fig.png}} 选最可能的细菌',
        '',
        '甲',
        '乙',
        '',
        '',
        '',
        '',
        'A',
        '解析里也有一张 {{img:fig.png}}',
        '',
      ],
    ]);
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    final q = r.questions.single;
    // 同一张图引用两次 → 两处各自成槽位
    expect(q.title, contains('{{img:0}}'));
    expect(q.analysis, contains('{{img:1}}'));
    expect(q.title, isNot(contains('fig.png')));
    expect(q.images.length, 2);
    expect(q.images[0].position, 0);
    expect(q.images[0].width, 40);
    expect(q.images[0].height, 20);
    expect(q.images[0].mime, 'image/png');
    expect(q.images[1].position, 1);
    expect(q.images[0].content, isNotEmpty);
  });

  test('图片缺失：记错误、清掉标记，题目照常导入', () async {
    final f = writeCsv('missing.csv', [
      header(),
      ['单选题', '题 {{img:nope.png}} 干', '', '甲', '乙', '', '', '', '', 'A', '', ''],
    ]);
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.questions.length, 1);
    expect(r.errors.any((e) => e.contains('图片未找到')), isTrue);
    final q = r.questions.single;
    expect(q.title, isNot(contains('{{img:')));
    expect(q.images, isEmpty);
  });

  test('「图片」列：多个文件名贴在题末', () async {
    final f = writeCsv('column.csv', [
      header(),
      [
        '单选题',
        '题',
        '',
        '甲',
        '乙',
        '',
        '',
        '',
        '',
        'A',
        '',
        'fig.png|fig2.png',
      ],
    ]);
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    final q = r.questions.single;
    expect(q.title, contains('{{img:0}}'));
    expect(q.title, contains('{{img:1}}'));
    expect(q.images.length, 2);
    expect(q.images[1].width, 24);
  });

  test('模板旁的 images/ 子目录也能找到图', () async {
    final f = writeCsv('subdir.csv', [
      header(),
      ['单选题', '图 {{img:sub.png}}', '', '甲', '乙', '', '', '', '', 'A', '', ''],
    ]);
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    expect(r.questions.single.images.single.width, 12);
  });

  test('BMP 配图：重编码为 JPEG，mime 与真实字节一致（不再按扩展名谎报）', () async {
    final f = writeCsv('bmp.csv', [
      header(),
      ['单选题', '图 {{img:fig.bmp}}', '', '甲', '乙', '', '', '', '', 'A', '', ''],
    ]);
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    final im = r.questions.single.images.single;
    expect(im.width, 40);
    expect(im.height, 20);
    // 旧实现：bytes 原样存 BMP，mime 却按扩展名兜底成 image/jpeg → 入库破图
    expect(im.mime, 'image/jpeg');
    expect(im.content[0], 0xFF);
    expect(im.content[1], 0xD8);
    final decoded = img.decodeImage(im.content);
    expect(decoded, isNotNull);
    expect(decoded!.width, 40);
  });

  test('内嵌图解码失败：给「不支持的图片格式」，题目照常导入', () async {
    final paras = <String>[
      '【题型】单选题',
      '【题干】看图@@IMG@@作答',
      'A. 甲',
      'B. 乙',
      '【答案】A',
      '',
    ];
    final f = File('${tmp.path}/bad_inline.docx')
      ..writeAsBytesSync(
          _docxBytesWithImage(paras, utf8.encode('not an image')));
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.questions, hasLength(1));
    expect(r.errors.any((e) => e.contains('不支持的图片格式')), isTrue);
    expect(r.questions.single.title, isNot(contains('{{img:')));
  });

  test('Word 「图片：」行转成题末配图', () async {
    final paras = <String>[
      '【题型】单选题',
      '【题干】细菌的致病物质包括？',
      'A. 毒力',
      'B. 侵入数量',
      '【答案】A,B',
      '【解析】两项都算。',
      '图片：fig.png',
      '',
    ];
    final f = File('${tmp.path}/pic.docx')
      ..writeAsBytesSync(_docxBytes(paras));
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    final q = r.questions.single;
    expect(q.title, endsWith('{{img:0}}'));
    expect(q.images.single.width, 40);
    expect(q.options.length, 2);
  });

  test('Word 里直接粘贴的图片：原位导入（不必手写文件名）', () async {
    final png = img.encodePng(img.Image(width: 40, height: 20));
    final paras = <String>[
      '【题型】单选题',
      '【题干】看图@@IMG@@作答',
      'A. 甲',
      'B. 乙',
      '【答案】A',
      '',
    ];
    final f = File('${tmp.path}/embedded.docx')
      ..writeAsBytesSync(_docxBytesWithImage(paras, png));
    final r = await TemplateImportService.parseFile(f.path);
    expect(r.errors, isEmpty);
    final q = r.questions.single;
    expect(q.title, '看图{{img:0}}作答');
    expect(q.images.single.width, 40);
    expect(q.correctAnswer, 'A');
  });
}

String _escXml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// 拼一个带内嵌图片的 .docx：段落里用 `@@IMG@@` 标出图片插入位置
List<int> _docxBytesWithImage(List<String> paragraphs, List<int> png) {
  final body = StringBuffer();
  for (final p in paragraphs) {
    final parts = p.split('@@IMG@@');
    body.write('<w:p>');
    for (var i = 0; i < parts.length; i++) {
      if (parts[i].isNotEmpty) {
        body.write('<w:r><w:t xml:space="preserve">${_escXml(parts[i])}</w:t>'
            '</w:r>');
      }
      if (i < parts.length - 1) {
        body.write('<w:r><w:drawing>'
            '<a:blip xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" '
            'r:embed="rId1"/></w:drawing></w:r>');
      }
    }
    body.write('</w:p>');
  }
  final doc = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<w:document xmlns:w="http://schemas.openxmlformats.org/'
      'wordprocessingml/2006/main"><w:body>$body</w:body></w:document>';
  const rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/'
      'relationships"><Relationship Id="rId1" Type="http://schemas.'
      'openxmlformats.org/officeDocument/2006/relationships/image" '
      'Target="media/pic1.png"/></Relationships>';
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('[Content_Types].xml', '<?xml version="1.0" encoding="UTF-8"?>'
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>');
  add('_rels/.rels', '<?xml version="1.0"?><Relationships/>');
  add('word/document.xml', doc);
  add('word/_rels/document.xml.rels', rels);
  archive.addFile(ArchiveFile('word/media/pic1.png', png.length, png));
  return ZipEncoder().encode(archive)!;
}

/// 拼一个最小可读的 .docx（只有一个 document.xml）
List<int> _docxBytes(List<String> paragraphs) {
  String esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  final body = paragraphs
      .map((p) => '<w:p><w:r><w:t xml:space="preserve">${esc(p)}</w:t></w:r></w:p>')
      .join();
  final doc = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<w:document xmlns:w="http://schemas.openxmlformats.org/'
      'wordprocessingml/2006/main"><w:body>$body</w:body></w:document>';
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('[Content_Types].xml', '<?xml version="1.0" encoding="UTF-8"?>'
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>');
  add('_rels/.rels', '<?xml version="1.0"?><Relationships/>');
  add('word/document.xml', doc);
  return ZipEncoder().encode(archive)!;
}
