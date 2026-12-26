import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/question_bank.dart';
import '../services/app_state.dart';
import '../services/theme_service.dart';
import '../utils/design_tokens.dart';
import '../utils/responsive.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import 'bank_questions_screen.dart';
import 'quiz_screen.dart';

/// 循序渐进（v2.0 深度重做）
///
/// - 题库通关仪表盘（进度 % / 正确率 / 待攻克未做 / 错题雷区）
/// - 题号全景热力地图（按入库顺序展示每题对/错/未做状态 + 区间高亮 + 断点标针 + 可点选）
/// - 智能分段闯关（自动按章节或每 20/30/50 题切段，单点套用或直接开刷）
/// - 精准区间控制台（双端滑杆 + 输入框 + 断点续刷/首个未做段预设 + 仅未做/仅错题过滤 + 刷题/背题切换）
class SequentialSetupScreen extends StatefulWidget {
  final int? initialBankId;

  const SequentialSetupScreen({super.key, this.initialBankId});

  @override
  State<SequentialSetupScreen> createState() => _SequentialSetupScreenState();
}

enum _SegmentKind { chapter, step20, step30, step50 }

class _MilestoneBlock {
  const _MilestoneBlock({
    required this.index,
    required this.title,
    required this.from,
    required this.to,
    required this.total,
    required this.answered,
    required this.correct,
    required this.needFix,
  });

  final int index;
  final String title;
  final int from;
  final int to;
  final int total;
  final int answered;
  final int correct;
  final int needFix;

  double get progress => total > 0 ? answered / total : 0;
  double? get accuracy => answered > 0 ? correct / answered : null;
  bool get completed => total > 0 && answered >= total && needFix == 0;
}

class _SequentialSetupScreenState extends State<SequentialSetupScreen> {
  int? _bankId;
  int? _resume;
  SequentialRange? _lastRange;
  List<(SequentialRange, int)> _frequent = const [];
  List<SequentialQuestionSlot> _slots = const [];
  bool _loading = false;
  bool _continueFromLast = false;
  bool _showNumberGrid = false;

  _SegmentKind _segmentKind = _SegmentKind.step20;
  String _scopeFilter = 'all'; // all / unanswered / wrong
  QuizMode _studyMode = QuizMode.normal;

  final _fromCtrl = TextEditingController();
  final _toCtrl = TextEditingController();

  @override
  void dispose() {
    _fromCtrl.dispose();
    _toCtrl.dispose();
    super.dispose();
  }

  QuestionBank? _bankOf(AppState appState) {
    for (final b in appState.banks) {
      if (b.id == _bankId) return b;
    }
    return null;
  }

  bool get _hasChapters =>
      _slots.any((s) => s.chapter != null && s.chapter!.trim().isNotEmpty);

  int _totalOf(QuestionBank bank) =>
      _slots.isNotEmpty ? _slots.length : bank.questionCount;

