// 导入准确率 / 耗时评测：直接用 App 真实设置（含已加密的 Key）跑 AI 切题，
// 再与自己生成的标准答案逐题比对。仅开发期用，不参与构建。
//
// 用法：
//   dart run tool/import_eval.dart <文件.docx|pdf文本> <ground.json> [--repeat=1]
//
// ground.json 形如：[{"stem":"...","answer":"C","type":"single"}...]
// 题目靠题干里的唯一片段匹配（本脚本用「知识点N」作为指纹）。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:xml/xml.dart';

Future<String> _docxText(String path) async {
  final bytes = await File(path).readAsBytes();
  final archive = ZipDecoder().decodeBytes(bytes);
  final entry = archive.files.firstWhere((f) => f.name == 'word/document.xml');
  final xml = XmlDocument.parse(utf8.decode(entry.content as List<int>));
  final buf = StringBuffer();
  for (final p in xml.findAllElements('w:p')) {
    final line = p
        .findAllElements('w:t')
        .map((e) => e.innerText)
        .join()
        .trim();
    if (line.isNotEmpty) buf.writeln(line);
  }
  return buf.toString();
}

Future<AppSettings> _settingsFromDb() async {
  final root = Platform.environment['LOCALAPPDATA'] ?? '';
  final path = '$root\\flashcard_app\\flashcard.db';
  sqfliteFfiInit();
  final db = await databaseFactoryFfi.openDatabase(path,
      options: OpenDatabaseOptions(readOnly: true));
  final rows = await db.query('settings');
  final map = {
    for (final r in rows)
      r['key'] as String: (r['value'] ?? '').toString(),
  };
  await db.close();
  return AppSettings.fromMap(map);
}



String? _token(String s) {
  final m = RegExp(r'知识点\d+').firstMatch(s);
  return m?.group(0);
}

void main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法: dart run tool/import_eval.dart <文档> <ground.json>');
    exit(2);
  }
  final settings = await _settingsFromDb();
  if (settings.apiKey.isEmpty) {
    stderr.writeln('数据库里没有 API Key（先跑一次桌面端并配置）');
    exit(3);
  }
  final text = args[0].toLowerCase().endsWith('.docx')
      ? await _docxText(args[0])
      : await File(args[0]).readAsString();
  final ground = (jsonDecode(await File(args[1]).readAsString()) as List)
      .cast<Map<String, dynamic>>();

  final ai = AIService(settings);
  final sw = Stopwatch()..start();
  var lastStatus = '';
  final result = await ai.parseQuestionsFromRawText(text, 0, (d, t) {
    lastStatus = '进度 ${d.floor()}/$t';
  }, onStatus: (m) {
    lastStatus = m;
  });
  sw.stop();

  final imported = result.questions;
  final byToken = <String, dynamic>{};
  for (final q in imported) {
    final tok = _token(q.title);
    if (tok != null) byToken[tok] = q;
  }
  var stemHit = 0;
  var answerHit = 0;
  var typeHit = 0;
  final misses = <String>[];
  for (final g in ground) {
    final tok = _token(g['stem'] as String);
    final q = tok == null ? null : byToken[tok];
    if (q == null) {
      misses.add('缺题 $tok');
      continue;
    }
    stemHit++;
    if (q.correctAnswer.trim() == (g['answer'] as String).trim()) {
      answerHit++;
    } else {
      misses.add('答案不符 $tok: 期望 ${g['answer']} 实得 ${q.correctAnswer}');
    }
    final wantType = switch (g['type'] as String) {
      'single' => 'single_choice',
      'multi' => 'multi_choice',
      'tf' => 'true_false',
      _ => 'fill_blank',
    };
    if (q.questionType == wantType) typeHit++;
  }
  final n = ground.length;
  stdout.writeln('状态: $lastStatus');
  stdout.writeln('题目: 标准 $n / 导入 ${imported.length} / 指纹匹配 $stemHit');
  stdout.writeln('召回率: ${(stemHit / n * 100).toStringAsFixed(2)}%');
  if (stemHit > 0) {
    stdout.writeln(
        '答案准确率: ${(answerHit / stemHit * 100).toStringAsFixed(2)}%');
    stdout.writeln('题型准确率: ${(typeHit / stemHit * 100).toStringAsFixed(2)}%');
  }
  stdout.writeln('耗时: ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
  stdout.writeln('分块失败: ${result.failedChunks}');
  if (result.errors.isNotEmpty) {
    for (final e in result.errors.take(5)) {
      stdout.writeln('  err: $e');
    }
  }
  for (final m in misses.take(15)) {
    stdout.writeln('  $m');
  }
  ai.dispose();
  exit(0);
}
