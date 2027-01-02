import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/utils/option_shuffler.dart';

Question _makeQuestion({
  int? id = 1,
  String type = 'single_choice',
  String title = '下列哪项正确？',
  List<String> options = const ['甲', '乙', '丙', '丁'],
  String answer = 'B',
}) =>
    Question(
      id: id,
      bankId: 1,
      title: title,
      options: options,
      correctAnswer: answer,
      questionType: type,
      createdAt: '2027-01-02T00:00:00.000',
    );

void main() {
  group('OptionShuffler', () {
    test('skips non-choice and cross-referencing option questions', () {
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(type: 'true_false', options: const ['对', '错']),
        ),
        isTrue,
      );
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(type: 'fill_blank', options: const []),
        ),
        isTrue,
      );
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(type: 'calc', options: const []),
        ),
        isTrue,
      );
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(options: const ['唯一选项']),
        ),
        isTrue,
      );
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(options: const ['甲', '乙', 'A和B都对', '丙']),
        ),
        isTrue,
      );
      expect(
        OptionShuffler.shouldSkipShuffle(
          _makeQuestion(options: const ['甲', '乙', '除C外', '丁']),
        ),
        isTrue,
      );
    });

    test('deterministic non-identity permutation per (seed, questionId)', () {
      final q = _makeQuestion(id: 42);
      final m1 = OptionShuffler.buildForQuestion(q, seed: 123456);
      final m2 = OptionShuffler.buildForQuestion(q, seed: 123456);
      expect(m1.displayToOriginal, equals(m2.displayToOriginal));
      expect(m1.isShuffled, isTrue);

      final shuffled = m1.applyOptions(q.options);
      expect(shuffled.toSet(), equals(q.options.toSet()));
      expect(shuffled.length, equals(q.options.length));
    });

    test('pins all/none-of-the-above tail option at the end', () {
      final q = _makeQuestion(
        id: 7,
        options: const ['甲', '乙', '丙', '以上都正确'],
        answer: 'D',
      );
      for (var seed = 1; seed <= 20; seed++) {
        final m = OptionShuffler.buildForQuestion(q, seed: seed);
        expect(m.displayToOriginal.last, equals(3));
        expect(m.applyOptions(q.options).last, equals('以上都正确'));
        expect(m.isShuffled, isTrue);
      }
    });

    test('bijective display <-> original answer mapping for single and multi',
        () {
      final singleQ = _makeQuestion(id: 10, answer: 'C');
      final m = OptionShuffler.buildForQuestion(singleQ, seed: 999);
      final dispSingle = m.originalAnswerToDisplay('C', isMulti: false);
      expect(m.displayAnswerToOriginal(dispSingle, isMulti: false), equals('C'));
      expect(
        m.optionTextForOriginalLetter(singleQ.options, 'C'),
        equals('丙'),
      );
      expect(m.mappingHint(), contains('现A=原'));

      final multiQ = _makeQuestion(
        id: 11,
        type: 'multi_choice',
        options: const ['一', '二', '三', '四', '五'],
        answer: 'A,C,E',
      );
      final mm = OptionShuffler.buildForQuestion(multiQ, seed: 777);
      final dispMulti = mm.originalAnswerToDisplay('A,C,E', isMulti: true);
      expect(
        mm.displayAnswerToOriginal(dispMulti, isMulti: true),
        equals('A,C,E'),
      );
    });
  });
}
