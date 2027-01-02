import 'package:flutter/material.dart';
import '../models/question.dart';
import '../models/question_image.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/math_text_renderer.dart';
import '../utils/question_image_tokens.dart';

/// 编辑对话框的保存结果（v1.30：补上解析、题型与「重置记录」）。
class QuestionEditResult {
  final String title;
  final String answer;
  final String? analysis;
  final String? type;
  final List<QuestionImage> images;

  /// 勾选后连同该题的作答记录与复习卡一起清空（改答案/改题型后重刷用）
  final bool resetRecords;

  const QuestionEditResult({
    required this.title,
    required this.answer,
    required this.analysis,
    required this.type,
    required this.images,
    required this.resetRecords,
  });
}

class QuestionEditDialog extends StatefulWidget {
  final Question question;

  /// [images] 为编辑后保留的配图：删图即连同题内 `{{img:N}}` 占位符一起移除
  final void Function(QuestionEditResult result) onSave;

  /// 传入则在对话框里显示「删除此题」（题库页预览/编辑用）
  final VoidCallback? onDelete;

  const QuestionEditDialog({
    super.key,
    required this.question,
    required this.onSave,
    this.onDelete,
  });

  @override
  State<QuestionEditDialog> createState() => _QuestionEditDialogState();
}

class _QuestionEditDialogState extends State<QuestionEditDialog> {
  late TextEditingController _titleCtrl;
  late TextEditingController _answerCtrl;
  late TextEditingController _analysisCtrl;
  late String? _type;
  late List<QuestionImage> _images;
  bool _resetRecords = false;

  static const _types = {
    'single_choice': '单选',
    'multi_choice': '多选',
    'true_false': '判断',
    'fill_blank': '填空',
    'cloze': '挖空',
    'image_occlusion': '图遮',
    'calc': '计算',
    'jian_da': '简答',
    'ming_jie': '名解',
    // v1.0.2 修复：问答型题目编辑不再触发 DropdownButton 断言崩溃
    'jie_da': '问答',
  };

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.question.title);
    _answerCtrl = TextEditingController(text: widget.question.correctAnswer);
    _analysisCtrl = TextEditingController(text: widget.question.analysis ?? '');
    // v1.0.2 修复：未知题型兜底为单选，避免 value 不在 items 中触发断言
    _type = _types.containsKey(widget.question.questionType)
        ? widget.question.questionType
        : 'single_choice';
    _images = List.of(widget.question.images);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _answerCtrl.dispose();
    _analysisCtrl.dispose();
    super.dispose();
  }

  /// 删图：图片是题目的一部分，占位符随之从题干移除（挪图则直接改题干文本）
  void _removeImage(QuestionImage img) {
    setState(() {
      _images = _images.where((i) => i.position != img.position).toList();
      _titleCtrl.text =
          _titleCtrl.text.replaceAll('{{img:${img.position}}}', '');
    });
  }

  @override
  Widget build(BuildContext context) {
    // 主题令牌：此前这里用 Colors.grey / Colors.black54 绕过主题，浅色与墨黑
    // 主题只能共用同一个灰度——现在配色一律走 AppThemeColors / design_tokens。
    final ac = AppThemeColors.of(context);
    final hasOptions = widget.question.options.isNotEmpty;
    return AlertDialog(
      title: const Text('编辑题目'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 280, maxWidth: 480),
        child: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<String?>(
              value: _type,
              decoration: const InputDecoration(
                  labelText: '题型', border: OutlineInputBorder()),
              items: _types.entries
                  .map((e) => DropdownMenuItem(value: e.key, child: Text(e.value)))
                  .toList(),
              onChanged: (v) => setState(() => _type = v),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _titleCtrl,
              maxLines: 4,
              minLines: 2,
              decoration: const InputDecoration(
                  labelText: '题干', border: OutlineInputBorder()),
            ),
            if (hasOptions) ...[
              const SizedBox(height: 6),
              MathTextRenderer.buildText(
                '选项（此项不可在此编辑）：${widget.question.options.map(stripImageTokens).join(' / ')}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _answerCtrl,
              maxLines: 2,
              minLines: 1,
              decoration: const InputDecoration(
                  labelText: '答案', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _analysisCtrl,
              maxLines: 5,
              minLines: 2,
              decoration: const InputDecoration(
                  labelText: '解析（可留空）', border: OutlineInputBorder()),
            ),
            if (_images.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('题目配图 · 题干里 {{img:N}} 标位置，可改文本挪图',
                  // 说明性文字用字阶 + 文本档位，不再写死 Colors.grey
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final img in _images)
                    SizedBox(
                      width: 64,
                      height: 64,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: MaoRadius.smallBorder,
                              child:
                                  Image.memory(img.content, fit: BoxFit.cover),
                            ),
                          ),
                          Positioned(
                            top: 0,
                            right: 0,
                            // 删图角标：视觉维持原小角标不动，热区扩到 40×40
                            //（触达目标下限）——原来可点区域只有十几像素，很难点中
                            child: SizedBox(
                              width: 40,
                              height: 40,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () => _removeImage(img),
                                child: Align(
                                  alignment: Alignment.topRight,
                                  child: Container(
                                    padding: const EdgeInsets.all(2),
                                    decoration: BoxDecoration(
                                        // 角标叠在任意配图上，配色必须与主题
                                        // 无关：取设计令牌里唯一的中性黑遮罩色
                                        //（MaoScrim.guide 0xB3000000 × 0.54
                                        // = Colors.black54，像素完全一致），
                                        // 不再写死 Colors.black54
                                        color: MaoScrim.guide.withOpacity(0.54),
                                        shape: BoxShape.circle),
                                    child: const Icon(Icons.close,
                                        size: 12, color: Colors.white),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 4),
            // v1.30 决策：改答案/题型后是否重置该题记录由用户勾选，
            // 默认不勾——只改错别字不该把历史成绩一起抹掉。
            CheckboxListTile(
              value: _resetRecords,
              onChanged: (v) => setState(() => _resetRecords = v ?? false),
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text('同时重置该题记录',
                  style: MaoType.captionStyle.copyWith(color: ac.textPrimary)),
              subtitle: Text('清空这道题的作答历史与复习计划',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary)),
            ),
          ],
        ),
      ),
      ),
      actionsAlignment: MainAxisAlignment.spaceBetween,
      actions: [
        if (widget.onDelete != null)
          TextButton(
            onPressed: () {
              final cb = widget.onDelete!;
              Navigator.pop(context);
              cb();
            },
            style: TextButton.styleFrom(foregroundColor: ac.danger),
            child: const Text('删除此题'),
          )
        else
          const SizedBox.shrink(),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
                onPressed: () => Navigator.pop(context), child: const Text('取消')),
            const SizedBox(width: 4),
            FilledButton(
              onPressed: () {
                final result = QuestionEditResult(
                  title: _titleCtrl.text.trim(),
                  answer: _answerCtrl.text.trim(),
                  analysis: _analysisCtrl.text.trim().isEmpty
                      ? null
                      : _analysisCtrl.text.trim(),
                  type: _type,
                  images: _images,
                  resetRecords: _resetRecords,
                );
                Navigator.pop(context);
                widget.onSave(result);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ],
    );
  }
}
