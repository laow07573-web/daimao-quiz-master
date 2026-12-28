import 'package:flutter/material.dart';

import '../../models/question_image.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../../utils/question_image_tokens.dart';
import '../../utils/text_direction_helper.dart';

/// 题目图文混排文本：把含 `{{img:N}}` 占位符的题目文本渲染为
/// 「文字段 ↔ 图片」交替的内容流。
///
/// 图片是题目内容的一部分——出现在占位符所在的阅读位置，随题显示；
/// 槽位缺图时显示「图片缺失」占位块（显式可见，绝不静默丢图）。
class MjRichQuestionText extends StatelessWidget {
  const MjRichQuestionText({
    super.key,
    required this.text,
    this.images = const [],
    this.style,
    this.textBuilder,
    this.heroGroup,
  });

  /// 题目文本（可含 `{{img:N}}` 占位符）
  final String text;

  /// 该题配图（按 position 对应占位符）
  final List<QuestionImage> images;

  /// 文字段样式（缺省用主题正文）
  final TextStyle? style;

  /// 文字段渲染器（缺省 [Text]）；解析区可换成 markdown 渲染器，
  /// 图片段照样插在文本段之间
  final Widget Function(BuildContext context, String text)? textBuilder;

  /// Hero 分组（同题内稳定的标识，如题号）：图片查看的 Hero tag 默认
  /// `qimg-$slot`（同题内稳定）；一屏渲染多道题时（如导入预览列表）必须
  /// 传入各题唯一的 [heroGroup]，否则同槽位 tag 相同会触发 Flutter 的
  /// 「multiple heroes that share the same tag」断言。
  final String? heroGroup;

  @override
  Widget build(BuildContext context) {
    final segments = splitByImageTokens(text);
    final hasImage = segments.any((s) => s is QuestionImageSlot);
    final dir = detectTextDirection(text);
    if (!hasImage) {
      return Directionality(
        textDirection: dir,
        child: _buildText(context, text, dir),
      );
    }

    // 单行段落中所有图片都是超紧凑行内公式图且未自定义 textBuilder 时，采用同行 Wrap 排布，
    // 避免 23×25 或 150×25 的公式碎片强占一整行甚至被拉满屏幕。
    final imageSlots = segments.whereType<QuestionImageSlot>().toList();
    final hasNewline = text.contains('\n');
    final allInlineCompact = !hasNewline &&
        textBuilder == null &&
        imageSlots.isNotEmpty &&
        imageSlots.every((s) {
          final img = _findImage(s.slot, images);
          return img != null && _isInlineCompactFormula(img);
        });

    var occ = 0;
    if (allInlineCompact) {
      final inlineChildren = <Widget>[];
      for (final seg in segments) {
        if (seg is QuestionTextRun) {
          final t = seg.text.trim();
          if (t.isNotEmpty) {
            inlineChildren.add(_buildText(context, seg.text, dir));
          }
        } else if (seg is QuestionImageSlot) {
          inlineChildren.add(_QuestionImageBlock(
            slot: seg.slot,
            images: images,
            heroGroup: heroGroup,
            occurrence: occ++,
            inline: true,
          ));
        }
      }
      return Directionality(
        textDirection: dir,
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 4,
          runSpacing: 4,
          children: inlineChildren,
        ),
      );
    }

    final children = <Widget>[];
    for (final seg in segments) {
      if (seg is QuestionTextRun) {
        if (seg.text.trim().isNotEmpty) {
          children.add(_buildText(context, seg.text, dir));
          children.add(const SizedBox(height: MaoSpace.xs));
        }
      } else if (seg is QuestionImageSlot) {
        children.add(_QuestionImageBlock(
          slot: seg.slot,
          images: images,
          heroGroup: heroGroup,
          occurrence: occ++,
        ));
        children.add(const SizedBox(height: MaoSpace.xs));
      }
    }
    return Directionality(
      textDirection: dir,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }

  Widget _buildText(BuildContext context, String value, TextDirection dir) =>
      textBuilder?.call(context, value) ??
      MathTextRenderer.buildText(value, style: style, textDirection: dir);
}

QuestionImage? _findImage(int slot, List<QuestionImage> images) {
  for (final i in images) {
    if (i.position == slot) return i;
  }
  return null;
}

bool _isCompactFormula(QuestionImage img) =>
    img.width > 0 && img.height > 0 && img.width <= 360 && img.height <= 96;

bool _isInlineCompactFormula(QuestionImage img) =>
    img.width > 0 && img.height > 0 && img.width <= 320 && img.height <= 56;