  Future<void> _selectBank(AppState appState, QuestionBank bank) async {
    setState(() {
      _bankId = bank.id;
      _loading = true;
      _resume = null;
      _lastRange = null;
      _frequent = const [];
      _slots = const [];
      _continueFromLast = false;
      _showNumberGrid = false;
    });
    final history = await appState.getSequentialHistory(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final frequent = await appState.getFrequentRanges(bank.id!, top: 3);
    if (!mounted || _bankId != bank.id) return;
    final resume = await appState.getSequentialResumePoint(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final slots = await appState.getBankSequentialOverview(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final total = slots.isNotEmpty ? slots.length : bank.questionCount;
    final hasChap =
        slots.any((s) => s.chapter != null && s.chapter!.trim().isNotEmpty);

    setState(() {
      _loading = false;
      _resume = resume;
      _lastRange = history.isEmpty ? null : history.first;
      _frequent = frequent;
      _slots = slots;
      _segmentKind = hasChap ? _SegmentKind.chapter : _SegmentKind.step20;
      _continueFromLast = resume != null;
      final from = (resume ?? 1).clamp(1, math.max(1, total));
      _fromCtrl.text = '$from';
      _toCtrl.text = '$total';
    });
  }

  /// 预览题目返回后刷新题库元数据，但不重置用户已编辑的区间、分段模式与题号网格展开状态。
  Future<void> _refreshCurrentBankData(AppState appState, QuestionBank bank) async {
    final oldTotal = _totalOf(bank);
    final prevFrom = int.tryParse(_fromCtrl.text.trim());
    final prevTo = int.tryParse(_toCtrl.text.trim());
    final history = await appState.getSequentialHistory(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final frequent = await appState.getFrequentRanges(bank.id!, top: 3);
    if (!mounted || _bankId != bank.id) return;
    final resume = await appState.getSequentialResumePoint(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final slots = await appState.getBankSequentialOverview(bank.id!);
    if (!mounted || _bankId != bank.id) return;
    final newTotal = slots.length;
    final maxTotal = math.max(1, newTotal);
    final nextFrom =
        newTotal == 0 ? 1 : (prevFrom ?? resume ?? 1).clamp(1, maxTotal);
    final nextTo = newTotal == 0
        ? 0
        : (prevTo == null || prevTo == oldTotal)
            ? newTotal
            : prevTo.clamp(nextFrom, maxTotal);

    setState(() {
      _resume = resume;
      _lastRange = history.isEmpty ? null : history.first;
      _frequent = frequent;
      _slots = slots;
      _fromCtrl.text = '$nextFrom';
      _toCtrl.text = '$nextTo';
    });
  }

  void _setRange(int from, int to, {bool? continueFlag}) {
    setState(() {
      if (continueFlag != null) _continueFromLast = continueFlag;
      _fromCtrl.text = '$from';
      _toCtrl.text = '$to';
    });
  }

  (int from, int to)? _parsedRange(int total) {
    final f = int.tryParse(_fromCtrl.text.trim());
    final t = int.tryParse(_toCtrl.text.trim());
    if (f == null || t == null || f < 1 || t < 1 || f > t || t > total) {
      return null;
    }
    return (f, t);
  }

  int _matchingCount(QuestionBank bank) {
    final total = _totalOf(bank);
    final r = _parsedRange(total);
    if (r == null) return 0;
    final (from, to) = r;
    if (_slots.isEmpty || _scopeFilter == 'all') {
      return to - from + 1;
    }
    var cnt = 0;
    for (var i = from - 1; i < to && i < _slots.length; i++) {
      final s = _slots[i];
      if (_scopeFilter == 'unanswered' && !s.isAnswered) cnt++;
      if (_scopeFilter == 'wrong' && s.isNeedFix) cnt++;
    }
    return cnt;
  }

  List<_MilestoneBlock> _buildMilestones(QuestionBank bank) {
    final total = _totalOf(bank);
    if (total <= 0) return const [];

    if (_segmentKind == _SegmentKind.chapter && _hasChapters) {
      final blocks = <_MilestoneBlock>[];
      var i = 0;
      var idx = 0;
      while (i < _slots.length) {
        final rawChap = (_slots[i].chapter ?? '').trim();
        final label = rawChap.isEmpty ? '未分章节' : rawChap;
        var j = i + 1;
        while (j < _slots.length) {
          final nextRaw = (_slots[j].chapter ?? '').trim();
          if ((nextRaw.isEmpty ? '未分章节' : nextRaw) != label) break;
          j++;
        }
        var answered = 0;
        var correct = 0;
        var needFix = 0;
        for (var k = i; k < j; k++) {
          if (_slots[k].isAnswered) answered++;
          if (_slots[k].isMasteredCorrect) correct++;
          if (_slots[k].isNeedFix) needFix++;
        }
        blocks.add(_MilestoneBlock(
          index: ++idx,
          title: label,
          from: i + 1,
          to: j,
          total: j - i,
          answered: answered,
          correct: correct,
          needFix: needFix,
        ));
        i = j;
      }
      return blocks;
    }

    final step = switch (_segmentKind) {
      _SegmentKind.step20 => 20,
      _SegmentKind.step30 => 30,
      _SegmentKind.step50 => 50,
      _SegmentKind.chapter => 20,
    };
    final blocks = <_MilestoneBlock>[];
    var idx = 0;
    for (var start = 1; start <= total; start += step) {
      final end = math.min(total, start + step - 1);
      var answered = 0;
      var correct = 0;
      var needFix = 0;
      for (var k = start - 1; k < end && k < _slots.length; k++) {
        if (_slots[k].isAnswered) answered++;
        if (_slots[k].isMasteredCorrect) correct++;
        if (_slots[k].isNeedFix) needFix++;
      }
      blocks.add(_MilestoneBlock(
        index: ++idx,
        title: '第 $start–$end 题',
        from: start,
        to: end,
        total: end - start + 1,
        answered: answered,
        correct: correct,
        needFix: needFix,
      ));
    }
    return blocks;
  }

  int? _firstUnansweredOrdinal() {
    for (final s in _slots) {
      if (!s.isAnswered) return s.ordinal;
    }
    return null;
  }

  String _rangeLabel(QuestionBank bank, {bool compact = false}) =>
      _studyMode == QuizMode.memorize ? '开始背题' : '开始刷题';

  Future<void> _start(
    AppState appState,
    QuestionBank bank, {
    int? overrideFrom,
    int? overrideTo,
    String? overrideFilter,
  }) async {
    if (_loading) return;
    final total = _totalOf(bank);
    final from = overrideFrom ?? int.tryParse(_fromCtrl.text.trim());
    final to = overrideTo ?? int.tryParse(_toCtrl.text.trim());
    final filter = overrideFilter ?? _scopeFilter;
    final messenger = ScaffoldMessenger.of(context);
    if (from == null || to == null) {
      messenger.showSnackBar(const SnackBar(content: Text('请填完整的起止题号')));
      return;
    }
    if (from < 1 || to < 1) {
      messenger.showSnackBar(const SnackBar(content: Text('题号从 1 开始')));
      return;
    }
    if (from > to) {
      messenger.showSnackBar(const SnackBar(content: Text('起始题号不能大于结束题号')));
      return;
    }
    if (to > total) {
      messenger
          .showSnackBar(SnackBar(content: Text('该题库只有 $total 题，结束题号超出')));
      return;
    }
    setState(() => _loading = true);
    await appState.startSequentialQuiz(
      bankId: bank.id!,
      from: from,
      to: to,
      filter: filter,
      persistSession: _studyMode != QuizMode.memorize,
    );
    if (!mounted) return;
    setState(() => _loading = false);
    if (appState.quizQuestions.isEmpty) {
      final msg = switch (filter) {
        'unanswered' => '这个区间里的题目都已经做过啦',
        'wrong' => '这个区间里暂无错题或到期题',
        _ => '这个区间里没有题目',
      };
      messenger.showSnackBar(SnackBar(content: Text(msg)));
      return;
    }
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => QuizScreen(quizMode: _studyMode)),
    );
  }

  Widget _buildBankShelf(
      AppState appState, AppThemeColors ac, bool vertical) {
    if (vertical) {
      return GuideAnchor(
        id: GuideAnchorIds.seqBank,
        child: MJSurface(
          padding: const EdgeInsets.all(MaoSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('00',
                      style: MaoType.microStyle.copyWith(
                          color: ac.accent,
                          fontWeight: FontWeight.w600,
                          letterSpacing: MaoType.labelSpacing)),
                  const SizedBox(width: 6),
                  Text('题库书架',
                      style: MaoType.h3Style.copyWith(color: ac.textPrimary)),
                  const Spacer(),
                  Text('${appState.banks.length}',
                      style: MaoType.microStyle.copyWith(
                          color: ac.textTertiary,
                          fontFeatures: MaoType.tabular)),
                ],
              ),
              const SizedBox(height: MaoSpace.sm),
              const MJDivider(),
              const SizedBox(height: MaoSpace.xs),
              for (final b in appState.banks)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: MJSurface(
                    accentEdge: b.id == _bankId,
                    tone: b.id == _bankId ? MJTone.alt : MJTone.base,
                    hoverable: true,
                    padding: const EdgeInsets.symmetric(
                        horizontal: MaoSpace.sm, vertical: MaoSpace.xs + 2),
                    onTap: () => _selectBank(appState, b),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            b.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: MaoType.bodyStyle.copyWith(
                              color: ac.textPrimary,
                              fontWeight: b.id == _bankId
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${b.questionCount}',
                          style: MaoType.microStyle.copyWith(
                            color: b.id == _bankId
                                ? ac.accent
                                : ac.textTertiary,
                            fontFeatures: MaoType.tabular,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MJSectionHeader(
          index: '01',
          title: '选择题库',
          trailing: Text('${appState.banks.length} 个题库',
              style: MaoType.microStyle.copyWith(color: ac.textTertiary)),
        ),
        GuideAnchor(
          id: GuideAnchorIds.seqBank,
          child: SizedBox(
            height: 72,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: appState.banks.length,
              separatorBuilder: (_, __) => const SizedBox(width: MaoSpace.xs),
              itemBuilder: (ctx, i) {
                final b = appState.banks[i];
                final active = b.id == _bankId;
                final r = ac.isTelemetry ? BorderRadius.circular(14) : null;
                return MaoPressScale(
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: r,
                    clipBehavior: r != null ? Clip.antiAlias : Clip.none,
                    child: InkWell(
                      borderRadius: r,
                      onTap: () => _selectBank(appState, b),
                      child: AnimatedContainer(
                        duration:
                            MaoMotion.effective(context, MaoMotion.stateChange),
                        width: 176,
                        padding: const EdgeInsets.symmetric(
                            horizontal: MaoSpace.sm, vertical: MaoSpace.xs),
                        decoration: BoxDecoration(
                          color: active ? ac.accentSoft : ac.surface,
                          borderRadius: r,
                          border: Border.all(
                            color: active ? ac.accent : ac.border,
                            width: MaoLine.width,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              b.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MaoType.bodyStyle.copyWith(
                                height: 1.25,
                                color: ac.textPrimary,
                                fontWeight:
                                    active ? FontWeight.w600 : FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '共 ${b.questionCount} 题',
                              style: MaoType.microStyle.copyWith(
                                color: active ? ac.accent : ac.textSecondary,
                                fontFeatures: MaoType.tabular,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMasteryStrip(
      QuestionBank bank, AppThemeColors ac, bool wide) {
    final total = _totalOf(bank);
    final answered = _slots.where((s) => s.isAnswered).length;
    final mastered = _slots.where((s) => s.isMasteredCorrect).length;
    final needFix = _slots.where((s) => s.isNeedFix).length;
    final unanswered = math.max(0, total - answered);
    final progressPct = total > 0 ? (answered * 100 / total).round() : 0;

    final totalAttempts =
        _slots.fold<int>(0, (sum, s) => sum + s.answered);
    final totalCorrect =
        _slots.fold<int>(0, (sum, s) => sum + s.correct);
    final accPct = totalAttempts > 0
        ? (totalCorrect * 100 / totalAttempts).round()
        : null;

    final items = [
      _SeqKpi(
        index: '01',
        label: '通关进度',
        value: progressPct,
        suffix: '%',
        sub: '$answered / $total 题',
        color: ac.textPrimary,
      ),
      _SeqKpi(
        index: '02',
        label: '本库正确率',
        value: accPct ?? 0,
        suffix: accPct == null ? '' : '%',
        rawText: accPct == null ? '—' : null,
        sub: totalAttempts == 0 ? '尚无记录' : '$totalCorrect/$totalAttempts 次',
        color: accPct == null
            ? ac.textTertiary
            : (accPct >= 80 ? ac.success : ac.accent),
      ),
      _SeqKpi(
        index: '03',
        label: '待攻克未做',
        value: unanswered,
        suffix: '题',
        sub: _slots.isEmpty
            ? '读取进度中…'
            : (_firstUnansweredOrdinal() == null
                ? '全部刷过一遍'
                : '首题 #${_firstUnansweredOrdinal()}'),
        color: ac.info,
      ),
      _SeqKpi(
        index: '04',
        label: '错题雷区',
        value: needFix,
        suffix: '题',
        sub: needFix == 0 ? '当前零雷区' : '建议优先复盘',
        color: needFix > 0 ? ac.danger : ac.success,
        highlight: needFix > 0,
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide)
          Row(
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(width: MaoSpace.xs),
                Expanded(child: items[i]),
              ],
            ],
          )
        else
          Column(
            children: [
              Row(
                children: [
                  Expanded(child: items[0]),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(child: items[1]),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              Row(
                children: [
                  Expanded(child: items[2]),
                  const SizedBox(width: MaoSpace.xs),
                  Expanded(child: items[3]),
                ],
              ),
            ],
          ),
        const SizedBox(height: MaoSpace.xs),
        // 三段式通关条
        Container(
          height: 6,
          color: ac.surfaceAlt,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (mastered > 0)
                Expanded(flex: mastered, child: ColoredBox(color: ac.success)),
              if (needFix > 0)
                Expanded(flex: needFix, child: ColoredBox(color: ac.danger)),
              if (unanswered > 0)
                Expanded(
                    flex: unanswered, child: ColoredBox(color: ac.border)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMinimapPanel(QuestionBank bank, AppThemeColors ac) {
    final total = _totalOf(bank);
    if (total <= 0) return const SizedBox.shrink();
    final r = _parsedRange(total) ?? (1, total);
    final (from, to) = r;

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('MAP',
                  style: MaoType.microStyle.copyWith(
                      color: ac.accent,
                      fontWeight: FontWeight.w600,
                      letterSpacing: MaoType.labelSpacing)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '题号全景热力图',
                  style: MaoType.h3Style.copyWith(color: ac.textPrimary),
                ),
              ),
              if (total <= 240)
                TextButton(
                  onPressed: () =>
                      setState(() => _showNumberGrid = !_showNumberGrid),
                  child: Text(
                    _showNumberGrid ? '收起方阵' : '展开编号方阵',
                    style: MaoType.captionStyle.copyWith(color: ac.accent),
                  ),
                ),
            ],
          ),
          const SizedBox(height: MaoSpace.xs),
          // 连续热力条：点击任意位置将起点落在该题号
          LayoutBuilder(
            builder: (ctx, box) {
              void handleAt(double dx) {
                if (box.maxWidth <= 0 || total <= 1) return;
                final frac = (dx / box.maxWidth).clamp(0.0, 1.0);
                final picked = (frac * (total - 1)).round() + 1;
                final span = math.max(19, to - from);
                final nextTo = math.min(total, picked + span);
                _setRange(picked, nextTo, continueFlag: false);
              }

              return GestureDetector(
                onTapDown: (d) => handleAt(d.localPosition.dx),
                onHorizontalDragUpdate: (d) => handleAt(d.localPosition.dx),
                child: Container(
                  height: 36,
                  width: double.infinity,
                  clipBehavior: Clip.hardEdge,
                  decoration: BoxDecoration(
                    color: ac.surfaceAlt,
                    border: Border.all(color: ac.border, width: MaoLine.width),
                  ),
                  child: CustomPaint(
                    painter: _MinimapPainter(
                      slots: _slots,
                      total: total,
                      from: from,
                      to: to,
                      resume: _resume,
                      success: ac.success,
                      danger: ac.danger,
                      unanswered: ac.border.withOpacity(0.5),
                      accent: ac.accent,
                      textPrimary: ac.textPrimary,
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              _MapLegend(color: ac.success, text: '已答对'),
              _MapLegend(color: ac.danger, text: '错题/到期'),
              _MapLegend(color: ac.border, text: '未做'),
              _MapLegend(color: ac.accent, text: '当前选中 $from–$to'),
              if (_resume != null)
                Text('断点 #$_resume',
                    style: MaoType.microStyle.copyWith(
                        color: ac.accent,
                        fontWeight: FontWeight.w600,
                        fontFeatures: MaoType.tabular)),
            ],
          ),
          MJCollapse(
            expanded: _showNumberGrid && _slots.isNotEmpty,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: MaoSpace.sm),
                const MJDivider(),
                const SizedBox(height: MaoSpace.sm),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final s in _slots.take(240))
                      _OrdinalCell(
                        slot: s,
                        inRange: s.ordinal >= from && s.ordinal <= to,
                        isResume: _resume == s.ordinal,
                        onTap: () {
                          // 点选方阵：落在当前区间前设起点，落在起点后设终点
                          if (s.ordinal < from) {
                            _setRange(s.ordinal, to, continueFlag: false);
                          } else if (s.ordinal > to) {
                            _setRange(from, s.ordinal, continueFlag: false);
                          } else {
                            _setRange(s.ordinal, math.min(total, s.ordinal + 19),
                                continueFlag: false);
                          }
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMilestonesPanel(
      AppState appState, QuestionBank bank, AppThemeColors ac, bool wide) {
    final blocks = _buildMilestones(bank);
    if (blocks.isEmpty) return const SizedBox.shrink();
    final total = _totalOf(bank);
    final activeRange = _parsedRange(total);

    final narrowSeg = MediaQuery.sizeOf(context).width < 420;
    final segments = <(_SegmentKind, String)>[
      if (_hasChapters) (_SegmentKind.chapter, narrowSeg ? '章节' : '按章节'),
      (_SegmentKind.step20, narrowSeg ? '20题' : '每 20 题'),
      (_SegmentKind.step30, narrowSeg ? '30题' : '每 30 题'),
      (_SegmentKind.step50, narrowSeg ? '50题' : '每 50 题'),
    ];

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: MaoSpace.sm,
              runSpacing: MaoSpace.xs,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('STAGE',
                        style: MaoType.microStyle.copyWith(
                            color: ac.accent,
                            fontWeight: FontWeight.w600,
                            letterSpacing: MaoType.labelSpacing)),
                    const SizedBox(width: 8),
                    Text('智能分段闯关',
                        style: MaoType.h3Style.copyWith(color: ac.textPrimary)),
                  ],
                ),
                MJSegmentedControl<_SegmentKind>(
                  dense: true,
                  value: _segmentKind,
                  segments: segments,
                  onChanged: (v) => setState(() => _segmentKind = v),
                ),
              ],
            ),
          ),
          const SizedBox(height: MaoSpace.sm),
          LayoutBuilder(
            builder: (ctx, box) {
              final cols = box.maxWidth >= 900
                  ? 3
                  : (box.maxWidth >= 520 ? 2 : 1);
              final tileW = (box.maxWidth - MaoSpace.xs * (cols - 1)) / cols;
              return Wrap(
                spacing: MaoSpace.xs,
                runSpacing: MaoSpace.xs,
                children: [
                  for (final b in blocks)
                    SizedBox(
                      width: tileW,
                      child: _MilestoneCard(
                        block: b,
                        selected: activeRange != null &&
                            activeRange.$1 == b.from &&
                            activeRange.$2 == b.to,
                        onSelect: () =>
                            _setRange(b.from, b.to, continueFlag: false),
                        onQuickStart: () => _start(
                          appState,
                          bank,
                          overrideFrom: b.from,
                          overrideTo: b.to,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildRangeConsole(
      AppState appState, QuestionBank bank, AppThemeColors ac) {
    final total = _totalOf(bank);
    final parsed = _parsedRange(total);
    final maxVal = math.max(1.0, total.toDouble());
    final sliderFrom = (parsed?.$1 ?? 1).toDouble().clamp(1.0, maxVal).toDouble();
    final sliderTo =
        (parsed?.$2 ?? math.max(1, total)).toDouble().clamp(sliderFrom, maxVal).toDouble();
    final firstUnanswered = _firstUnansweredOrdinal();

    return GuideAnchor(
      id: GuideAnchorIds.seqRange,
      child: MJSurface(
        padding: const EdgeInsets.all(MaoSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.tune_rounded, size: 17, color: ac.accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('刷题区间与策略（按入库顺序）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.h3Style.copyWith(color: ac.textPrimary)),
                ),
                const SizedBox(width: 8),
                Text('共 $total 题',
                    style: MaoType.captionStyle.copyWith(
                        color: ac.textSecondary,
                        fontFeatures: MaoType.tabular)),
              ],
            ),
            const SizedBox(height: MaoSpace.sm),
            // 快捷区间预设
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (_resume != null && total > 0)
                  MJChip(
                    dense: true,
                    label: '断点续刷 20 题',
                    selected: false,
                    onTap: () => _setRange(
                      _resume!.clamp(1, total),
                      math.min(total, _resume! + 19),
                      continueFlag: true,
                    ),
                  ),
                if (firstUnanswered != null && total > 0)
                  MJChip(
                    dense: true,
                    label: '首个未做段 (#$firstUnanswered 起)',
                    selected: false,
                    onTap: () => _setRange(
                      firstUnanswered.clamp(1, total),
                      math.min(total, firstUnanswered + 19),
                      continueFlag: false,
                    ),
                  ),
                if (_resume != null && total > 0)
                  MJChip(
                    dense: true,
                    label: '断点刷到底',
                    selected: false,
                    onTap: () => _setRange(
                      _resume!.clamp(1, total),
                      total,
                      continueFlag: true,
                    ),
                  ),
                if (total > 0)
                  MJChip(
                    dense: true,
                    label: '整库通刷 (1–$total)',
                    selected: parsed != null &&
                        parsed.$1 == 1 &&
                        parsed.$2 == total,
                    onTap: () => _setRange(1, total, continueFlag: false),
                  ),
              ],
            ),
            if (total > 1) ...[
              const SizedBox(height: MaoSpace.xs),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  activeTrackColor: ac.accent,
                  inactiveTrackColor: ac.border,
                  activeTickMarkColor: Colors.transparent,
                  inactiveTickMarkColor: Colors.transparent,
                  thumbColor: ac.accent,
                  overlayColor: ac.accent.withOpacity(0.12),
                  trackHeight: 3,
                  rangeThumbShape: const RoundRangeSliderThumbShape(
                    enabledThumbRadius: 7,
                    elevation: 0,
                    pressedElevation: 2,
                  ),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 16),
                ),
                child: RangeSlider(
                  values: RangeValues(sliderFrom, sliderTo),
                  min: 1,
                  max: total.toDouble(),
                  divisions: total - 1,
                  labels: RangeLabels(
                    '第 ${sliderFrom.round()} 题',
                    '第 ${sliderTo.round()} 题',
                  ),
                  onChanged: (v) {
                    _setRange(v.start.round(), v.end.round(),
                        continueFlag: false);
                  },
                ),
              ),
            ] else
              const SizedBox(height: MaoSpace.sm),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _fromCtrl,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    style: MaoType.h3Style.copyWith(
                      color: ac.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontFeatures: MaoType.tabular,
                    ),
                    decoration: const InputDecoration(
                      labelText: '从第几题',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10),
                  child: Text('—'),
                ),
                Expanded(
                  child: TextField(
                    controller: _toCtrl,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    style: MaoType.h3Style.copyWith(
                      color: ac.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontFeatures: MaoType.tabular,
                    ),
                    decoration: const InputDecoration(
                      labelText: '到第几题',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ],
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.only(top: MaoSpace.sm),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            const SizedBox(height: MaoSpace.md),
            // 筛选范围 + 刷题/背题模式
            Wrap(
              spacing: MaoSpace.md,
              runSpacing: MaoSpace.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: MaoSpace.xs,
                  runSpacing: MaoSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('题目过滤',
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary)),
                    MJSegmentedControl<String>(
                      dense: true,
                      value: _scopeFilter,
                      segments: const [
                        ('all', '区间全部'),
                        ('unanswered', '仅未做'),
                        ('wrong', '仅错题'),
                      ],
                      onChanged: (v) => setState(() => _scopeFilter = v),
                    ),
                  ],
                ),
                Wrap(
                  spacing: MaoSpace.xs,
                  runSpacing: MaoSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('模式',
                        style: MaoType.captionStyle
                            .copyWith(color: ac.textSecondary)),
                    MJSegmentedControl<QuizMode>(
                      dense: true,
                      value: _studyMode,
                      segments: const [
                        (QuizMode.normal, '顺序刷题'),
                        (QuizMode.memorize, '顺序背题'),
                      ],
                      onChanged: (v) => setState(() => _studyMode = v),
                    ),
                  ],
                ),
              ],
            ),
            if (_lastRange != null) ...[
              const SizedBox(height: MaoSpace.sm),
              const MJDivider(),
              GuideAnchor(
                id: GuideAnchorIds.seqResume,
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _continueFromLast,
                  title: Text('从上次继续',
                      style: MaoType.bodyStyle.copyWith(
                          color: ac.textPrimary, fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    '上次区间：${_lastRange!.from}–${_lastRange!.to}'
                    ' · ${_formatAt(_lastRange!.at)}'
                    '${_resume == null ? '' : '（停在第 $_resume 题）'}',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary),
                  ),
                  onChanged: (v) {
                    setState(() {
                      _continueFromLast = v;
                      final nextFrom = (v ? (_resume ?? _lastRange!.to) : 1)
                          .clamp(1, math.max(1, total));
                      _fromCtrl.text = '$nextFrom';
                      if (total > 0) {
                        final curTo =
                            int.tryParse(_toCtrl.text.trim()) ?? total;
                        if (curTo < nextFrom || curTo > total) {
                          _toCtrl.text = '$total';
                        }
                      }
                    });
                  },
                ),
              ),
            ],
            if (_frequent.isNotEmpty) ...[
              const SizedBox(height: MaoSpace.xs),
              Text('最常刷题区间',
                  style:
                      MaoType.microStyle.copyWith(color: ac.textTertiary)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (range, count) in _frequent)
                    MJChip(
                      dense: true,
                      label: '${range.from}–${range.to} ($count 次)',
                      selected: parsed != null &&
                          parsed.$1 == range.from &&
                          parsed.$2 == range.to,
                      onTap: () => _setRange(range.from, range.to,
                          continueFlag: false),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBottomBar(
      AppState appState, QuestionBank bank, AppThemeColors ac) {
    final matchCount = _matchingCount(bank);
    final compact = MediaQuery.sizeOf(context).width < 460;
    return Container(
      decoration: BoxDecoration(
        color: ac.surface,
        border: Border(top: BorderSide(color: ac.border, width: MaoLine.width)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
              MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.sm),
          child: Row(
            children: [
              MJButton(
                label: compact ? '预览' : '预览题目',
                kind: MJButtonKind.secondary,
                icon: Icons.visibility_outlined,
                onPressed: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => BankQuestionsScreen(bank: bank)),
                  );
                  if (mounted) await _refreshCurrentBankData(appState, bank);
                },
              ),
              const SizedBox(width: MaoSpace.sm),
              Expanded(
                child: GuideAnchor(
                  id: GuideAnchorIds.seqStart,
                  child: MJButton(
                    expand: true,
                    icon: _studyMode == QuizMode.memorize
                        ? Icons.menu_book_outlined
                        : Icons.play_arrow_rounded,
                    label: _rangeLabel(bank, compact: compact),
                    onPressed: _loading || matchCount <= 0
                        ? null
                        : () => _start(appState, bank),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final screenW = MediaQuery.sizeOf(context).width;
    final splitDesktop = screenW >= 980;
    final wide = isWideLayout(context);

    return Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        title: const GuideAnchor(
          id: GuideAnchorIds.seqTitle,
          child: Text('循序渐进'),
        ),
      ),
      body: ResponsivePage(
        maxWidth: MaoWorkbench.maxWidth,
        alignTop: true,
        child: Consumer<AppState>(
          builder: (context, appState, _) {
            if (appState.banks.isEmpty) {
              return const MJEmptyState(
                icon: Icons.library_books_outlined,
                title: '还没有题库',
                description: '先去导入题库，再按顺序分段通关',
              );
            }
            if (_bankId == null) {
              final initial = appState.banks.firstWhere(
                (b) => b.id == widget.initialBankId,
                orElse: () => appState.banks.first,
              );
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _bankId == null) {
                  _selectBank(appState, initial);
                }
              });
            }
            final bank = _bankOf(appState);
            if (bank == null) {
              return const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MJSkeleton(width: 200),
                    SizedBox(height: MaoSpace.sm),
                    MJSkeleton(width: 140),
                  ],
                ),
              );
            }

            final mainBody = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!splitDesktop) ...[
                  _buildBankShelf(appState, ac, false),
                  const SizedBox(height: MaoSpace.md),
                ],
                _buildMasteryStrip(bank, ac, wide),
                const SizedBox(height: MaoSpace.md),
                _buildMinimapPanel(bank, ac),
                const SizedBox(height: MaoSpace.md),
                _buildMilestonesPanel(appState, bank, ac, wide),
                const SizedBox(height: MaoSpace.md),
                _buildRangeConsole(appState, bank, ac),
                const SizedBox(height: MaoSpace.lg),
              ],
            );

            return Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(MaoSpace.md),
                    child: splitDesktop
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 268,
                                child: _buildBankShelf(appState, ac, true),
                              ),
                              const SizedBox(width: MaoSpace.lg),
                              Expanded(child: mainBody),
                            ],
                          )
                        : mainBody,
                  ),
                ),
                _buildBottomBar(appState, bank, ac),
              ],
            );
          },
        ),
      ),
    );
  }

  String _formatAt(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(at.month)}/${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
  }
}

class _SeqKpi extends StatelessWidget {
  const _SeqKpi({
    required this.index,
    required this.label,
    required this.value,
    required this.suffix,
    required this.sub,
    required this.color,
    this.rawText,
    this.highlight = false,
  });

  final String index;
  final String label;
  final int value;
  final String suffix;
  final String sub;
  final Color color;
  final String? rawText;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return MJSurface(
      accentEdge: highlight,
      padding: const EdgeInsets.symmetric(
          horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(index,
                  style: MaoType.microStyle.copyWith(
                      color: ac.textTertiary,
                      letterSpacing: MaoType.labelSpacing)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          if (rawText != null)
            MaoNumber(rawText!, size: 24, color: color)
          else
            MaoAnimatedNumber(value, size: 24, color: color, suffix: suffix),
          const SizedBox(height: 2),
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: MaoType.microStyle.copyWith(color: ac.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _MapLegend extends StatelessWidget {
  const _MapLegend({required this.color, required this.text});

  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(width: 8, height: 8, color: color),
        const SizedBox(width: 5),
        Text(text, style: MaoType.microStyle.copyWith(color: ac.textSecondary)),
      ],
    );
  }
}

class _OrdinalCell extends StatelessWidget {
  const _OrdinalCell({
    required this.slot,
    required this.inRange,
    required this.isResume,
    required this.onTap,
  });

  final SequentialQuestionSlot slot;
  final bool inRange;
  final bool isResume;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    Color bg;
    Color fg;
    if (slot.isNeedFix) {
      bg = ac.dangerSoft;
      fg = ac.danger;
    } else if (slot.isMasteredCorrect) {
      bg = ac.successSoft;
      fg = ac.success;
    } else {
      bg = ac.surfaceAlt;
      fg = ac.textSecondary;
    }

    return InkWell(
      onTap: onTap,
      child: Container(
        width: 34,
        height: 28,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: bg,
          border: Border.all(
            color: isResume
                ? ac.accent
                : (inRange ? ac.textPrimary : ac.border),
            width: isResume ? 1.6 : MaoLine.width,
          ),
        ),
        child: Text(
          '${slot.ordinal}',
          style: MaoType.microStyle.copyWith(
            color: fg,
            fontWeight: isResume || inRange ? FontWeight.w600 : FontWeight.w400,
            fontFeatures: MaoType.tabular,
          ),
        ),
      ),
    );
  }
}

class _MilestoneCard extends StatelessWidget {
  const _MilestoneCard({
    required this.block,
    required this.selected,
    required this.onSelect,
    required this.onQuickStart,
  });

  final _MilestoneBlock block;
  final bool selected;
  final VoidCallback onSelect;
  final VoidCallback onQuickStart;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final idxText = block.index.toString().padLeft(2, '0');
    final MJTag statusTag;
    if (block.completed) {
      statusTag = const MJTag('已通关', tone: MJTagTone.success);
    } else if (block.needFix > 0) {
      statusTag = MJTag('雷区 ${block.needFix}', tone: MJTagTone.danger);
    } else if (block.answered > 0) {
      statusTag = const MJTag('推进中', tone: MJTagTone.warning);
    } else {
      statusTag = const MJTag('未开启', tone: MJTagTone.neutral);
    }

    return MaoPressScale(
      scale: 0.985,
      child: InkWell(
        onTap: onSelect,
        child: AnimatedContainer(
          duration: MaoMotion.effective(context, MaoMotion.stateChange),
          padding: const EdgeInsets.all(MaoSpace.sm),
          decoration: BoxDecoration(
            color: selected ? ac.accentSoft : ac.surface,
            border: Border.all(
              color: selected ? ac.accent : ac.border,
              width: MaoLine.width,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(idxText,
                      style: MaoType.microStyle.copyWith(
                          color: selected ? ac.accent : ac.textTertiary,
                          fontWeight: FontWeight.w600,
                          fontFeatures: MaoType.tabular)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      block.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.bodyStyle.copyWith(
                          color: ac.textPrimary, fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(width: 4),
                  MJIconButton(
                    icon: Icons.play_arrow_rounded,
                    tooltip: '直接刷这一段',
                    size: 16,
                    onPressed: onQuickStart,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  statusTag,
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${block.from}–${block.to} · 已做 ${block.answered}/${block.total}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MaoType.microStyle.copyWith(
                          color: ac.textSecondary,
                          fontFeatures: MaoType.tabular),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              MJProgress(
                value: block.progress,
                color: block.completed
                    ? ac.success
                    : (block.needFix > 0 ? ac.danger : ac.accent),
                height: 3,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MinimapPainter extends CustomPainter {
  const _MinimapPainter({
    required this.slots,
    required this.total,
    required this.from,
    required this.to,
    required this.resume,
    required this.success,
    required this.danger,
    required this.unanswered,
    required this.accent,
    required this.textPrimary,
  });

  final List<SequentialQuestionSlot> slots;
  final int total;
  final int from;
  final int to;
  final int? resume;
  final Color success;
  final Color danger;
  final Color unanswered;
  final Color accent;
  final Color textPrimary;

  @override
  void paint(Canvas canvas, Size size) {
    if (total <= 0 || size.width <= 0 || size.height <= 0) return;

    final cellW = size.width / total;
    const barTop = 6.0;
    final barH = size.height - 12.0;

    // 1. 绘制每题状态竖条（高题量时自动按像素聚合保持清晰）
    final bucketCount = math.min(total, math.max(1, (size.width / 2.5).floor()));
    final bucketW = size.width / bucketCount;
    for (var b = 0; b < bucketCount; b++) {
      final startIdx = (b * total / bucketCount).floor();
      final endIdx = math.max(startIdx + 1, ((b + 1) * total / bucketCount).floor());
      var hasDanger = false;
      var hasSuccess = false;
      for (var i = startIdx; i < endIdx && i < slots.length; i++) {
        if (slots[i].isNeedFix) {
          hasDanger = true;
          break;
        }
        if (slots[i].isMasteredCorrect) hasSuccess = true;
      }
      final paint = Paint()
        ..color = hasDanger
            ? danger
            : (hasSuccess ? success : unanswered);
      final left = b * bucketW;
      final w = math.max(1.0, bucketW - (bucketCount <= 80 ? 1.0 : 0.0));
      canvas.drawRect(Rect.fromLTWH(left, barTop, w, barH), paint);
    }

    // 2. 当前选中区间遮罩与双边界线
    // 防御边界：当选中末题（如 277–277）且 cellW < 2px 时，
    // 直接 clamp(selLeft + 2.0, size.width) 会因 lowerLimit > upperLimit 抛 ArgumentError，
    // 导致 Flutter paint 阶段画布栈失衡、后续组件整体错位。
    final safeFrom = from.clamp(1, total);
    final safeTo = to.clamp(safeFrom, total);
    final minWidth = math.min(2.0, size.width);
    final maxLeft = math.max(0.0, size.width - minWidth);
    final selLeft = ((safeFrom - 1) * cellW).clamp(0.0, maxLeft).toDouble();
    final selRight =
        (safeTo * cellW).clamp(selLeft + minWidth, size.width).toDouble();
    final selRect = Rect.fromLTRB(selLeft, 0, selRight, size.height);
    canvas.drawRect(selRect, Paint()..color = accent.withOpacity(0.14));
    canvas.drawRect(
      selRect,
      Paint()
        ..color = accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );

    // 3. 上次断点竖针
    if (resume != null && resume! >= 1 && resume! <= total) {
      final rx = size.width <= 2.0
          ? size.width / 2
          : ((resume! - 0.5) * cellW)
              .clamp(1.0, size.width - 1.0)
              .toDouble();
      canvas.drawLine(
        Offset(rx, 0),
        Offset(rx, size.height),
        Paint()
          ..color = textPrimary
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MinimapPainter old) =>
      old.slots != slots ||
      old.total != total ||
      old.from != from ||
      old.to != to ||
      old.resume != resume ||
      old.accent != accent ||
      old.success != success ||
      old.danger != danger ||
      old.unanswered != unanswered ||
      old.textPrimary != textPrimary;
}
