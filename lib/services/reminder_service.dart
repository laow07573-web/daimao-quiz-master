import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'database_service.dart';
import 'debug_log_service.dart';
import 'hitokoto_service.dart';
import '../utils/format_utils.dart';

/// 每日提醒（v1.0.2）双保险：
/// - 前台服务（主力）：flutter_foreground_task 每 30 秒轮询，
///   到点窗口 10 分钟内 + 今日未刷 + 未弹过 → 弹通知(id 1002) + 取消当天 alarm(id 1001) 防双弹
/// - AlarmManager（兜底）：zonedSchedule 单次排程，每次启动/答题后续排明天，
///   inexactAllowWhileIdle 免精确闹钟权限
/// - 补弹：App 打开时 catchUpReminderIfMissed：已过时间 + 未刷 + 未弹过 → 补弹；
///   先查通知栏活跃通知（1001/1002）防双弹，先弹后记录
/// - 启动条件：reminderEnabled && !vacationModeEnabled
class ReminderService {
  ReminderService._();
  static final ReminderService instance = ReminderService._();

  static const int alarmId = 1001;
  static const int notifyId = 1002;

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  final DatabaseService _db = DatabaseService.instance;

  static const _permissionChannel = MethodChannel('com.flashcard.app/notification');

  bool _initialized = false;
  String _notifiedKeyPrefix = 'reminder_notified_';

  bool get initialized => _initialized;

  // ======================== Android 13+ 通知权限 ========================

  /// 请求通知运行时权限（弹系统授权框）。
  /// 已授权或 Android < 13 直接返回 true；发起请求时返回 false（需用户确认后
  /// 通过 [hasNotificationPermission] 复查）。
  /// v1.0.2 设计审查修复：通道异常 fail-closed（此前 fail-open 会把失败当已授权）
  Future<bool> requestNotificationPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _permissionChannel
              .invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 是否已有通知权限（v1.0.2 设计审查修复：通道异常 fail-closed）
  Future<bool> hasNotificationPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _permissionChannel.invokeMethod<bool>('hasNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  // ======================== 初始化 ========================

  Future<void> init() async {
    if (_initialized) return;
    if (!Platform.isAndroid) return;

    // 时区
    tzdata.initializeTimeZones();
    try {
      final tzName = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(tzName));
    } catch (e) {
      // v1.0.2 设计审查修复：兜底不再硬编码上海时区
      // （非中国用户提醒时间会偏移数小时且无感知），改用 UTC 并记录日志
      tz.setLocalLocation(tz.UTC);
      DebugLogService.instance.log('REMINDER', '本地时区获取失败，兜底 UTC: $e');
    }

    // 通知
    await _notifications.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );

