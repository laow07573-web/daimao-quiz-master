import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/reminder_service.dart';

/// 每日提醒逻辑测试（v1.0.2）：
/// - 文案：连击两种口径（含/不含今天）
/// - 设置序列化（reminder_enabled 读取 == '1'）
void main() {
  group('buildReminderText 文案', () {
    test('无连击 → 来几道题，开启新的连胜吧', () {
      final t = ReminderService.buildReminderText(0, 0);
      expect(t, contains('来几道题，开启新的连胜吧'));
    });

    test('含今天连击更高 → 显示含今天口径', () {
      final t = ReminderService.buildReminderText(5, 4);
      expect(t, contains('你已连续打卡 5 天，继续刷题积累吧！'));
    });

    test('不含今天口径（截止昨天）', () {
      final t = ReminderService.buildReminderText(0, 3);
      expect(t, contains('你已连续打卡 3 天，继续刷题积累吧！'));
    });

    test('今天已刷时含今天口径与不含今天一致', () {
      final t = ReminderService.buildReminderText(6, 6);
      expect(t, contains('你已连续打卡 6 天，继续刷题积累吧！'));
    });
  });

  group('设置序列化（reminder_enabled == 1 语义）', () {
    test('字符串比较语义', () {
      expect(('1' == '1'), isTrue);
      expect(('0' == '1'), isFalse);
      expect((null ?? '0') == '1', isFalse);
    });
  });

  group('buildDueReminderMessage 到期题目 + 多邻国风提醒', () {
    test('有到期题目 + 有连胜：标题与正文列出到期题库、示例题干与连胜催促', () {
      final msg = ReminderService.buildDueReminderMessage(
        dueTotal: 12,
        dueBanks: const [
          DueBankCount(name: '医学免疫学', count: 8),
          DueBankCount(name: '病理生理学', count: 4),
        ],
        sampleTitles: const ['机体在初次免疫应答中最早产生的抗体是？', '休克早期微循环变化特点'],
        streakWithToday: 7,
        streakWithoutToday: 6,
        date: DateTime(2026, 12, 5),
      );
      expect(msg.title, contains('12'));
      expect(msg.body, contains('《医学免疫学》8题'));
      expect(msg.body, contains('《病理生理学》4题'));
      expect(msg.body, contains('机体在初次免疫应答中最早产生的抗体是？'));
      expect(msg.bigText, contains('1. 机体在初次免疫应答中最早产生的抗体是？'));
      expect(msg.bigText, contains('2. 休克早期微循环变化特点'));
      expect(msg.summaryText, contains('12'));
      expect(msg.summaryText, contains('7'));
    });

    test('超过 3 个题库到期时折叠显示前 3 个并标注总数', () {
      final msg = ReminderService.buildDueReminderMessage(
        dueTotal: 20,
        dueBanks: const [
          DueBankCount(name: '免疫学', count: 8),
          DueBankCount(name: '病理学', count: 6),
          DueBankCount(name: '药理学', count: 4),
          DueBankCount(name: '生理学', count: 2),
        ],
        sampleTitles: const ['示例题'],
        streakWithToday: 0,
        streakWithoutToday: 0,
        date: DateTime(2026, 12, 6),
      );
      expect(msg.body, contains('《免疫学》8题'));
      expect(msg.body, contains('《药理学》4题'));
      expect(msg.body, contains('等 4 个题库'));
      expect(msg.body, isNot(contains('《生理学》')));
    });

    test('今日无到期题但有连胜：提示复习队列清空并保住连胜', () {
      final msg = ReminderService.buildDueReminderMessage(
        dueTotal: 0,
        dueBanks: const [],
        sampleTitles: const [],
        streakWithToday: 0,
        streakWithoutToday: 5,
        date: DateTime(2026, 12, 5),
      );
      expect(msg.title, contains('5'));
      expect(msg.body, contains('5'));
      expect(msg.summaryText, contains('5'));
    });

    test('今日无到期题且无连胜：多邻国风热身开局文案', () {
      final msg = ReminderService.buildDueReminderMessage(
        dueTotal: 0,
        dueBanks: const [],
        sampleTitles: const [],
        streakWithToday: 0,
        streakWithoutToday: 0,
        date: DateTime(2026, 12, 5),
      );
      expect(msg.title, isNotEmpty);
      expect(msg.body, isNotEmpty);
      expect(msg.bigText, equals(msg.body));
    });
  });

  group('DatabaseService.getDueReminderSummary 查询今日到期题目摘要', () {
    test('按题库汇总到期数并返回最早到期的题干预览（剔除图片占位）', () async {
      await DatabaseService.instance.close();
      final tmp = Directory.systemTemp.createTempSync('mj_due_reminder_');
      DatabaseService.overrideDbPath = '${tmp.path}/due.db';
      addTearDown(() async {
        await DatabaseService.instance.close();
        DatabaseService.overrideDbPath = null;
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final db = await DatabaseService.instance.database;
      final now = DateTime(2026, 12, 5, 20, 0);
      final b1 = await db.insert('question_banks', {
        'name': '免疫学',
        'created_at': now.toIso8601String(),
      });
      final b2 = await db.insert('question_banks', {
        'name': '生理学',
        'created_at': now.toIso8601String(),
      });

      Future<int> addQ(int bankId, String title, DateTime nextReview) async {
        final qid = await db.insert('questions', {
          'bank_id': bankId,
          'title': title,
          'options': '[]',
          'correct_answer': 'A',
          'question_type': 'single_choice',
          'created_at': now.toIso8601String(),
        });
        final card = FSRSCardState(
          questionId: qid,
          stability: 1,
          difficulty: 5,
          reviewCount: 1,
          lastReviewAt: now.subtract(const Duration(days: 1)),
          nextReviewAt: nextReview,
        );
        await DatabaseService.instance.upsertFSRSCard(card);
        return qid;
      }

      await addQ(b1, '{{img:0}} 初次免疫应答最早出现的抗体是？', now.subtract(const Duration(hours: 2)));
      await addQ(b1, '能通过胎盘的免疫球蛋白是？', now.subtract(const Duration(minutes: 10)));
      await addQ(b2, '静息电位主要取决于哪种离子平衡电位？', now.subtract(const Duration(hours: 1)));
      // 明天才到期：不应计入今天
      await addQ(b2, '明天才到期的题目', now.add(const Duration(days: 1)));

      final summary = await DatabaseService.instance.getDueReminderSummary(asOf: now);
      expect(summary['total'], 3);
      final banks = summary['banks'] as List<Map<String, dynamic>>;
      expect(banks.length, 2);
      expect(banks[0]['name'], '免疫学');
      expect(banks[0]['count'], 2);
      expect(banks[1]['name'], '生理学');
      expect(banks[1]['count'], 1);

      final samples = summary['samples'] as List<String>;
      expect(samples.length, 3);
      expect(samples.first, contains('[图]'));
      expect(samples.first, isNot(contains('{{img:0}}')));
    });
  });
}
