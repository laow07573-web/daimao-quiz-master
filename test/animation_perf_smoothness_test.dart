import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/screens/main_shell.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/screens/stats_tab.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/stats_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/design_tokens.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flashcard_app/widgets/kit/telemetry_kit.dart';
import 'package:flashcard_app/widgets/quiz/question_note_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _PerfFakeAppState extends AppState {
  int statsRevisionBumpCount = 0;

  @override
  AppSettings get settings => AppSettings(autoSync: false);

  @override
  List<QuestionBank> get banks => const [];

  @override
  Set<int> get selectedBankIds => const {};

  @override
  ImportTaskResult? get pendingImportResult => null;

  @override
  bool get vacationModeEnabled => false;

  @override
  bool get reminderEnabled => false;

  @override
  DateTime? get reminderTime => null;

  @override
  Future<double?> fetchAIBalance() async => null;

  @override
  Future<int> getUntaggedQuestionCount() async => 0;

  @override
  Future<Map<String, int>> getYearlyTotals() async => const {};

  @override
  Future<int> getStreakDays() async => 0;

  @override
  Future<PeriodStats> getPeriodStats(String period) async => PeriodStats(
        totalQuestions: 0,
        accuracy: 0,
        totalDurationSeconds: 0,
      );

  @override
  Future<int> getPeriodLongestStreak(String period) async => 0;

  @override
  Future<List<Map<String, dynamic>>> getTrendData({int days = 30}) async =>
      const [];

  @override
  Future<List<BankAccuracy>> getBankAccuracies() async => const [];

  @override
  Future<List<Map<String, dynamic>>> getAccuracyByKnowledgePoint(
          {Set<int>? bankIds}) async =>
      const [];

  @override
  Future<List<Map<String, dynamic>>> getErrorBookStats() async => const [];

  @override
  Future<void> refreshWeeklyStats() async {
    statsRevisionBumpCount++;
  }
}

class _PerfFakeSync extends ChangeNotifier implements SyncEngine {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  bool get syncing => false;
  @override
  String get statusMessage => '';
  @override
  DateTime? get lastSyncAt => null;
  @override
  List<DiscoveredPeer> get peers => const [];
  @override
  bool get started => false;
  @override
  String get deviceCode => 'PERF0000TEST0001';
  @override
  String get peerCode => '';
  @override
  bool get paired => false;
  @override
  String get tempCode => '';
  @override
  DateTime? get tempExpiry => null;
  @override
  bool get tempCodeAlive => false;
}