    // 前台服务
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'flashcard_foreground',
        channelName: '刷题提醒服务',
        channelDescription: '保持刷题提醒服务运行（每 30 秒检查一次）',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        interval: 30000,
        // v1.0.2 设计审查修复（简化保活）：去开机自启。
        // 重启后提醒恢复依赖 ScheduledNotificationBootReceiver 恢复 pending alarm
        // + 用户打开 App 时 syncSchedule
        autoRunOnBoot: false,
      ),
    );

    _initialized = true;
  }

  /// 同步提醒状态：按设置启停前台服务 + 排程 + 主 isolate 轮询
  Future<void> syncSchedule() async {
    if (!Platform.isAndroid || !_initialized) return;
    final now = DateTime.now();
    final enabled = (await _db.getSetting('reminder_enabled') ?? '0') == '1';
    final inVacation = await _isInActiveVacation(now);
    final start = enabled && !inVacation;
    if (start) {
      await _startForegroundService();
      _startPolling();
      final skipToday =
          await _practicedToday(now) || await _alreadyNotified(now);
      await _scheduleAlarm(forceTomorrow: skipToday);
    } else {
      _stopPolling();
      await _stopAll();
    }
  }

  Timer? _pollTimer;
  bool _checking = false;

  /// 主 isolate 每 30 秒轮询（配合前台服务保活 + AlarmManager 兜底）
  void _startPolling() {
    _pollTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(_checkAndNotify());
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  // ======================== 排程 ========================

  /// 今日提醒时间（默认 20:00）
  Future<DateTime> _reminderTimeToday() async {
    final raw = await _db.getSetting('reminder_time');
    final t = raw != null ? DateTime.tryParse(raw) : null;
    final now = DateTime.now();
    if (t == null) return DateTime(now.year, now.month, now.day, 20);
    return DateTime(now.year, now.month, now.day, t.hour, t.minute);
  }

  /// 排程单次 AlarmManager（zonedSchedule；当天时间已过则排明天；
  /// [forceTomorrow] 为 true 时无条件排明天——答题后续排用，避免"已刷当天仍弹"）
  Future<void> _scheduleAlarm({bool forceTomorrow = false}) async {
    final now = DateTime.now();
    var target = await _reminderTimeToday();
    if (forceTomorrow || target.isBefore(now)) {
      target = DateTime(
        target.year,
        target.month,
        target.day + 1,
        target.hour,
        target.minute,
      );
    }
    if (await _isInActiveVacation(target)) {
      await _notifications.cancel(alarmId);
      return;
    }
    final msg = await _buildReminderMessage(asOf: target);
    await _notifications.zonedSchedule(
      alarmId,
      msg.title,
      msg.body,
      tz.TZDateTime.from(target, tz.local),
      _notificationDetails(msg),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    );
  }

  /// 答题/启动后续排明天（今天已刷，不再重复提醒）
  Future<void> rescheduleNextDay() async {
    if (!Platform.isAndroid || !_initialized) return;
    final enabled = (await _db.getSetting('reminder_enabled') ?? '0') == '1';
    if (!enabled) return;
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    if (await _isInActiveVacation(tomorrow)) {
      await _notifications.cancel(alarmId);
      return;
    }
    await _scheduleAlarm(forceTomorrow: true);
  }

  // ======================== 前台服务 ========================

  Future<void> _startForegroundService() async {
    if (await FlutterForegroundTask.isRunningService) return;
    final hitokoto = await _fetchHitokoto();
    await FlutterForegroundTask.startService(
      notificationTitle: '猫卷',
      notificationText: hitokoto,
      callback: _foregroundCallback,
    );
  }

  Future<String> _fetchHitokoto() async {
    try {
      final hitokoto = await HitokotoService.fetch();
      return hitokoto ?? HitokotoService.defaultText;
    } catch (_) {
      return HitokotoService.defaultText;
    }
  }

  // ======================== 轮询检查（前台服务每 30 秒调用） ========================

  Future<void> _checkAndNotify() async {
    if (!Platform.isAndroid || _checking) return;
    _checking = true;
    try {
      final enabled = (await _db.getSetting('reminder_enabled') ?? '0') == '1';
      final now = DateTime.now();
      if (!enabled || await _isInActiveVacation(now)) return;

      final target = await _reminderTimeToday();
      // 到点窗口 10 分钟内
      if (now.isBefore(target) ||
          now.isAfter(target.add(const Duration(minutes: 10)))) {
        return;
      }
      if (await _alreadyNotified(now)) return;
      if (await _practicedToday(now)) return;

      // 防双弹：AlarmManager 与轮询并发触发时若已有活跃提醒通知则跳过
      final active = await _notifications.getActiveNotifications();
      final ids = active.map((n) => n.id).toSet();
      if (ids.contains(alarmId) || ids.contains(notifyId)) return;

      await _notify(now);
      // 弹通知后取消当天 alarm 防双弹，并接力排明天（保证次日提醒不中断）
      await _notifications.cancel(alarmId);
      final tomorrow = DateTime(now.year, now.month, now.day + 1);
      if (!await _isInActiveVacation(tomorrow)) {
        await _scheduleAlarm(forceTomorrow: true);
      }
    } catch (e) {
      DebugLogService.instance.log('REMINDER', '轮询检查失败: $e');
    } finally {
      _checking = false;
    }
  }

  Future<bool> _practicedToday(DateTime now) async {
    final daily = await _db.getDailyStats(1);
    if (daily.isEmpty) return false;
    final last = daily.last;
    final d = last['date'];
    if (d is! DateTime || dateKeyOf(d) != dateKeyOf(now)) return false;
    return ((last['total'] as int?) ?? 0) > 0;
  }

  Future<bool> _alreadyNotified(DateTime now) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('$_notifiedKeyPrefix${dateKeyOf(now)}') ?? false;
  }

  NotificationDetails _notificationDetails(ReminderMessage msg) {
    return NotificationDetails(
      android: AndroidNotificationDetails(
        'flashcard_reminder',
        '每日刷题提醒',
        channelDescription: '每天定时提醒你复习今天到期的题目',
        importance: Importance.high,
        priority: Priority.high,
        styleInformation: BigTextStyleInformation(
          msg.bigText,
          contentTitle: msg.title,
          summaryText: msg.summaryText,
        ),
      ),
    );
  }

  Future<void> _notify(DateTime now) async {
    // 先记录已弹，再弹通知：进程在 show 与记录之间被杀也不会重复弹
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('$_notifiedKeyPrefix${dateKeyOf(now)}', true);
    final msg = await _buildReminderMessage(asOf: now);
    await _notifications.show(
      notifyId,
      msg.title,
      msg.body,
      _notificationDetails(msg),
    );
  }

  /// 补弹：App 打开时调用。已过时间 + 未刷 + 未弹过 → 补弹（防双弹：先查通知栏活跃通知）
  Future<void> catchUpReminderIfMissed() async {
    if (!Platform.isAndroid || !_initialized) return;
    final enabled = (await _db.getSetting('reminder_enabled') ?? '0') == '1';
    final now = DateTime.now();
    if (!enabled || await _isInActiveVacation(now)) return;

    final target = await _reminderTimeToday();
    if (now.isBefore(target)) return; // 还没到点
    if (await _alreadyNotified(now)) return;
    if (await _practicedToday(now)) return;

    // 防双弹：查通知栏活跃通知（1001/1002）
    final active = await _notifications.getActiveNotifications();
    final ids = active.map((n) => n.id).toSet();
    if (ids.contains(alarmId) || ids.contains(notifyId)) return;

    await _notify(now);
    await _notifications.cancel(alarmId);
    // 补弹后同样接力排明天（明天在假期内则跳过）
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    if (!await _isInActiveVacation(tomorrow)) {
      await _scheduleAlarm(forceTomorrow: true);
    }
  }

  /// 发送测试通知（设置页按钮，验证通知渠道可用）。
  /// 返回是否实际发出（非 Android 或未初始化返回 false）。
  /// v1.0.2 设计审查修复：权限被拒时如实返回 false（此前无条件报「已发送」）
  Future<bool> sendTestNotification() async {
    if (!Platform.isAndroid || !_initialized) return false;
    if (!await hasNotificationPermission()) return false;
    final msg = await _buildReminderMessage(asOf: DateTime.now());
    await _notifications.show(
      9999,
      '${msg.title}（测试）',
      msg.body,
      _notificationDetails(msg),
    );
    return true;
  }

  // ======================== 文案（到期题目 + 多邻国风猫卷提醒） ========================

  /// 提醒文案（兼容旧签名，供既有测试与外部调用）：
  /// 有连击 → 「你已连续打卡 X 天，继续刷题积累吧！」
  /// 无连击 → 「来几道题，开启新的连胜吧」
  static String buildReminderText(int streakWithToday, int streakWithoutToday) {
    final cur = streakWithToday > streakWithoutToday
        ? streakWithToday
        : streakWithoutToday;
    if (cur > 0) {
      return '你已连续打卡 $cur 天，继续刷题积累吧！';
    }
    return '来几道题，开启新的连胜吧';
  }

  /// 多邻国风格猫卷定时提醒构造器（纯函数，便于单测全分支校验）。
  ///
  /// 结合「今天到期的具体题库 + 到期题干预览 + 连续打卡天数」，
  /// 每天按日期种子轮换带点委屈/催促/俏皮感的小猫语气温柔催学。
  static ReminderMessage buildDueReminderMessage({
    required int dueTotal,
    required List<DueBankCount> dueBanks,
    required List<String> sampleTitles,
    required int streakWithToday,
    required int streakWithoutToday,
    DateTime? date,
  }) {
    final streak = streakWithToday > streakWithoutToday
        ? streakWithToday
        : streakWithoutToday;
    final daySeed = (date ?? DateTime.now()).day;

    // ── 场景 1：今天有到期题目（重点播报哪些题库/题目到期 + 多邻国风催促） ──
    if (dueTotal > 0) {
      final bankBrief = _formatBankBrief(dueBanks);
      final titles = streak > 0
          ? [
              '🐱 你的 $streak 天连胜快熄火了！今天有 $dueTotal 题到期',
              '🐱 小猫把今天的 $dueTotal 道到期题叼到桌上了',
              '🐱 别让 $streak 天打卡断在今天！$dueTotal 道题在等你',
              '🐱 叮！再不复习，$dueTotal 道老题就要从脑子里溜走了',
            ]
          : [
              '🐱 小猫在桌边蹲守：今天有 $dueTotal 道题到期啦',
              '🐱 这 $dueTotal 道题今天到期，小猫已经替你翻开卷子了',
              '🐱 3 分钟就能救回今天到期的 $dueTotal 道题，来不来？',
              '🐱 嘘……那 $dueTotal 道到期题刚才偷偷问我你还记不记得它们',
            ];
      final title = titles[daySeed % titles.length];

      final nudges = streak > 0
          ? [
              '花 3 分钟清掉它们，顺手把 $streak 天连胜火苗续上 🔥',
              '小猫已经帮你按记忆曲线排好队，刷完今天连胜就稳了！',
              '再拖一会儿小猫可要委屈趴在错题本上哭了（连胜 $streak 天危！）',
            ]
          : [
              '趁热刷掉几道，今天就重新点燃连胜火苗吧 🔥',
              '小猫盯着时钟等你好久了，翻两页就当热身？',
              '别等睡前才想起它们，现在点开刚好趁热记住！',
            ];
      final nudge = nudges[daySeed % nudges.length];

      final bodyLines = <String>[
        if (bankBrief.isNotEmpty) '今日到期：$bankBrief。',
        if (sampleTitles.isNotEmpty) '例如：「${sampleTitles.first}」',
        nudge,
      ];
      final body = bodyLines.join(' ');

      final bigLines = <String>[
        if (bankBrief.isNotEmpty) '📌 今日到期分布：$bankBrief（共 $dueTotal 题）',
        if (sampleTitles.isNotEmpty) ...[
          '📝 待复习题目预览：',
          for (var i = 0; i < sampleTitles.length; i++)
            '${i + 1}. ${sampleTitles[i]}',
        ],
        nudge,
      ];

      return ReminderMessage(
        title: title,
        body: body,
        bigText: bigLines.join('\n'),
        summaryText: streak > 0
            ? '今日到期 $dueTotal 题 · 连续打卡 $streak 天'
            : '今日到期 $dueTotal 题',
      );
    }

    // ── 场景 2：今天暂无到期复习题，但保持多邻国风格连胜/热身提醒 ──
    if (streak > 0) {
      final titles = [
        '🐱 你的 $streak 天连胜还在等今天这把火！',
        '🐱 今天没有到期旧题，但 $streak 天连胜不能断呀',
        '🐱 小猫提醒：顺手刷 5 道新题，守住 $streak 天连胜',
      ];
      final bodies = [
        '今天复习队列已经清空 ✨ 顺手刷几道新题，把 $streak 天连续打卡稳稳续上！',
        '旧题全记牢了，厉害！来 3 分钟新题热身，别让 $streak 天连胜在今晚熄火 🔥',
        '小猫翻遍错题本发现今天 0 到期，不过 $streak 天连胜还差你今天这一笔～',
      ];
      final title = titles[daySeed % titles.length];
      final body = bodies[daySeed % bodies.length];
      return ReminderMessage(
        title: title,
        body: body,
        bigText: body,
        summaryText: '连续打卡 $streak 天',
      );
    }

    final idleTitles = [
      '🐱 小猫翻开卷子等你很久了',
      '🐱 今天的 3 分钟刷题计划，要现在开始吗？',
      '🐱 来几道题，和小猫一起点燃第 1 天连胜吧',
    ];
    final idleBodies = [
      '今天还没有到期旧题，正好挑一个题库刷上几道，开启你的新连胜 🔥',
      '哪怕只做 3 道题也算赢！点开猫卷，小猫陪你热个身。',
      '题库在书架上静静等你呢，来几道题开启新的连胜吧！',
    ];
    final title = idleTitles[daySeed % idleTitles.length];
    final body = idleBodies[daySeed % idleBodies.length];
    return ReminderMessage(
      title: title,
      body: body,
      bigText: body,
      summaryText: '猫卷 · 每日刷题提醒',
    );
  }

  static String _formatBankBrief(List<DueBankCount> banks) {
    if (banks.isEmpty) return '';
    final top = banks.take(3).map((b) => '《${b.name}》${b.count}题').toList();
    final more = banks.length > 3 ? '等 ${banks.length} 个题库' : '';
    return '${top.join('、')}$more';
  }

  Future<ReminderMessage> _buildReminderMessage({DateTime? asOf}) async {
    final targetAt = asOf ?? DateTime.now();
    final daily = await _db.getDailyStats(365);
    final totals = <String, int>{
      for (final d in daily) dateKeyOf(d['date'] as DateTime): d['total'] as int,
    };
    final now = DateTime.now();
    final (start, end) = await _vacationRange();
    final withoutToday = DatabaseService.countConsecutiveDays(
      totals,
      now: now,
      vacationStart: start,
      vacationEnd: end,
    );
    final upToToday = DatabaseService.countConsecutiveDays(
      totals,
      now: now,
      vacationStart: start,
      vacationEnd: end,
      upTo: now,
    );

    final summary = await _db.getDueReminderSummary(asOf: targetAt);
    final total = (summary['total'] as int?) ?? 0;
    final rawBanks = (summary['banks'] as List?) ?? const [];
    final banks = [
      for (final b in rawBanks)
        DueBankCount(
          name: (b as Map)['name'] as String,
          count: (b)['count'] as int,
        ),
    ];
    final samples = ((summary['samples'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList();

    return buildDueReminderMessage(
      dueTotal: total,
      dueBanks: banks,
      sampleTitles: samples,
      streakWithToday: upToToday,
      streakWithoutToday: withoutToday,
      date: targetAt,
    );
  }

  /// 假期区间（起止日期）。v1.0.2 设计审查修复：区间判断，
  /// 不再逐日展开列表
  Future<(DateTime?, DateTime?)> _vacationRange() async {
    final startRaw = await _db.getSetting('vacation_start_date');
    final endRaw = await _db.getSetting('vacation_end_date');
    final enabled = (await _db.getSetting('vacation_mode_enabled') ?? '0') == '1';
    if (!enabled || startRaw == null || endRaw == null) return (null, null);
    return (DateTime.tryParse(startRaw), DateTime.tryParse(endRaw));
  }

  /// 指定自然日是否处于有效假期窗口内：
  /// 假期开关关闭返回 false；开关打开且配了起止日期时仅在 `[start, end]` 内生效
  /// （过期后自动恢复提醒）；若开关打开但未配起止日期则视为长期静默。
  Future<bool> _isInActiveVacation(DateTime day) async {
    final enabled = (await _db.getSetting('vacation_mode_enabled') ?? '0') == '1';
    if (!enabled) return false;
    final startRaw = await _db.getSetting('vacation_start_date');
    final endRaw = await _db.getSetting('vacation_end_date');
    final start = startRaw != null ? DateTime.tryParse(startRaw) : null;
    final end = endRaw != null ? DateTime.tryParse(endRaw) : null;
    if (start == null && end == null) return true;
    final d = DateTime(day.year, day.month, day.day);
    if (start != null && d.isBefore(DateTime(start.year, start.month, start.day))) {
      return false;
    }
    if (end != null && d.isAfter(DateTime(end.year, end.month, end.day))) {
      return false;
    }
    return true;
  }

  // ======================== 停止 ========================

  Future<void> _stopAll() async {
    await FlutterForegroundTask.stopService();
    await _notifications.cancel(alarmId);
    await _notifications.cancel(notifyId);
  }

  Future<void> stopAll() async {
    _stopPolling();
    await _stopAll();
  }
}

/// 前台服务后台任务处理器（v1.0.2 设计审查修复：仅保 Flutter 引擎存活，
/// 提醒检查由主 isolate Timer 承担；后台 isolate 无法访问 sqflite 插件。
/// 重启后提醒恢复依赖 boot 恢复 pending alarm + 用户下次打开 App 时 syncSchedule）
class _ReminderTaskHandler extends TaskHandler {
  @override
  void onStart(DateTime timestamp, SendPort? sendPort) {}

  @override
  void onRepeatEvent(DateTime timestamp, SendPort? sendPort) {}

  @override
  void onDestroy(DateTime timestamp, SendPort? sendPort) {}
}

/// 前台服务回调（后台 isolate 入口）
@pragma('vm:entry-point')
void _foregroundCallback() {
  FlutterForegroundTask.setTaskHandler(_ReminderTaskHandler());
}

/// 某题库今日到期的题数摘要
class DueBankCount {
  const DueBankCount({required this.name, required this.count});

  final String name;
  final int count;
}

/// 组装好的本地通知内容（折叠态单行 body + 展开态 BigText + 副标题）
class ReminderMessage {
  const ReminderMessage({
    required this.title,
    required this.body,
    required this.bigText,
    required this.summaryText,
  });

  final String title;
  final String body;
  final String bigText;
  final String summaryText;
}
