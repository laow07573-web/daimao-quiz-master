// P1-1 导入健壮性回归：请求预算、取消令牌、拆半条件。
//
// 背景：旧实现对除 401/402/404 外的所有错误都对半拆块重试——断网 / 429 / 5xx
// 时每块都会被拆成两半再各重试 3 次，单块最坏 3+6+12=21 次请求、每次 60s 超时；
// 且「取消」只丢弃结果，在途请求仍在跑。这里钉死三件事：
//   1) 只有「撞输出上限」或「200 + 空响应」才拆半；
//   2) 一次导入共享总请求预算，预算耗尽后不再发请求；
//   3) 取消令牌在每个请求/重试/拆块检查点生效，取消后请求数不再增长。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:flashcard_app/models/app_settings.dart';
import 'package:flashcard_app/services/ai_service.dart';

void main() {
  AppSettings settings() => AppSettings.fromMap({
        'api_key': 'sk-test-key',
        'api_endpoint': 'https://api.deepseek.com/v1/chat/completions',
        'model': 'deepseek-chat',
      });

  // charset=utf-8 不能省：package:http 对无 charset 的响应默认 latin1。
  http.Response ok(String content) => http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': content}
            }
          ],
          'usage': {'total_tokens': 10},
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  http.Response error(int status, String message) => http.Response(
        jsonEncode({
          'error': {'message': message}
        }),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  const validJson =
      '{"questions":[{"title":"测试题干","options":["甲","乙"],"answer":"A"}]}';

  // 单块但长度 > 400（拆半阈值），用来证明「不拆半」而不是「太短没法拆」。
  String longSingleQuestion() => '1．${'甲' * 450}';

  // 三块（每行 > 2000 字强制分块），用于预算测试。
  String threeChunks() => [
        '1．${'甲' * 2100}',
        '2．${'乙' * 2100}',
        '3．${'丙' * 2100}',
      ].join('\n');

  // 42 块：超过默认 40 预算，但每块首次尝试不应被预算拦住。
  String manyChunks(int n) => List.generate(
        n,
        (i) => '${i + 1}．${String.fromCharCode(0x4e00 + i) * 2100}',
      ).join(String.fromCharCode(10));

  group('P1-1 请求预算与取消', () {
    test('持续 429 不拆半：单块最多 3 次重试即止', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return error(429, 'rate limited');
      });
      final service = AIService(settings(),
          client: client, retryDelay: (_) => Duration.zero);

      final result = await service.parseQuestionsFromRawText(
          longSingleQuestion(), 0, null);

      expect(result.questions, isEmpty);
      expect(result.errors, hasLength(1));
      expect(result.errors.single, contains('429'));
      expect(calls, 3,
          reason: '429 拆半只会把请求数成倍放大，两半同样失败');
      service.dispose();
    });

    test('断网（SocketException）不拆半：请求数仍是 3 次上限', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        throw const SocketException('network down');
      });
      final service = AIService(settings(),
          client: client, retryDelay: (_) => Duration.zero);

      final result = await service.parseQuestionsFromRawText(
          longSingleQuestion(), 0, null);

      expect(result.questions, isEmpty);
      expect(result.errors.single, contains('AI请求失败'));
      expect(calls, 3, reason: '网络异常拆半没有意义，旧实现会放大到 21 次');
      service.dispose();
    });

    test('重试预算耗尽后停止重试，首次尝试不受影响', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return error(429, 'rate limited');
      });
      final service = AIService(settings(),
          client: client,
          importRequestBudget: 4,
          retryDelay: (_) => Duration.zero);

      final result = await service.parseQuestionsFromRawText(
          threeChunks(), 0, null);

      // 3 块各 1 次首次尝试（免费）+ 4 次重试 = 7 次。
      expect(calls, 7, reason: '预算只限重试，不再把首次请求算进去');
      expect(result.errors.any((e) => e.contains('上限')), isTrue,
          reason: '预算耗尽要给出人话，而不是静默丢弃剩余块');
      service.dispose();
    });

    test('块数超过预算也不丢题（首次尝试不计数）', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return ok(validJson);
      });
      final service = AIService(settings(),
          client: client,
          importRequestBudget: 40,
          retryDelay: (_) => Duration.zero);

      // 42 块 > 40 预算：旧实现第 41 块起直接报预算耗尽，这里必须全解析。
      final result = await service.parseQuestionsFromRawText(
          manyChunks(42), 0, null);

      expect(calls, 42, reason: '每块首次尝试都应发出');
      expect(result.questions, hasLength(42));
      expect(result.errors, isEmpty);
      service.dispose();
    });

    test('取消令牌让在途请求立即返回，后续请求数不再增长', () async {
      final token = AIParseCancellationToken();
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        // 模拟用户在第 1 个请求在途时点了「取消」
        token.cancel();
        return ok(validJson);
      });
      final service = AIService(settings(),
          client: client, retryDelay: (_) => Duration.zero);

      final result = await service.parseQuestionsFromRawText(
          longSingleQuestion(), 0, null,
          cancelToken: token);

      expect(calls, 1);
      expect(token.isCancelled, isTrue);
      expect(result.errors.join(), contains('已取消导入'));
      service.dispose();
    });

    test('只有空响应才拆半；拆半后进度按实际子块计数', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        // 前三口是整块的 3 次空响应重试，之后两半各救回一次
        if (calls <= 3) return ok('');
        return ok(validJson);
      });
      final service = AIService(settings(),
          client: client, retryDelay: (_) => Duration.zero);
      final progress = <(double, int)>[];

      final result = await service.parseQuestionsFromRawText(
          longSingleQuestion(), 0, (done, total) => progress.add((done, total)));

      expect(result.questions, hasLength(2), reason: '两半各救回一道题');
      expect(calls, 5, reason: '整块 3 次空响应 + 两半各 1 次');
      expect(progress.last, (2.0, 2),
          reason: '拆半后进度按两个子块计，而不是原始块数 1');
      service.dispose();
    });

    test('开始解析立刻上报 0/N，并逐次上报「第几次尝试」', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (calls == 1) return error(429, 'rate limited');
        return ok(validJson);
      });
      final service = AIService(settings(),
          client: client, retryDelay: (_) => Duration.zero);
      final progress = <(double, int)>[];
      final statuses = <String>[];

      final result = await service.parseQuestionsFromRawText(
        '1．测试题干\nA. 甲\nB. 乙\n答案：A',
        0,
        (done, total) => progress.add((done, total)),
        onStatus: statuses.add,
      );

      expect(progress.first, (0.0, 1),
          reason: '进入 AI 阶段就要把进度打到 0/N，别让界面停在上一阶段的 90%');
      expect(result.questions, hasLength(1));
      expect(statuses.first, contains('第 1/3 次尝试'));
      expect(progress.any((p) => p.$1 > 0 && p.$1 < 1), isTrue,
          reason: '块内重试也要推进小数进度，进度条不能停在整块分界线上');
      expect(progress.every((p) => p.$1 >= 0 && p.$1 <= p.$2), isTrue,
          reason: '小数进度只能逼近整块，不能把已完成块数顶过总块数');
      expect(statuses.any((s) => s.contains('第 2/3 次尝试')), isTrue,
          reason: '重试要让用户看见，而不是静默等 60s');
      service.dispose();
    });
  });
}
