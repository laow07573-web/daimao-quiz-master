import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../models/question_note.dart';
import '../utils/cloze_parser.dart';
import '../utils/draft_image_exporter.dart';
import '../utils/image_safety.dart';
import '../utils/question_image_tokens.dart';
import 'export_storage.dart';

/// 将猫卷本地笔记导出为标准 Obsidian Vault 目录树（支持 ZIP 或直接落盘到文件夹）。
///
/// 目录结构：
/// - `猫卷笔记库/00-总览索引.md`
/// - `猫卷笔记库/01-重点笔记（4-5星）.md`
/// - `猫卷笔记库/<学科>/_<学科>索引.md`
/// - `猫卷笔记库/<学科>/<题型>/[N星] <题干摘要>_Q<id>.md`
///
/// 所有笔记均含 YAML Frontmatter、Obsidian Callout（原题与折叠参考答案）、
/// 原样保留用户 Markdown（`**加粗**`、`==高亮==`、`<span style="color:...">`）以及双向链接。
class ObsidianExportService {
  ObsidianExportService._();

  static const String vaultRootName = '猫卷笔记库';

  static final RegExp _windowsReservedName = RegExp(
    r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$',
    caseSensitive: false,
  );

  /// 将字符串清洗为 Windows/macOS/Android 均安全的文件/目录名。
  static String sanitizeFileName(String raw, {int maxLength = 36}) {
    var clean = raw
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    clean = clean.replaceAll(RegExp(r'[.\s]+$'), '');
    if (clean.length > maxLength) {
      clean = clean.substring(0, maxLength).trim();
      clean = clean.replaceAll(RegExp(r'[.\s]+$'), '');
    }
    if (clean.isEmpty) return '未命名';
    if (_windowsReservedName.hasMatch(clean)) {
      clean = '_$clean';
    }
    return clean;
  }

  /// 扫描笔记正文中的本地图片链接 `![alt](path)`，重写为 Vault 相对路径
  /// `../../attachments/<name>` 并返回需要打包进 Vault 的附件映射。
  ///
  /// 严格限制仅允许导出 `<AppSupport>/note_attachments/` 目录内受信任的合法图片附件
  /// （防止通过不可信笔记外泄任意本地文件或触发 Windows UNC/SMB 外连）。
  static ({String markdown, Map<String, File> attachments})
      rewriteLocalImagesForVault(
    String content, {
    int questionId = 0,
    Directory? allowedAttachmentRoot,
  }) {
    final attachments = <String, File>{};
    final usedNames = <String>{};
    final rewritten = content.replaceAllMapped(
      RegExp(r'!\[([^\]]*)\]\(([^)]+)\)'),
      (m) {
        final alt = m.group(1) ?? '';
        final raw = (m.group(2) ?? '').trim();
        if (raw.startsWith('http://') ||
            raw.startsWith('https://') ||
            raw.startsWith('../../attachments/')) {
          return m.group(0)!;
        }
        final file = DraftImageExporter.resolveSafeNoteAttachment(
          raw,
          allowedRoot: allowedAttachmentRoot,
        );
        if (file == null) return m.group(0)!;
        final base = sanitizeFileName(
          p.basenameWithoutExtension(file.path),
          maxLength: 32,
        );
        final extRaw = p.extension(file.path).toLowerCase();
        final ext =
            DraftImageExporter.allowedAttachmentExtensions.contains(extRaw)
                ? extRaw
                : '.jpg';
        var safeName = '${base}_Q$questionId$ext';
        var suffix = 2;
        while (!usedNames.add(safeName)) {
          safeName = '${base}_Q${questionId}_$suffix$ext';
          suffix++;
        }
        final vaultRelPath = '$vaultRootName/attachments/$safeName';
        attachments[vaultRelPath] = file;
        return '![$alt](../../attachments/$safeName)';
      },
    );
    return (markdown: rewritten, attachments: attachments);
  }

