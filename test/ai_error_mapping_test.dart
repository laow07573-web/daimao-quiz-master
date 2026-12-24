// AI 调用健壮性回归：空响应重试、402 终态人话、非法 JSON 干净报错。
// 背景：用户导入题库时第 4 块报「响应不是合法 JSON (Unexpected end of input
// at character 1)」——空内容一路走到 jsonDecode('') 炸出异常堆栈；随后实测
// 账户已 402 Insufficient Balance。这里把三类失败的可读性与重试行为钉死。
import 'dart:convert';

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

  http.Response chat(int status, {String? content, String? rawBody}) {
    if (rawBody != null) {
      return http.Response(rawBody, status,
          headers: {'content-type': 'application/json; charset=utf-8'});
    }
    // charset=utf-8 不能省：package:http 对无 charset 的响应默认 latin1，
    // 响应体里的中文会直接炸在构造时（真实服务端都带 charset，应用侧走 bodyBytes）
    return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': content}
            }
          ],
          'usage': {'total_tokens': 10},
        }),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'});
  }

  test('402 余额不足：人话报错 + 终态不重试（1 次调用即止）', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      return chat(402,
          rawBody:
              '{"error":{"message":"Insufficient Balance","type":"unknown_error"}}');
    });
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．测试题干\nA．甲', 0, null);
    expect(res.errors.single, contains('账户余额不足'));
    expect(res.errors.single, contains('402'));
    expect(res.errors.single, isNot(contains('PERMANENT')), reason: '内部标记不出现在用户文案');
    expect(calls, 1, reason: '402 是终态错误，不该浪费重试');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('404 地址不存在：人话提示完整路径 + 终态不重试', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      return chat(404, rawBody: '{"error":{"message":"Not Found"}}');
    });
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．测试题干\nA．甲', 0, null);
    expect(res.errors.single, contains('404'));
    expect(res.errors.single, contains('API 地址'));
    expect(res.errors.single, isNot(contains('未知错误')));
    expect(res.errors.single, isNot(contains('PERMANENT')));
    expect(calls, 1, reason: '404 是终态错误，重试无益');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('空响应：重试 3 次后报「空响应」，绝不抛 FormatException 堆栈', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      return chat(200, content: '');
    });
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．测试题干\nA．甲', 0, null);
    expect(res.errors.single, contains('AI 返回了空响应'));
    expect(res.errors.single, isNot(contains('FormatException')));
    expect(calls, 3, reason: '瞬时空响应值得重试');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('只剩围栏的响应也算空响应', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      return chat(200, content: '```json\n```');
    });
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．测试题干\nA．甲', 0, null);
    expect(res.errors.single, contains('AI 返回了空响应'));
    expect(calls, greaterThanOrEqualTo(1));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('非法 JSON：报错收敛为人话（不带异常串）', () async {
    final client = MockClient((req) async => chat(200, content: '完全不是 JSON 也没有抢修点'));
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．测试题干\nA．甲', 0, null);
    expect(res.errors.single, contains('响应不是合法 JSON'));
    expect(res.errors.single, isNot(contains('FormatException')));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('正常响应对照：题目照常解析', () async {
    final client = MockClient((req) async => chat(200,
        content: '{"questions":[{"title":"肽键是","options":["甲","乙"],'
            '"correct_answer":"A","question_type":"single_choice"}]}'));
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．肽键是\nA．甲\nB．乙', 0, null);
    expect(res.questions, hasLength(1));
    expect(res.questions.single.title, '肽键是');
  });

  test('isAiError：带空格的「AI 解析生成失败」也要判为错误（漏判回归）', () {
    expect(AIService.isAiError('AI 解析生成失败：响应不是合法 JSON'), isTrue);
    expect(AIService.isAiError('AI返回了空响应（可能是限流或账户余额不足）'), isTrue);
    expect(AIService.isAiError('AI服务返回错误 (402)：账户余额不足'), isTrue);
    expect(AIService.isAiError('肽键是蛋白质的基本结构单位'), isFalse);
  });

  // 2026-10-21 真机反馈：PDF 导入「多块内容返回空响应」「选择题被判成填空题」。
  // 下面三条把新增的救回策略钉住：关 json 模式重试 / 整块拆半重试 / 只救回一半。
  const oneQuestion =
      '{"questions":[{"title":"肽键是","options":["甲","乙"],"correct_answer":"A",'
      '"question_type":"single_choice"}]}';

  test('空响应后关掉 json 模式重试：第二次就成，题目照常入库', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      final usesJson = req.body.contains('response_format');
      return usesJson ? chat(200, content: '') : chat(200, content: oneQuestion);
    });
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText('1．肽键是\nA．甲\nB．乙', 0, null);
    expect(calls, 2, reason: '第一次 json 模式空响应，第二次关掉就该成');
    expect(res.questions, hasLength(1));
    expect(res.questions.single.questionType, 'single_choice');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('整块空响应：对半拆开后两半都救回，合并成 2 题', () async {
    var calls = 0;
    final client = MockClient((req) async {
      calls++;
      // 前 3 次是整块（含两段标记），之后是拆开的半块：各自只含一段标记。
      final body = req.body;
      final both = body.contains('AAA') && body.contains('BBB');
      if (both) return chat(200, content: '');
      final title = body.contains('AAA') ? '前半题' : '后半题';
      return chat(200,
          content:
              '{"questions":[{"title":"$title","options":["甲","乙"],"correct_answer":"A",'
              '"question_type":"single_choice"}]}');
    });
    final long = '1．AAA ${'甲' * 200}\nA．甲\nB．乙\n\n2．BBB ${'乙' * 200}\nA．丙\nB．丁';
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText(long, 0, null);
    expect(res.questions, hasLength(2), reason: '两半都救回');
    expect(res.questions.map((q) => q.title), containsAll(['前半题', '后半题']));
    expect(calls, 5, reason: '整块 3 次 + 两半各 1 次');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('只救回一半：成功的一半入库，失败的半块进 errors', () async {
    final client = MockClient((req) async {
      final body = req.body;
      final both = body.contains('AAA') && body.contains('BBB');
      if (both) return chat(200, content: '');
      if (body.contains('AAA')) return chat(200, content: oneQuestion);
      return chat(200, content: '');
    });
    final long = '1．AAA ${'甲' * 200}\nA．甲\nB．乙\n\n2．BBB ${'乙' * 200}\nA．丙\nB．丁';
    final res = await AIService(settings(), client: client)
        .parseQuestionsFromRawText(long, 0, null);
    expect(res.questions, hasLength(1));
    expect(res.errors, isNotEmpty);
    expect(res.errors.join(), contains('空响应'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
