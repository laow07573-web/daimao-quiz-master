import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_image.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/image_occlusion.dart';
import 'package:flashcard_app/utils/math_answer_matcher.dart';
import 'package:flashcard_app/widgets/quiz/image_occlusion_panel.dart';

// 1x1 透明 PNG，用于测试图片遮挡渲染
final Uint8List _kTinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  group('MathAnswerMatcher 计算题数值等价与单位归一', () {
    test('小数 / 分数 / 百分数 / 科学计数法等价判对', () {
      expect(MathAnswerMatcher.isEquivalent('0.75', '3/4'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('75%', '0.75'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('3/4', '75％'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('1.2e-3', '0.0012'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('1.2×10^-3', '1.2e-3'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('1.2×10⁻³', '0.0012'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('2π', '6.2832'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('√2', '1.4142'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('0.74', '0.75'), isFalse);
    });

    test('单位归一与容错（同单位不同写法判对，不同单位判错）', () {
      expect(MathAnswerMatcher.isEquivalent('9.8m/s^2', '9.8 m/s²'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('9.8 m·s⁻²', '9.8 m/s^2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('37℃', '37 摄氏度'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('9.8', '9.8 m/s^2'), isTrue);
      expect(MathAnswerMatcher.isEquivalent('9.8 km/h', '9.8 m/s'), isFalse);
    });

    test('QuizService.judgeAnswer 对 calc 与数值 fill_blank 均生效', () {
      final now = DateTime.now().toIso8601String();
      final calcQ = Question(
        bankId: 1,
        title: '计算加速度',
        correctAnswer: '9.8 m/s²',
        questionType: 'calc',
        createdAt: now,
      );
      expect(QuizService.judgeAnswer(calcQ, '9.8m/s^2'), isTrue);
      expect(QuizService.judgeAnswer(calcQ, '10 m/s^2'), isFalse);

      final fillQ = Question(
        bankId: 1,
        title: '概率为（）',
        correctAnswer: '3/4',
        questionType: 'fill_blank',
        createdAt: now,
      );
      expect(QuizService.judgeAnswer(fillQ, '0.75'), isTrue);
      expect(QuizService.judgeAnswer(fillQ, '75%'), isTrue);
    });
  });

  group('OcclusionBox 与 JSON 导入（图遮 + 计算题）', () {
    test('OcclusionBox 序列化/反序列化往返且边界夹取安全', () {
      final raw = OcclusionBox.encodeList(const [
        OcclusionBox(id: 'a', x: 0.1, y: 0.2, w: 0.3, h: 0.15, label: '左心室'),
        OcclusionBox(id: 'b', x: 0.5, y: 0.6, w: 0.2, h: 0.1),
      ]);
      final list = OcclusionBox.decodeList(raw);
      expect(list.length, 2);
      expect(list[0].label, '左心室');
      expect(list[1].x, closeTo(0.5, 0.001));
      expect(OcclusionBox.decodeList('bad json'), isEmpty);
    });

    test('JSON 导入自动识别 occlusions 与 calc 题型', () async {
      final tmp = Directory.systemTemp.createTempSync('mj_p3_import_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final file = File('${tmp.path}/p3_sample.json');
      await file.writeAsString(jsonEncode([
        {
          'title': '指出心脏结构 {{img:0}}',
          'answer': '1. 左心室',
          'occlusions': [
            {'x': 0.2, 'y': 0.3, 'w': 0.25, 'h': 0.12, 'label': '左心室'},
          ],
          'images': [
            {
              'position': 0,
              'mime': 'image/png',
              'width': 100,
              'height': 100,
              'data_b64': base64Encode(_kTinyPng),
            },
          ],
        },
        {
          'title': '求自由落体加速度',
          'type': '计算题',
          'answer': '9.8 m/s²',
        },
      ]));

      final (groups, err) = await BankFileService.parseJsonFile(file.path);
      expect(err, isNull);
      final qs = groups.values.first;
      expect(qs.length, 2);
      expect(qs[0].questionType, 'image_occlusion');
      expect(qs[0].occlusionBoxes.length, 1);
      expect(qs[0].occlusionBoxes.first.label, '左心室');
      expect(qs[1].questionType, 'calc');
      expect(qs[1].typeLabel, '计算');
    });
  });

  group('ImageOcclusionPanel 组件交互', () {
    testWidgets('点击遮挡框揭开后展开 FSRS 四档评分并正确回调', (tester) async {
      final occJson = OcclusionBox.encodeList(const [
        OcclusionBox(id: 'm1', x: 0.2, y: 0.2, w: 0.3, h: 0.2, label: '主动脉'),
      ]);
      final q = Question(
        id: 9,
        bankId: 1,
        title: '辨认血管 {{img:0}}',
        correctAnswer: '主动脉',
        questionType: 'image_occlusion',
        occlusionJson: occJson,
        createdAt: DateTime.now().toIso8601String(),
        images: [
          QuestionImage(
            position: 0,
            mime: 'image/png',
            width: 200,
            height: 150,
            content: _kTinyPng,
          ),
        ],
      );

      int? pickedRating;
      bool? pickedCorrect;

      await tester.pumpWidget(ChangeNotifierProvider<ThemeService>(
        create: (_) => ThemeService(),
        child: MaterialApp(
          theme: ThemeService().themeData,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ImageOcclusionPanel(
                question: q,
                memorizeMode: false,
                isSettled: false,
                settledIsCorrect: false,
                submitting: false,
                onCommitRating: (r, c) {
                  pickedRating = r;
                  pickedCorrect = c;
                },
                onSaveBoxes: (_) async {},
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('已揭开 0/1'), findsOneWidget);
      expect(find.text('全部揭开并评分'), findsOneWidget);

      await tester.tap(find.text('全部揭开并评分'));
      await tester.pumpAndSettle();

      expect(find.text('已揭开 1/1'), findsOneWidget);
      expect(find.textContaining('参考标注：主动脉'), findsOneWidget);

      await tester.ensureVisible(find.text('记得'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('记得'));
      await tester.pump();
      expect(pickedRating, 3);
      expect(pickedCorrect, isTrue);
    });
  });
}