class _QuestionImageBlock extends StatelessWidget {
  const _QuestionImageBlock({
    required this.slot,
    required this.images,
    this.heroGroup,
    this.occurrence = 0,
    this.inline = false,
  });

  final int slot;
  final List<QuestionImage> images;
  final String? heroGroup;
  final int occurrence;
  final bool inline;

  /// 同题内稳定、可跨题与同题重复占位符区分的 Hero tag
  String get _tag => heroGroup == null
      ? 'qimg-$slot-$occurrence'
      : 'qimg-$heroGroup-$slot-$occurrence';

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final img = _findImage(slot, images);
    if (img == null || img.content.isEmpty) return _missing(ac);

    final compact = _isCompactFormula(img);
    final content = GestureDetector(
      onTap: () => Navigator.of(context).push(PageRouteBuilder<void>(
        // 查看页：fade 先落位压住旧内容，Hero 图同步从缩略位飞入全屏；
        // 进 MaoMotion.slow / 出 MaoMotion.exit，曲线统一 standard
        transitionDuration: MaoMotion.effective(context, MaoMotion.slow),
        reverseTransitionDuration: MaoMotion.effective(context, MaoMotion.exit),
        transitionsBuilder: (context, animation, secondary, child) {
          final isReverse = animation.status == AnimationStatus.reverse;
          final curve = isReverse
              ? MaoMotion.standard.flipped
              : const Interval(0, 0.6, curve: MaoMotion.standard);
          return FadeTransition(
            opacity: animation.drive(CurveTween(curve: curve)),
            child: child,
          );
        },
        pageBuilder: (_, __, ___) =>
            _ImageViewerPage(image: img, heroTag: _tag),
      )),
      child: Hero(
        tag: _tag,
        child: compact
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  // 透明底黑字公式图统一垫白底，防止深色主题隐身
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (img.width * 1.15).clamp(28.0, 360.0),
                    maxHeight: (img.height * 1.35).clamp(24.0, 120.0),
                  ),
                  child: Image.memory(
                    img.content,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (_, __, ___) => _missingCompact(),
                  ),
                ),
              )
            : ClipRRect(
                borderRadius: MaoRadius.cardBorder,
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(4),
                  child: Builder(
                    builder: (ctx) {
                      final targetCacheW = (MediaQuery.sizeOf(ctx).width *
                              MediaQuery.devicePixelRatioOf(ctx))
                          .round()
                          .clamp(480, 1440);
                      final needsResize =
                          img.width <= 0 || img.width > targetCacheW;
                      return Image.memory(
                        img.content,
                        fit: BoxFit.contain,
                        width: double.infinity,
                        cacheWidth: needsResize ? targetCacheW : null,
                        gaplessPlayback: true,
                        errorBuilder: (_, __, ___) => _missing(ac),
                      );
                    },
                  ),
                ),
              ),
      ),
    );

    if (compact && !inline) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: content,
      );
    }
    return content;
  }

  /// 紧凑槽位缺图提示（避免在小尺寸公式框内触发 RenderFlex overflow 或深色白底字盲区）
  Widget _missingCompact() {
    return const Icon(
      Icons.image_not_supported_outlined,
      size: 16,
      color: Colors.black54,
    );
  }

  /// 槽位缺图：显式占位块（图片本应是题目的一部分，缺了必须看得见）
  Widget _missing(AppThemeColors ac) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(MaoSpace.sm),
      decoration: BoxDecoration(
        border: Border.all(color: ac.border),
        borderRadius: MaoRadius.cardBorder,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.image_not_supported_outlined, size: 16, color: ac.textTertiary),
          const SizedBox(width: 6),
          Text('图片缺失',
              style: MaoType.captionStyle.copyWith(color: ac.textTertiary)),
        ],
      ),
    );
  }
}

/// 配图全屏查看（双指缩放，点击任意处退出）
class _ImageViewerPage extends StatelessWidget {
  const _ImageViewerPage({required this.image, required this.heroTag});

  final QuestionImage image;

  /// 与缩略块配对的 Hero tag（同题内稳定）
  final String heroTag;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 全屏看图需要中性纯黑压场，让图不受任何主题底色干扰——
      // 图片本身垫纯白底，确保透明黑字公式图在全屏查看时清晰可见
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: () => Navigator.of(context).pop(),
        child: Center(
          child: InteractiveViewer(
            maxScale: 6,
            child: Hero(
              tag: heroTag,
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(6),
                child: Image.memory(image.content, fit: BoxFit.contain),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