  /// 生成相对路径 -> Markdown UTF-8 内容的映射（纯函数，便于单测）。
  static Map<String, String> buildVaultFiles(
    List<QuestionNoteRecord> notes, {
    DateTime? now,
    Map<String, File>? outAttachments,
    Directory? allowedAttachmentRoot,
  }) {
    final ts = now ?? DateTime.now();
    final files = <String, String>{};
    if (notes.isEmpty) return files;

    final sorted = List<QuestionNoteRecord>.of(notes)
      ..sort((a, b) {
        final s = b.stars.compareTo(a.stars);
        if (s != 0) return s;
        final bt = b.updatedAt?.millisecondsSinceEpoch ?? 0;
        final at = a.updatedAt?.millisecondsSinceEpoch ?? 0;
        if (bt != at) return bt.compareTo(at);
        return (b.question.id ?? 0).compareTo(a.question.id ?? 0);
      });

    final bySubject = <String, List<QuestionNoteRecord>>{};
    final noteLinkByQid = <int, ({String path, String link})>{};
    final usedPaths = <String>{};

    for (final rec in sorted) {
      final q = rec.question;
      final qid = q.id ?? 0;
      final subjectFolder = sanitizeFileName(rec.effectiveSubject);
      final typeFolder = sanitizeFileName(rec.typeLabel);
      final cleanStem = ClozeParser.stripSyntax(stripImageTokens(q.title));
      final stemPart = sanitizeFileName(cleanStem, maxLength: 26);
      final starPrefix = rec.stars > 0 ? '[${rec.stars}星] ' : '';
      var baseName = '$starPrefix${stemPart}_Q$qid';
      var relPath = '$vaultRootName/$subjectFolder/$typeFolder/$baseName.md';
      var suffix = 2;
      while (!usedPaths.add(relPath)) {
        baseName = '$starPrefix${stemPart}_Q${qid}_$suffix';
        relPath = '$vaultRootName/$subjectFolder/$typeFolder/$baseName.md';
        suffix++;
      }

      final wikiLink = '$subjectFolder/$typeFolder/$baseName';
      noteLinkByQid[qid] = (path: relPath, link: wikiLink);
      bySubject.putIfAbsent(rec.effectiveSubject, () => []).add(rec);

      final rewritten = rewriteLocalImagesForVault(
        rec.content,
        questionId: qid,
        allowedAttachmentRoot: allowedAttachmentRoot,
      );
      if (outAttachments != null) {
        outAttachments.addAll(rewritten.attachments);
      }

      files[relPath] = _renderNoteMarkdown(
        rec: rec,
        contentOverride: rewritten.markdown,
        subjectFolder: subjectFolder,
        exportedAt: ts,
      );
    }

    // 每个学科生成一个 _<学科>索引.md
    final subjectEntries = bySubject.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    for (final entry in subjectEntries) {
      final subject = entry.key;
      final subjectFolder = sanitizeFileName(subject);
      final byType = <String, List<QuestionNoteRecord>>{};
      for (final rec in entry.value) {
        byType.putIfAbsent(rec.typeLabel, () => []).add(rec);
      }

      final idx = StringBuffer()
        ..writeln('---')
        ..writeln('title: ${_yamlString('$subject 索引')}')
        ..writeln('subject: ${_yamlString(subject)}')
        ..writeln('count: ${entry.value.length}')
        ..writeln('updated_at: ${ts.toIso8601String()}')
        ..writeln('tags:')
        ..writeln('  - 猫卷笔记')
        ..writeln('  - 索引')
        ..writeln('---')
        ..writeln()
        ..writeln('# $subject')
        ..writeln()
        ..writeln('> 返回 [[00-总览索引]] · 共 **${entry.value.length}** 条笔记')
        ..writeln();

      for (final typeEntry in byType.entries) {
        idx.writeln('## ${typeEntry.key}（${typeEntry.value.length}）');
        idx.writeln();
        for (final rec in typeEntry.value) {
          final info = noteLinkByQid[rec.question.id ?? 0]!;
          final starText = rec.stars > 0 ? '★${rec.stars} ' : '';
          final preview = _oneLinePreview(rec.question.title, maxLen: 40);
          idx.writeln('- $starText[[${info.link}|$preview]]');
        }
        idx.writeln();
      }
      files['$vaultRootName/$subjectFolder/_$subjectFolder索引.md'] =
          idx.toString();
    }

    // 重点笔记页（4~5 星）
    final starred = sorted.where((e) => e.stars >= 4).toList();
    final starDoc = StringBuffer()
      ..writeln('---')
      ..writeln('title: "重点笔记（4-5星）"')
      ..writeln('count: ${starred.length}')
      ..writeln('updated_at: ${ts.toIso8601String()}')
      ..writeln('tags:')
      ..writeln('  - 猫卷笔记')
      ..writeln('  - 重点')
      ..writeln('---')
      ..writeln()
      ..writeln('# 重点笔记（4-5星）')
      ..writeln()
      ..writeln('> 返回 [[00-总览索引]] · 共 **${starred.length}** 条高星重点')
      ..writeln();
    if (starred.isEmpty) {
      starDoc.writeln('当前还没有 4~5 星重点笔记，在猫卷中点亮星级后重新导出即可自动归集到此页。');
    } else {
      for (final rec in starred) {
        final info = noteLinkByQid[rec.question.id ?? 0]!;
        final preview = _oneLinePreview(rec.question.title, maxLen: 44);
        starDoc.writeln(
          '- **${'★' * rec.stars}** · `${rec.effectiveSubject}` / `${rec.typeLabel}` · [[${info.link}|$preview]]',
        );
      }
    }
    files['$vaultRootName/01-重点笔记（4-5星）.md'] = starDoc.toString();

    // 总览索引页
    final overview = StringBuffer()
      ..writeln('---')
      ..writeln('title: "猫卷笔记库 · 总览索引"')
      ..writeln('total_notes: ${sorted.length}')
      ..writeln('subjects: ${subjectEntries.length}')
      ..writeln('exported_at: ${ts.toIso8601String()}')
      ..writeln('tags:')
      ..writeln('  - 猫卷笔记')
      ..writeln('  - MOC')
      ..writeln('---')
      ..writeln()
      ..writeln('# 猫卷笔记库 · 总览索引')
      ..writeln()
      ..writeln(
        '> 导出时间：${_fmtDateTime(ts)} · 共 **${sorted.length}** 条笔记 · **${subjectEntries.length}** 个学科 · 重点 [[01-重点笔记（4-5星）|4-5星重点（${starred.length}）]]',
      )
      ..writeln()
      ..writeln('## 学科目录')
      ..writeln();
    for (final entry in subjectEntries) {
      final folder = sanitizeFileName(entry.key);
      final highCnt = entry.value.where((e) => e.stars >= 4).length;
      final highHint = highCnt > 0 ? '（含 $highCnt 条重点）' : '';
      overview.writeln(
        '- [[$folder/_$folder索引|${entry.key}]] — ${entry.value.length} 条$highHint',
      );
    }
    overview
      ..writeln()
      ..writeln('## 使用提示')
      ..writeln()
      ..writeln('- 将本文件夹直接作为 **Obsidian 仓库**打开，或整体拖入你现有的 Vault。')
      ..writeln('- 原文保留 `==高亮==`、`**加粗**` 及 `<span style="color:#...">彩色文字</span>`，在 Obsidian 阅读视图中开箱即用。');
    files['$vaultRootName/00-总览索引.md'] = overview.toString();

    return files;
  }

