import '../models/question.dart';
import '../models/question_image.dart';

/// 题目配图占位符：`{{img:N}}`，N 为题内槽位（0 起）。
/// 取双花括号是因为中文试卷正文里几乎不会出现，AI 也不易误改写。
final RegExp questionImageTokenPattern = RegExp(r'\{\{img:(\d+)\}\}');

/// 抢修归一用的容错形态：`{{img:3}}` / `{{图3}}` / `img:3`。
/// 刻意不含 `[图3]`/`【图3】`——试卷正文里「如[图3]所示」是真实文字，
/// 误认成占位符会吞掉正文。
final RegExp _tolerantTokenPattern = RegExp(
    r'\{\{\s*(?:img|图)\s*:?\s*(\d+)\s*\}\}|(?<![A-Za-z0-9_])img\s*:\s*(\d+)');

/// 题目文本片段：文字段或图片槽位（图文交替的内容流）
sealed class QuestionTextSegment {
  const QuestionTextSegment();
}

class QuestionTextRun extends QuestionTextSegment {
  const QuestionTextRun(this.text);
  final String text;
}

class QuestionImageSlot extends QuestionTextSegment {
  const QuestionImageSlot(this.slot);
  final int slot;
}

/// 把题目文本切成「文字段 ↔ 图片槽位」交替序列（按出现顺序）
List<QuestionTextSegment> splitByImageTokens(String text) {
  final out = <QuestionTextSegment>[];
  var cursor = 0;
  for (final m in questionImageTokenPattern.allMatches(text)) {
    final slot = int.tryParse(m.group(1)!);
    if (slot == null) continue;
    if (m.start > cursor) out.add(QuestionTextRun(text.substring(cursor, m.start)));
    out.add(QuestionImageSlot(slot));
    cursor = m.end;
  }
  if (cursor < text.length) out.add(QuestionTextRun(text.substring(cursor)));
  return out;
}

/// 文本中出现的图片槽位（升序去重）
Set<int> imageSlotsIn(String text) {
  final out = <int>{};
  for (final m in questionImageTokenPattern.allMatches(text)) {
    final slot = int.tryParse(m.group(1)!);
    if (slot != null) out.add(slot);
  }
  return out;
}

/// 摘要用：去掉占位符（列表行/单行标题里无法内联出图，只留纯文字）
String stripImageTokens(String text) =>
    text.replaceAll(questionImageTokenPattern, '').replaceAll(RegExp(r'\s+'), ' ').trim();

/// 抢修归一：把 AI 改写过的容错形态恢复成规范 `{{img:N}}`
String normalizeImageTokens(String text) {
  return text.replaceAllMapped(_tolerantTokenPattern, (m) {
    final n = m.group(1) ?? m.group(2);
    return '{{img:$n}}';
  });
}

/// 一题的图文重排结果：文本已按题内槽位重编，[images] 为该题配图
typedef QuestionImagesRewrite = ({
  String title,
  List<String> options,
  String? analysis,
  String? material,
  List<QuestionImage> images,
});

/// 把题目的 (title, options, analysis, material) 里的图片槽位按阅读顺序
/// 重编为题内 0..m-1，并从 [pool]（文档级全局槽位 → 图）产出该题配图。
///
/// [pool] 里没有的槽位仍保留占位（渲染时显示「图片缺失」），绝不静默丢图位。
/// 入口先做 [normalizeImageTokens]，容错形态一并归一。
QuestionImagesRewrite rewriteQuestionImages({
  required String title,
  required List<String> options,
  required String? analysis,
  String? material,
  required Map<int, QuestionImage> pool,
}) {
  var next = 0;
  final images = <QuestionImage>[];

  String mapText(String s) {
    final normalized = normalizeImageTokens(s);
    return normalized.replaceAllMapped(questionImageTokenPattern, (m) {
      final global = int.tryParse(m.group(1)!);
      if (global == null) return m.group(0)!;
      final local = next++;
      final src = pool[global];
      if (src != null) images.add(src.asDraftAt(local));
      return '{{img:$local}}';
    });
  }

  return (
    title: mapText(title),
    options: options.map(mapText).toList(),
    analysis: analysis == null ? null : mapText(analysis),
    material: material == null ? null : mapText(material),
    images: images,
  );
}

/// 编辑保存后的删除清理：把 [deletedSlots] 对应的占位符从所有文本字段清掉。
/// 图片删除即从题目内容中移除（含不可编辑的选项/解析/材料字段）。
({String title, List<String> options, String? analysis, String? material})
    stripDeletedImageSlots({
  required String title,
  required List<String> options,
  required String? analysis,
  String? material,
  required Set<int> deletedSlots,
}) {
  String strip(String s) {
    var out = s;
    for (final slot in deletedSlots) {
      out = out.replaceAll('{{img:$slot}}', '');
    }
    return out;
  }

  return (
    title: strip(title),
    options: options.map(strip).toList(),
    analysis: analysis == null ? null : strip(analysis),
    material: material == null ? null : strip(material),
  );
}

