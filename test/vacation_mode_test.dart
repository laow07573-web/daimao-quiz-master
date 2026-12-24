import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/services/database_service.dart';

/// countConsecutiveDays 纯函数测试（口径：截止昨天、>=50 题/天、假期冻结）
void main() {
  String key(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  DateTime day(int offset) {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day)
        .add(Duration(days: offset));
  }

  Map<String, int> totals(List<DateTime> days) =>
      {for (final d in days) key(d): 80};

  test('连续达标 3 天（截止昨天）', () {
    final stats = totals([day(-1), day(-2), day(-3)]);
    expect(
      DatabaseService.countConsecutiveDays(stats, now: DateTime.now()),
      3,
    );
  });

  test('今天不计入（截止昨天）', () {
    final stats = totals([day(0), day(-1), day(-2)]);
    expect(
      DatabaseService.countConsecutiveDays(stats, now: DateTime.now()),
      2,
    );
  });

  test('中断中断裂', () {
    final stats = totals([day(-1), day(-2), day(-4), day(-5)]);
    expect(
      DatabaseService.countConsecutiveDays(stats, now: DateTime.now()),
      2,
    );
  });

  test('低于阈值的天不达标', () {
    final now = DateTime.now();
    final stats = {
      key(DateTime(now.year, now.month, now.day)
          .subtract(const Duration(days: 1))): 49,
    };
    expect(DatabaseService.countConsecutiveDays(stats, now: now), 0);
  });

  test('假期跳过：不中断也不计入', () {
    final now = DateTime.now();
    final stats = totals([day(-1), day(-2), day(-3), day(-4)]);
    // 昨天和前天是假期，之前 2 天达标 → 连击 2（假期不打断）
    expect(
      DatabaseService.countConsecutiveDays(
        stats,
        now: now,
        vacationDays: [day(-1), day(-2)],
      ),
      2,
    );
  });

  test('假期夹在中间不中断连击', () {
    final now = DateTime.now();
    final stats = totals([day(-1), day(-3), day(-4)]);
    // 昨天达标，前天(day-2)假期跳过，day-3/day-4 达标 → 3 天
    expect(
      DatabaseService.countConsecutiveDays(
        stats,
        now: now,
        vacationDays: [day(-2)],
      ),
      3,
    );
  });

  test('自定义阈值', () {
    final now = DateTime.now();
    final stats = {
      key(DateTime(now.year, now.month, now.day)
          .subtract(const Duration(days: 1))): 30,
    };
    expect(
      DatabaseService.countConsecutiveDays(stats, now: now, threshold: 30),
      1,
    );
  });

  test('假期区间判断：不逐日展开（v1.0.2 设计审查）', () {
    final now = DateTime.now();
    final stats = totals([day(-1), day(-2), day(-3), day(-4)]);
    // 昨天与前天在假期区间内（不展开列表），之前 2 天达标 → 连击 2
    expect(
      DatabaseService.countConsecutiveDays(
        stats,
        now: now,
        vacationStart: day(-2),
        vacationEnd: day(-1),
      ),
      2,
    );
    // 区间包含 day(-3)：连击只剩 day(-4) → 1
    expect(
      DatabaseService.countConsecutiveDays(
        stats,
        now: now,
        vacationStart: day(-3),
        vacationEnd: day(-1),
      ),
      1,
    );
    // 区间只含很久以前 → 不影响 → 4
    expect(
      DatabaseService.countConsecutiveDays(
        stats,
        now: now,
        vacationStart: day(-30),
        vacationEnd: day(-20),
      ),
      4,
    );
  });

  // ══════════════════════════════════════════════════════════════
  // P1-1 连击口径：今天没刷不能清零
  // ══════════════════════════════════════════════════════════════

  test('P1-1 countTodayIfMet：今天未刷 → 与「截止昨天」结果一致（不再显示 0）', () {
    final now = DateTime.now();
    // 昨天/前天达标，今天 0 题（用户常常是「还没开始刷」）
    final stats = totals([day(-1), day(-2)]);
    expect(
      DatabaseService.countConsecutiveDays(stats,
          now: now, countTodayIfMet: true),
      2,
      reason: '今天还没刷，不该把已有的 2 天连击清零',
    );
    // 与默认（截止昨天）口径一致
    expect(DatabaseService.countConsecutiveDays(stats, now: now), 2);
  });

  test('P1-1 countTodayIfMet：今天已达标 → 计入当天（正常路径不破）', () {
    final now = DateTime.now();
    expect(
      DatabaseService.countConsecutiveDays(
        totals([day(0), day(-1), day(-2)]),
        now: now,
        countTodayIfMet: true,
      ),
      3,
    );
    // 今天达标但昨天断了 → 只剩今天
    expect(
      DatabaseService.countConsecutiveDays({key(day(0)): 80},
          now: now, countTodayIfMet: true),
      1,
    );
  });

  test('P1-1 countTodayIfMet：今天只刷了 49 题（差一点）也算未达标 → 回退昨天', () {
    final now = DateTime.now();
    expect(
      DatabaseService.countConsecutiveDays(
        {key(day(0)): 49, key(day(-1)): 80, key(day(-2)): 80},
        now: now,
        countTodayIfMet: true,
      ),
      2,
    );
    // 今天 49 题、昨天也断 → 0（今天确实没达标，不能凭「有记录」算一天）
    expect(
      DatabaseService.countConsecutiveDays({key(day(0)): 49},
          now: now, countTodayIfMet: true),
      0,
    );
  });

  test('P1-1 countTodayIfMet：upTo 显式传入时优先（reminder_service 的两个口径）', () {
    final now = DateTime.now();
    final stats = totals([day(0), day(-1), day(-2)]);
    // 传 upTo = 今天：今天达标 → 3；今天未达标 → 0（旧口径，供提醒文案区分）
    expect(
      DatabaseService.countConsecutiveDays(stats, now: now, upTo: now),
      3,
    );
    expect(
      DatabaseService.countConsecutiveDays(totals([day(-1), day(-2)]),
          now: now, upTo: now),
      0,
    );
  });

  // ══════════════════════════════════════════════════════════════
  // P1-2 假期区间下界：极端区间不允许把线程拖死
  // ══════════════════════════════════════════════════════════════

  test('P1-2 假期区间横跨数十年（1900→9999）→ 有确定下界，毫秒级返回', () {
    final now = DateTime.now();
    final sw = Stopwatch()..start();
    final streak = DatabaseService.countConsecutiveDays(
      totals([day(-1), day(-2), day(-3)]),
      now: now,
      // 整段时间都在放假：旧实现会把 cursor 一天天减到 DateTime 下界（数十万次循环）
      vacationStart: DateTime(1900, 1, 1),
      vacationEnd: DateTime(9999, 12, 31),
    );
    sw.stop();
    expect(streak, 0, reason: '整段都在假期里 → 没有计入的达标日');
    expect(sw.elapsedMilliseconds, lessThan(1000),
        reason: '必须有确定下界：不能逐日回溯数万年');
  });

  test('P1-2 假期区间延伸到最早记录之前 → 在数据下界处收尾，不吞掉已有连击', () {
    final now = DateTime.now();
    final sw = Stopwatch()..start();
    final streak = DatabaseService.countConsecutiveDays(
      totals([day(-1), day(-2), day(-3)]),
      now: now,
      // 1970 一直放假到「数据最早一天(day-3)」的前一天：再往前没有任何记录
      vacationStart: DateTime(1970, 1, 1),
      vacationEnd: day(-4),
    );
    sw.stop();
    expect(streak, 3, reason: '数据下界之前的日子不该被当成连击的一部分，但也不能触发长循环');
    expect(sw.elapsedMilliseconds, lessThan(1000));
  });

  test('P1-2 硬上限生效：数据下界异常久远时最多回溯 maxStreakLookbackDays 天', () {
    final now = DateTime.now();
    // 伪造一份「从 1900 年起天天达标」的极端数据：正常路径由数据下界兜住，
    // 这里验证兜底层——循环次数有上限（旧实现会一直数下去）
    final today = DateTime(now.year, now.month, now.day);
    final stats = <String, int>{
      // 用日期构造器（而非 subtract(Duration)）滚动，避免夏令时把日期挪掉一天
      for (var i = 1; i <= DatabaseService.maxStreakLookbackDays + 500; i++)
        key(DateTime(today.year, today.month, today.day - i)): 80,
    };
    final sw = Stopwatch()..start();
    final streak = DatabaseService.countConsecutiveDays(stats, now: now);
    sw.stop();
    expect(streak, DatabaseService.maxStreakLookbackDays);
    expect(sw.elapsedMilliseconds, lessThan(1000));
  });
}
