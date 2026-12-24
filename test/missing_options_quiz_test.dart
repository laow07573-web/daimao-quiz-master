import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/screens/quiz_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/theme_service.dart';

/// P2-5 回归：AI/导入产生「单选题但没解析出选项」的死题时，刷题页不能
/// 渲染一片空白（用户既选不了也交不了）。必须给出缺选项提示 + 编辑入口，
/// 且此路径不得出现任何提交按钮。
void main() {
  setUp(() async {
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath =
        '${dir.path}/flashcard_app/test_missing_options_${DateTime.now().millisecondsSinceEpoch}_${DateTime.now().microsecond}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    DatabaseService.overrideDbPath = null;
  });

  Widget host(AppState appState, Widget child) => MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
        ],
        child: MaterialApp(theme: ThemeService().themeData, home: child),
      );

  Future<void> settleFrames(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)));
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('单选题缺选项：显示缺选项提示 + 编辑入口，无提交按钮', (tester) async {
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final appState = AppState();
    await tester.runAsync(() async {
      await appState.init();
      final now = DateTime.now().toIso8601String();
      final bankId = await DatabaseService.instance
          .insertBank(QuestionBank(name: '缺选项题库', createdAt: now));
      await DatabaseService.instance.insertQuestions([
        Question(
          bankId: bankId,
          title: '以下哪项是细菌的特殊结构？',
          options: const [],
          correctAnswer: 'A',
          questionType: 'single_choice',
          createdAt: now,
        ),
      ]);
      appState.toggleBankSelection(bankId);
      await appState.startQuiz();
    });

    await tester.pumpWidget(host(appState, const QuizScreen()));
    await settleFrames(tester);

    expect(find.text('本题缺少选项（原文可能没解析出选项）'), findsOneWidget);
    expect(find.text('编辑本题'), findsOneWidget);
    // 无从选择，也不能有任何提交入口（多选确认按钮同样不许出现）
    expect(find.textContaining('确认提交'), findsNothing);
    expect(find.widgetWithText(ElevatedButton, '提交答案'), findsNothing);

    // 收尾：卸载树 + 冲刷定时器后关闭 DB
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 2; i++) {
      await tester.pump(const Duration(seconds: 12));
    }
    await tester.runAsync(() => DatabaseService.instance.close());
  });
}
