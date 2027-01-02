import 'package:flutter/material.dart';

import '../../models/question_image.dart';
import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';
import '../../utils/math_text_renderer.dart';
import '../../utils/question_image_tokens.dart';
import '../kit/mj_kit.dart';
import '../kit/mj_rich_question_text.dart';

/// P2 · 复合材料题 / A3-A4 病例 / 阅读理解共用材料面板：
/// - 桌面宽屏（[sideBySide] = true）：左侧独立可滚动固定栏，切同组小题时材料稳停不动；
/// - 手机窄屏（[sideBySide] = false）：顶部可折叠材料卡，一键收起/展开并显示「同组第 m/n 题」进度。
class CompoundMaterialPanel extends StatelessWidget {
  const CompoundMaterialPanel({
    super.key,
    required this.material,
    required this.images,
    required this.sideBySide,
    this.collapsed = false,
    this.onToggleCollapse,
    this.groupOrder,
    this.groupTotal,
  });

  final String material;
  final List<QuestionImage> images;
  final bool sideBySide;
  final bool collapsed;
  final VoidCallback? onToggleCollapse;
  final int? groupOrder;
  final int? groupTotal;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final badgeText = (groupOrder != null && groupTotal != null && groupTotal! > 1)
        ? '共用材料 · 第 $groupOrder/$groupTotal 小题'
        : '题干材料';

    final header = Row(
      children: [
        Container(
          width: 3,
          height: 14,
          color: ac.info,
          margin: const EdgeInsets.only(right: MaoSpace.xs),
        ),
        Expanded(
          child: Text(
            badgeText,
            style: MaoType.microStyle.copyWith(
              color: ac.info,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
            ),
          ),
        ),
        if (!sideBySide && onToggleCollapse != null)
          InkWell(
            onTap: onToggleCollapse,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    collapsed ? '展开材料' : '收起',
                    style: MaoType.microStyle.copyWith(color: ac.textSecondary),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    collapsed
                        ? Icons.keyboard_arrow_down_sharp
                        : Icons.keyboard_arrow_up_sharp,
                    size: 16,
                    color: ac.textSecondary,
                  ),
                ],
              ),
            ),
          ),
      ],
    );

    final body = MjRichQuestionText(
      text: material,
      images: images,
      style: MaoType.bodyStyle.copyWith(
        color: ac.textPrimary,
        height: 1.72,
      ),
    );

    if (sideBySide) {
      return MJSurface(
        tone: MJTone.alt,
        padding: const EdgeInsets.all(MaoSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header,
            const SizedBox(height: MaoSpace.sm),
            Container(height: MaoLine.width, color: ac.border),
            const SizedBox(height: MaoSpace.sm),
            Expanded(
              child: SingleChildScrollView(child: body),
            ),
          ],
        ),
      );
    }

    return MJSurface(
      tone: MJTone.alt,
      padding: const EdgeInsets.all(MaoSpace.sm + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          ClipRect(
            child: AnimatedSize(
              duration: MaoMotion.effective(context, MaoMotion.inkWipe),
              curve: MaoMotion.inkCurve,
              alignment: Alignment.topCenter,
              child: collapsed
                  ? Padding(
                      padding: const EdgeInsets.only(top: MaoSpace.xs),
                      child: MathTextRenderer.buildText(
                        stripImageTokens(material).replaceAll('\n', ' '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary),
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SizedBox(height: MaoSpace.xs + 2),
                        Container(height: MaoLine.width, color: ac.border),
                        const SizedBox(height: MaoSpace.xs + 2),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 220),
                          child: SingleChildScrollView(child: body),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}