  /// 打包为 UTF-8 ZIP 文件并落盘，返回完整 ZIP 文件路径。
  static Future<String> exportAsZip(
    List<QuestionNoteRecord> notes, {
    Directory? targetDir,
    Directory? allowedAttachmentRoot,
    DateTime? now,
  }) async {
    final ts = now ?? DateTime.now();
    final rootDir = allowedAttachmentRoot ??
        await DraftImageExporter.ensureNoteAttachmentsRoot();
    final attachments = <String, File>{};
    final files = buildVaultFiles(
      notes,
      now: ts,
      outAttachments: attachments,
      allowedAttachmentRoot: rootDir,
    );
    final archive = Archive();
    for (final entry in files.entries) {
      final bytes = utf8.encode(entry.value);
      archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
    }
    for (final entry in attachments.entries) {
      final bytes = await entry.value.readAsBytes();
      if (ImageSafety.inspect(
            bytes,
            maxBytes: DraftImageExporter.maxAttachmentBytes,
          ) ==
          null) {
        continue;
      }
      archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
    }
    final zipBytes = ZipEncoder().encode(archive);
    if (zipBytes == null) {
      throw StateError('生成 Obsidian 压缩包失败');
    }
    final dir = targetDir ?? await ExportStorage.resolve();
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final stamp =
        '${ts.year}${_two(ts.month)}${_two(ts.day)}_${_two(ts.hour)}${_two(ts.minute)}';
    final outPath = p.join(dir.path, '猫卷Obsidian笔记库_$stamp.zip');
    await File(outPath).writeAsBytes(zipBytes, flush: true);
    return outPath;
  }

  /// 直接写入用户指定的父目录（生成 `<parentDir>/猫卷笔记库/...`），返回库根目录路径。
  static Future<String> exportToDirectory(
    List<QuestionNoteRecord> notes,
    Directory parentDir, {
    Directory? allowedAttachmentRoot,
    DateTime? now,
  }) async {
    final rootDir = allowedAttachmentRoot ??
        await DraftImageExporter.ensureNoteAttachmentsRoot();
    final attachments = <String, File>{};
    final files = buildVaultFiles(
      notes,
      now: now,
      outAttachments: attachments,
      allowedAttachmentRoot: rootDir,
    );
    for (final entry in files.entries) {
      final segments = entry.key.split('/');
      final fullPath = p.joinAll([parentDir.path, ...segments]);
      final file = File(fullPath);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      await file.writeAsString(entry.value, flush: true);
    }
    for (final entry in attachments.entries) {
      final bytes = await entry.value.readAsBytes();
      if (ImageSafety.inspect(
            bytes,
            maxBytes: DraftImageExporter.maxAttachmentBytes,
          ) ==
          null) {
        continue;
      }
      final segments = entry.key.split('/');
      final fullPath = p.joinAll([parentDir.path, ...segments]);
      final dest = File(fullPath);
      if (!dest.parent.existsSync()) {
        dest.parent.createSync(recursive: true);
      }
      await dest.writeAsBytes(bytes, flush: true);
    }
    return p.join(parentDir.path, vaultRootName);
  }

