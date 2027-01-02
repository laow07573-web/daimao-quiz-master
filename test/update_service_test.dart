import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/services/update_service.dart';
import 'package:flashcard_app/widgets/update_dialog.dart';

void main() {
  group('UpdateService semver & URL guard', () {
    test('parses and compares semver formats cleanly', () {
      expect(UpdateService.parseSemver('v2.0.3.25'), equals((2, 0, 3)));
      expect(UpdateService.parseSemver('2.0.3+25'), equals((2, 0, 3)));
      expect(UpdateService.parseSemver('v2.0.3'), equals((2, 0, 3)));
      expect(UpdateService.isNewerVersion('2.0.3', 'v2.0.2.24'), isTrue);
      expect(UpdateService.isNewerVersion('2.1.0', '2.0.9'), isTrue);
      expect(UpdateService.isNewerVersion('2.0.3', 'v2.0.3.25'), isFalse);
      expect(UpdateService.isNewerVersion('2.0.2', 'v2.0.3.25'), isFalse);
      expect(UpdateService.isNewerVersion('bad', '2.0.2'), isFalse);
    });

    test('validates trusted HTTPS update hosts only', () {
      expect(
        UpdateService.isTrustedUpdateUrl('https://maojuan.pages.dev/version.json'),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://laow07573-web.github.io/daimao-quiz-master/downloads/MaoJuan-v2.0.3-android-arm64.apk',
        ),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://github.com/laow07573-web/daimao-quiz-master/releases/tag/v2.0.3',
        ),
        isTrue,
      );
      expect(
        UpdateService.isTrustedUpdateUrl('http://maojuan.pages.dev/version.json'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl('https://evil.example.com/a.apk'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl('javascript:alert(1)'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl('https://github.com/other/repo/releases'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl('https://maojuan.pages.dev:8443/version.json'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(r'https://maojuan.pages.dev\evil'),
        isFalse,
      );
      expect(
        UpdateService.isTrustedUpdateUrl(
          'https://objects.githubusercontent.com/github-production-release-asset/foo.apk',
        ),
        isFalse,
      );
    });

    test('falls back across endpoints to GitHub Releases API', () async {
      final requested = <String>[];
      final client = MockClient((req) async {
        requested.add(req.url.toString());
        if (req.url.host == 'maojuan.pages.dev') {
          return http.Response('err', 502);
        }
        if (req.url.host == 'laow07573-web.github.io') {
          return http.Response('not found', 404);
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'tag_name': 'v2.0.3',
            'name': '猫卷 v2.0.3',
            'published_at': '2027-01-02T12:00:00Z',
            'html_url':
                'https://github.com/laow07573-web/daimao-quiz-master/releases/tag/v2.0.3',
            'body': '### 新增\n- 打乱选项排序\n- 应用内检查更新\n### 下载\nignored',
            'assets': [
              {
                'name': 'MaoJuan-v2.0.3-android-arm64.apk',
                'browser_download_url':
                    'https://github.com/laow07573-web/daimao-quiz-master/releases/download/v2.0.3/MaoJuan-v2.0.3-android-arm64.apk',
              },
            ],
          })),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final service = UpdateService(
        client: client,
        currentVersion: 'v2.0.2.24',
        readIgnoredVersion: () async => null,
      );
      final res = await service.checkForUpdate(manual: false);

      expect(requested.length, equals(3));
      expect(res.status, equals(UpdateCheckStatus.available));
      expect(res.info?.version, equals('2.0.3'));
      expect(res.info?.publishedAt, equals('2027-01-02'));
      expect(res.info?.notes, contains('打乱选项排序'));
      expect(
        res.info?.preferredDownloadUrl(isAndroid: true, isWindows: false),
        contains('MaoJuan-v2.0.3-android-arm64.apk'),
      );
    });

    test('ignored version suppresses auto check but not manual check', () async {
      String? ignored = '2.0.3';
      final client = MockClient((req) async {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'version': '2.0.3',
            'tag': 'v2.0.3',
            'publishedAt': '2027-01-02',
            'notes': ['新增选项乱序'],
          })),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final service = UpdateService(
        client: client,
        currentVersion: 'v2.0.2.24',
        readIgnoredVersion: () async => ignored,
        writeIgnoredVersion: (v) async => ignored = v,
        deleteIgnoredVersion: () async => ignored = null,
      );

      final autoRes = await service.checkForUpdate(manual: false);
      expect(autoRes.status, equals(UpdateCheckStatus.ignored));
      expect(autoRes.wasIgnored, isTrue);

      final manualRes = await service.checkForUpdate(manual: true);
      expect(manualRes.status, equals(UpdateCheckStatus.available));
      expect(manualRes.wasIgnored, isTrue);
    });
  });

  testWidgets('showAppUpdateDialog shows version, notes, and ignore action',
      (tester) async {
    String? ignoredVer;
    const info = AppUpdateInfo(
      version: '2.0.3',
      tag: 'v2.0.3',
      publishedAt: '2027-01-02',
      title: '猫卷 v2.0.3',
      notes: ['发起刷题支持打乱选项排序', '修复 AI 解析公式乱码'],
      releasePageUrl:
          'https://github.com/laow07573-web/daimao-quiz-master/releases/tag/v2.0.3',
      websiteUrl: 'https://maojuan.pages.dev/',
      downloads: {},
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeService().themeData,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showAppUpdateDialog(
                ctx,
                info,
                currentVersion: 'v2.0.2',
                onIgnoreVersion: (v) async => ignoredVer = v,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('v2.0.3'), findsOneWidget);
    expect(find.text('发起刷题支持打乱选项排序'), findsOneWidget);
    expect(find.text('修复 AI 解析公式乱码'), findsOneWidget);

    await tester.tap(find.text('忽略此版本'));
    await tester.pumpAndSettle();

    expect(ignoredVer, equals('2.0.3'));
    expect(find.text('发现新版本'), findsNothing);
  });
}
