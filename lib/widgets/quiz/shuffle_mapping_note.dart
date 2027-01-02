import 'package:flutter/material.dart';

import '../../services/theme_service.dart';
import '../../utils/design_tokens.dart';

/// 选项乱序映射提示条（答题页解析区与练习结果页共用）。
class ShuffleMappingNote extends StatelessWidget {
  const ShuffleMappingNote({
    super.key,
    required this.hint,
    this.showAnalysisSuffix = true,
  });

  final String hint;
  final bool showAnalysisSuffix;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: MaoSpace.sm,
        vertical: MaoSpace.xs + 1,
      ),
      decoration: BoxDecoration(
        color: ac.surfaceAlt,
        borderRadius: BorderRadius.circular(ac.isTelemetry ? 10 : MaoRadius.small),
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.shuffle_rounded,
              size: 13,
              color: ac.textSecondary,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              showAnalysisSuffix
                  ? '已打乱选项 · $hint（以下解析按原题库字母说明）'
                  : '已打乱选项 · $hint',
              style: MaoType.microStyle.copyWith(
                color: ac.textSecondary,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
