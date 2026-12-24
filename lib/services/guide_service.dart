import 'package:shared_preferences/shared_preferences.dart';

/// 新手引导的展示状态（v3：章节式）
///
/// 两件事：
/// 1. 「首启引导是否已经播过」——决定启动时要不要自动播「认识界面」那一章；
/// 2. 「哪些章已经看过」——目录页上标出进度。
///
/// 键名带版本后缀：引导内容大改时递增后缀，老用户就能看到新的一版。
/// v1 是静态三页版，v2 是 13 步单线版，v3 起是章节式（键名同步升 V3，
/// 旧键不再读取但留在存储里无害）。
class GuideService {
  GuideService._();
  static final GuideService instance = GuideService._();

  /// 首启引导已播过（章节式 · v3）
  static const String keyGuideSeenV3 = 'first_run_guide_seen_v3';

  /// 已完成过的章节 id 列表（v3）
  static const String keyChapterSeenV3 = 'guide_chapter_seen_v3';

  bool? _seen;
  Set<String>? _seenChapters;

  /// 是否已经播过首启引导。
  ///
  /// 存储异常时按「已播过」处理：宁可少播一次引导，也不要在插件/存储异常时
  /// 每次启动都拦一道（同一取向下 [DeviceService] 也是给缺省值、不抛）。
  Future<bool> hasSeen() async {
    if (_seen != null) return _seen!;
    try {
      final prefs = await SharedPreferences.getInstance();
      _seen = prefs.getBool(keyGuideSeenV3) ?? false;
    } catch (_) {
      _seen = true;
    }
    return _seen!;
  }

  /// 标记首启引导已播过（幂等）。
  Future<void> markSeen() async {
    _seen = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(keyGuideSeenV3, true);
    } catch (_) {}
  }

  /// 已经看完的章节 id 集合（读不出就给空集）
  Future<Set<String>> seenChapters() async {
    if (_seenChapters != null) return _seenChapters!;
    try {
      final prefs = await SharedPreferences.getInstance();
      _seenChapters = (prefs.getStringList(keyChapterSeenV3) ?? const [])
          .toSet();
    } catch (_) {
      _seenChapters = <String>{};
    }
    return _seenChapters!;
  }

  /// 是否看过某一章。
  Future<bool> hasSeenChapter(String id) async =>
      (await seenChapters()).contains(id);

  /// 记下某一章已看完（幂等，也会顺手把「首启已播」置真）。
  Future<void> markChapterSeen(String id) async {
    final set = await seenChapters();
    set.add(id);
    await markSeen();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(keyChapterSeenV3, set.toList()..sort());
    } catch (_) {}
  }

  /// 清掉所有章节进度（目录页「全部重播」用不到，但测试要能清状态）。
  Future<void> clearForTest() async {
    _seen = null;
    _seenChapters = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(keyGuideSeenV3);
      await prefs.remove(keyChapterSeenV3);
    } catch (_) {}
  }

  /// 仅测试用：清掉进程内缓存，让下一次 [hasSeen] 重新读存储。
  void resetCacheForTest() {
    _seen = null;
    _seenChapters = null;
  }
}
