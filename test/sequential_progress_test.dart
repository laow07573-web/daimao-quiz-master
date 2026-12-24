import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';

/// 代码审查回归：循序渐进「上次停在第 N 题」不能被其它模式的刷题覆盖。
void main() {
  setUp(() async {
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath = '${dir.path}/flashcard_app/test_sequential_progress.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  Future<int> seedBank(String name, int count) async {
    final db = DatabaseService.instance;
    final now = DateTime.now().toIso8601String();
    final bankId =
        await db.insertBank(QuestionBank(name: name, createdAt: now));
    await db.insertQuestions([
      for (var i = 1; i <= count; i++)
        Question(
          bankId: bankId,
          title: '$name-题$i',
          correctAnswer: 'A',
          options: const ['A', 'B', 'C'],
          createdAt: now,
        ),
    ]);
    return bankId;
  }

  /// 进度是 unawaited 写入的，轮询到期望值再断言，避免和 DB 线程抢跑。
  Future<int?> waitResumePoint(AppState s, int bankId, int expected) async {
    for (var i = 0; i < 100; i++) {
      final v = await s.getSequentialResumePoint(bankId);
      if (v == expected) return v;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return s.getSequentialResumePoint(bankId);
  }

  test('刷完循序渐进后切到普通刷题，不会覆盖「上次停在第几题」', () async {
    final bankA = await seedBank('循序渐进', 10);
    final bankB = await seedBank('普通', 10);
    final appState = AppState();

    // 循序渐进刷 5–9：跳到区间第 3 题 → 上次停在第 7 题
    await appState.startSequentialQuiz(bankId: bankA, from: 5, to: 9);
    appState.jumpToQuestion(2);
    expect(await waitResumePoint(appState, bankA, 7), 7,
        reason: '循序渐进会话内要正常记录进度');

    // 同一个 AppState 再刷另一题库（single 模式）：不能用旧区间写进度
    appState.toggleBankSelection(bankB);
    await appState.startQuiz();
    appState.jumpToQuestion(3);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await appState.getSequentialResumePoint(bankA), 7,
        reason: '普通刷题不应写循序渐进的进度（旧实现会写成 5+3=8）');
  });
}
