import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/services/fsrs_service.dart';

/// FSRS-5 排期公式回归测试（工作区审查报告 P1-4）
///
/// 覆盖：
/// - Again（答错）后难度必须上升：修复前 `D + w[4]·(0 − w[3])` = D − 56.25
///   恒被钳到下限 2.0，答错反而变成「最容易」
/// - Hard/Good/Easy 的难度按 rating 单调、且含向初始难度的均值回归
/// - 稳定性方向：答错下降、答对上升
/// - 间隔：随 S 单调递增、随 D 单调递减、D=10 时仍 > 1 天、任何合法 S/D ≥ 1 天
/// - 间隔随 rating 单调递增（修复前高难度卡恒为 1 天）
/// - 外来行稳健性（P1-4 补口）：非法 S/D（0/负/NaN/Infinity/越界）不产生
///   36500 天级或 NaN 级间隔；间隔硬上限 3650 天（10 年）
/// - initCard 确定性初值；FSRSCardState 持久化字段与表结构未被改动
void main() {
  final now = DateTime(2026, 8, 1, 10);

  /// 构造一张指定 S/D 的卡；[elapsedDays] 控制上次复习到 now 的间隔
  /// （用于让 R = 0.9^(elapsed/S) 取到非 1 的值，便于观察稳定性增长）
  FSRSCardState card({
    double stability = 5,
    double difficulty = 5,
    int elapsedDays = 0,
    int questionId = 1,
  }) =>
      FSRSCardState(
        questionId: questionId,
        stability: stability,
        difficulty: difficulty,
        reviewCount: 1,
        lastReviewAt: now.subtract(Duration(days: elapsedDays)),
        nextReviewAt: now,
      );

  group('难度更新：Again 上升（P1-4 核心）', () {
    test('中等难度答错 → 难度上升，不再恒定钳到 2.0', () {
      final again = FSRSService.schedule(card(difficulty: 5), 1, now);
      expect(again.difficulty, greaterThan(5.0));
      expect(again.difficulty, greaterThan(2.0));
    });

    test('下限难度答错 → 难度也上升（脱离钳制）', () {
      final again = FSRSService.schedule(card(difficulty: 2), 1, now);
      expect(again.difficulty, greaterThan(2.0));
    });

    test('新卡首次答错 → 难度高于初始难度', () {
      final fresh = FSRSService.initCard(1, now);
      final again = FSRSService.schedule(fresh, 1, now);
      expect(again.difficulty, greaterThan(fresh.difficulty));
    });

    test('连续答错 20 次：难度单调不降并最终封顶 10', () {
      var c = card(difficulty: 5);
      var prev = c.difficulty;
      for (var i = 0; i < 20; i++) {
        c = FSRSService.schedule(c, 1, now);
        expect(c.difficulty, greaterThanOrEqualTo(prev));
        expect(c.difficulty, lessThanOrEqualTo(10.0));
        expect(c.difficulty, greaterThanOrEqualTo(2.0));
        prev = c.difficulty;
      }
      expect(c.difficulty, closeTo(10.0, 1e-9));
      expect(c.stability, greaterThanOrEqualTo(0.01));
    });

    test('四种评分：难度随 rating 单调递减，Good 向初始难度回拉', () {
      final base = card(difficulty: 6);
      final again = FSRSService.schedule(base, 1, now);
      final hard = FSRSService.schedule(base, 2, now);
      final good = FSRSService.schedule(base, 3, now);
      final easy = FSRSService.schedule(base, 4, now);

      // Again > Hard > Good > Easy（单调）
      expect(again.difficulty, greaterThan(hard.difficulty));
      expect(hard.difficulty, greaterThan(good.difficulty));
      expect(good.difficulty, greaterThan(easy.difficulty));
      // 答错升难、答对降难（均值回归方向正确）
      expect(again.difficulty, greaterThan(6.0));
      expect(easy.difficulty, lessThan(6.0));
      // 全部落在 [2,10]
      for (final c in [again, hard, good, easy]) {
        expect(c.difficulty, greaterThanOrEqualTo(2.0));
        expect(c.difficulty, lessThanOrEqualTo(10.0));
      }
    });

    test('越界评分被归一化（不会产生越界难度/异常放大）', () {
      final base = card(difficulty: 5);
      final easy = FSRSService.schedule(base, 4, now);
      final overflow = FSRSService.schedule(base, 9, now);
      final underflow = FSRSService.schedule(base, 0, now);
      final again = FSRSService.schedule(base, 1, now);

      expect(overflow.difficulty, easy.difficulty);
      expect(overflow.stability, easy.stability);
      expect(underflow.difficulty, again.difficulty);
      expect(underflow.stability, again.stability);
    });
  });

  group('稳定性方向', () {
    test('答错下降；Hard/Good/Easy 上升且 Easy ≥ Good ≥ Hard > 原值', () {
      final base = card(stability: 5, difficulty: 5, elapsedDays: 5);
      final again = FSRSService.schedule(base, 1, now);
      final hard = FSRSService.schedule(base, 2, now);
      final good = FSRSService.schedule(base, 3, now);
      final easy = FSRSService.schedule(base, 4, now);

      expect(again.stability, lessThan(5.0));
      expect(hard.stability, greaterThan(5.0));
      expect(good.stability, greaterThan(hard.stability));
      expect(easy.stability, greaterThan(good.stability));
    });
  });

  group('间隔：难度与稳定性单调性（P1-4 核心）', () {
    test('D 越高间隔越短，且 D=10 时仍 > 1 天', () {
      const s = 30.0;
      final byDifficulty = [
        for (final d in [2.0, 4.0, 6.0, 8.0, 10.0])
          FSRSService.nextIntervalDays(s, d),
      ];
      for (var i = 1; i < byDifficulty.length; i++) {
        expect(byDifficulty[i], lessThan(byDifficulty[i - 1]));
      }
      // 修复前 D=10 → 9·(1/10) − 1 = −0.1 → 负数 → 恒定 1 天
      expect(FSRSService.nextIntervalDays(s, 10.0), greaterThan(1.0));
    });

    test('S 越高间隔越长（D 固定）', () {
      final byStability = [
        for (final s in [6.0, 12.0, 30.0]) FSRSService.nextIntervalDays(s, 5.0),
      ];
      expect(byStability[0], lessThan(byStability[1]));
      expect(byStability[1], lessThan(byStability[2]));
    });

    test('任何合法 S/D 下间隔都 ≥ 1 天', () {
      for (final s in [0.01, 0.15, 1.0, 5.0, 36500.0]) {
        for (final d in [2.0, 5.0, 10.0]) {
          expect(FSRSService.nextIntervalDays(s, d),
              greaterThanOrEqualTo(1.0));
        }
      }
    });

    test('间隔随 rating 单调递增（修复前高难度恒 1 天）', () {
      final base = card(stability: 10, difficulty: 5, elapsedDays: 10);
      final days = [
        for (final rating in [1, 2, 3, 4])
          FSRSService.schedule(base, rating, now)
              .nextReviewAt
              .difference(now)
              .inDays,
      ];
      for (var i = 1; i < days.length; i++) {
        expect(days[i], greaterThan(days[i - 1]));
      }
      expect(days.first, greaterThanOrEqualTo(1));
    });

    test('高难度卡经过 schedule 后间隔仍 > 1 天', () {
      final base = card(stability: 30, difficulty: 10, elapsedDays: 30);
      final good = FSRSService.schedule(base, 3, now);
      expect(good.difficulty, greaterThan(9.0));
      final interval = good.nextReviewAt.difference(now).inDays;
      expect(interval, greaterThan(1));
      expect(interval, lessThan(60));
    });
  });

  group('initCard：确定性 FSRS-5 初值', () {
    test('不再使用随机数：同样入参结果完全一致', () {
      final a = FSRSService.initCard(7, now);
      final b = FSRSService.initCard(7, now);
      expect(a.stability, b.stability);
      expect(a.difficulty, b.difficulty);
      expect(a.nextReviewAt, b.nextReviewAt);
      expect(a.reviewCount, 0);
    });

    test('按首次评分取初值：S0 随 rating 递增、D0 随 rating 递减', () {
      final again = FSRSService.initCard(1, now, rating: 1);
      final hard = FSRSService.initCard(1, now, rating: 2);
      final good = FSRSService.initCard(1, now, rating: 3);
      final easy = FSRSService.initCard(1, now, rating: 4);

      expect(again.stability, lessThan(hard.stability));
      expect(hard.stability, lessThan(good.stability));
      expect(good.stability, lessThan(easy.stability));

      expect(again.difficulty, greaterThan(hard.difficulty));
      expect(hard.difficulty, greaterThan(good.difficulty));
      expect(good.difficulty, greaterThanOrEqualTo(easy.difficulty));
      expect(easy.difficulty, greaterThanOrEqualTo(2.0));
    });

    test('默认（未传评分）按首次答错建卡，且下次复习 ≥ 1 天', () {
      final c = FSRSService.initCard(1, now);
      expect(c.reviewCount, 0);
      expect(c.lastReviewAt, now);
      expect(c.nextReviewAt.difference(now).inDays, greaterThanOrEqualTo(1));
    });
  });

  group('持久化契约：FSRSCardState 字段/表结构未变（不触发迁移）', () {
    test('toMap 键集合与既有 fsrs_cards 列一致', () {
      final map = FSRSService.schedule(card(), 3, now).toMap();
      expect(map.keys.toSet(), {
        'question_id',
        'stability',
        'difficulty',
        'review_count',
        'last_review_at',
        'next_review_at',
      });
    });

    test('toMap → fromMap 往返一致', () {
      final c = FSRSService.schedule(card(), 3, now);
      final back = FSRSCardState.fromMap(c.toMap());
      expect(back.questionId, c.questionId);
      expect(back.stability, c.stability);
      expect(back.difficulty, c.difficulty);
      expect(back.reviewCount, c.reviewCount);
      expect(back.lastReviewAt, c.lastReviewAt);
      expect(back.nextReviewAt, c.nextReviewAt);
    });

    test('schedule 保留 questionId 并累加 reviewCount', () {
      final c = FSRSService.schedule(
          card(questionId: 42, elapsedDays: 1), 3, now);
      expect(c.questionId, 42);
      expect(c.reviewCount, 2);
      expect(c.lastReviewAt, now);
    });
  });

  group('外来行稳健性：非法 S/D 不产生荒唐间隔（P1-4 补口）', () {
    // 与 FSRSService._maxIntervalDays 同口径（10 年）
    const maxIntervalDays = 3650.0;

    /// 断言排期结果整体合法：有限、≥1 天、≤ 上限、nextReviewAt 可解析
    void expectSane(FSRSCardState out, {required String reason}) {
      expect(out.stability.isFinite, isTrue, reason: reason);
      expect(out.stability, greaterThan(0), reason: reason);
      expect(out.stability, lessThanOrEqualTo(36500.0), reason: reason);
      expect(out.difficulty.isFinite, isTrue, reason: reason);
      expect(out.difficulty, inInclusiveRange(2.0, 10.0), reason: reason);
      final days = out.nextReviewAt.difference(now).inDays;
      expect(days, greaterThanOrEqualTo(1), reason: reason);
      expect(days, lessThanOrEqualTo(maxIntervalDays), reason: reason);
      expect(DateTime.parse(out.nextReviewAt.toIso8601String()),
          out.nextReviewAt,
          reason: reason);
    }

    test('非法 stability（0/负/NaN/±Infinity）→ 按 initCard 语义重建该卡', () {
      final badStabilities = <String, double>{
        'S=0': 0.0,
        'S<0': -1.0,
        'S=NaN': double.nan,
        'S=+Infinity': double.infinity,
        'S=-Infinity': double.negativeInfinity,
      };
      for (final entry in badStabilities.entries) {
        for (final rating in [1, 2, 3, 4]) {
          final reason = '${entry.key} / rating=$rating';
          final out = FSRSService.schedule(
              card(stability: entry.value, difficulty: 5), rating, now);
          // 「重建」= 与同评分档新卡的初值完全一致
          final rebuilt = FSRSService.initCard(1, now, rating: rating);
          expect(out.stability, rebuilt.stability, reason: reason);
          expect(out.difficulty, rebuilt.difficulty, reason: reason);
          expect(out.reviewCount, 2, reason: reason); // 原行 1 次 + 本次
          expectSane(out, reason: reason);
        }
      }
    });

    test('t12 回归：S=0 不再算出 37334 天（旧：S=36500 → 37334d）', () {
      final out =
          FSRSService.schedule(card(stability: 0, difficulty: 5), 3, now);
      final days = out.nextReviewAt.difference(now).inDays;
      expect(days, lessThan(36501)); // 旧值 37334
      expect(days, lessThanOrEqualTo(maxIntervalDays));
      expect(out.stability, lessThan(36500.0)); // 旧值被 NaN.clamp 抬到 36500
      expectSane(out, reason: 'S=0');
    });

    test('非法 difficulty（越界/负/NaN/Infinity）→ 清洗，不产生 NaN/负间隔', () {
      final badDifficulties = <String, double>{
        'D=0': 0.0,
        'D<2': -3.0,
        'D=11': 11.0,
        'D=NaN': double.nan,
        'D=+Infinity': double.infinity,
      };
      for (final entry in badDifficulties.entries) {
        final out = FSRSService.schedule(
            card(stability: 5, difficulty: entry.value), 3, now);
        expectSane(out, reason: entry.key);
      }
      // 越界值被钳到边界（D=0 → 2.0；D=11 → 收敛到 <10），而不是被当成
      // 有效难度去放大/缩短间隔
      expect(
          FSRSService.schedule(card(stability: 5, difficulty: 0), 3, now)
              .difficulty,
          2.0);
      expect(
          FSRSService.schedule(card(stability: 5, difficulty: 11), 3, now)
              .difficulty,
          lessThan(10.0));
    });

    test('间隔上限：极端 S 不再放大到百年量级，上限内保持原值', () {
      // 旧口径下这三个分别是 54750 / 36500 / 6083 天
      expect(FSRSService.nextIntervalDays(36500, 2), maxIntervalDays);
      expect(FSRSService.nextIntervalDays(36500, 5), maxIntervalDays);
      expect(FSRSService.nextIntervalDays(36500, 10), maxIntervalDays);
      expect(FSRSService.nextIntervalDays(3650, 5), 3650.0); // 恰好等于上限
      expect(FSRSService.nextIntervalDays(3000, 5), 3000.0); // 上限内不变
    });

    test('nextIntervalDays 自带守卫（公开纯函数，外部直接调用也不越界）', () {
      for (final s in [0.0, -5.0, double.nan, double.infinity]) {
        for (final d in [5.0, 0.0, 11.0, double.nan, double.infinity]) {
          final days = FSRSService.nextIntervalDays(s, d);
          final reason = 'S=$s D=$d';
          expect(days.isFinite, isTrue, reason: reason);
          expect(days, greaterThanOrEqualTo(1.0), reason: reason);
          expect(days, lessThanOrEqualTo(maxIntervalDays), reason: reason);
        }
      }
    });

    test('极端但有限的 S（1e-300 / 1e300）仍给出合法排期', () {
      for (final s in [1e-300, 1e300]) {
        final out =
            FSRSService.schedule(card(stability: s, difficulty: 5), 3, now);
        expectSane(out, reason: 'S=$s');
      }
    });

    test('正常路径不受影响（合法 S/D 取值锚点）', () {
      expect(FSRSService.nextIntervalDays(10, 5), 10.0);
      expect(FSRSService.nextIntervalDays(30, 10), closeTo(5.0, 1e-9));
      expect(FSRSService.nextIntervalDays(0.01, 10), 1.0);
      final good = FSRSService.schedule(
          card(stability: 10, difficulty: 5, elapsedDays: 10), 3, now);
      // 与 P1-4 定稿公式一致（S=10, D=5, Good）
      expect(
          good.nextReviewAt.difference(now).inDays, inInclusiveRange(19, 21));
    });
  });
}
