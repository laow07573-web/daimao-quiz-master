import '../utils/design_tokens.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';
import '../services/app_state.dart';
import '../services/theme_service.dart';
import '../widgets/kit/mj_kit.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import 'settings_screen.dart';
import '../services/pdf_import_service.dart';
import '../services/ocr_service.dart';
import '../services/template_import_service.dart';
import '../services/export_storage.dart';
import 'import_preview_screen.dart';
import 'package:share_plus/share_plus.dart';

class ImportScreen extends StatefulWidget {
  const ImportScreen({super.key});

  @override
  State<ImportScreen> createState() => _ImportScreenState();
}

class _ImportScreenState extends State<ImportScreen> {
  List<String> _selectedFiles = [];

  /// 扫描版 PDF 的页范围与预估（只对「选中单个 PDF」生效）。
  /// 信息来自 PdfImportService.probe（只读页数与前几页文字层、不渲染）。
  int? _pdfPageCount;
  PdfProbeInfo? _pdfProbe;
  PdfImportMode _pdfMode = PdfImportMode.standard;
  bool _docxUseOnlineOcr = false;
  int _probeSeq = 0;
  final _pageFromCtrl = TextEditingController();
  final _pageToCtrl = TextEditingController();

  /// v1.27 后台导入：示例题库任务交给应用层，立即回首页（进度在首页展示，
  /// 完成后弹提示），不再阻塞在导入页。
  void _importSample() {
    final appState = context.read<AppState>();
    // 后台导入互斥在应用层是静默 return——UI 层提前明示，别让用户干等
    if (appState.importTaskActive) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已有导入任务进行中')),
      );
      return;
    }
    MJImportTask.discarded = false;
    unawaited(appState.startBackgroundSampleImport());
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已开始导入示例题库，进度见开始页顶部卡片')),
    );
    Navigator.pop(context);
  }

  /// 取消导入：置取消令牌（解析侧停止后续请求）+ 丢弃解析结果。
  /// 已发出的 HTTP 请求无法掐断，但其响应到达后会被丢弃、不再重试/拆块。
  void _cancelImport(AppState appState) {
    MJImportTask.discarded = true;
    appState.cancelActiveImport();
    // 丢弃解析结果，并借 clearPreview 的通知让各页立即隐藏任务卡
    appState.clearPreview();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已取消导入，正在停止后续请求')),
    );
  }

  Future<void> _pickFiles() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: [
        'doc',
        'docx',
        'json',
        'pdf'
      ], // v1.0.2: 支持 JSON 题库；v12: 支持 PDF
      allowMultiple: true,
    );

    if (result != null) {
      setState(() {
        _selectedFiles = result.files
            .where((f) => f.path != null)
            .map((f) => f.path!)
            .toList();
      });
      await _probePdf();
    }
  }

  /// 选择模板文件（.xlsx / .csv / .docx）：本地规则解析，**不调 AI、不需要 Key**。
  Future<void> _pickTemplateFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['xlsx', 'csv', 'docx'],
      allowMultiple: false,
    );
    final files = result?.files ?? const [];
    if (files.isEmpty) return;
    final path = files.first.path;
    if (path == null) return;
    if (!mounted) return;
    final appState = context.read<AppState>();
    final bankName = p.basenameWithoutExtension(path);
    final parsed =
        await TemplateImportService.parseFile(path, bankName: bankName);
    if (!mounted) return;
    if (parsed.questions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:
            Text(parsed.errors.isEmpty ? '模板里没有解析出题目' : parsed.errors.first),
      ));
      return;
    }
    appState.loadTemplatePreview(parsed.questions, bankName,
        errors: parsed.errors);
    Navigator.push(context,
        MaterialPageRoute(builder: (_) => const ImportPreviewScreen()));
  }

  /// 下载模板：写到导出目录再分享（手机上直接发到电脑/WPS 打开填写）。
  ///
  /// 提示里带上文件夹与「打开文件夹」出口：分享面板是全屏的，用户从面板返回后
  /// 往往不知道文件落在哪；桌面端尤其需要——模板是拿出去用 Excel/WPS 填的，
  /// 找不到目录这个功能就断了。
  Future<void> _downloadTemplate(TemplateFormat format) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final dir = await ExportStorage.resolve();
      final file = await TemplateImportService.writeTemplate(format, dir.path);
      if (!mounted) return;
      var shared = true;
      try {
        await Share.shareXFiles([XFile(file.path)], subject: '猫卷题库导入模板');
      } catch (_) {
        // 分享失败不影响模板本身，下面的提示会标明「已保存，未分享」
        shared = false;
      }
      if (!mounted) return;
      final name = p.basename(file.path);
      final folder = ExportStorage.folderOf(file.path);
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(shared ? '模板已生成：$name' : '模板已生成（已保存，未分享）：$name'),
            const SizedBox(height: 3),
            Text(
              '保存位置：$folder',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: MaoType.caption,
                color: Colors.white.withOpacity(0.85),
              ),
            ),
          ],
        ),
        action: ExportStorage.canReveal
            ? SnackBarAction(
                label: '打开文件夹',
                onPressed: () async {
                  messenger.hideCurrentSnackBar();
                  final ok = await ExportStorage.revealInFileManager(file.path);
                  if (!ok) {
                    messenger.showSnackBar(SnackBar(
                      content: Text('打不开文件夹，路径：$folder'),
                    ));
                  }
                },
              )
            : SnackBarAction(
                label: '复制路径',
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: file.path));
                  messenger.hideCurrentSnackBar();
                  messenger.showSnackBar(const SnackBar(
                    content: Text('已复制模板完整路径'),
                    duration: Duration(seconds: 2),
                  ));
                },
              ),
      ));
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('生成模板失败：$e')));
    }
  }

  Future<void> _downloadJsonTemplate() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final dir = await ExportStorage.resolve();
      final file = await TemplateImportService.writeJsonTemplate(dir.path);
      if (!mounted) return;
      var shared = true;
      try {
        await Share.shareXFiles([XFile(file.path)], subject: '猫卷 JSON 全题型模板');
      } catch (_) {
        shared = false;
      }
      if (!mounted) return;
      final name = p.basename(file.path);
      final folder = ExportStorage.folderOf(file.path);
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(shared ? '模板已生成：$name' : '模板已生成（已保存，未分享）：$name'),
            const SizedBox(height: 3),
            Text(
              '保存位置：$folder',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: MaoType.caption,
                color: Colors.white.withOpacity(0.85),
              ),
            ),
          ],
        ),
        action: ExportStorage.canReveal
            ? SnackBarAction(
                label: '打开文件夹',
                onPressed: () async {
                  messenger.hideCurrentSnackBar();
                  final ok = await ExportStorage.revealInFileManager(file.path);
                  if (!ok) {
                    messenger.showSnackBar(SnackBar(
                      content: Text('打不开文件夹，路径：$folder'),
                    ));
                  }
                },
              )
            : SnackBarAction(
                label: '复制路径',
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: file.path));
                  messenger.hideCurrentSnackBar();
                  messenger.showSnackBar(const SnackBar(
                    content: Text('已复制模板完整路径'),
                    duration: Duration(seconds: 2),
                  ));
                },
              ),
      ));
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('生成模板失败：$e')));
    }
  }

  void _showTemplateGuide() {
    final ac = AppThemeColors.of(context);
    MJSheet.show<void>(
      context,
      title: '模板字段与题型速查',
      maxWidth: 640,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.65,
        ),
        child: ListView.separated(
          shrinkWrap: true,
          itemCount: TemplateImportService.guideRows.length - 1,
          separatorBuilder: (_, __) => const MJDivider(),
          itemBuilder: (ctx, i) {
            final row = TemplateImportService.guideRows[i + 1];
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: MaoSpace.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      MJTag(row[0], tone: MJTagTone.accent, filled: false),
                      const SizedBox(width: MaoSpace.xs),
                      Expanded(
                        child: Text(
                          row[2],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: MaoType.microStyle
                              .copyWith(color: ac.info),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: MaoSpace.xxs),
                  Text(
                    row[1],
                    style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// 探测选中 PDF 的页数、是否疑似扫描件及数学公式乱码提示。
  /// 只读页数与前几页文字层、不渲染；带序号防异步竞态，每次切换文件重置页范围防止旧范围截断新文件。
  Future<void> _probePdf() async {
    final seq = ++_probeSeq;
    _pageFromCtrl.clear();
    _pageToCtrl.clear();
    if (mounted) {
      context.read<AppState>().setImportPageRange(null, null);
    }
    final aiFiles = _selectedFiles.where(_isAiDoc).toList();
    final targetPath = aiFiles.isEmpty ? null : aiFiles.first;
    if (targetPath == null || !targetPath.toLowerCase().endsWith('.pdf')) {
      if (mounted &&
          (_pdfPageCount != null ||
              _pdfProbe != null ||
              _pdfMode != PdfImportMode.standard)) {
        setState(() {
          _pdfPageCount = null;
          _pdfProbe = null;
          _pdfMode = PdfImportMode.standard;
        });
      }
      return;
    }
    try {
      final info = await PdfImportService.probe(targetPath);
      if (!mounted || seq != _probeSeq) return;
      final onlineReady = context.read<AppState>().settings.isOnlineOcrReady;
      setState(() {
        _pdfProbe = info;
        _pdfPageCount = info.pageCount;
        _pdfMode =
            onlineReady ? PdfImportMode.onlineOcr : PdfImportMode.standard;
        _pageFromCtrl.text = '1';
        _pageToCtrl.text = '${info.pageCount}';
      });
      _applyRange();
    } catch (_) {
      if (!mounted || seq != _probeSeq) return;
      setState(() {
        _pdfPageCount = null;
        _pdfProbe = null;
        _pdfMode = PdfImportMode.standard;
      });
    }
  }

  void _applyRange() {
    if (!mounted) return;
    context.read<AppState>().setImportPageRange(
          int.tryParse(_pageFromCtrl.text.trim()),
          int.tryParse(_pageToCtrl.text.trim()),
        );
  }

  /// 导入耗时/费用预估。
  /// 速率取自真机实测：渲染提到 2.5×（≈180dpi）后约 **2.2 秒/页**（含渲染+编码+OCR）。
  String _estimateLine(int pages) {
    if (OcrService.isSupported) {
      final minutes = (pages * 2.2 / 60).ceil();
      return minutes <= 1
          ? '预计 1 分钟内（端上 OCR，离线免 Key）'
          : '预计约 $minutes 分钟（端上 OCR，离线免 Key）';
    }
    return '端上无 OCR：需逐页送视觉模型，约 $pages 次调用（按页计费）';
  }

  @override
  void dispose() {
    _pageFromCtrl.dispose();
    _pageToCtrl.dispose();
    super.dispose();
  }

  /// DOC/DOCX/PDF 走 AI 解析；JSON 直接入库（与应用层同一口径）
  bool _isAiDoc(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.docx') ||
        lower.endsWith('.doc') ||
        lower.endsWith('.pdf');
  }

  @override
  Widget build(BuildContext context) {
    // v1.0.2 设计审查修复：整页蓝白硬编码 → 主题色（此前切换任意主题都不变）
    final ac = AppThemeColors.of(context);
    final w = MediaQuery.sizeOf(context).width;
    final gutter = workbenchPageGutter(context);
    final maxW = isWideLayout(context)
        ? 1040.0
        : (isTablet(context) ? 720.0 : kContentMaxWidth);
    final titleSpacing = (((w - maxW).clamp(0.0, double.infinity) / 2) +
            gutter -
            56.0)
        .clamp(0.0, double.infinity);
    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        title: const Text('导入题库'),
        titleSpacing: titleSpacing,
        elevation: 0,
        backgroundColor: ac.navBar,
        foregroundColor: Theme.of(context).appBarTheme.foregroundColor,
      ),
      body: Consumer<AppState>(
        builder: (context, appState, _) {
          // v1.27 后台导入：任务状态改用应用层标志（进度精确展示，离开页面不中断）
          final isProcessing = appState.importTaskActive;

          // 平板适配：内容限宽居中（手机无影响）。
          // v1.27 修复：整页改单滚动结构——此前文件列表被压在 Column 的
          // Expanded 里，上方固定内容占满小窗口/手机屏时列表区几乎为 0，
          // 无法滚动查看已选文件名；现在整页可滚动，操作按钮固定在页底。
          return ResponsivePage(
            maxWidth: maxW,
            alignTop: true,
            child: SingleChildScrollView(
              padding: EdgeInsets.all(gutter),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '支持 DOCX / PDF / JSON；DOCX/PDF 先预览再入库',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary),
                  ),

                  const SizedBox(height: 12),

                  // 一键导入内置示例题库（新用户/演示：无需文件立即体验刷题）
                  // 首启引导的第 9 步就落在这块上——它是导入页里唯一
                  // 无条件存在、点了立刻有题可刷、还不依赖 API Key 的入口
                  GuideAnchor(
                    id: GuideAnchorIds.importSample,
                    child: MouseRegion(
                      cursor: isProcessing
                          ? SystemMouseCursors.basic
                          : SystemMouseCursors.click,
                      child: GestureDetector(
                      onTap: isProcessing ? null : _importSample,
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: MaoSpace.md, vertical: MaoSpace.sm),
                        decoration: BoxDecoration(
                          color: ac.surfaceAlt,
                          borderRadius:
                              BorderRadius.circular(MaoRadius.control),
                          border: Border.all(color: ac.border),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.rocket_launch_outlined,
                                color: ac.accent, size: 24),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('一键导入示例题库',
                                      style: TextStyle(
                                          fontSize: MaoType.h3,
                                          fontWeight: FontWeight.w600,
                                          color: ac.textPrimary)),
                                  const SizedBox(height: 2),
                                  Text('19 道全题型试验题（含图遮/挖空/矩阵/病例串题/阿语），无需文件',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textSecondary)),
                                ],
                              ),
                            ),
                            Icon(Icons.chevron_right, color: ac.accent),
                          ],
                        ),
                      ),
                    ),
                    ),
                  ),

                  const SizedBox(height: 16),

                  // 文件选择
                  GuideAnchor(
                    // 引导锚点：AI 解析（选文件）整卡
                    id: GuideAnchorIds.importAi,
                    child: MouseRegion(
                      cursor: isProcessing
                          ? SystemMouseCursors.basic
                          : SystemMouseCursors.click,
                      child: GestureDetector(
                      onTap: isProcessing ? null : _pickFiles,
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(MaoSpace.xxl),
                        decoration: BoxDecoration(
                          color: ac.card,
                          borderRadius:
                              BorderRadius.circular(MaoRadius.control),
                          border: Border.all(color: ac.border),
                        ),
                        child: Column(
                          children: [
                            Icon(Icons.cloud_upload_outlined,
                                size: 48, color: ac.textSecondary),
                            const SizedBox(height: 12),
                            Text('选择文件（DOCX / PDF / JSON）',
                                style: TextStyle(
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                            const SizedBox(height: 4),
                            Text('JSON 直接入库，无需 AI 解析',
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    color: ac.textSecondary)),
                          ],
                        ),
                      ),
                    ),
                    ),
                  ),

                  const SizedBox(height: 12),

                  // 模板导入：下载模板 → 自己填 → 离线规则解析，不消耗 AI
                  GuideAnchor(
                    // 引导锚点：按模板导入整卡
                    id: GuideAnchorIds.importTemplate,
                    child: Container(
                      padding: const EdgeInsets.all(MaoSpace.md),
                      decoration: BoxDecoration(
                        color: ac.card,
                        borderRadius: BorderRadius.circular(MaoRadius.control),
                        border: Border.all(color: ac.border.withOpacity(0.7)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.table_chart_outlined,
                                  size: 20, color: ac.accent),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text('按模板导入（不用 AI Key）',
                                    style: TextStyle(
                                        fontSize: MaoType.h3,
                                        fontWeight: FontWeight.w600,
                                        color: ac.textPrimary)),
                              ),
                              TextButton(
                                onPressed: _showTemplateGuide,
                                child: const Text('格式速查'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                              '支持 10 类全题型（含挖空闪卡 / 计算 / 病例串题 / 图片遮挡 / 章节）',
                              style: TextStyle(
                                  fontSize: MaoType.caption,
                                  color: ac.textSecondary)),
                          const SizedBox(height: 10),
                          GuideAnchor(
                            // 引导锚点：模板按钮组（选文件 / Excel / CSV / Word）
                            id: GuideAnchorIds.importTemplateBtns,
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                FilledButton.tonalIcon(
                                  onPressed:
                                      isProcessing ? null : _pickTemplateFile,
                                  icon: const Icon(Icons.upload_file_outlined,
                                      size: 18),
                                  label: const Text('选择模板文件'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: isProcessing
                                      ? null
                                      : () => _downloadTemplate(
                                          TemplateFormat.xlsx),
                                  icon: const Icon(Icons.grid_on_outlined,
                                      size: 18),
                                  label: const Text('Excel'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: isProcessing
                                      ? null
                                      : () =>
                                          _downloadTemplate(TemplateFormat.csv),
                                  icon: const Icon(Icons.description_outlined,
                                      size: 18),
                                  label: const Text('CSV'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: isProcessing
                                      ? null
                                      : () => _downloadTemplate(
                                          TemplateFormat.docx),
                                  icon: const Icon(Icons.article_outlined,
                                      size: 18),
                                  label: const Text('Word'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: isProcessing
                                      ? null
                                      : _downloadJsonTemplate,
                                  icon: const Icon(Icons.data_object_outlined,
                                      size: 18),
                                  label: const Text('JSON'),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '模板保存到「猫卷导出」文件夹（Windows 在「文档」下）',
                            style: TextStyle(
                                fontSize: MaoType.micro,
                                color: ac.textTertiary),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 16),

                  // 已选文件（v1.27：随整页滚动，不再被压在 Expanded 小区域）
                  if (_selectedFiles.isNotEmpty) ...[
                    Text('已选文件',
                        style: TextStyle(
                            fontSize: MaoType.body,
                            fontWeight: FontWeight.w600,
                            color: ac.textPrimary)),
                    // 多选文档只解析第 1 个（应用层如此实现）——选了就得说，
                    // 否则用户以为剩下的也会被解析
                    if (_selectedFiles.where((f) => _isAiDoc(f)).length >
                        1) ...[
                      const SizedBox(height: 4),
                      Text('多选文档将只解析第 1 个，其余文件请分次导入',
                          style: TextStyle(
                              fontSize: MaoType.body, color: ac.warning)),
                    ],
                    const SizedBox(height: 8),
                    // 单个 PDF：页范围 + 预估（页数来自只读探测，探测失败则不显示）
                    if (_pdfPageCount != null && _pdfPageCount! > 0) ...[
                      Container(
                        padding: const EdgeInsets.all(MaoSpace.sm),
                        decoration: BoxDecoration(
                          color: ac.surfaceAlt,
                          borderRadius: BorderRadius.circular(MaoRadius.small),
                          border: Border.all(color: ac.border.withOpacity(0.6)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _pdfMode == PdfImportMode.onlineOcr
                                  ? '共 ${_pdfPageCount!} 页 · 在线 OCR 将上传整份文档'
                                  : (_pdfMode == PdfImportMode.pageVision
                                      ? '共 ${_pdfPageCount!} 页 · 逐页交视觉模型识公式/图'
                                      : (_pdfProbe?.likelyScanned == true
                                          ? '共 ${_pdfPageCount!} 页 · ${_estimateLine(_pdfPageCount!)}'
                                          : '共 ${_pdfPageCount!} 页 · 文字版 PDF（可本机直接提取）')),
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary),
                            ),
                            if (_pdfPageCount! > 100 &&
                                _pdfMode != PdfImportMode.onlineOcr)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  '页数较多：建议先用页范围分批导入，中途失败只需重来那一批',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.warning),
                                ),
                              ),
                            if (_pdfMode != PdfImportMode.onlineOcr) ...[
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text('只导这些页',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textSecondary)),
                                  SizedBox(
                                    width: 64,
                                    child: TextField(
                                      controller: _pageFromCtrl,
                                      keyboardType: TextInputType.number,
                                      enabled: !isProcessing,
                                      decoration: const InputDecoration(
                                          isDense: true,
                                          labelText: '从',
                                          border: OutlineInputBorder()),
                                      onChanged: (_) => _applyRange(),
                                    ),
                                  ),
                                  Text('–',
                                      style:
                                          TextStyle(color: ac.textSecondary)),
                                  SizedBox(
                                    width: 64,
                                    child: TextField(
                                      controller: _pageToCtrl,
                                      keyboardType: TextInputType.number,
                                      enabled: !isProcessing,
                                      decoration: const InputDecoration(
                                          isDense: true,
                                          labelText: '到',
                                          border: OutlineInputBorder()),
                                      onChanged: (_) => _applyRange(),
                                    ),
                                  ),
                                  Text('留空 = 全部',
                                      style: TextStyle(
                                          fontSize: MaoType.caption,
                                          color: ac.textSecondary)),
                                ],
                              ),
                            ],
                            const SizedBox(height: 10),
                            Text('解析模式',
                                style: TextStyle(
                                    fontSize: MaoType.caption,
                                    fontWeight: FontWeight.w600,
                                    color: ac.textPrimary)),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                for (final mode in PdfImportMode.values)
                                  MJChip(
                                    label: mode.label,
                                    selected: _pdfMode == mode,
                                    onTap: isProcessing
                                        ? null
                                        : () => setState(() => _pdfMode = mode),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _pdfMode.hint,
                              style: TextStyle(
                                  fontSize: MaoType.caption,
                                  color: ac.textSecondary),
                            ),
                            if (_pdfProbe?.hasFormulaWarning == true)
                              Container(
                                width: double.infinity,
                                margin: const EdgeInsets.only(top: 8),
                                padding: const EdgeInsets.all(MaoSpace.xs),
                                decoration: BoxDecoration(
                                  color: ac.warning.withOpacity(0.1),
                                  borderRadius:
                                      BorderRadius.circular(MaoRadius.small),
                                  border: Border.all(
                                      color: ac.warning.withOpacity(0.45)),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Icon(Icons.warning_amber_rounded,
                                        size: 16, color: ac.warning),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        _pdfProbe!.warningHint!,
                                        style: TextStyle(
                                            fontSize: MaoType.caption,
                                            color: ac.warning),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (_pdfMode == PdfImportMode.pageVision &&
                                !appState.settings.useIndependentVisionModel &&
                                (appState.settings.model
                                        .toLowerCase()
                                        .contains('deepseek-chat') ||
                                    appState.settings.model
                                        .toLowerCase()
                                        .contains('deepseek-reasoner')))
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Text(
                                  '提示：当前主模型（${appState.settings.model}）可能不支持看图，建议在「设置 → AI 接口」开启独立视觉模型（如 Qwen-VL / GLM-4V）',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.warning),
                                ),
                              ),
                            if (_pdfMode == PdfImportMode.onlineOcr &&
                                !appState.settings.isOnlineOcrReady)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '尚未配置「在线解析」通道或 API Key',
                                        style: TextStyle(
                                            fontSize: MaoType.caption,
                                            color: ac.danger),
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => const SettingsScreen(
                                              group: SettingsGroup.advanced),
                                        ),
                                      ),
                                      child: const Text('去配置'),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (_selectedFiles.where(_isAiDoc).isNotEmpty &&
                        _selectedFiles
                            .where(_isAiDoc)
                            .first
                            .toLowerCase()
                            .endsWith('.docx') &&
                        appState.settings.isOnlineOcrReady)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                MJChip(
                                  dense: true,
                                  label: '本地提取（保留 Word 图片）',
                                  selected: !_docxUseOnlineOcr,
                                  onTap: isProcessing
                                      ? null
                                      : () => setState(
                                          () => _docxUseOnlineOcr = false),
                                ),
                                MJChip(
                                  dense: true,
                                  label: '在线 OCR（纯文本）',
                                  selected: _docxUseOnlineOcr,
                                  onTap: isProcessing
                                      ? null
                                      : () => setState(
                                          () => _docxUseOnlineOcr = true),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _docxUseOnlineOcr
                                  ? '在线 OCR 可处理含旧式 WMF/EMF 公式的 Word，但不会保留原内嵌图片。'
                                  : '默认本地提取可完整保留 Word 内嵌图片与原生公式。',
                              style: TextStyle(
                                  fontSize: MaoType.caption,
                                  color: ac.textSecondary),
                            ),
                          ],
                        ),
                      ),
                    for (var index = 0; index < _selectedFiles.length; index++)
                      Card(
                        margin: const EdgeInsets.only(bottom: 6),
                        child: ListTile(
                          dense: true,
                          leading: Icon(Icons.description_outlined,
                              color: ac.accent),
                          // v1.0.2 设计审查修复：取文件名用 path 包 basename
                          title: Text(p.basename(_selectedFiles[index]),
                              style: const TextStyle(fontSize: MaoType.body)),
                          trailing: IconButton(
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: isProcessing
                                ? null
                                : () {
                                    setState(
                                        () => _selectedFiles.removeAt(index));
                                    _probePdf();
                                  },
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          );
        },
      ),

      // v1.27 修复：余额/开始导入/进度固定在页底——文件再多也能滚动查看，
      // 操作按钮始终可见（小窗口不再被挤出屏幕）。
      bottomNavigationBar: Consumer<AppState>(
        builder: (context, appState, _) {
          final isProcessing = appState.importTaskActive;
          if (_selectedFiles.isEmpty && !isProcessing) {
            return const SizedBox.shrink();
          }
          return SafeArea(
            child: Container(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.md),
              decoration: BoxDecoration(
                color: ac.background,
                border:
                    Border(top: BorderSide(color: ac.border.withOpacity(0.6))),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 余额提示（选了文件且余额已加载时显示）
                  if (_selectedFiles.isNotEmpty &&
                      appState.aiService?.cachedBalance != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Builder(
                        // v1.0.2 设计审查修复：getEstimatedRemainingQuestions
                        // 只调用一次（此前同一 build 调用两次）
                        builder: (ctx) {
                          final remaining =
                              appState.getEstimatedRemainingQuestions();
                          return Text(
                            '💰 余额 ¥${appState.aiService!.cachedBalance!.toStringAsFixed(2)}，预估可再导入 ${remaining > 0 ? "~$remaining 题" : "..."}',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                color: ac.textSecondary),
                          );
                        },
                      ),
                    ),

                  // 开始导入（仅选了文件时显示；导入中展示进度）
                  if (_selectedFiles.isNotEmpty)
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        icon: isProcessing
                            ? SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: ac.onAccent),
                              )
                            : const Icon(Icons.auto_awesome, size: 20),
                        label: Text(
                          isProcessing ? 'AI 解析中...' : '开始 AI 导入',
                          style: const TextStyle(fontSize: MaoType.h3),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: ac.accent,
                          foregroundColor: ac.onAccent,
                          padding:
                              const EdgeInsets.symmetric(vertical: MaoSpace.sm),
                          shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small)),
                        ),
                        onPressed: isProcessing
                            ? null
                            : () {
                                if (_selectedFiles.isEmpty) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('请先选择文件')),
                                  );
                                  return;
                                }
                                // 后台导入互斥在应用层是静默 return——UI 层提前明示
                                if (appState.importTaskActive) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('已有导入任务进行中')),
                                  );
                                  return;
                                }
                                // v1.28.1 新生引导：DOCX/PDF 依赖 AI 解析，无 Key 时
                                // 前置拦截并直达设置页，不再让后台任务失败后
                                // 只弹一个"知道了"
                                final aiFiles =
                                    _selectedFiles.where(_isAiDoc).toList();
                                final hasAi = aiFiles.isNotEmpty;
                                if (hasAi && !appState.settings.isConfigured) {
                                  showMaoDialog<void>(
                                    context: context,
                                    builder: (dlgCtx) => AlertDialog(
                                      title: const Text('需要 API Key'),
                                      content: const Text(
                                          'DOCX/PDF 导入使用 AI 解析题目，需要先配置 API Key。\n\n'
                                          '没有 Key？可以先点「一键导入示例题库」离线体验；'
                                          'JSON 题库文件也无需 Key。'),
                                      actions: [
                                        TextButton(
                                          onPressed: () =>
                                              Navigator.pop(dlgCtx),
                                          child: const Text('知道了'),
                                        ),
                                        FilledButton.icon(
                                          icon: const Icon(Icons.settings,
                                              size: 16),
                                          label: const Text('去设置'),
                                          onPressed: () {
                                            Navigator.pop(dlgCtx);
                                            Navigator.push(
                                              context,
                                              MaterialPageRoute(
                                                  builder: (_) =>
                                                      const SettingsScreen(
                                                          group: SettingsGroup
                                                              .ai)),
                                            );
                                          },
                                        ),
                                      ],
                                    ),
                                  );
                                  return;
                                }
                                // v1.27 后台导入：JSON 直接入库 + DOCX 走 AI 解析，
                                // 全部在应用层执行；立即回首页（进度在首页展示、
                                // 完成弹提示），导入期间可随时离开本页。
                                final jsonFiles = _selectedFiles
                                    .where((f) =>
                                        f.toLowerCase().endsWith('.json'))
                                    .toList();
                                final firstAiIsPdf = aiFiles.isNotEmpty &&
                                    aiFiles.first
                                        .toLowerCase()
                                        .endsWith('.pdf');
                                final selectedMode = firstAiIsPdf
                                    ? _pdfMode
                                    : (_docxUseOnlineOcr &&
                                            appState.settings.isOnlineOcrReady
                                        ? PdfImportMode.onlineOcr
                                        : PdfImportMode.standard);
                                if (firstAiIsPdf &&
                                    selectedMode == PdfImportMode.onlineOcr &&
                                    !appState.settings.isOnlineOcrReady) {
                                  showMaoDialog<void>(
                                    context: context,
                                    builder: (dlgCtx) => AlertDialog(
                                      title: const Text('尚未配置在线解析'),
                                      content: const Text(
                                          '当前选择了「在线 OCR」模式，但尚未启用通道或填写 API Key。请前往「设置 → 高级 → 在线解析」完成配置，或切回「标准提取 / 整页视觉」。'),
                                      actions: [
                                        TextButton(
                                          onPressed: () =>
                                              Navigator.pop(dlgCtx),
                                          child: const Text('知道了'),
                                        ),
                                        FilledButton.icon(
                                          icon: const Icon(Icons.settings,
                                              size: 16),
                                          label: const Text('去配置'),
                                          onPressed: () {
                                            Navigator.pop(dlgCtx);
                                            Navigator.push(
                                              context,
                                              MaterialPageRoute(
                                                builder: (_) =>
                                                    const SettingsScreen(
                                                        group: SettingsGroup
                                                            .advanced),
                                              ),
                                            );
                                          },
                                        ),
                                      ],
                                    ),
                                  );
                                  return;
                                }
                                // 在线 OCR 上传整份文档，显式清掉旧页范围以免影响后续导入
                                if (selectedMode == PdfImportMode.onlineOcr) {
                                  appState.setImportPageRange(null, null);
                                }
                                MJImportTask.discarded = false;
                                unawaited(appState.startBackgroundImport(
                                  jsonFiles: jsonFiles,
                                  aiFiles: aiFiles,
                                  pdfMode: selectedMode,
                                ));
                                _pageFromCtrl.clear();
                                _pageToCtrl.clear();
                                setState(() {
                                  _selectedFiles.clear();
                                  _pdfPageCount = null;
                                  _pdfProbe = null;
                                  _pdfMode = PdfImportMode.standard;
                                  _docxUseOnlineOcr = false;
                                });
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                      content:
                                          Text('导入任务已开始，进度见开始页顶部卡片，可先浏览其他页面')),
                                );
                                Navigator.pop(context);
                              },
                      ),
                    ),

                  // v1.27 进度展示：与首页/开始页同一张任务卡（任务在应用层继续，
                  // 离开本页后开始页顶部卡片同步展示）
                  if (isProcessing && !MJImportTask.discarded)
                    Padding(
                      padding: const EdgeInsets.only(top: MaoSpace.sm),
                      child: MJTaskCard(
                        progress: appState.importProgress,
                        status: appState.importStatus,
                        onCancel: () => _cancelImport(appState),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