/// 导入物化结果
class MaterializeResult {
  const MaterializeResult({required this.questions, required this.orphans});
  final List<Question> questions;

  /// AI 丢掉占位符、又挂不上题的图（全局槽位 → 图）：预览页手动指派
  final Map<int, QuestionImage> orphans;
}

/// 导入物化：把 AI 解析出的题目（文本带文档级全局 `{{img:N}}`）重编为题内槽位，
/// 并把 [pool] 里的图挂到各题上（图片是题目的一部分，随题走）。
///
/// AI 丢掉占位符的图不静默丢：结合单调区间与已匹配邻居漂移做安全补挂
/// （解答图 `:ans` 落进 `analysis` 而非 `title`）；有歧义或越界的留在
/// [MaterializeResult.orphans]，由预览页手动指派，绝不乱串给相邻题。
MaterializeResult materializeQuestionImages({
  required List<Question> questions,
  required Map<int, QuestionImage> pool,
}) {
  // 先把容错占位符（如 {{图3}}、img:3）归一为规范 {{img:N}}，确保后续
  // 「上图」搬移和 used 统计与 rewriteQuestionImages 完全同口径（防重复挂图）。
  final moved = [
    for (final q in questions)
      q.copyWith(
        title: normalizeImageTokens(q.title),
        options: q.options.map(normalizeImageTokens).toList(),
        analysis: q.analysis == null ? null : normalizeImageTokens(q.analysis!),
        material: q.material == null ? null : normalizeImageTokens(q.material!),
      ),
  ];

  // 「上图所示」版式：图在两题之间时，占位符会以上一题的尾巴收场。
  // 下一题首行提到上图/前图且本身尚未带前置图、上一题未明示「如图/下图」归己时，
  // 把尾巴上连续的非解答占位符搬到该题最前——原地顺次更新不跳过 i+1，连续两题都是「上图」也能逐题搬移。
  final trailingSingle = RegExp(r'\{\{img:(\d+)\}\}\s*$');
  final leadingImgPattern = RegExp(r'^\s*\{\{img:\d+\}\}');
  final prevOwnsFigurePattern = RegExp(r'(?:如图|下图|图示|见图)\s*$');
  for (var i = 0; i + 1 < moved.length; i++) {
    if (leadingImgPattern.hasMatch(moved[i + 1].title)) continue;
    if (RegExp(r'上图|前图').hasMatch(moved[i + 1].title.split('\n').first)) {
      var title = moved[i].title.trimRight();
      final peeled = <String>[];
      while (true) {
        final m = trailingSingle.firstMatch(title);
        if (m == null) break;
        final g = int.tryParse(m.group(1)!);
        if (g == null || isAnswerFigureAnchor(pool[g]?.anchor)) break;
        peeled.add(m.group(0)!.trim());
        title = title.substring(0, m.start).trimRight();
      }
      if (peeled.isNotEmpty && !prevOwnsFigurePattern.hasMatch(title)) {
        final tokens = peeled.reversed.join(' ');
        moved[i] = moved[i].copyWith(title: title);
        moved[i + 1] =
            moved[i + 1].copyWith(title: '$tokens\n${moved[i + 1].title}');
      }
    }
  }

  final used = <int>{};
  final slotQuestions = <int, Set<int>>{};
  for (var qi = 0; qi < moved.length; qi++) {
    final q = moved[qi];
    void record(String? s) {
      if (s == null) return;
      for (final g in imageSlotsIn(s)) {
        used.add(g);
        if (pool.containsKey(g)) {
          (slotQuestions[g] ??= <int>{}).add(qi);
        }
      }
    }

    record(q.title);
    for (final o in q.options) {
      record(o);
    }
    record(q.analysis);
    record(q.material);
  }
  // 仅采信存在于 pool 中且未跨题重复引用的槽位作为单调边界锚点（防 AI 幻觉 {{img:999}} 污染区间）
  final matchedSlotToQ = <int, int>{};
  slotQuestions.forEach((g, qs) {
    if (qs.length == 1) matchedSlotToQ[g] = qs.single;
  });

  final out = <Question>[];
  for (final q in moved) {
    final r = rewriteQuestionImages(
      title: q.title,
      options: q.options,
      analysis: q.analysis,
      material: q.material,
      pool: pool,
    );
    out.add(q.copyWith(
      title: r.title,
      options: r.options,
      analysis: r.analysis,
      material: r.material,
      images: r.images,
    ));
  }

  final orphans = <int, QuestionImage>{};
  pool.forEach((g, img) {
    if (used.contains(g)) return;
    final rawOrdinal = expectedQuestionIndexFromAnchor(img.anchor);
    if (rawOrdinal == null) {
      orphans[g] = img;
      return;
    }

    int? targetIdx;
    if (matchedSlotToQ.isEmpty) {
      // 没有任何已匹配邻居时（如单图题或全部丢 token），沿用直接期望下标校验
      if (rawOrdinal >= 0 && rawOrdinal < out.length) {
        targetIdx = rawOrdinal;
      }
    } else {
      // 计算单调区间 [lo, hi]：全局槽位递增 → 归属题序单调不减
      var lo = 0;
      var hi = out.length - 1;
      int? leftSlot;
      int? rightSlot;
      matchedSlotToQ.forEach((k, actualQ) {
        if (k < g) {
          if (actualQ > lo) lo = actualQ;
          if (leftSlot == null || k > leftSlot!) leftSlot = k;
        } else if (k > g) {
          if (actualQ < hi) hi = actualQ;
          if (rightSlot == null || k < rightSlot!) rightSlot = k;
        }
      });

      if (lo > hi || out.isEmpty) {
        orphans[g] = img;
        return;
      }

      final leftExp = leftSlot == null
          ? null
          : expectedQuestionIndexFromAnchor(pool[leftSlot!]?.anchor);
      final rightExp = rightSlot == null
          ? null
          : expectedQuestionIndexFromAnchor(pool[rightSlot!]?.anchor);
      final leftDrift = (leftSlot != null && leftExp != null)
          ? matchedSlotToQ[leftSlot!]! - leftExp
          : null;
      final rightDrift = (rightSlot != null && rightExp != null)
          ? matchedSlotToQ[rightSlot!]! - rightExp
          : null;

      if (lo == hi && leftSlot != null && rightSlot != null) {
        // 左右两端均有真实锚点夹住同一题时唯一确定
        targetIdx = lo;
      } else if (leftDrift != null && rightDrift != null) {
        if (leftDrift == rightDrift) {
          final adjusted = rawOrdinal + leftDrift;
          if (adjusted >= lo && adjusted <= hi) {
            targetIdx = adjusted;
          }
        }
      } else {
        // 仅单侧邻居（如首块/尾块失败）时，必须零漂移且原期望题序落在区间内才补挂
        final onlyDrift = leftDrift ?? rightDrift;
        if (onlyDrift == 0 && rawOrdinal >= lo && rawOrdinal <= hi) {
          targetIdx = rawOrdinal;
        }
      }
    }

    if (targetIdx == null || targetIdx < 0 || targetIdx >= out.length) {
      orphans[g] = img;
      return;
    }

    final q = out[targetIdx];
    final slot = nextFreeSlot(q);
    if (isAnswerFigureAnchor(img.anchor)) {
      final prevAnalysis = q.analysis?.trim() ?? '';
      out[targetIdx] = q.copyWith(
        analysis: prevAnalysis.isEmpty
            ? '{{img:$slot}}'
            : '$prevAnalysis\n{{img:$slot}}',
        images: [...q.images, img.asDraftAt(slot)],
      );
    } else {
      out[targetIdx] = q.copyWith(
        title: '${q.title}\n{{img:$slot}}',
        images: [...q.images, img.asDraftAt(slot)],
      );
    }
  });
  return MaterializeResult(questions: out, orphans: orphans);
}

/// anchor 里的期望题序（`页码:y:题序` 或 `页码:y:题序:ans` 第三段）
int? expectedQuestionIndexFromAnchor(String? anchor) {
  if (anchor == null) return null;
  final parts = anchor.split(':');
  if (parts.length < 3) return null;
  return int.tryParse(parts[2]);
}

/// 判断图片 anchor 是否标记为解答/解析区插图（第 4 段为 `ans`）。
bool isAnswerFigureAnchor(String? anchor) {
  if (anchor == null) return false;
  final parts = anchor.split(':');
  return parts.length >= 4 && parts[3] == 'ans';
}

/// 该题下一个可用图片槽位（已用槽位取 max+1；跳过悬空位防串图）
int nextFreeSlot(Question q) {
  var max = -1;
  void scan(String? s) {
    if (s == null) return;
    for (final n in imageSlotsIn(s)) {
      if (n > max) max = n;
    }
  }

  scan(q.title);
  for (final o in q.options) {
    scan(o);
  }
  scan(q.analysis);
  scan(q.material);
  for (final i in q.images) {
    if (i.position > max) max = i.position;
  }
  return max + 1;
}