Widget _wrap(Widget child, {ThemeService? ts}) {
  final service = ts ?? ThemeService();
  return ChangeNotifierProvider<ThemeService>.value(
    value: service,
    child: MaterialApp(
      theme: service.themeData,
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  group('Mao Motion 4.2 · 零卡顿动画回归', () {
    test('fluidOut 软化起速避免首帧掉帧瞬移感，且严格单调', () {
      expect(MaoMotion.fluidOut.transform(0.0), closeTo(0.0, 1e-6));
      expect(MaoMotion.fluidOut.transform(1.0), closeTo(1.0, 1e-6));
      expect(MaoMotion.fluidOut.transform(0.1), lessThan(0.55));
      var prev = 0.0;
      for (var i = 1; i <= 100; i++) {
        final v = MaoMotion.fluidOut.transform(i / 100);
        expect(v, greaterThanOrEqualTo(prev - 1e-6));
        prev = v;
      }
    });

    testWidgets('静态 MJSurface / 禁用 MaoPressScale / 超限 stagger / 空闲 MaoShake 零多余动画节点',
        (tester) async {
      await tester.pumpWidget(
        _wrap(
          const Column(
            children: [
              MJSurface(child: Text('静态面板')),
              MaoPressScale(enabled: false, child: Text('静态按压')),
              MaoStaggeredEntrance(
                index: MaoMotion.staggerMax,
                child: Text('超限条目'),
              ),
              MaoShake(shakeKey: null, child: Text('空闲震动')),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AnimatedContainer), findsNothing);
      expect(find.byType(AnimatedScale), findsNothing);
      expect(
        find.descendant(
          of: find.byType(MaoStaggeredEntrance),
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(MaoShake),
          matching: find.byType(AnimatedBuilder),
        ),
        findsNothing,
      );
    });

    testWidgets('MJSwitchFade 首帧透明度即为 1.0，切换 switchKey 时重播', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const MJSwitchFade(switchKey: 'a', child: Text('内容 A')),
        ),
      );
      final initialFade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(MJSwitchFade),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(initialFade.opacity.value, closeTo(1.0, 1e-6));

      await tester.pumpWidget(
        _wrap(
          const MJSwitchFade(switchKey: 'b', child: Text('内容 B')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final swappingFade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(MJSwitchFade),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(swappingFade.opacity.value, lessThan(1.0));
      await tester.pumpAndSettle();
      expect(swappingFade.opacity.value, closeTo(1.0, 1e-6));
    });

    testWidgets('MJCollapse 收起时不挂载子组件，展开后挂载，收起结束后卸载', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const MJCollapse(expanded: false, child: Text('折叠内容')),
        ),
      );
      expect(find.text('折叠内容'), findsNothing);

      await tester.pumpWidget(
        _wrap(
          const MJCollapse(expanded: true, child: Text('折叠内容')),
        ),
      );
      await tester.pump();
      expect(find.text('折叠内容'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('折叠内容'), findsOneWidget);

      await tester.pumpWidget(
        _wrap(
          const MJCollapse(expanded: false, child: Text('折叠内容')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('折叠内容'), findsNothing);
    });

    testWidgets('MainShell 懒挂载 Tab 且切回首页不触发 statsRevision/refreshWeeklyStats',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = _PerfFakeAppState();
      final ts = ThemeService();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: appState),
            ChangeNotifierProvider<ThemeService>.value(value: ts),
          ],
          child: MaterialApp(
            theme: ts.themeData,
            home: const MainShell(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 首屏只挂载首页，StatsTab 尚未构建
      expect(find.byType(StatsTab, skipOffstage: false), findsNothing);

      // 切到统计页后懒挂载
      await tester.tap(find.text('统计'));
      await tester.pumpAndSettle();
      expect(find.byType(StatsTab, skipOffstage: false), findsOneWidget);

      // 切回书架（Tab 0）不调用 refreshWeeklyStats / 不递增版本
      final before = appState.statsRevisionBumpCount;
      await tester.tap(find.text('书架'));
      await tester.pumpAndSettle();
      expect(appState.statsRevisionBumpCount, equals(before));
    });

    testWidgets('TelemetryDotBarChart 零嵌套 AnimatedContainer', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const TelemetryDotBarChart(
            labels: ['一', '二', '三', '四', '五', '六', '日'],
            values: [10, 20, 30, 0, 50, 15, 40],
            todayIndex: 6,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AnimatedContainer), findsNothing);
    });

    testWidgets('QuestionNoteDrawer 首帧 TextField 不开启 autofocus 抢键盘', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final q = Question(
        id: 1,
        bankId: 1,
        questionType: 'single_choice',
        title: '测试题目',
        options: const ['A. 1', 'B. 2'],
        correctAnswer: 'A',
        createdAt: '2026-01-01T00:00:00',
      );
      final ts = ThemeService();
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeService>.value(
          value: ts,
          child: MaterialApp(
            theme: ts.themeData,
            home: Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () {
                    showQuestionNoteDrawer(
                      context: ctx,
                      question: q,
                      initialNote: '',
                      onSave: (_, __) async {},
                    );
                  },
                  child: const Text('打开笔记'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开笔记'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final tf = tester.widget<TextField>(find.byType(TextField));
      expect(tf.autofocus, isFalse);
      await tester.pumpAndSettle();
    });

    testWidgets('SettingsScreen 输入文字时局部更新 PopScope 不重建其他无关子树', (tester) async {
      final appState = _PerfFakeAppState();
      final ts = ThemeService();
      final sync = _PerfFakeSync();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: appState),
            ChangeNotifierProvider<ThemeService>.value(value: ts),
            ChangeNotifierProvider<SyncEngine>.value(value: sync),
          ],
          child: MaterialApp(
            theme: ts.themeData,
            home: const SettingsScreen(group: SettingsGroup.ai),
          ),
        ),
      );
      await tester.pumpAndSettle();

      PopScope popScope() => tester.widget<PopScope>(
            find.byWidgetPredicate((w) => w is PopScope),
          );
      expect(popScope().canPop, isTrue);

      final fields = find.byType(TextField);
      expect(fields, findsWidgets);
      await tester.enterText(fields.first, 'sk-test-dirty-key');
      await tester.pump();

      expect(popScope().canPop, isFalse);
      // 分组隔离：AI 分组不构造外观/同步卡片
      expect(find.text('主题外观'), findsNothing);
      expect(find.text('局域网同步'), findsNothing);
    });

    test('MathTextRenderer.buildInlineSpans 相同参数命中 LRU 缓存返回同一列表', () {
      const style = TextStyle(fontSize: 14);
      final first = MathTextRenderer.buildInlineSpans(r'设 $x^2 + y^2 = 1$', style);
      final second = MathTextRenderer.buildInlineSpans(r'设 $x^2 + y^2 = 1$', style);
      expect(identical(first, second), isTrue);
    });
  });
}
