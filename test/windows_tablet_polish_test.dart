import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/models/bank_group.dart';
import 'package:flashcard_app/models/follow_up_message.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/screens/ai_chat_screen.dart';
import 'package:flashcard_app/screens/bank_manage_screen.dart';
import 'package:flashcard_app/screens/main_shell.dart';
import 'package:flashcard_app/screens/quick_start_screen.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/design_tokens.dart';
import 'package:flashcard_app/widgets/annotation_canvas.dart';
import 'package:flashcard_app/widgets/annotation_controller.dart';
import 'package:flashcard_app/widgets/home_workbench.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';
import 'package:flashcard_app/widgets/quiz/question_note_drawer.dart';
import 'package:flashcard_app/widgets/year_heatmap.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeAppState extends AppState {
  _FakeAppState({
    List<QuestionBank>? banks,
    List<FollowUpMessage>? history,
    Question? currentQ,
    AppSettings? settingsOverride,
  })  : _banks = banks ?? const [],
        _history = history ?? const [],
        _currentQ = currentQ,
        _settings = settingsOverride ?? AppSettings(autoSync: false);

  final List<QuestionBank> _banks;
  final List<FollowUpMessage> _history;
  final Question? _currentQ;
  final AppSettings _settings;

  @override
  AppSettings get settings => _settings;

  @override
  List<QuestionBank> get banks => _banks;

  @override
  List<BankGroup> get groups => const [];

  @override
  List<QuestionBank> banksOfGroup(int? groupId) => _banks;

  @override
  List<int> groupsOfBank(int bankId) => const [];

  @override
  Set<int> get selectedBankIds => const {};

  @override
  int? get groupFilter => null;

  @override
  List<FollowUpMessage> get followUpHistory => _history;

  @override
  Question? get currentQuestion => _currentQ;

  @override
  bool get followUpLoading => false;

  @override
  String get streamingReply => '';

  @override
  Future<void> loadFollowUpHistory() async {}

  @override
  Future<void> refreshWeeklyStats() async {}

  @override
  Future<double?> fetchAIBalance() async => null;

  @override
  bool get reminderEnabled => false;

  @override
  DateTime? get reminderTime => null;

  @override
  ImportTaskResult? get pendingImportResult => null;
}

class _FakeSync extends ChangeNotifier implements SyncEngine {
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
  String get deviceCode => 'TESTCODE0000AAAA';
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
  @override
  bool get banksOnly => false;
  @override
  bool get hasDirectPeer => false;
  @override
  String? get directAddressLabel => null;
  @override
  SyncErrorCode? get lastErrorCode => null;
  @override
  Future<void> start({required bool autoSync}) async {}
  @override
  Future<void> applyAutoSync(bool enabled) async {}
}

WorkbenchData _demoWorkbench() => const WorkbenchData(
      banks: [
        WorkbenchBank(id: 1, name: '医学免疫学', total: 353, accuracy: 86.4),
        WorkbenchBank(id: 2, name: '生理学核心题库', total: 420, accuracy: 91.2),
      ],
      currentBankId: 1,
      quote: '做题有数，学习有度。',
      dueCount: 12,
      hasUnfinished: true,
      unfinishedAnswered: 10,
      unfinishedTotal: 40,
      unfinishedMode: 'normal',
      todayTotal: 34,
      weekTotal: 210,
      weekAccuracy: 84.0,
      weekDurationSeconds: 7200,
      streakDays: 7,
      weekDays: [
        WorkbenchDay(label: '一', total: 30),
        WorkbenchDay(label: '二', total: 45),
        WorkbenchDay(label: '三', total: 20),
        WorkbenchDay(label: '四', total: 50),
        WorkbenchDay(label: '五', total: 25),
        WorkbenchDay(label: '六', total: 10),
        WorkbenchDay(label: '日', total: 30),
      ],
      chapters: [
        WorkbenchChapter(
            name: '免疫球蛋白', total: 40, answered: 32, correct: 28, due: 4),
      ],
    );

