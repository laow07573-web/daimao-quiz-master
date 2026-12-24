import 'package:flutter/widgets.dart';

import 'guide_step.dart';

/// 引导的一章：一组围绕同一流程的步骤
///
/// 为什么分章：一条线走完所有流程要三十多步，新用户在中途就疲劳了，
/// 而且「我想再看一遍怎么分组」不该被逼着重看刷题。分章之后：
/// - 首启只播 [autoPlay] 的那一章（认识界面），播完提示目录在哪；
/// - 「我的 → 新手引导」是目录页，任选一章重看；
/// - 每章的完成状态单独记，目录上能看出哪些还没看过。
class GuideChapter {
  const GuideChapter({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.steps,
    this.autoPlay = false,
  });

  /// 稳定 id（存储已完成章节用，不要随文案改）
  final String id;

  /// 目录里的章节名
  final String title;

  /// 目录里的一行说明（讲这一章能学会什么）
  final String subtitle;

  /// 目录图标
  final IconData icon;

  final List<GuideStep> steps;

  /// 首启自动播放这一章（只应有一章为 true）
  final bool autoPlay;

  int get stepCount => steps.length;
}
