import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:flashcard_app/screens/import_screen.dart';
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/export_storage.dart';
import 'package:flashcard_app/services/theme_service.dart';

/// 模板导出要把「文件落在哪个文件夹」明确展示给用户：
/// 之前只提示文件名，桌面端用户离开分享面板后就找不着模板了。
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tpl_export_folder_');
    ExportStorage.overrideDirForTest = '${tmp.path}/猫卷导出';
    await DatabaseService.instance.close();
    final base =
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    final dbPath =
        '$base/flashcard_app/test_tpl_folder_${DateTime.now().microsecondsSinceEpoch}.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
    ExportStorage.overrideDirForTest = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('导出模板后提示里带保存位置与打开文件夹出口', (tester) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final appState = AppState();
    await tester.runAsync(() => appState.init());
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: appState),
        ChangeNotifierProvider<ThemeService>.value(value: ThemeService()),
      ],
      child: MaterialApp(
          theme: ThemeService().themeData, home: const ImportScreen()),
    ));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 模板区先说明落点（不依赖导出也能看到）
    expect(find.textContaining('模板保存到「猫卷导出」文件夹'), findsOneWidget);

    final excelBtn = find.text('Excel');
    expect(excelBtn, findsOneWidget);
    await tester.ensureVisible(excelBtn);
    await tester.tap(excelBtn);

    // 写文件是真实 IO：真实事件循环（runAsync）负责把 IO 完成送达，
    // 每一轮结束再 pump 一次，让 await 的后续真正执行下去。
    // 依次推进：写盘 → 分享失败 → 弹 SnackBar。
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 60));
    }

    final folder = ExportStorage.overrideDirForTest!;
    final saved = Directory(folder).listSync().whereType<File>();
    expect(saved.any((f) => f.path.endsWith('猫卷题库模板.xlsx')), isTrue);

    expect(find.textContaining('保存位置：'), findsOneWidget);
    expect(find.textContaining('猫卷导出'), findsWidgets);
    // 桌面端给的是「打开文件夹」，移动端才是「复制路径」
    expect(find.text(ExportStorage.canReveal ? '打开文件夹' : '复制路径'),
        findsOneWidget);
  });

  test('canReveal 只对桌面端为真（不真的拉起文件管理器）', () {
    expect(
      ExportStorage.canReveal,
      Platform.isWindows || Platform.isMacOS || Platform.isLinux,
    );
  });
}