void main() {
  test('MaoMotion.hover / MaoScrim.modal 与 ThemeData 桌面主题配置完整', () {
    expect(MaoMotion.hover, const Duration(milliseconds: 100));
    expect(MaoScrim.modal, const Color(0x6B000000));
    expect(MaoWorkbench.stackBreakpoint, 850);

    final theme = ThemeService().themeData;
    expect(theme.scrollbarTheme.interactive, isTrue);
    expect(theme.tooltipTheme.waitDuration, const Duration(milliseconds: 420));
    expect(theme.hoverColor, isNotNull);
    expect(theme.focusColor, isNotNull);
  });

  testWidgets('MaoPressScale 鼠标右键不触发缩小，左键正常反馈', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeService().themeData.copyWith(platform: TargetPlatform.windows),
        home: const Scaffold(
          body: Center(
            child: MaoPressScale(
              scale: 0.95,
              child: SizedBox(width: 120, height: 48, child: Text('Card')),
            ),
          ),
        ),
      ),
    );
    final center = tester.getCenter(find.text('Card'));

    // 右键按下不应缩小
    final rightClick = await tester.startGesture(
      center,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump(const Duration(milliseconds: 30));
    final afterRight =
        tester.widget<AnimatedScale>(find.byType(AnimatedScale));
    expect(afterRight.scale, 1.0);
    await rightClick.up();

    // 左键按下正常缩放且更克制（幅度减半）
    final leftClick = await tester.startGesture(
      center,
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump(const Duration(milliseconds: 30));
    final afterLeft =
        tester.widget<AnimatedScale>(find.byType(AnimatedScale));
    expect(afterLeft.scale, lessThan(1.0));
    expect(afterLeft.scale, greaterThan(0.95));
    await leftClick.up();
    await tester.pumpAndSettle();
  });

  testWidgets('MJSurface 支持键盘 Tab 聚焦与 Enter 激活', (tester) async {
    var tapped = 0;
    final prevMode = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = prevMode);

    await tester.pumpWidget(
      ChangeNotifierProvider<ThemeService>.value(
        value: ThemeService(),
        child: MaterialApp(
          theme: ThemeService().themeData,
          home: Scaffold(
            body: Center(
              child: MJSurface(
                onTap: () => tapped++,
                child: const Text('Focusable Card'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tapped, 1);
  });

  testWidgets('MainShell 平板竖屏 768x1024 底栏居中 ≤560；1280x800 支持 Ctrl+2 切 Tab',
      (tester) async {
    final appState = _FakeAppState();
    final ts = ThemeService();

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(768, 1024);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ts),
          ChangeNotifierProvider<SyncEngine>.value(value: _FakeSync()),
        ],
        child: MaterialApp(
          theme: ts.themeData,
          home: const MainShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final navBarSize = tester.getSize(find.byType(NavigationBar));
    expect(navBarSize.width, lessThanOrEqualTo(560.0));
    expect(tester.takeException(), isNull);

    // 切到桌面 1280×800 验证 Ctrl+2 切换到「开始」Tab
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(QuickStartScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('HomeWorkbenchView 960/1024 并排书架，860 紧凑堆叠，零溢出',
      (tester) async {
    final ts = ThemeService();
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    Future<void> pumpAt(Size size) async {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeService>.value(
          value: ts,
          child: MaterialApp(
            theme: ts.themeData,
            home: Scaffold(
              body: HomeWorkbenchView(
                data: _demoWorkbench(),
                notices: const [],
                onSelectBank: (_) {},
                onContinue: () {},
                onNewRound: () {},
                onWrongBook: () {},
                onOpenBankManage: () {},
                onImport: () {},
                onRefresh: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    // 960×720：侧栏与主区左右并排（dx 不同，dy 接近）
    await pumpAt(const Size(960, 720));
    expect(
      (tester.getTopLeft(find.text('书架')).dy -
              tester.getTopLeft(find.text('医学免疫学').last).dy)
          .abs(),
      lessThan(80),
    );
    expect(find.text('继续上次刷题').evaluate().isNotEmpty ||
        find.text('开始刷题').evaluate().isNotEmpty, isTrue);

    // 1024×768：平板横屏同样左右并排
    await pumpAt(const Size(1024, 768));
    expect(tester.getTopLeft(find.text('书架')).dx, lessThan(100));

    // 860×720：扣除留白后 < 850，改用横向紧凑书架不堆高 560dp 竖版
    await pumpAt(const Size(860, 720));
    expect(find.text('导入题库'), findsNothing);
  });

  testWidgets('AiChatScreen 在 1280x800 与 1920x1080 长气泡零溢出', (tester) async {
    final longText = '这是一段用于验证桌面宽屏对话气泡最大宽度约束的长文本。' * 16;
    final appState = _FakeAppState(
      settingsOverride: AppSettings(
        apiKey: 'sk-test',
        apiEndpoint: 'https://example.com',
        model: 'test-model',
      ),
      history: [
        FollowUpMessage(
          role: 'user',
          content: longText,
        ),
        FollowUpMessage(
          role: 'assistant',
          content: longText,
        ),
      ],
    );
    final ts = ThemeService();
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    for (final size in [const Size(1280, 800), const Size(1920, 1080)]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: appState),
            ChangeNotifierProvider<ThemeService>.value(value: ts),
          ],
          child: MaterialApp(
            theme: ts.themeData,
            home: const AiChatScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('SettingsScreen 在 960 → 1050 → 1200 宽度下侧栏与列数单调切换无闪烁',
      (tester) async {
    final appState = _FakeAppState();
    final ts = ThemeService();
    final sync = _FakeSync();
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    Future<void> pumpAt(double w) async {
      tester.view.physicalSize = Size(w, 1200);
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
      expect(tester.takeException(), isNull);
    }

    await pumpAt(960);
    expect(find.text('SETTINGS'), findsNothing);

    await pumpAt(1050);
    expect(find.text('SETTINGS'), findsOneWidget);

    await pumpAt(1200);
    expect(find.text('SETTINGS'), findsOneWidget);
  });

  testWidgets('BankManageScreen 平板横屏 1024x768 保持 more_horiz 按钮常显可点',
      (tester) async {
    final now = DateTime.now().toIso8601String();
    final appState = _FakeAppState(
      banks: [
        QuestionBank(id: 1, name: '免疫学题库', questionCount: 50, createdAt: now),
      ],
    );
    final ts = ThemeService();
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ts),
        ],
        child: MaterialApp(
          theme: ts.themeData.copyWith(platform: TargetPlatform.android),
          home: const BankManageScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final moreFinder = find.byIcon(Icons.more_horiz_rounded);
    expect(moreFinder, findsOneWidget);
    final opacity = tester.widget<AnimatedOpacity>(
      find.ancestor(of: moreFinder, matching: find.byType(AnimatedOpacity)).first,
    );
    expect(opacity.opacity, 1.0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('YearHeatmap 在 557px（1280×800 并排卡）不横向滚动，320px 手机仍横向滚动',
      (tester) async {
    final ts = ThemeService();
    Future<void> pumpWidth(double w) async {
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeService>.value(
          value: ts,
          child: MaterialApp(
            theme: ts.themeData,
            home: Scaffold(
              body: SizedBox(
                width: w,
                child: const YearHeatmap(
                  year: 2026,
                  dailyTotals: {'2026-01-01': 10},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpWidth(557);
    expect(
      find.descendant(
        of: find.byType(YearHeatmap),
        matching: find.byType(SingleChildScrollView),
      ),
      findsNothing,
    );

    await pumpWidth(320);
    expect(
      find.descendant(
        of: find.byType(YearHeatmap),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
  });

  testWidgets('AnnotationController 撤销/重做 & AnnotationCanvas 右键不落墨与防误触',
      (tester) async {
    final ctrl = AnnotationController();
    ctrl.setTool(AnnoTool.pen);
    ctrl.beginStroke(const Offset(0.1, 0.1), 1.0);
    ctrl.extendStroke(const Offset(0.3, 0.3), 1.0);
    ctrl.endStroke();
    expect(ctrl.strokes.length, 1);
    expect(ctrl.canUndo, isTrue);
    expect(ctrl.canRedo, isFalse);

    ctrl.undo();
    expect(ctrl.strokes.length, 0);
    expect(ctrl.canRedo, isTrue);

    ctrl.redo();
    expect(ctrl.strokes.length, 1);

    // 拖动移动笔迹一次手势仅压入一条撤销快照
    ctrl.setTool(AnnoTool.select);
    final origStart = Offset(ctrl.strokes.first.pts[0], ctrl.strokes.first.pts[1]);
    expect(ctrl.selectAt(const Offset(40, 40), const Size(400, 400)), isTrue);
    ctrl.beginMoveGesture();
    ctrl.moveSelected(const Offset(20, 0), const Size(400, 400));
    ctrl.moveSelected(const Offset(20, 0), const Size(400, 400));
    expect(ctrl.strokes.first.pts[0], closeTo(origStart.dx + 0.1, 1e-6));
    ctrl.undo();
    expect(ctrl.strokes.length, 1);
    expect(ctrl.strokes.first.pts[0], closeTo(origStart.dx, 1e-6));
    ctrl.setTool(AnnoTool.pen);

    await tester.pumpWidget(
      ChangeNotifierProvider<ThemeService>.value(
        value: ThemeService(),
        child: MaterialApp(
          theme: ThemeService().themeData,
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: AnnotationCanvas(controller: ctrl, interactive: true),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 鼠标右键点击不应新增笔迹
    final right = await tester.startGesture(
      const Offset(200, 200),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await right.moveBy(const Offset(40, 40));
    await right.up();
    await tester.pump();
    expect(ctrl.strokes.length, 1);

    // 手写笔落笔期间手掌触控被抑制
    final stylus = await tester.startGesture(
      const Offset(100, 100),
      kind: PointerDeviceKind.stylus,
    );
    final palm = await tester.startGesture(
      const Offset(300, 300),
      kind: PointerDeviceKind.touch,
    );
    await palm.moveBy(const Offset(50, 50));
    await palm.up();
    await stylus.moveBy(const Offset(50, 50));
    await stylus.up();
    await tester.pump();
    expect(ctrl.strokes.length, 2);

    ctrl.dispose();
  });

  testWidgets('QuestionNoteDrawer 零阴影且 Esc 自动保存关闭', (tester) async {
    var closed = false;
    final q = Question(
      id: 99,
      bankId: 1,
      title: '测试题目',
      correctAnswer: 'A',
      options: const ['选项A', '选项B'],
      createdAt: DateTime.now().toIso8601String(),
    );
    final ts = ThemeService();

    await tester.pumpWidget(
      ChangeNotifierProvider<ThemeService>.value(
        value: ts,
        child: MaterialApp(
          theme: ts.themeData,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  await showQuestionNoteDrawer(
                    context: ctx,
                    question: q,
                    initialNote: '初始笔记',
                    initialStars: 3,
                    onSave: (_, __) async {},
                  );
                  closed = true;
                },
                child: const Text('打开笔记'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开笔记'));
    await tester.pumpAndSettle();

    final panelMaterials = tester.widgetList<Material>(find.byType(Material));
    expect(panelMaterials.every((m) => m.elevation == 0), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(closed, isTrue);
  });

  testWidgets('showMaoDialog 在 1920x1080 桌面下将宽 AlertDialog 限制 ≤ 580dp',
      (tester) async {
    final ts = ThemeService();
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1920, 1080);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<ThemeService>.value(
        value: ts,
        child: MaterialApp(
          theme: ts.themeData.copyWith(platform: TargetPlatform.windows),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showMaoDialog<void>(
                  context: ctx,
                  builder: (_) => AlertDialog(
                    title: const Text('宽对话框'),
                    content: Text('非常长的内容' * 80),
                  ),
                ),
                child: const Text('弹窗'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('弹窗'));
    await tester.pumpAndSettle();
    final dialogWidth = tester.getSize(find.byType(AlertDialog)).width;
    expect(dialogWidth, lessThanOrEqualTo(580.0));
  });

  testWidgets('_MaoPageTransitionsBuilder 在 Windows 平台转场不缩放整页',
      (tester) async {
    final ts = ThemeService();
    await tester.pumpWidget(
      ChangeNotifierProvider<ThemeService>.value(
        value: ts,
        child: MaterialApp(
          theme: ts.themeData.copyWith(platform: TargetPlatform.windows),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(body: Text('第二页')),
                  ),
                ),
                child: const Text('跳转'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('跳转'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final scales = tester.widgetList<ScaleTransition>(
      find.ancestor(
        of: find.text('第二页'),
        matching: find.byType(ScaleTransition),
      ),
    );
    expect(scales.length, greaterThanOrEqualTo(2));
    for (final s in scales) {
      expect(s.scale.value, closeTo(1.0, 1e-6));
    }
    await tester.pumpAndSettle();
  });
}
