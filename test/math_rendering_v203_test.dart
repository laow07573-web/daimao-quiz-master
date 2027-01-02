import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/theme_service.dart';
import 'package:flashcard_app/utils/math_symbol_normalizer.dart';
import 'package:flashcard_app/utils/math_text_renderer.dart';
import 'package:flashcard_app/widgets/ai_response_widget.dart';
import 'package:flashcard_app/widgets/markdown_note_view.dart';

String _collectPlainText(WidgetTester tester) {
  final buf = StringBuffer();
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    buf.writeln(rich.text.toPlainText());
  }
  return buf.toString();
}

Widget _wrapWithTheme(Widget child) {
  final theme = ThemeService().themeData;
  return MaterialApp(
    theme: theme,
    home: Scaffold(
      body: SingleChildScrollView(child: child),
    ),
  );
}

void main() {
  group('AiResponseWidget & MarkdownNoteView multiline math', () {
    testWidgets('screenshot 2 exact multiline \\[...\\] renders without raw markup',
        (tester) async {
      const raw = r'''核心解析：由复合函数求导法则，$y=\ln 2x$ 可视为 $\ln u$ 与 $u=2x$ 的复合，故
\[
\frac{dy}{dx}=\frac{1}{2x}\cdot 2=\frac{1}{x},
\]
于是 $dy=\frac{1}{x}dx$。''';

      await tester.pumpWidget(_wrapWithTheme(const AiResponseWidget(text: raw)));
      final rendered = _collectPlainText(tester);

      expect(rendered, isNot(contains(r'\[')));
      expect(rendered, isNot(contains(r'\]')));
      expect(rendered, isNot(contains(r'\frac')));
      expect(rendered, isNot(contains(r'\cdot')));
      expect(rendered, isNot(contains(r'\ln')));
      expect(rendered, contains('核心解析'));
      expect(rendered, contains('dy'));
      expect(rendered, contains('dx'));
      expect(rendered, contains('2x'));
    });

    testWidgets('multiline aligned, array, pmatrix and fenced code render cleanly',
        (tester) async {
      const raw = r'''推导过程：
$$
\begin{aligned}
f(x) &= x^2 + 1 \\
f'(x) &= 2x
\end{aligned}
$$
$$
\begin{array}{cc}
1 & 2 \\
3 & 4
\end{array}
$$
```python
print("ok")
```''';

      await tester.pumpWidget(_wrapWithTheme(const AiResponseWidget(text: raw)));
      final rendered = _collectPlainText(tester);

      expect(rendered, isNot(contains(r'$$')));
      expect(rendered, isNot(contains(r'\begin{aligned}')));
      expect(rendered, isNot(contains(r'\end{aligned}')));
      expect(rendered, isNot(contains('endaligned')));
      expect(rendered, isNot(contains(r'\begin{array}')));
      expect(rendered, isNot(contains('```')));
      expect(rendered, contains('print("ok")'));
    });

    testWidgets(r'table cell with \( |x| \) and section line with $A^{**}$ work',
        (tester) async {
      const raw = r'''**核心解析：** 矩阵 $A^{**}$ 满足下列关系。

| 表达式 | 结果 |
| --- | --- |
| \(|x|\) | 非负 |
| \(P(A|B)\) | 条件概率 |''';

      await tester.pumpWidget(_wrapWithTheme(const AiResponseWidget(text: raw)));
      final rendered = _collectPlainText(tester);

      expect(rendered, isNot(contains(r'\(')));
      expect(rendered, isNot(contains(r'\)')));
      expect(rendered, isNot(contains('**核心解析')));
      expect(rendered, contains('核心解析：矩阵 A'));
      expect(rendered, contains('非负'));
      expect(rendered, contains('条件概率'));
      expect(rendered, contains('P(A|B)'));
    });

    testWidgets('MarkdownNoteView renders multiline display math and bold math',
        (tester) async {
      const note = r'''笔记：*向量 $a^* + b^*$* 的模长为：
\[
\vec{v} = \frac{1}{\sqrt{2}} \begin{pmatrix} 1 \\ 1 \end{pmatrix}
\]''';

      await tester.pumpWidget(_wrapWithTheme(const MarkdownNoteView(text: note)));
      final rendered = _collectPlainText(tester);

      expect(rendered, isNot(contains(r'\[')));
      expect(rendered, isNot(contains(r'\]')));
      expect(rendered, isNot(contains(r'\frac')));
      expect(rendered, isNot(contains(r'\begin{pmatrix}')));
      expect(rendered, contains('→'));
      expect(rendered, contains('√2'));
    });
  });

  group('MathTextRenderer & MathSymbolNormalizer', () {
    test('normalizes 0xF0A2 prime, 0xF06A phi, 0xF051 context, and U+1D465 math italic',
        () {
      expect(MathSymbolNormalizer.normalize('f\uF0A2(x)'), equals('f′(x)'));
      expect(MathSymbolNormalizer.normalize('\uF06A'), equals('φ'));
      expect(MathSymbolNormalizer.normalize('sin \uF051'), equals('sin Θ'));
      expect(MathSymbolNormalizer.normalize('。\uF051 x>0'), equals('。∵ x>0'));
      // 0x1D465 = MATHEMATICAL ITALIC SMALL X (𝑥), 0x1D466 = 𝑦
      expect(MathSymbolNormalizer.normalize('𝑥 + 𝑦 = 1'), equals('x + y = 1'));
    });

    testWidgets('renders \\left. \\right|, \\mathbb{R}, bare \\frac, and stacked accents',
        (tester) async {
      await tester.pumpWidget(
        _wrapWithTheme(
          Column(
            children: [
              MathTextRenderer.buildText(r'$\left. F(x) \right|_0^1, x \in \mathbb{R}$'),
              MathTextRenderer.buildText(r'结果是 \frac{1}{2}，且 \alpha + \beta = \gamma'),
              MathTextRenderer.buildText(r'$\vec{a} + \hat{b} + \widetilde{c} + x^{n+1}$'),
            ],
          ),
        ),
      );
      final rendered = _collectPlainText(tester);

      expect(rendered, isNot(contains(r'\left')));
      expect(rendered, isNot(contains(r'\right')));
      expect(rendered, isNot(contains(r'. F(x)')));
      expect(rendered, isNot(contains(r'\frac')));
      expect(rendered, isNot(contains(r'\alpha')));
      expect(rendered, isNot(contains('\u20D7')));
      expect(rendered, isNot(contains('\u0302')));
      expect(rendered, isNot(contains('\u0303')));
      expect(rendered, isNot(contains('⁽')));
      expect(rendered, contains('ℝ'));
      expect(rendered, contains('α'));
      expect(rendered, contains('→'));
      expect(rendered, contains('xⁿ⁺¹'));
    });

    test('buildFormulaSpans normalizes PUA and Math Alphanumeric symbols', () {
      final spans = MathTextRenderer.buildFormulaSpans('𝑥\uF0B2 + \uF06C', null);
      final text = TextSpan(children: spans).toPlainText();
      expect(text, contains('x″'));
      expect(text, contains('λ'));
    });
  });

  group('AIService JSON LaTeX escape repair', () {
    test('repairs unescaped LaTeX backslashes before jsonDecode', () {
      const brokenJson =
          r'{"questions":[{"title":"求 \frac{1}{2} \times \begin{pmatrix} 1 \\ 2 \end{pmatrix} \right|","options":["\alpha","\theta"],"correct_answer":"A"}]}';
      final repaired = AIService.repairJsonLatexEscapes(brokenJson);
      final decoded = jsonDecode(repaired) as Map<String, dynamic>;
      final q = (decoded['questions'] as List).first as Map<String, dynamic>;
      expect(q['title'], contains(r'\frac{1}{2}'));
      expect(q['title'], contains(r'\times'));
      expect(q['title'], contains(r'\begin{pmatrix}'));
      expect(q['title'], contains(r'\right|'));
      expect(q['options'][0], equals(r'\alpha'));
      expect(q['options'][1], equals(r'\theta'));
    });

    test('repairs control characters produced by corrupted JSON decode', () {
      const corrupted = '\frac{1}{2} \times \begin{pmatrix} 1 \right)';
      final fixed = AIService.repairCorruptedLatexControlChars(corrupted);
      expect(fixed, equals(r'\frac{1}{2} \times \begin{pmatrix} 1 \right)'));
    });

    test('does not corrupt ambiguous short prose escapes or Digamma', () {
      const proseJson = r'{"title":"line1\ne = mc^2\tan apple\r\nend"}';
      final repaired = AIService.repairJsonLatexEscapes(proseJson);
      final decoded = jsonDecode(repaired) as Map<String, dynamic>;
      expect(decoded['title'], contains('\ne = mc^2'));
      expect(decoded['title'], contains('\tan apple'));
      // U+1D7CA = Mathematical Bold Capital Digamma, must NOT wrap to Α
      expect(MathSymbolNormalizer.normalize('\u{1D7CA}'), isNot(equals('Α')));
    });

    testWidgets(r'escaped \$ vs \\$, \sqrt[3] {8}, nested env, and inline backtick',
        (tester) async {
      const raw = r'''价格 \$100，公式 \\$x = \sqrt[3] {8}$。行内代码 `\[` 不吞下文。
\begin{aligned}
M &= \begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix} \\
\det(M) &= -2
\end{aligned}
结尾文字正常可见''';

      await tester.pumpWidget(_wrapWithTheme(const AiResponseWidget(text: raw)));
      final rendered = _collectPlainText(tester);

      expect(rendered, contains(r'$100'));
      expect(rendered, contains('³√8'));
      expect(rendered, contains(r'\['));
      expect(rendered, contains('结尾文字正常可见'));
      expect(rendered, isNot(contains(r'\begin{aligned}')));
      expect(rendered, isNot(contains(r'\begin{pmatrix}')));
    });
  });
}
