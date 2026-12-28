import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/screens/settings_screen.dart';
import 'package:flashcard_app/services/ai_service.dart'
    show AIParseCancellationToken;
import 'package:flashcard_app/services/app_state.dart';
import 'package:flashcard_app/services/deepseek_file_service.dart';
import 'package:flashcard_app/services/sync/sync_engine.dart';
import 'package:flashcard_app/services/sync/sync_models.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

class _FakeOnlineOcrAppState extends AppState {
  AppSettings current = AppSettings(autoSync: false);

  @override
  AppSettings get settings => current;

  @override
  Future<void> updateSettings(AppSettings settings) async {
    current = settings;
    notifyListeners();
  }

  @override
  bool get reminderEnabled => false;

  @override
  DateTime? get reminderTime => null;

  @override
  Future<double?> fetchAIBalance() async => null;

  Future<int> getUntaggedErrorCount() async => 0;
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
  List<DiscoveredPeer> get peers => [];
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
  String? setDirectAddress(String raw, {String name = ''}) => null;
  @override
  void applyPeerCode(String raw) {}
  @override
  void generateTempCode() {}
  @override
  void clearTempCode() {}
  @override
  void applyBanksOnly(bool banksOnly) {}
}

void main() {
  late Directory tmpDir;
  late File samplePdf;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('online_ocr_test_');
    samplePdf = File('${tmpDir.path}/sample.pdf');
    await samplePdf.writeAsString('%PDF-1.4\n%sample test document');
  });

  tearDown(() async {
    if (tmpDir.existsSync()) {
      await tmpDir.delete(recursive: true);
    }
  });

  group('DeepSeek 官方 OCR 通道', () {
    test('请求 /v1/tools/ocr 且 purpose 在 file 之前、无多余字段、容忍空白保活并按 index 排序', () async {
      Uri? capturedUri;
      String? capturedMethod;
      String? capturedBody;

      final client = MockClient.streaming((request, bodyStream) async {
        capturedMethod = request.method;
        capturedUri = request.url;
        final reqBytes = await bodyStream.toBytes();
        capturedBody = utf8.decode(reqBytes, allowMalformed: true);

        final payload = jsonEncode({
          'id': 'ocr_1',
          'object': 'ocr.result',
          'created': 1760000000,
          'purpose': 'text_recognition',
          'page_count': 2,
          'pages': [
            {'index': 1, 'text': '第二页内容'},
            {'index': 0, 'text': '第一页内容'},
          ],
        });
        // 模拟服务端处理期间流式发送的空白/换行保活字符
        final chunk1 = utf8.encode('   \n\n\t  ');
        final chunk2 = utf8.encode(payload);
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable([chunk1, chunk2]),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final svc = DeepSeekFileService('sk-secret-key', client: client);
      final text = await svc.extractText(samplePdf);
      svc.dispose();

      expect(capturedMethod, 'POST');
      expect(capturedUri.toString(), 'https://api.deepseek.com/v1/tools/ocr');
      expect(capturedBody, isNotNull);

      final purposePos = capturedBody!.indexOf('name="purpose"');
      final filePos = capturedBody!.indexOf('name="file"');
      expect(purposePos, greaterThanOrEqualTo(0));
      expect(filePos, greaterThan(purposePos));
      expect(capturedBody!, contains('text_recognition'));

      final fieldNames = RegExp(r'\bname="([^"]+)"')
          .allMatches(capturedBody!)
          .map((m) => m.group(1))
          .toList();
      expect(fieldNames, ['purpose', 'file']);
      expect(text, '第一页内容\n\n第二页内容');
    });

    test('HTTP 550 / 401 / 413 返回清晰中文提示且不泄露 Key', () async {
      const secret = 'sk-never-leak-this-value';
      for (final entry in [
        (550, '', '网关与源站连接中断（HTTP 550）'),
        (401, '{"error":{"message":"invalid token"}}', 'HTTP 401'),
        (413, '{"error":{"message":"too large"}}', 'HTTP 413'),
      ]) {
        final client = MockClient.streaming((request, bodyStream) async {
          await bodyStream.toBytes();
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode(entry.$2)),
            entry.$1,
          );
        });
        final svc = OnlineFileParseService(
          provider: OnlineOcrProvider.deepseek,
          apiKey: secret,
          client: client,
        );
        try {
          await svc.extractText(samplePdf);
          fail('expected OnlineFileParseException for HTTP ${entry.$1}');
        } on OnlineFileParseException catch (e) {
          expect(e.message, contains(entry.$3));
          expect(e.message, isNot(contains(secret)));
        } finally {
          svc.dispose();
        }
      }
    });

    test('testConnection 命中 /models 并区分 200 与 401', () async {
      final okClient = MockClient((req) async {
        expect(req.url.toString(), 'https://api.deepseek.com/models');
        return http.Response('{"data":[]}', 200);
      });
      final okSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.deepseek,
        apiKey: 'sk-ok',
        client: okClient,
      );
      final (ok, okMsg) = await okSvc.testConnection();
      expect(ok, isTrue);
      expect(okMsg, contains('DeepSeek 官方 OCR'));

      final failClient = MockClient((req) async => http.Response(
            jsonEncode({'error': {'message': 'bad key'}}),
            401,
          ));
      final failSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.deepseek,
        apiKey: 'sk-bad',
        client: failClient,
      );
      final (failOk, failMsg) = await failSvc.testConnection();
      expect(failOk, isFalse);
      expect(failMsg, contains('401'));
    });
  });

  group('Kimi（Moonshot）通道', () {
    test('完整流程：上传 → 轮询(processing→ok) → 拉取 JSON content → 删除远端文件',
        () async {
      final trace = <String>[];
      var pollCount = 0;

      final client = MockClient((req) async {
        trace.add('${req.method} ${req.url.path}');
        if (req.method == 'POST' && req.url.path == '/v1/files') {
          expect(req.url.host, 'api.moonshot.cn');
          expect(req.body, contains('file-extract'));
          return http.Response(
            jsonEncode({'id': 'file-123', 'status': 'processing'}),
            200,
          );
        }
        if (req.method == 'GET' && req.url.path == '/v1/files/file-123') {
          pollCount++;
          return http.Response(
            jsonEncode({
              'id': 'file-123',
              'status': pollCount >= 2 ? 'ok' : 'processing',
            }),
            200,
          );
        }
        if (req.method == 'GET' &&
            req.url.path == '/v1/files/file-123/content') {
          return http.Response(
            jsonEncode({'content': '提取的 Markdown 正文'}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.method == 'DELETE' && req.url.path == '/v1/files/file-123') {
          return http.Response('{"deleted":true}', 200);
        }
        return http.Response('unexpected', 404);
      });

      final svc = OnlineFileParseService(
        provider: OnlineOcrProvider.moonshot,
        apiKey: 'sk-kimi',
        client: client,
        pollInterval: const Duration(milliseconds: 1),
      );
      final text = await svc.extractText(samplePdf);
      svc.dispose();

      expect(text, '提取的 Markdown 正文');
      expect(pollCount, 2);
      expect(trace.last, 'DELETE /v1/files/file-123');
    });

    test('/content 返回纯文本且出错时 finally 仍执行 DELETE', () async {
      var deleted = false;
      final plainClient = MockClient((req) async {
        if (req.method == 'POST') {
          return http.Response(
            jsonEncode({'id': 'f-plain', 'status': 'ready'}),
            200,
          );
        }
        if (req.method == 'GET' && req.url.path.endsWith('/content')) {
          return http.Response(
            '第一题：你好',
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        }
        if (req.method == 'DELETE' && req.url.path == '/v1/files/f-plain') {
          deleted = true;
          return http.Response('{"deleted":true}', 200);
        }
        return http.Response('not found', 404);
      });
      final plainSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.moonshot,
        apiKey: 'sk-kimi',
        client: plainClient,
      );
      final plainText = await plainSvc.extractText(samplePdf);
      expect(plainText, '第一题：你好');
      expect(deleted, isTrue);

      deleted = false;
      final errClient = MockClient((req) async {
        if (req.method == 'POST') {
          return http.Response(
            jsonEncode({'id': 'f-err', 'status': 'ok'}),
            200,
          );
        }
        if (req.method == 'GET' && req.url.path.endsWith('/content')) {
          return http.Response('boom', 500);
        }
        if (req.method == 'DELETE' && req.url.path == '/v1/files/f-err') {
          deleted = true;
          return http.Response('{"deleted":true}', 200);
        }
        return http.Response('not found', 404);
      });
      final errSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.moonshot,
        apiKey: 'sk-kimi',
        client: errClient,
      );
      await expectLater(
        () => errSvc.extractText(samplePdf),
        throwsA(isA<OnlineFileParseException>()),
      );
      expect(deleted, isTrue);
    });
  });

  group('智谱 BigModel 通道', () {
    test('完整异步流程：create(lite, PDF) → poll(processing→succeeded)', () async {
      var polls = 0;
      final client = MockClient((req) async {
        if (req.method == 'POST' &&
            req.url.path == '/api/paas/v4/files/parser/create') {
          expect(req.body, contains('lite'));
          expect(req.body, contains('PDF'));
          return http.Response(
            jsonEncode({'success': true, 'task_id': 'task-99'}),
            200,
          );
        }
        if (req.method == 'GET' &&
            req.url.path == '/api/paas/v4/files/parser/result/task-99/text') {
          polls++;
          return http.Response(
            jsonEncode(polls == 1
                ? {'status': 'processing'}
                : {'status': 'succeeded', 'content': '智谱识别结果正文'}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('unexpected', 404);
      });

      final svc = OnlineFileParseService(
        provider: OnlineOcrProvider.zhipu,
        apiKey: 'zp-key',
        client: client,
        pollInterval: const Duration(milliseconds: 1),
      );
      final text = await svc.extractText(samplePdf);
      expect(text, '智谱识别结果正文');
      expect(polls, 2);
    });

    test('failed 状态抛出明确错误；testConnection 命中 /models', () async {
      final client = MockClient((req) async {
        if (req.method == 'GET' && req.url.path == '/api/paas/v4/models') {
          return http.Response('{"data":[]}', 200);
        }
        if (req.method == 'POST') {
          return http.Response(
            jsonEncode({'success': true, 'task_id': 't-fail'}),
            200,
          );
        }
        return http.Response(
          jsonEncode({'status': 'failed', 'message': 'PDF 已损坏'}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final svc = OnlineFileParseService(
        provider: OnlineOcrProvider.zhipu,
        apiKey: 'zp-key',
        client: client,
        pollInterval: const Duration(milliseconds: 1),
      );
      final (ok, _) = await svc.testConnection();
      expect(ok, isTrue);

      await expectLater(
        () => svc.extractText(samplePdf),
        throwsA(isA<OnlineFileParseException>()
            .having((e) => e.message, 'message', contains('PDF 已损坏'))),
      );
    });
  });

  group('自定义通道、安全校验与取消令牌', () {
    test('normalizeCustomBaseUrl 规范化路径并拦截不安全地址', () {
      expect(
        OnlineFileParseService.normalizeCustomBaseUrl(
                'https://example.com/v1/chat/completions')
            .toString(),
        'https://example.com/v1',
      );
      expect(
        OnlineFileParseService.normalizeCustomBaseUrl(
                'https://example.com/api/v1/files/')
            .toString(),
        'https://example.com/api/v1',
      );
      expect(
        OnlineFileParseService.normalizeCustomBaseUrl('https://example.com')
            .toString(),
        'https://example.com/v1',
      );
      expect(
        () => OnlineFileParseService.normalizeCustomBaseUrl(
            'http://169.254.169.254/latest/meta-data'),
        throwsA(isA<OnlineFileParseException>()),
      );
      expect(
        () => OnlineFileParseService.normalizeCustomBaseUrl('http://evil.com'),
        throwsA(isA<OnlineFileParseException>()),
      );
    });

    test('轮询期间调用 cancel() 可立即取消', () async {
      final token = AIParseCancellationToken();
      final client = MockClient((req) async {
        if (req.method == 'POST') {
          return http.Response(
            jsonEncode({'id': 'f-cancel', 'status': 'processing'}),
            200,
          );
        }
        if (req.method == 'DELETE') {
          return http.Response('{"deleted":true}', 200);
        }
        return http.Response(
          jsonEncode({'id': 'f-cancel', 'status': 'processing'}),
          200,
        );
      });

      final svc = OnlineFileParseService(
        provider: OnlineOcrProvider.moonshot,
        apiKey: 'sk-kimi',
        client: client,
        pollInterval: const Duration(seconds: 30),
      );

      final fut = svc.extractText(samplePdf, cancelToken: token);
      Future<void>.delayed(const Duration(milliseconds: 20), token.cancel);

      await expectLater(
        fut,
        throwsA(isA<OnlineFileParseException>()
            .having((e) => e.message, 'message', contains('已取消'))),
      );
    });
  });

  group('AppSettings 与设置页 UI', () {
    test('toMap / fromMap / copyWith 往返保持 onlineOcrProvider 与 endpoint', () {
      final orig = AppSettings(
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.zhipu,
        onlineOcrEndpoint: 'https://custom.example/v1',
        deepseekOfficialKey: 'sk-ocr',
      );
      final map = orig.toMap();
      final restored = AppSettings.fromMap(map);
      expect(restored.onlineOcrEnabled, isTrue);
      expect(restored.onlineOcrProvider, OnlineOcrProvider.zhipu);
      expect(restored.onlineOcrEndpoint, 'https://custom.example/v1');
      expect(restored.deepseekOfficialKey, 'sk-ocr');

      final copied = orig.copyWith(onlineOcrProvider: OnlineOcrProvider.custom);
      expect(copied.onlineOcrProvider, OnlineOcrProvider.custom);
    });

    test('effectiveOnlineOcrKey 仅在严格官方 HTTPS 域名时复用主 Key，不向第三方/custom 泄露',
        () {
      final dsOfficial = AppSettings(
        apiKey: 'sk-main-ds',
        apiEndpoint: 'https://api.deepseek.com/v1',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.deepseek,
      );
      expect(dsOfficial.effectiveOnlineOcrKey, 'sk-main-ds');
      expect(dsOfficial.isOnlineOcrReady, isTrue);

      final thirdPartyRelay = AppSettings(
        apiKey: 'sk-main-relay',
        apiEndpoint: 'https://my-proxy.example.com/v1',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.deepseek,
      );
      expect(thirdPartyRelay.canReuseMainKeyForOnlineOcr, isFalse);
      expect(thirdPartyRelay.effectiveOnlineOcrKey, isEmpty);
      expect(thirdPartyRelay.isOnlineOcrReady, isFalse);

      final customChannel = AppSettings(
        apiKey: 'sk-main-ds',
        apiEndpoint: 'https://api.deepseek.com/v1',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.custom,
        onlineOcrEndpoint: 'https://ocr.example.com/v1',
      );
      expect(customChannel.canReuseMainKeyForOnlineOcr, isFalse);
      expect(customChannel.effectiveOnlineOcrKey, isEmpty);
      expect(customChannel.isOnlineOcrReady, isFalse);

      // C1：空地址或私有非回环 HTTP 网关绝不能因 resolve() fallback 把主 Key 误判为 DeepSeek
      final emptyEndpoint = AppSettings(
        apiKey: 'sk-private-main',
        apiEndpoint: '',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.deepseek,
      );
      expect(emptyEndpoint.canReuseMainKeyForOnlineOcr, isFalse);
      expect(emptyEndpoint.effectiveOnlineOcrKey, isEmpty);

      final privateHttp = AppSettings(
        apiKey: 'sk-private-main',
        apiEndpoint: 'http://192.168.1.10:8080/v1',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.deepseek,
      );
      expect(privateHttp.canReuseMainKeyForOnlineOcr, isFalse);
      expect(privateHttp.effectiveOnlineOcrKey, isEmpty);

      final moonshotOfficial = AppSettings(
        apiKey: 'sk-kimi-main',
        apiEndpoint: 'https://api.moonshot.cn/v1',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.moonshot,
      );
      expect(moonshotOfficial.effectiveOnlineOcrKey, 'sk-kimi-main');
      expect(moonshotOfficial.isOnlineOcrReady, isTrue);

      final zhipuOfficial = AppSettings(
        apiKey: 'zp-main',
        apiEndpoint: 'https://open.bigmodel.cn/api/paas/v4',
        onlineOcrEnabled: true,
        onlineOcrProvider: OnlineOcrProvider.zhipu,
      );
      expect(zhipuOfficial.effectiveOnlineOcrKey, 'zp-main');
      expect(zhipuOfficial.isOnlineOcrReady, isTrue);
    });

    test('formatHttpError 脱敏回显密钥；SSRF 拦截元数据与 3xx 重定向；智谱 200 success=false 快失败',
        () async {
      const secret = 'id12345.secretXYZ999';
      final scrubbed = OnlineFileParseService.formatHttpError(
        '智谱 BigModel',
        401,
        '{"error":{"message":"invalid key $secret"}}',
        secretKey: secret,
      );
      expect(scrubbed, isNot(contains(secret)));
      expect(scrubbed, contains('[REDACTED]'));

      for (final bad in [
        'https://100.100.100.200/v1',
        'https://[::ffff:169.254.169.254]/v1',
        'https://[fd00:ec2::254]/v1',
        'https://metadata.google.internal./v1',
      ]) {
        expect(
          () => OnlineFileParseService.normalizeCustomBaseUrl(bad),
          throwsA(isA<OnlineFileParseException>()),
          reason: 'Should block $bad',
        );
      }

      // 3xx 重定向必须被拦截
      final redirClient = MockClient.streaming((req, _) async {
        expect(req.followRedirects, isFalse);
        return http.StreamedResponse(
          const Stream<List<int>>.empty(),
          302,
          headers: {'location': 'http://169.254.169.254/latest/meta-data'},
        );
      });
      final redirSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.custom,
        apiKey: 'sk-custom',
        customBaseUrl: 'https://ocr.example.com/v1',
        client: redirClient,
      );
      await expectLater(
        redirSvc.testConnection(),
        completion(allOf(
          isA<(bool, String)>(),
          predicate<(bool, String)>(
              (r) => !r.$1 && r.$2.contains('重定向')),
        )),
      );

      // 智谱轮询 HTTP 200 + success:false 立即快失败（不空转 300s）
      final samplePdf = File(
          '${Directory.systemTemp.path}/mj_zhipu_fail_${DateTime.now().microsecondsSinceEpoch}.pdf')
        ..writeAsStringSync('%PDF-1.4\ntest');
      addTearDown(() {
        if (samplePdf.existsSync()) samplePdf.deleteSync();
      });
      var pollCalls = 0;
      final zhipuClient = MockClient.streaming((req, _) async {
        if (req.method == 'POST') {
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"success":true,"task_id":"t-1"}')),
            200,
          );
        }
        pollCalls++;
        return http.StreamedResponse(
          Stream.value(
              utf8.encode('{"success":false,"message":"quota exceeded"}')),
          200,
        );
      });
      final zhipuSvc = OnlineFileParseService(
        provider: OnlineOcrProvider.zhipu,
        apiKey: 'zp-key',
        client: zhipuClient,
        pollInterval: const Duration(milliseconds: 5),
        maxPollDuration: const Duration(seconds: 5),
      );
      await expectLater(
        zhipuSvc.extractText(samplePdf),
        throwsA(isA<OnlineFileParseException>()
            .having((e) => e.message, 'message', contains('quota exceeded'))),
      );
      expect(pollCalls, 1);
    });

    testWidgets('设置页切换在线解析通道时正确显隐自定义基址输入框', (tester) async {
      tester.view.physicalSize = const Size(1000, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final app = _FakeOnlineOcrAppState();
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<SyncEngine>.value(value: _FakeSync()),
          ChangeNotifierProvider<ThemeService>(create: (_) => ThemeService()),
        ],
        child: const MaterialApp(
          home: SettingsScreen(group: SettingsGroup.advanced),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('在线解析已关闭'));
      await tester.pumpAndSettle();

      expect(app.settings.onlineOcrEnabled, isTrue);
      for (final p in OnlineOcrProvider.values) {
        expect(find.text(p.label), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('online-ocr-endpoint-field')),
          findsNothing);

      await tester.tap(find.text(OnlineOcrProvider.custom.label));
      await tester.pumpAndSettle();
      expect(app.settings.onlineOcrProvider, OnlineOcrProvider.custom);
      expect(find.byKey(const ValueKey('online-ocr-endpoint-field')),
          findsOneWidget);

      await tester.tap(find.text(OnlineOcrProvider.deepseek.label));
      await tester.pumpAndSettle();
      expect(app.settings.onlineOcrProvider, OnlineOcrProvider.deepseek);
      expect(find.byKey(const ValueKey('online-ocr-endpoint-field')),
          findsNothing);
    });
  });
}
