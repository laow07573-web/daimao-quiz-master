import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import '../utils/design_tokens.dart';

/// 块级公式水平滚动容器（AI 解析与本地 Markdown 笔记共用）。
///
/// 使用独立 `ScrollController` 搭配可见 `Scrollbar`，避免长公式无横向滚动提示。
class MathDisplayBox extends StatefulWidget {
  const MathDisplayBox({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  State<MathDisplayBox> createState() => _MathDisplayBoxState();
}

class _MathDisplayBoxState extends State<MathDisplayBox> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final radius = BorderRadius.circular(ac.isTelemetry ? 12 : MaoRadius.small);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: ac.surfaceAlt,
          borderRadius: radius,
          border: Border.all(color: ac.border, width: MaoLine.width),
        ),
        child: Scrollbar(
          controller: _controller,
          child: SingleChildScrollView(
            controller: _controller,
            scrollDirection: Axis.horizontal,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}
