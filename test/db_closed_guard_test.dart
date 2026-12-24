import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/screens/home_screen.dart';
import 'package:flashcard_app/screens/quick_start_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/stats_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/widgets/kit/mj_kit.dart';

/// 「已关库竞态」的**永久**回归网（把 t16 / t19 的临时探针固化下来）。
///
/// 背景：页面在首帧后发起 fire-and-forget 的异步查询，返回时页面可能已销毁、
/// 库可能已关闭。2026-10-14 全量测试满负载下就咬过一次——
/// `SqfliteFfiException: This database has already been closed` 打到了未捕获
/// zone（`test/dpi_stats_test.dart` 的 post-test 异步异常）。修法固定为同一套：
/// **只对 `DatabaseService.isDatabaseClosedError(e)` 静默归零；其余异常一律
/// `Error.throwWithStackTrace` 原样上抛**，且 await 前后各有一道 `mounted`。
///
/// 本文件覆盖三处（对应用户实际会碰到的三条路径）：
///
/// | 层 | 位置 | 已关库时 | 真错误时 |
/// |---|---|---|---|
/// | 库层 | `DatabaseService.getLatestUnfinishedSession`（t16） | 返回 null | 照旧上抛 |
/// | 页面层 | `QuickStartScreen._loadUnfinished`（t16） | 不逃逸到 zone | 逃逸到 zone |
/// | 页面层 | `HomeScreen._loadWeeklyData` / `_resumeQuiz`（t19） | 不逃逸、页面照常渲染、点续刷不跳页 | 逃逸到 zone、不跳页 |
///
/// **每个「守卫生效」的正向断言都配一条反向断言**，避免守卫退化成「全部吞掉」
/// 也照样全绿——t19 发现的正是这种回归（`_loadWeeklyData` 的 `catch (_)`
/// 把真错误一起吞了，表现为「首页数据静默不对」）。反向断言断言的是
/// **错误确实逃逸到 zone**（而不是"页面没崩就算过"）：只要又吞回去，
/// 列表就是空的，用例立刻红。
///
/// 三个实现细节（都是踩过的坑，别改回去）：
/// 1. 「库已关闭」的异常必须**真实捕获**（关掉底层句柄后再查一次），不能手搓
///    错误字符串——判据走的是 sqflite 官方的 `isDatabaseClosedError()`。
/// 2. 真实捕获必须发生在 `testWidgets` 之外（本文件放在 `setUpAll`）。
///    `testWidgets` 跑在 FakeAsync 里，真实 sqflite(FFI isolate) I/O 的 await
///    永远不会完成，用例会挂到 10 分钟超时——第一版就是栽在这里。
/// 3. 断言「错误逃逸」必须自建 zone（`captureZoneEscapes` 里的
///    `runZonedGuarded`）。flutter_test 对这类未捕获异步错误的处理是**立刻把测试
///    判失败并消费掉异常**，所以 `takeException()` 拿不到它；详情见该函数注释。
///
/// 生产代码未做任何改动。
void main() {
  /// 真实捕获的两个异常，供页面层用例使用（页面用例因此零真实 I/O）。
  late DatabaseException realClosedDbError;
  late DatabaseException realMissingTableError;

  /// 跑一个「本应抛 DatabaseException」的动作并返回那个异常。
  Future<DatabaseException> captureDatabaseException(
      Future<void> Function() action) async {
    try {
      await action();
    } on DatabaseException catch (e) {
      return e;
    }
    fail('该动作本应抛 DatabaseException，但它正常返回了');
  }

  /// 页面已挂载后稳定若干帧（首帧后的 addPostFrameCallback 才有机会跑）。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// 在**自有 zone** 里跑一段「驱动页面的 pump」，把逃逸到 zone 的未捕获异步
  /// 错误抓下来。
  ///
  /// 为什么必须自建 zone（两个页面都一样）：页面的断点续刷 / 周数据加载都是
  /// fire-and-forget，它们用 `Error.throwWithStackTrace` 上抛的错误会走
  /// `Zone.handleUncaughtError`；而 flutter_test 对这类错误的处理是**立刻把测试
  /// 判失败**（binding.dart `handleUncaughtError` → `FlutterError.reportError
  /// ('running a test')` → 消费掉 `_pendingExceptionDetails` 并结束测试），所以
  /// `takeException()` 拿不到它，也没法「边断言错误确实上抛、边保持绿灯」。
  /// 放进 `runZonedGuarded` 后错误先落到本 zone 的 handler：
  /// 「守卫生效」的用例断言这个列表为空，「真错误上抛」的用例断言里面就是它。
  /// 两种断言共用同一机制，互为对照——**只要页面把真错误吞回去（t19 那类
  /// `catch (_)` 回归），断言非空的用例立刻红**。
  Future<List<Object>> captureZoneEscapes(Future<void> Function() drive) async {
    final escaped = <Object>[];
    await runZonedGuarded(drive, (error, stack) {
      escaped.add(error);
    });
    return escaped;
  }

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    // 一次性种子库：只为把两个**真实**异常抓出来。
    final seedPath =
        '${Directory.systemTemp.path}/flashcard_db_closed_guard_seed_'
        '${DateTime.now().microsecondsSinceEpoch}.db';
    DatabaseService.overrideDbPath = seedPath;
    final db = await DatabaseService.instance.database;

    // ① 真错误：表被删掉（是 DatabaseException，但不是关库竞态）
    await db.execute('DROP TABLE quiz_sessions');
    realMissingTableError = await captureDatabaseException(
        () => db.rawQuery('SELECT * FROM quiz_sessions'));

    // ② 关库竞态：直接关掉底层句柄（不复位服务字段，正是「查询在飞行中
    //    库被关」之后留下的状态），再查一次
    await db.close();
    expect(db.isOpen, isFalse);
    realClosedDbError =
        await captureDatabaseException(() => db.rawQuery('SELECT 1'));

    // 两个异常的判据必须一负一正，否则整套保真性就没了
    expect(
        DatabaseService.isDatabaseClosedError(realMissingTableError), isFalse,
        reason: 'no such table 不是关库竞态，不该被判成可静默');
    expect(DatabaseService.isDatabaseClosedError(realClosedDbError), isTrue,
        reason: 'FFI 的 "already been closed" 必须能被 sqflite 官方判据识别');

    // 收尾：把服务字段复位，后面的用例各自开新库
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    final seedFile = File(seedPath);
    if (await seedFile.exists()) await seedFile.delete();
  });

  // ─────────── 断言机制自检（防止「列表为空」其实是没抓到） ───────────

  group('captureZoneEscapes 自检', () {
    test('真的能抓到逃逸到 zone 的异步错误', () async {
      final escaped = await captureZoneEscapes(() async {
        unawaited(Future<void>(() => throw StateError('机制自检')));
        await Future<void>.delayed(const Duration(milliseconds: 1));
      });
      expect(escaped, hasLength(1),
          reason: '抓不到的话，所有「escaped isEmpty」的正向断言都会退化成空转');
      expect(escaped.single, isA<StateError>());
    });
  });

  // ────────────────────────── 库层 ──────────────────────────

  group('库层守卫：DatabaseService.getLatestUnfinishedSession', () {
    late String dbPath;

    setUp(() async {
      await DatabaseService.instance.close();
      dbPath = '${Directory.systemTemp.path}/flashcard_db_closed_guard_'
          '${DateTime.now().microsecondsSinceEpoch}.db';
      DatabaseService.overrideDbPath = dbPath;
      final f = File(dbPath);
      if (await f.exists()) await f.delete();
    });

    tearDown(() async {
      // 句柄已被某个用例直接关掉时，close() 在 sqflite 内部是 no-op
      // （openHelper.closeDatabase: `if (!isOpen) return;`），并且会把服务
      // 持有的 `_database` 复位，保证下一个用例拿到的是新库。
      await DatabaseService.instance.close();
      DatabaseService.overrideDbPath = null;
      final f = File(dbPath);
      if (await f.exists()) await f.delete();
    });

    /// 关掉底层句柄**但不复位**服务字段——这正是「查询在飞行中被关库」之后
    /// 留下的状态：`DatabaseService` 仍指着那个 already closed 的句柄。
    Future<Database> closeRawHandle() async {
      final db = await DatabaseService.instance.database;
      await db.close();
      expect(db.isOpen, isFalse);
      return db;
    }

    test('句柄关闭后返回 null（不抛），且不会偷偷重开新库', () async {
      final db = await closeRawHandle();

      final info = await DatabaseService.instance.getLatestUnfinishedSession();
      expect(info, isNull,
          reason: '库已关闭 = 这次数据拿不到，对 UI 就是「没有可继续的会话」，'
              '不能把 SqfliteFfiException 甩给调用方');

      expect(identical(await DatabaseService.instance.database, db), isTrue,
          reason: '守卫应在 [Database.isOpen] 上短路：如果它顺手重开了新库，'
              '本条断言就会退化成「空库当然返回 null」，失去回归意义');
    });

    test('反向：正常库里的未完成会话仍查得到（守卫没把正常路径一起吞掉）', () async {
      final db = await DatabaseService.instance.database;
      final bankId = await db.insert('question_banks', {
        'uid': 'qa-bank-1',
        'name': '回归网题库',
        'file_source': 'qa.docx',
        'question_count': 1,
        'created_at': '2026-10-14T00:00:00.000',
        'updated_at': '2026-10-14T00:00:00.000',
      });
      final questionId = await db.insert('questions', {
        'uid': 'qa-q-1',
        'bank_id': bankId,
        'title': '守卫不该吞掉正常查询',
        'options': '["A","B"]',
        'correct_answer': 'A',
        'question_type': 'single_choice',
        'source': 'real',
        'created_at': '2026-10-14T00:00:00.000',
        'updated_at': '2026-10-14T00:00:00.000',
      });
      final sessionId = await db.insert('quiz_sessions', {
        'uid': 'qa-s-1',
        'bank_ids': '$bankId',
        'mode': 'random',
        'total_questions': 1,
        'correct_count': 0,
        'wrong_count': 0,
        'start_time': '2026-10-14T00:00:00.000',
        'end_time': null, // 未完成
        'duration_seconds': 0,
        'source': 'real',
      });
      await db.insert('session_questions', {
        'session_id': sessionId,
        'position': 0,
        'question_id': questionId,
        'question_uid': 'qa-q-1',
      });

      final info = await DatabaseService.instance.getLatestUnfinishedSession();
      expect(info, isNotNull, reason: '有未完成会话时必须返回它');
      expect(info!.$1.id, sessionId);
      expect(info.$2, 0, reason: '没有作答记录时已答题数为 0');
    });

    test('反向：表缺失这类真错误仍然上抛 DatabaseException（不被静默吞掉）', () async {
      final db = await DatabaseService.instance.database;
      await db.execute('DROP TABLE quiz_sessions');

      await expectLater(
        DatabaseService.instance.getLatestUnfinishedSession(),
        throwsA(isA<DatabaseException>()),
        reason: '守卫只该认「库已关闭」；no such table 是真错误，必须照旧上抛',
      );
    });

    test('判据本身：isDatabaseClosedError 只认关库，同类 DatabaseException 的其它错误不算',
        () async {
      // ① 真错误（no such table）：是 DatabaseException，但不算关库
      final db = await DatabaseService.instance.database;
      await db.execute('DROP TABLE quiz_sessions');
      final realError = await captureDatabaseException(
          () => db.rawQuery('SELECT * FROM quiz_sessions'));
      expect(DatabaseService.isDatabaseClosedError(realError), isFalse,
          reason: '否则页面层的 catch 会把「表/语法坏了」也当成可静默的竞态');

      // ② 关库异常：算
      await db.close();
      final closedError =
          await captureDatabaseException(() => db.rawQuery('SELECT 1'));
      expect(DatabaseService.isDatabaseClosedError(closedError), isTrue);

      // ③ 与库无关的异常/字符串：不算（只按类型 + sqflite 判据识别）
      expect(DatabaseService.isDatabaseClosedError(StateError('x')), isFalse);
      expect(DatabaseService.isDatabaseClosedError('already closed'), isFalse);
    });
  });

  // ────────────────────────── 页面层 ──────────────────────────

  group('页面层守卫：QuickStartScreen._loadUnfinished', () {
    /// pump 出真实 QuickStartScreen（只替换 AppState 的断点续刷查询）。
    Future<void> pumpQuickStart(
        WidgetTester tester, _GuardAppState appState) async {
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
        ],
        child: MaterialApp(
          theme: ThemeService().themeData,
          home: const QuickStartScreen(),
        ),
      ));
      await settle(tester);
    }

    /// pump 一次 QuickStartScreen，并回收逃逸到 zone 的错误。
    Future<List<Object>> pumpAndCaptureEscapes(
            WidgetTester tester, _GuardAppState appState) =>
        captureZoneEscapes(() => pumpQuickStart(tester, appState));

    testWidgets('stub 已关库异常 → 页面不把异常逃逸到 zone（takeException 为 null）',
        (tester) async {
      final appState = _GuardAppState()..error = realClosedDbError;

      final escaped = await pumpAndCaptureEscapes(tester, appState);
      expect(appState.calls, 1, reason: '页面必须在首帧后真的发起查询；否则下面的断言就是空转');

      expect(escaped, isEmpty,
          reason: '已关库是可预期竞态（退出应用/重置库/tearDown 关库），'
              '页面层必须静默归零，不能让 SqfliteFfiException 逃到 zone');
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('反向：非关库的 DatabaseException（表缺失）仍然逃逸到 zone（不被误吞）',
        (tester) async {
      final appState = _GuardAppState()..error = realMissingTableError;

      final escaped = await pumpAndCaptureEscapes(tester, appState);
      expect(appState.calls, 1);

      expect(escaped, hasLength(1),
          reason: '同一异常类型、只是分类不同：真错误必须照旧上抛'
              '（Error.throwWithStackTrace），不能被页面层的 catch 一起吞掉');
      expect(escaped.single, isA<DatabaseException>());
      expect('${escaped.single}', contains('no such table'));
      expect(DatabaseService.isDatabaseClosedError(escaped.single), isFalse,
          reason: '它确实不是关库竞态——正因为如此才不该被静默');

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('反向：StateError 这类真 bug 仍然逃逸到 zone', (tester) async {
      final appState = _GuardAppState()..error = StateError('真错误不能被吞');

      final escaped = await pumpAndCaptureEscapes(tester, appState);
      expect(appState.calls, 1);

      expect(escaped, hasLength(1));
      expect(escaped.single, isA<StateError>());
      expect('${escaped.single}', contains('真错误不能被吞'));

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('查询在页面销毁之后才返回：不 setState、不抛（mounted 守卫）', (tester) async {
      final gate = Completer<void>();
      final appState = _GuardAppState()..gate = gate;

      final escaped = await captureZoneEscapes(() async {
        await pumpQuickStart(tester, appState);
        expect(appState.calls, 1, reason: '查询已经在飞，只是被闸门挡住');
        expect(gate.isCompleted, isFalse);

        // 页面先销毁（等价于用户快速返回/切页），查询此刻才返回
        await tester.pumpWidget(const SizedBox.shrink());
        gate.complete();
        await settle(tester);
      });

      expect(escaped, isEmpty,
          reason: '返回后 mounted 为 false：丢弃结果即可，不能 setState（会抛'
              ' setState after dispose）也不能让异常逃逸');
      expect(tester.takeException(), isNull);
    });

    testWidgets('反向：正常返回 null 时页面安静（守卫不影响成功路径）', (tester) async {
      final appState = _GuardAppState(); // error/gate 都为空 → 立刻返回 null

      final escaped = await pumpAndCaptureEscapes(tester, appState);
      expect(appState.calls, 1);
      expect(escaped, isEmpty);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  // ────────────────────── 首页（t19 探针固化） ──────────────────────

  group('首页守卫：HomeScreen 续刷入口与周数据加载', () {
    late _PushRecorder pushes;

    Widget host(AppState appState) {
      pushes = _PushRecorder();
      return MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: appState),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
        ],
        child: MaterialApp(
          theme: ThemeService().themeData,
          navigatorObservers: [pushes],
          home: const HomeScreen(),
        ),
      );
    }

    Future<List<Object>> pumpHome(
        WidgetTester tester, _HomeStubAppState appState) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      return captureZoneEscapes(() async {
        await tester.pumpWidget(host(appState));
        await settle(tester);
      });
    }

    /// 点击【继续上次刷题】主动作。先断言入口真的在屏上——否则「不跳页、不抛异常」
    /// 可能只是「压根没点到」的空转。
    Future<List<Object>> tapResume(WidgetTester tester) =>
        captureZoneEscapes(() async {
          final entry = find.text('继续上次刷题');
          expect(entry, findsOneWidget, reason: 'stub 给了未完成会话，续刷入口必须先出现');
          await tester.ensureVisible(entry);
          await tester.pump();
          await tester.tap(entry);
          await settle(tester);
        });

    testWidgets('已关库时点击【继续上次刷题】：既不抛异常、也不跳页（t19 探针固化）', (tester) async {
      final appState = _HomeStubAppState()
        ..unfinished = (fakeSession(), 1)
        ..resumeError = realClosedDbError;

      expect(await pumpHome(tester, appState), isEmpty);

      final escaped = await tapResume(tester);
      expect(appState.resumeCalls, 1, reason: '点击必须真的走到续刷入口，否则下面的断言全是空转');
      expect(escaped, isEmpty,
          reason: '库已关闭是可预期竞态（退出应用/重置库/tearDown 关库）：'
              '静默放弃这次进入即可，不能让 SqfliteFfiException 逃到 zone');
      expect(pushes.pushed, hasLength(1), reason: '只有首页初始路由：失败时不该 push 答题页');
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('反向：续刷遇到真错误仍逃逸到 zone（不被 catch(_) 吞掉），且不跳页', (tester) async {
      final appState = _HomeStubAppState()
        ..unfinished = (fakeSession(), 1)
        ..resumeError = realMissingTableError;

      expect(await pumpHome(tester, appState), isEmpty);

      final escaped = await tapResume(tester);
      expect(appState.resumeCalls, 1);
      expect(escaped, hasLength(1),
          reason: 't19 修掉的正是「catch(_) 把真错误一起吞了」——真错误必须上抛；'
              '如果哪天又吞回去，这里会是空列表直接红');
      expect(escaped.single, isA<DatabaseException>());
      expect('${escaped.single}', contains('no such table'));
      expect(pushes.pushed, hasLength(1), reason: '上抛意味着这次不进入答题页');
    });

    testWidgets('反向：首页周数据加载遇到真错误仍逃逸到 zone（t19 catch(_) 回归网）', (tester) async {
      final appState = _HomeStubAppState()..weeklyError = realMissingTableError;

      final escaped = await pumpHome(tester, appState);
      // 首页会在首帧 build（statsRevision 变化）与首帧后的回调各加载一次，
      // 所以只断言「确实发起过」——次数是实现细节，别钉死。
      expect(appState.weeklyCalls, greaterThan(0),
          reason: '周数据加载必须真的发起，否则断言空转');
      expect(escaped, isNotEmpty,
          reason: '真错误若被 catch(_) 吞掉，这里会是空列表 —— 这条就是那个回归网');
      expect(escaped, everyElement(isA<DatabaseException>()));
      expect('${escaped.first}', contains('no such table'));
      expect(DatabaseService.isDatabaseClosedError(escaped.first), isFalse,
          reason: '它确实不是关库竞态——正因为如此才不该被静默');

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('已关库时首页周数据加载：静默归零、页面照常渲染、不上抛', (tester) async {
      final appState = _HomeStubAppState()
        ..weeklyError = realClosedDbError
        ..unfinished = (fakeSession(), 1);

      final escaped = await pumpHome(tester, appState);
      expect(appState.weeklyCalls, greaterThan(0));
      expect(escaped, isEmpty, reason: '关库竞态只该静默归零（保留旧数据），不该上抛');
      expect(tester.takeException(), isNull);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.text('猫卷'), findsWidgets, reason: '骨架渲染成功（标题在）');
      expect(find.byType(MJResumeCard), findsNothing,
          reason: '数据没拿到就不显示续刷入口：静默归零不能凭空造出一张卡片');

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

/// 一个「刷到一半」的会话（id 只用于展示，不落库）。
QuizSession fakeSession() => QuizSession(
      id: 1,
      bankIds: '1',
      mode: 'single',
      totalQuestions: 3,
      correctCount: 1,
      startTime: '2026-10-14T00:00:00.000',
    );

/// 记录路由 push（判断「有没有跳页」）。比 find.byType(QuizScreen) 更稳：
/// 断言「没跳页」时不必真的把答题页建出来（那会牵进真实的题库/DB）。
class _PushRecorder extends NavigatorObserver {
  final List<Route<dynamic>> pushed = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
    super.didPush(route, previousRoute);
  }
}

/// QuickStartScreen 的测试替身：只接管「断点续刷」这一个查询，其余完全继承
/// 真实 `AppState`（不 mock 整个接口，避免把无关行为也替换掉）。
class _GuardAppState extends AppState {
  /// 查询被调用次数：正向断言必须带上它，否则「根本没发起查询」也会看起来通过。
  int calls = 0;

  /// 非空时先等这个闸门：用来精确控制「查询在页面销毁之后才返回」。
  Completer<void>? gate;

  /// 非空时在返回前抛出（用来喂真实捕获的异常）。
  Object? error;

  @override
  Future<(QuizSession, int)?> getUnfinishedSessionInfo() async {
    calls++;
    final pending = gate;
    if (pending != null) await pending.future;
    final toThrow = error;
    if (toThrow != null) {
      Error.throwWithStackTrace(toThrow, StackTrace.current);
    }
    return null;
  }
}

/// HomeScreen 的测试替身：只接管首页要用的异步入口，其余继承真实 `AppState`。
/// 全部是「返回固定值 / 按需抛异常」，页面用例因此不碰任何真实 DB I/O
/// （`testWidgets` 跑在 FakeAsync 里，真实 ffi await 永远不会返回）。
class _HomeStubAppState extends AppState {
  int weeklyCalls = 0;
  int resumeCalls = 0;

  /// 首页周数据加载时抛出的异常（第一个查询就抛，等价于真实 DB 出错）。
  Object? weeklyError;

  /// 点击续刷卡片时 `resumeUnfinishedSession` 抛出的异常。
  Object? resumeError;

  /// 续刷卡片要展示的未完成会话（null = 没有）。
  (QuizSession, int)? unfinished;

  void maybeThrow(Object? error) {
    if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
  }

  @override
  Future<Map<String, int>> getYearlyTotals() async {
    weeklyCalls++;
    maybeThrow(weeklyError);
    return const <String, int>{};
  }

  @override
  Future<int> getStreakDays() async => 0;

  @override
  Future<PeriodStats> getPeriodStats(String period) async =>
      PeriodStats(totalQuestions: 0, accuracy: 0, totalDurationSeconds: 0);

  @override
  Future<(QuizSession, int)?> getUnfinishedSessionInfo() async => unfinished;

  // 手机首页也会加载书架数据；替身必须接管，否则 FakeAsync 会等真实 FFI。
  @override
  Future<List<BankAccuracy>> getBankAccuracies() async => const [];

  @override
  Future<int> countDueReviewCardsForBank(int bankId) async => 0;

  @override
  Future<List<Map<String, dynamic>>> getKnowledgePointOverview(
          int bankId) async =>
      const [];

  @override
  Future<bool> resumeUnfinishedSession() async {
    resumeCalls++;
    maybeThrow(resumeError);
    return false;
  }
}
