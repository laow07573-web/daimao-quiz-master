/// 兼容壳：锚点 id 与步骤表已迁到 [guide_chapters.dart]（章节式引导）
///
/// 各页面原本 `import 'widgets/guide/guide_steps.dart'` 只为拿 [GuideAnchorIds]，
/// 保留这个文件后那 8 个 import 一行都不用改。真正的内容在：
/// - `guide_chapter.dart`：一章的数据结构
/// - `guide_chapters.dart`：锚点 id 常量 + 七章步骤表
export 'guide_chapters.dart';