  static String _renderNoteMarkdown({
    required QuestionNoteRecord rec,
    String? contentOverride,
    required String subjectFolder,
    required DateTime exportedAt,
  }) {
    final q = rec.question;
    final kp = (q.knowledgePoint ?? '').trim();
    final chapter = (q.chapter ?? '').trim();
    final source = (q.source ?? '').trim();
    final cleanStem = ClozeParser.stripSyntax(stripImageTokens(q.title)).trim();
    final importance = switch (rec.stars) {
      5 => '核心必背',
      4 => '重点',
      3 => '重要',
      2 => '留意',
      1 => '一般',
      _ => '未评级',
    };

    final md = StringBuffer()
      ..writeln('---')
      ..writeln('source: "猫卷"')
      ..writeln('question_id: ${q.id ?? 0}')
      ..writeln('subject: ${_yamlString(rec.effectiveSubject)}')
      ..writeln('bank: ${_yamlString(rec.bankName)}')
      ..writeln('question_type: ${_yamlString(rec.typeLabel)}')
      ..writeln('importance: ${_yamlString(importance)}')
      ..writeln('stars: ${rec.stars}');
    if (chapter.isNotEmpty) {
      md.writeln('chapter: ${_yamlString(chapter)}');
    }
    if (kp.isNotEmpty) {
      md.writeln('knowledge_point: ${_yamlString(kp)}');
    }
    if (source.isNotEmpty) {
      md.writeln('question_source: ${_yamlString(source)}');
    }
    if (rec.imageCount > 0) {
      md.writeln('image_count: ${rec.imageCount}');
    }
    if (rec.isArchivedQuestion) {
      md.writeln('archived: true');
    }
    final calloutMeta = <String>[
      rec.typeLabel,
      rec.bankName,
      if (chapter.isNotEmpty) chapter,
      if (kp.isNotEmpty) kp,
      if (rec.imageCount > 0) '含 ${rec.imageCount} 图',
      if (rec.isArchivedQuestion) '原题已归档',
    ];
    md
      ..writeln(
        'updated_at: ${(rec.updatedAt ?? exportedAt).toIso8601String()}',
      )
      ..writeln('tags:')
      ..writeln('  - 猫卷笔记')
      ..writeln('  - ${_yamlString(sanitizeFileName(rec.effectiveSubject, maxLength: 24))}')
      ..writeln('  - ${_yamlString(rec.typeLabel)}')
      ..writeln('---')
      ..writeln()
      ..writeln('> [!question] ${calloutMeta.join(' · ')}');
    if (q.hasMaterial) {
      for (final line in stripImageTokens(q.material!).trim().split('\n')) {
        md.writeln('> $line');
      }
      md.writeln('>');
    }
    for (final line in cleanStem.split('\n')) {
      md.writeln('> $line');
    }
    if (q.options.isNotEmpty) {
      md.writeln('>');
      for (var i = 0; i < q.options.length; i++) {
        final letter = String.fromCharCode(65 + i);
        md.writeln('> - **$letter.** ${stripImageTokens(q.options[i]).trim()}');
      }
    }
    md
      ..writeln()
      ..writeln('> [!success]- 参考答案与题库解析')
      ..writeln('> **答案：** ${q.correctAnswer.isEmpty ? "（未填写）" : q.correctAnswer}');
    final analysis = (q.analysis ?? '').trim();
    if (analysis.isNotEmpty) {
      md.writeln('>');
      for (final line in stripImageTokens(analysis).split('\n')) {
        md.writeln('> $line');
      }
    }
    md
      ..writeln()
      ..writeln('## 我的笔记')
      ..writeln()
      ..writeln((contentOverride ?? rec.content).trim())
      ..writeln()
      ..writeln('---')
      ..writeln(
        '返回：[[00-总览索引]] · [[$subjectFolder/_$subjectFolder索引|${rec.effectiveSubject} 索引]]',
      );
    return md.toString();
  }

  static String _oneLinePreview(String raw, {int maxLen = 40}) {
    final s = ClozeParser.stripSyntax(stripImageTokens(raw))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (s.length <= maxLen) return s;
    return '${s.substring(0, maxLen)}…';
  }

  static String _yamlString(String value) {
    final escaped = value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    return '"$escaped"';
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _fmtDateTime(DateTime dt) =>
      '${dt.year}-${_two(dt.month)}-${_two(dt.day)} ${_two(dt.hour)}:${_two(dt.minute)}';
}
