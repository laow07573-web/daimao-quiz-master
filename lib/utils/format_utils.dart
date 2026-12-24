/// v1.0.2 设计审查修复：散落各处的日期键/问候语/时间格式化收敛于此。
/// 任何一处格式漂移都会造成连击/热力图键匹配失效，必须单一来源。
library;

/// 'YYYY-MM-DD' 日期键（连击统计 / 热力图 / 每日明细共用）
String dateKeyOf(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 按时段问候语（首页 hero / 我的页头部共用）
String greetingNow({DateTime? now}) {
  final h = (now ?? DateTime.now()).hour;
  if (h < 5) return '夜深了，注意休息…';
  if (h < 9) return '早上好！';
  if (h < 12) return '上午好！';
  if (h < 14) return '中午好！';
  if (h < 18) return '下午好！';
  if (h < 23) return '晚上好！';
  return '夜深了，注意休息…';
}

/// 秒 → 'MM:SS'（刷题页计时徽标 / 小结页用时）
String fmtClock(int s) =>
    '${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';

/// 秒 → 'X分Y秒'（练习结果页）
String fmtDurationCn(int s) => '${s ~/ 60}分${s % 60}秒';

/// 秒 → 紧凑时长（窄容器专用，如首页三格指标）。
///
/// 相比 HomeStats.formattedDuration（'4 天 23 小时'，10 字符），
/// 这里压到 '4天23时'（5 字符）—— 三格并排时才不会截断。
/// 规则：省略为零的单位；不足 1 分钟显示秒。
String fmtDurationCompact(int seconds) {
  if (seconds <= 0) return '0';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  // 有界：超过 999 天就不再显示天数（否则 '1000天23时' 会撑破窄格）。
  // 999 天 ≈ 2.7 年专注刷题，实际不可能达到，纯防御。
  if (days >= 1000) return '999天+';
  if (days > 0) return hours > 0 ? '$days天$hours时' : '$days天';
  if (hours > 0) return minutes > 0 ? '$hours时$minutes分' : '$hours时';
  if (minutes > 0) return '$minutes分';
  return '$seconds秒';
}

/// FSRS 可见化：相对天数标签（按自然日粒度）。
/// 用 UTC 零点计算日历日差，避免夏令时切换日（23/25 小时）导致 inDays 偏差 1 天。
/// 返回 '已到期N天' / '今天' / '明天' / 'N天后'
String relativeDayLabel(DateTime due, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final today = DateTime.utc(n.year, n.month, n.day);
  final d = DateTime.utc(due.year, due.month, due.day);
  final diff = d.difference(today).inDays;
  if (diff < 0) return '已到期${-diff}天';
  if (diff == 0) return '今天';
  if (diff == 1) return '明天';
  return '$diff天后';
}

/// 刷题页未作答时的引导文案：必须与真实交互一致——
/// 单选/判断点选项即提交；多选要选完点「确认提交」；填空/简答要点「提交答案」。
/// 此前所有题型共用同一句「点击选项提交答案，答对自动进入下一题」，
/// 而多选/填空/简答都不会自动跳题，会误导用户（回归：answer_hint_test.dart）。
String answerHintText(String questionType) {
  switch (questionType) {
    case 'multi_choice':
      return '可多选，选好后点「确认提交」';
    case 'cloze':
      return '点击墨色遮罩块揭露答案，再按记忆掌握度自评';
    case 'image_occlusion':
      return '点击红色/墨色遮挡框揭开原图标注，再按记忆掌握度自评';
    case 'calc':
      return '可先开草稿纸演算，输入等价数值/分数/单位后提交';
    case 'fill_blank':
    case 'ming_jie':
    case 'jian_da':
    case 'jie_da':
      return '填写答案后点「提交答案」';
    default:
      return '点击选项提交答案，答对自动进入下一题';
  }
}
