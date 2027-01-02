import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/question.dart';
import '../services/app_state.dart';
import '../services/docx_export_service.dart';
import '../services/export_storage.dart';
import '../services/fsrs_service.dart';
import '../services/theme_service.dart';
import '../utils/app_constants.dart';
import '../utils/cloze_parser.dart';
import '../utils/design_tokens.dart';
import '../utils/format_utils.dart';
import '../utils/math_text_renderer.dart';
import '../utils/question_image_tokens.dart';
import '../utils/responsive.dart';
import '../utils/text_direction_helper.dart';
import '../widgets/ai_response_widget.dart';
import '../widgets/guide/guide_anchor.dart';
import '../widgets/guide/guide_steps.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/question_edit_dialog.dart';
import 'quiz_screen.dart';

/// 错题本（v2.0 深度重做）
///
/// - 仪表盘总览 + FSRS 记忆压力条（逾期 / 今日到期 / 高频顽固 / 收藏）
/// - 一键战术速刷（今日急救 / 顽固错题爆破 / 背题速览）
/// - 双视图切换：「题库总览」（薄弱知识点雷达 + 题库网格卡）与「逐题清单」（搜索 + 题型/状态筛选 + 排序 + 行内展开预览 + 斩题/编辑/单题重做）
/// - 底部固定发射台：支持题量上限、按紧迫度/乱序切换、刷题/背题一键直达
class ErrorBookScreen extends StatefulWidget {
  /// [initialFilter]：'all' 全部（到期∪收藏）/ 'wrong' 错题 / 'bookmark' 收藏
  const ErrorBookScreen({super.key, this.initialFilter = 'all'});

  final String initialFilter;

  @override
  State<ErrorBookScreen> createState() => _ErrorBookScreenState();
}

enum _ErrorViewMode { overview, recent24h, deck }

enum _DeckSort { urgency, mostWrong, lowestAcc, recent }

class _ErrorBookScreenState extends State<ErrorBookScreen> {
  List<Map<String, dynamic>>? _stats;
  List<Map<String, dynamic>> _kpStats = [];
  List<ErrorQuestionItem> _items = [];
  List<ErrorQuestionItem> _recent24hItems = [];
  bool _loading = true;
  bool _itemsLoading = false;
  int _scopedLoadSeq = 0;
  bool _adviceLoading = false;
  bool _launching = false;
  bool _showAllKps = false;

  final Set<int> _selectedBanks = {};
  final Set<int> _expandedIds = {};
  final Set<int> _collapsedRecentBanks = {};
  int? _recent24hBankFilter;
  bool _recent24hOnlyUnresolved = false;
  late String _filter = widget.initialFilter;
  _ErrorViewMode _viewMode = _ErrorViewMode.overview;

  // 逐题清单筛选与排序
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _searchQuery = '';
  String _urgencyFilter = 'all'; // all / overdue / today / stubborn / bookmark
  String _typeFilter = 'all'; // all / material / questionType
  _DeckSort _deckSort = _DeckSort.urgency;

  // 发射台复习参数
  int? _reviewLimit; // null = 全部，或 15 / 30
  bool _shuffleReview = false;

  static const _filters = [
    ('all', '全部'),
    ('wrong', '只看错题'),
    ('bookmark', '只看收藏'),
  ];

  String get _emptyText => switch (_filter) {
        'wrong' => '当前没有到期的错题',
        'bookmark' => '当前没有收藏的题目',
        _ => '当前没有错题或收藏',
      };

  String get _countKey => switch (_filter) {
        'wrong' => 'due_count',
        'bookmark' => 'bookmark_count',
        _ => 'all_count',
      };

  @override
  void initState() {
    super.initState();
    _loadAll();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    try {
      final appState = context.read<AppState>();
      final stats = await appState.getErrorBookStats();
      if (!mounted) return;
      final recent24h = await appState.getRecent24hWrongItems();
      if (!mounted) return;
      final validBankIds = {
        for (final it in recent24h) it.question.bankId,
      };
      if (_recent24hBankFilter != null &&
          !validBankIds.contains(_recent24hBankFilter)) {
        _recent24hBankFilter = null;
      }
      final validIds = stats.map((s) => s['bank_id'] as int).toSet();
      _selectedBanks.retainAll(validIds);
      if (stats.isEmpty && recent24h.isEmpty) {
        setState(() {
          _stats = stats;
          _recent24hItems = const [];
          _kpStats = [];
          _items = [];
          _loading = false;
        });
        return;
      }
      if (stats.isEmpty && recent24h.isNotEmpty) {
        setState(() {
          _stats = stats;
          _recent24hItems = recent24h;
          _kpStats = [];
          _items = [];
          _viewMode = _ErrorViewMode.recent24h;
          _loading = false;
        });
        return;
      }
      // 合并 _loadAll 与 _loadScopedData 的首轮提交，避免先 setState 一次再立即触发第二次整页重建
      await _loadScopedData(
        appState,
        pendingStats: stats,
        pendingRecent24h: recent24h,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stats = [];
        _recent24hItems = const [];
        _loading = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('加载错题本失败：$e')),
      );
    }
  }

  /// 同步加载当前筛选 + 已选题库下的「知识点分组」与「逐题富数据」。
  /// 顺序执行 SQL 查询，避免并发抢占 sqflite 锁触发 10s 看门狗定时器；
  /// 并通过 [_scopedLoadSeq] 在一次 setState 中原子提交，彻底消除筛选切换时的塌缩与闪烁。
  Future<void> _loadScopedData(
    AppState appState, {
    List<Map<String, dynamic>>? pendingStats,
    List<ErrorQuestionItem>? pendingRecent24h,
  }) async {
    final bankIds =
        _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
    final filter = _filter;
    final seq = ++_scopedLoadSeq;
    if (mounted && pendingStats == null && !_itemsLoading) {
      setState(() => _itemsLoading = true);
    }
    try {
      final kps =
          await appState.getKnowledgePointStats(filter, bankIds: bankIds);
      if (!mounted ||
          seq != _scopedLoadSeq ||
          _filter != filter ||
          !_sameSelection(bankIds)) {
        return;
      }
      final items =
          await appState.getRichErrorItems(filter, bankIds: bankIds);
      if (!mounted ||
          seq != _scopedLoadSeq ||
          _filter != filter ||
          !_sameSelection(bankIds)) {
        return;
      }
      setState(() {
        if (pendingStats != null) _stats = pendingStats;
        if (pendingRecent24h != null) _recent24hItems = pendingRecent24h;
        _loading = false;
        _kpStats = kps;
        _items = items;
        _itemsLoading = false;
      });
    } catch (_) {
      if (!mounted ||
          seq != _scopedLoadSeq ||
          _filter != filter ||
          !_sameSelection(bankIds)) {
        return;
      }
      setState(() {
        if (pendingStats != null) _stats = pendingStats;
        if (pendingRecent24h != null) _recent24hItems = pendingRecent24h;
        _loading = false;
        _itemsLoading = false;
      });
    }
  }

  bool _sameSelection(Set<int>? bankIds) {
    if (bankIds == null) return _selectedBanks.isEmpty;
    return bankIds.length == _selectedBanks.length &&
        bankIds.every(_selectedBanks.contains);
  }

  Future<void> _switchFilter(String filter) async {
    if (_filter == filter) return;
    setState(() {
      _filter = filter;
      _selectedBanks.clear();
      _expandedIds.clear();
      _showAllKps = false;
      // 不清空 _kpStats / _items：保留旧内容直到新结果原子落位，防止版面塌缩与数字闪零
    });
    await _loadScopedData(context.read<AppState>());
  }

  int get _totalCount {
    final key = _countKey;
    return _stats?.fold<int>(0, (sum, s) => sum + ((s[key] as int?) ?? 0)) ?? 0;
  }

  int get _totalSelected {
    final key = _countKey;
    return _stats
            ?.where((s) => _selectedBanks.contains(s['bank_id'] as int))
            .fold<int>(0, (sum, s) => sum + ((s[key] as int?) ?? 0)) ??
        0;
  }

  bool get _allSelected {
    final ids = _stats?.map((s) => s['bank_id'] as int).toSet() ?? {};
    return ids.isNotEmpty && ids.every(_selectedBanks.contains);
  }

  void _toggleSelectAll() {
    final ids = _stats?.map((s) => s['bank_id'] as int).toSet() ?? {};
    setState(() {
      if (_allSelected) {
        _selectedBanks.clear();
      } else {
        _selectedBanks.addAll(ids);
      }
    });
    _loadScopedData(context.read<AppState>());
  }

  bool _guard(AppState appState) {
    if (appState.vacationModeEnabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('寒暑假模式中，复习功能已暂停')),
      );
      return true;
    }
    return false;
  }

  List<ErrorQuestionItem> _filteredDeckItems(DateTime now) {
    final q = _searchQuery.trim().toLowerCase();
    final out = _items.where((it) {
      if (_urgencyFilter == 'due' && !it.isDueAt(now)) return false;
      if (_urgencyFilter == 'overdue' && !it.isOverdueAt(now)) return false;
      if (_urgencyFilter == 'today' && !it.isDueTodayAt(now)) return false;
      if (_urgencyFilter == 'stubborn' && !it.isStubborn) return false;
      if (_urgencyFilter == 'bookmark' && !it.isBookmarked) return false;

      if (_typeFilter == 'material') {
        if (!it.question.hasMaterial) return false;
      } else if (_typeFilter != 'all' &&
          it.question.questionType != _typeFilter) {
        return false;
      }

      if (q.isNotEmpty) {
        final hay = [
          it.question.title,
          it.question.knowledgePoint ?? '',
          it.question.chapter ?? '',
          it.question.correctAnswer,
          it.bankName,
        ].join(' ').toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }).toList();

    out.sort((a, b) {
      switch (_deckSort) {
        case _DeckSort.urgency:
          return b.urgencyScoreAt(now).compareTo(a.urgencyScoreAt(now));
        case _DeckSort.mostWrong:
          final w = b.wrong.compareTo(a.wrong);
          if (w != 0) return w;
          return b.answered.compareTo(a.answered);
        case _DeckSort.lowestAcc:
          final aa = a.accuracy ?? 1.0;
          final ba = b.accuracy ?? 1.0;
          final cmp = aa.compareTo(ba);
          if (cmp != 0) return cmp;
          return b.wrong.compareTo(a.wrong);
        case _DeckSort.recent:
          return (b.lastAnsweredAt ?? '').compareTo(a.lastAnsweredAt ?? '');
      }
    });
    return out;
  }

  /// 统一启动复习/背题：直接进 QuizScreen，返回后刷新统计与清单。
  Future<void> _launchQuestions(
    List<Question> questions, {
    String sessionMode = 'error_review',
    bool shuffle = false,
    QuizMode quizMode = QuizMode.normal,
    String emptyMessage = '暂无符合条件的题目',
  }) async {
    if (_launching) return;
    final appState = context.read<AppState>();
    if (_guard(appState)) return;
    if (questions.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(emptyMessage)));
      return;
    }
    _launching = true;
    try {
      await appState.startCustomErrorReview(
        questions: questions,
        sessionMode: sessionMode,
        shuffle: shuffle,
        persistSession: quizMode != QuizMode.memorize,
      );
      if (!mounted) return;
      if (appState.quizQuestions.isEmpty) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(emptyMessage)));
        return;
      }
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => QuizScreen(quizMode: quizMode)),
      );
      if (!mounted) return;
      await _loadAll();
    } finally {
      _launching = false;
    }
  }

  List<ErrorQuestionItem> _filteredRecent24hItems() {
    return _recent24hItems.where((it) {
      if (_recent24hBankFilter != null &&
          it.question.bankId != _recent24hBankFilter) {
        return false;
      }
      if (_recent24hOnlyUnresolved && it.latestIsCorrect == true) {
        return false;
      }
      return true;
    }).toList();
  }

  /// 按题库分组近 24 小时错题（各组按组内最新出错时间倒序排列）。
  List<({int bankId, String bankName, String? latestWrongAt, List<ErrorQuestionItem> items})>
      _groupRecent24hByBank(List<ErrorQuestionItem> items) {
    final map = <int, List<ErrorQuestionItem>>{};
    final nameMap = <int, String>{};
    for (final it in items) {
      final bid = it.question.bankId;
      map.putIfAbsent(bid, () => []).add(it);
      nameMap[bid] = it.bankName;
    }
    final groups = [
      for (final entry in map.entries)
        (
          bankId: entry.key,
          bankName: nameMap[entry.key] ?? '题库 #${entry.key}',
          latestWrongAt: entry.value
              .map((e) => e.lastWrongAt)
              .whereType<String>()
              .fold<String?>(
                null,
                (best, cur) =>
                    best == null || cur.compareTo(best) > 0 ? cur : best,
              ),
          items: entry.value,
        ),
    ];
    groups.sort(
      (a, b) => (b.latestWrongAt ?? '').compareTo(a.latestWrongAt ?? ''),
    );
    return groups;
  }

  Future<void> _startPrimaryReview({QuizMode quizMode = QuizMode.normal}) async {
    final now = DateTime.now();
    if (_viewMode == _ErrorViewMode.recent24h) {
      final filtered = _filteredRecent24hItems();
      final capped = _reviewLimit != null && filtered.length > _reviewLimit!
          ? filtered.take(_reviewLimit!).toList()
          : filtered;
      await _launchQuestions(
        [for (final it in capped) it.question],
        sessionMode: 'recent_24h_review',
        shuffle: _shuffleReview,
        quizMode: quizMode,
        emptyMessage: '当前筛选下没有近 24 小时错题',
      );
      return;
    }
    if (_viewMode == _ErrorViewMode.deck) {
      final filtered = _filteredDeckItems(now);
      final capped = _reviewLimit != null && filtered.length > _reviewLimit!
          ? filtered.take(_reviewLimit!).toList()
          : filtered;
      await _launchQuestions(
        [for (final it in capped) it.question],
        shuffle: _shuffleReview,
        quizMode: quizMode,
      );
      return;
    }

    final appState = context.read<AppState>();
    if (_guard(appState)) return;
    final bankIds = _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
    // 优先使用已拉取并排序好的富列表，避免重复查库，同时按紧迫度排列
    var source = _items;
    if (source.isEmpty || _itemsLoading) {
      source = await appState.getRichErrorItems(_filter, bankIds: bankIds);
      if (!mounted) return;
    }
    if (source.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('暂无符合条件的题目')));
      return;
    }
    final ordered = List<ErrorQuestionItem>.of(source)
      ..sort((a, b) => b.urgencyScoreAt(now).compareTo(a.urgencyScoreAt(now)));
    final picked = _reviewLimit != null && ordered.length > _reviewLimit!
        ? ordered.take(_reviewLimit!).toList()
        : ordered;
    await _launchQuestions(
      [for (final it in picked) it.question],
      shuffle: _shuffleReview,
      quizMode: quizMode,
    );
  }

  Future<void> _startBankQuickReview(int bankId) async {
    final appState = context.read<AppState>();
    final qs = await appState.getFullErrorQuestions(_filter, bankIds: {bankId});
    if (!mounted) return;
    await _launchQuestions(qs, shuffle: _shuffleReview);
  }

  Future<void> _startStubbornSprint() async {
    final appState = context.read<AppState>();
    final bankIds =
        _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
    final source = _itemsLoading
        ? await appState.getRichErrorItems(_filter, bankIds: bankIds)
        : _items;
    if (!mounted) return;
    final stubborn = source.where((it) => it.wrong > 0).toList()
      ..sort((a, b) {
        final w = b.wrong.compareTo(a.wrong);
        if (w != 0) return w;
        return (a.accuracy ?? 1.0).compareTo(b.accuracy ?? 1.0);
      });
    final picked = stubborn.take(20).map((e) => e.question).toList();
    await _launchQuestions(
      picked,
      shuffle: false,
      emptyMessage: '当前范围还没有多次做错的题目',
    );
  }

  Future<void> _masterQuestion(ErrorQuestionItem item) async {
    final id = item.question.id;
    if (id == null) return;
    final appState = context.read<AppState>();
    await appState.masterErrorQuestion(id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已标记掌握，FSRS 已推迟 14 天以上'),
        duration: MaoMotion.toast,
      ),
    );
    await _loadAll();
  }

  Future<void> _toggleBookmark(ErrorQuestionItem item) async {
    final id = item.question.id;
    if (id == null) return;
    final appState = context.read<AppState>();
    await appState.toggleErrorBook(id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(item.isBookmarked ? '已取消收藏' : '已加入收藏'),
        duration: MaoMotion.toast,
      ),
    );
    await _loadAll();
  }

  Future<void> _editQuestion(Question q) async {
    final appState = context.read<AppState>();
    await showMaoDialog<void>(
      context: context,
      builder: (_) => QuestionEditDialog(
        question: q,
        onSave: (r) async {
          await appState.saveQuestionEdits(
            q,
            title: r.title,
            answer: r.answer,
            type: r.type,
            analysis: r.analysis,
            images: r.images,
            resetRecords: r.resetRecords,
          );
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已保存'), duration: MaoMotion.toast),
          );
          await _loadAll();
        },
      ),
    );
  }

  /// 知识点标签点击 → 底部弹窗列出该知识点题目，可直接刷题或背题
  Future<void> _showKpQuestions(String kp) async {
    final ac = AppThemeColors.of(context);
    final appState = context.read<AppState>();
    final bankIds = _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
    final questions = await appState
        .getFullQuestionsByKnowledgePoint(kp, _filter, bankIds: bankIds);
    final ids = questions.map((q) => q.id).whereType<int>().toList();
    final cards = await appState.getFsrsCardsByIds(ids);
    final stats = await appState.getQuestionStatsByIds(ids);
    if (!mounted) return;
    MJSheet.show<void>(
      context,
      title: '$kp · ${questions.length} 题',
      maxWidth: kSheetMaxWidth,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (questions.isEmpty)
            Text('该知识点暂无符合条件的题目',
                style: MaoType.bodyStyle.copyWith(color: ac.textSecondary))
          else
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.48,
              ),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: questions.length > 20 ? 20 : questions.length,
                separatorBuilder: (_, __) => const MJDivider(),
                itemBuilder: (context, i) {
                  final q = questions[i];
                  final card = q.id != null ? cards[q.id] : null;
                  final st = q.id != null ? stats[q.id] : null;
                  final due =
                      card != null && FSRSService.isDue(card, DateTime.now());
                  final imgSlots = <int>{
                    ...imageSlotsIn(q.title),
                    for (final o in q.options) ...imageSlotsIn(o),
                    if (q.analysis != null) ...imageSlotsIn(q.analysis!),
                  }.length;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: MaoSpace.xs),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2, right: 8),
                          child: MJTag(q.typeLabel, filled: false),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              MathTextRenderer.buildText(
                                '${i + 1}. ${ClozeParser.stripSyntax(stripImageTokens(q.title))}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.bodyStyle
                                    .copyWith(color: ac.textPrimary),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                questionStatLine((
                                  question: q,
                                  answered: st?.$1 ?? 0,
                                  correct: st?.$2 ?? 0,
                                  card: card,
                                )),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.captionStyle.copyWith(
                                  color: due ? ac.danger : ac.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (imgSlots > 0) ...[
                          const SizedBox(width: 6),
                          Text('图$imgSlots',
                              style: MaoType.microStyle
                                  .copyWith(color: ac.textTertiary)),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
          if (questions.isNotEmpty) ...[
            const SizedBox(height: MaoSpace.md),
            Row(
              children: [
                Expanded(
                  child: MJButton(
                    label: '背题浏览',
                    kind: MJButtonKind.secondary,
                    icon: Icons.menu_book_outlined,
                    expand: true,
                    onPressed: () {
                      Navigator.pop(context);
                      _launchQuestions(
                        questions,
                        sessionMode: 'kp_review',
                        quizMode: QuizMode.memorize,
                      );
                    },
                  ),
                ),
                const SizedBox(width: MaoSpace.sm),
                Expanded(
                  flex: 2,
                  child: MJButton(
                    label: '复习该知识点',
                    icon: Icons.play_arrow_rounded,
                    expand: true,
                    onPressed: () {
                      Navigator.pop(context);
                      _startKpReview(kp);
                    },
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _startKpReview(String kp) async {
    if (_launching) return;
    final appState = context.read<AppState>();
    if (_guard(appState)) return;
    _launching = true;
    try {
      final bankIds = _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
      await appState.startErrorReview(mode: _filter, bankIds: bankIds, kp: kp);
      if (!mounted) return;
      if (appState.quizQuestions.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('该知识点暂无符合条件的题目')),
        );
        return;
      }
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => const QuizScreen()));
      if (!mounted) return;
      await _loadAll();
    } finally {
      _launching = false;
    }
  }

  /// AI 生成建议（薄弱知识点精炼 + 复习优先级）
  Future<void> _generateAdvice() async {
    final appState = context.read<AppState>();
    if (_guard(appState)) return;
    if (_kpStats.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂无错题数据，无法精炼。')),
      );
      return;
    }
    final ai = appState.aiService;
    if (ai == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在设置页配置 API Key')),
      );
      return;
    }

    setState(() => _adviceLoading = true);
    try {
      final accByKp = await appState.getAccuracyByKnowledgePoint(
          bankIds: _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks));
      final accMap = <String, Map<String, dynamic>>{
        for (final a in accByKp)
          if (a['name'] is String) a['name'] as String: a,
      };
      final statsText = '各知识点数据：\n${_kpStats.map((s) {
        final kp = s['kp'] as String;
        final row = accMap[kp];
        final total = (row?['total'] as int?) ?? 0;
        final correct = (row?['correct'] as int?) ?? 0;
        final acc = total > 0
            ? '${(correct / total * 100).toStringAsFixed(1)}%'
            : '无记录';
        return '**$kp**：错题 ${s['cnt']} 道，正确率 $acc';
      }).join('\n')}';

      final result = await ai.generateKpAdvice(statsText);
      if (!mounted) return;
      setState(() => _adviceLoading = false);
      showMaoDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('薄弱知识点建议'),
          content: SingleChildScrollView(
            child: SelectionArea(
              child: AiResponseWidget(text: result, fontSize: MaoType.body),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('好的')),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _adviceLoading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('生成建议失败：$e')),
      );
    }
  }

  /// 导出错题：范围选择 → 格式选择 → 分享落盘
  Future<void> _showExportOptions() async {
    final appState = context.read<AppState>();
    final ac = AppThemeColors.of(context);
    final bankIds = _selectedBanks.isEmpty ? null : Set<int>.from(_selectedBanks);
    await _loadScopedData(appState);
    if (!mounted) return;
    int? total;
    try {
      total = await appState.getFullErrorCount(_filter, bankIds: bankIds);
    } catch (_) {
      total = null;
    }
    if (!mounted) return;

    final kps = _kpStats;
    final weakestKp = kps.isEmpty ? null : (kps.first['kp'] as String?);

    final action = await showMaoBottomSheet<String>(
      context: context,
      backgroundColor: ac.background,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      shape: const RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(MaoRadius.card))),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(MaoSpace.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('导出错题',
                    style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
                const SizedBox(height: MaoSpace.xxs),
                Text('默认按「错得最多」排序，支持 Word 打印稿或 JSON 回导',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary)),
                const SizedBox(height: MaoSpace.md),
                if (_recent24hItems.isNotEmpty)
                  _ExportOption(
                    icon: Icons.bolt_outlined,
                    title: '近 24 小时错题',
                    subtitle: '共 ${_recent24hItems.length} 题，不受 FSRS 排期限制',
                    onTap: () => Navigator.pop(ctx, 'recent24h'),
                  ),
                _ExportOption(
                  icon: Icons.filter_alt_outlined,
                  title: '当前筛选',
                  subtitle: total == null ? '题数未知' : '共 $total 题',
                  onTap: () => Navigator.pop(ctx, 'current'),
                ),
                if (weakestKp != null)
                  _ExportOption(
                    icon: Icons.local_fire_department_outlined,
                    title: '最薄弱知识点',
                    subtitle: '$weakestKp（错题最多）',
                    onTap: () => Navigator.pop(ctx, 'kp:$weakestKp'),
                  ),
                _ExportOption(
                  icon: Icons.history_outlined,
                  title: '最近做过的',
                  subtitle: '当前范围内全部错题，最近作答的在前',
                  onTap: () => Navigator.pop(ctx, 'recent'),
                ),
                _ExportOption(
                  icon: Icons.schedule_outlined,
                  title: '近 7 天做过的',
                  subtitle: '错得最多的在前',
                  onTap: () => Navigator.pop(ctx, 'w7d'),
                ),
                _ExportOption(
                  icon: Icons.date_range_outlined,
                  title: '近 30 天做过的',
                  subtitle: '错得最多的在前',
                  onTap: () => Navigator.pop(ctx, 'w30d'),
                ),
                _ExportOption(
                  icon: Icons.checklist_outlined,
                  title: '选择题目导出…',
                  subtitle: '自己挑要导出的题',
                  onTap: () => Navigator.pop(ctx, 'pick'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;

    _ExportScope? scope;
    switch (action) {
      case 'recent24h':
        final ids = {
          for (final it in _recent24hItems)
            if (it.question.id != null) it.question.id!,
        };
        scope = _ExportScope(
          questionIds: ids,
          recentFirst: true,
          label: '近 24 小时错题',
        );
      case 'current':
        scope = _ExportScope(bankIds: bankIds, label: '当前筛选');
      case 'recent':
        scope =
            _ExportScope(bankIds: bankIds, recentFirst: true, label: '最近做过的');
      case 'w7d':
        scope = _ExportScope(bankIds: bankIds, window: '7d', label: '近 7 天做过的');
      case 'w30d':
        scope =
            _ExportScope(bankIds: bankIds, window: '30d', label: '近 30 天做过的');
      case 'pick':
        final ids = await _pickQuestions(bankIds: bankIds);
        if (ids == null || !mounted) return;
        scope = _ExportScope(questionIds: ids, label: '自选 ${ids.length} 题');
      default:
        if (action.startsWith('kp:')) {
          final kp = action.substring(3);
          scope = _ExportScope(
              bankIds: bankIds, knowledgePoint: kp, label: '知识点：$kp');
        }
    }
    if (scope == null || !mounted) return;

    final style = await _showExportStyle(scope);
    if (style == null || !mounted) return;
    switch (style) {
      case 'json':
        await _exportJson(scope);
      case 'docx_under_question':
        await _exportDocx(scope, DocxAnswerPlacement.underQuestion);
      case 'docx_last_page':
        await _exportDocx(scope, DocxAnswerPlacement.lastPage);
    }
  }

  Future<String?> _showExportStyle(_ExportScope scope) async {
    final ac = AppThemeColors.of(context);
    return showMaoBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: ac.background,
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      shape: const RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(MaoRadius.card))),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(MaoSpace.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('答案放在哪里？',
                    style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
                const SizedBox(height: MaoSpace.xxs),
                Text('导出「${scope.label}」的 Word 打印稿（.docx），可以直接打印成纸质题',
                    style:
                        MaoType.captionStyle.copyWith(color: ac.textSecondary)),
                const SizedBox(height: MaoSpace.md),
                const _AnswerStylePreview(),
                const SizedBox(height: MaoSpace.md),
                _ExportOption(
                  icon: Icons.vertical_align_top_rounded,
                  title: 'DOCX · 答案在题目下方',
                  subtitle: '题目和答案连着印，适合复习背诵',
                  onTap: () => Navigator.pop(ctx, 'docx_under_question'),
                ),
                _ExportOption(
                  icon: Icons.vertical_align_bottom_rounded,
                  title: 'DOCX · 答案在最后一页',
                  subtitle: '先做题，翻到最后对答案',
                  onTap: () => Navigator.pop(ctx, 'docx_last_page'),
                ),
                const Divider(height: MaoSpace.xl),
                _ExportOption(
                  icon: Icons.data_object_rounded,
                  title: 'JSON（可再导入回猫卷）',
                  subtitle: '要把这批题导回猫卷时选这个，不适合打印',
                  onTap: () => Navigator.pop(ctx, 'json'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<Set<int>?> _pickQuestions({Set<int>? bankIds}) async {
    final appState = context.read<AppState>();
    final ac = AppThemeColors.of(context);
    final cards =
        await appState.getErrorQuestionCards(_filter, bankIds: bankIds);
    if (!mounted) return null;
    if (cards.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('当前筛选下暂无错题')));
      return null;
    }
    final selected = <int>{};

    final ok = await showMaoBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: ac.background,
      constraints: const BoxConstraints(maxWidth: kSheetMaxWidth),
      shape: const RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(MaoRadius.card))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(MaoSpace.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('选择要导出的错题',
                        style: MaoType.h2Style.copyWith(color: ac.textPrimary)),
                    const Spacer(),
                    TextButton(
                      onPressed: () => setSheet(() {
                        if (selected.length == cards.length) {
                          selected.clear();
                        } else {
                          selected.addAll(cards.map((c) => c.question.id!));
                        }
                      }),
                      child: Text(
                          selected.length == cards.length ? '取消全选' : '全选',
                          style:
                              MaoType.captionStyle.copyWith(color: ac.accent)),
                    ),
                  ],
                ),
                const SizedBox(height: MaoSpace.xs),
                ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(ctx).size.height * 0.5),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: cards.length,
                    itemBuilder: (_, i) {
                      final it = cards[i];
                      final id = it.question.id!;
                      final checked = selected.contains(id);
                      return CheckboxListTile(
                        dense: true,
                        value: checked,
                        onChanged: (v) => setSheet(() {
                          if (v == true) {
                            selected.add(id);
                          } else {
                            selected.remove(id);
                          }
                        }),
                        controlAffinity: ListTileControlAffinity.leading,
                        title: MathTextRenderer.buildText(
                          stripImageTokens(it.question.title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: MaoType.bodyStyle
                              .copyWith(color: ac.textPrimary),
                        ),
                        subtitle: Text(questionStatLine(it),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: MaoType.microStyle
                                .copyWith(color: ac.textSecondary)),
                      );
                    },
                  ),
                ),
                const SizedBox(height: MaoSpace.sm),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed:
                        selected.isEmpty ? null : () => Navigator.pop(ctx, true),
                    child: Text(selected.isEmpty
                        ? '请先选择题目（共 ${cards.length} 题）'
                        : '下一步（${selected.length} 题）'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (ok != true || !mounted) return null;
    return selected;
  }

  Future<void> _exportJson(_ExportScope s) async {
    final appState = context.read<AppState>();
    final messenger = ScaffoldMessenger.of(context);
    (String?, int) result;
    try {
      result = await appState.exportErrorQuestionsJson(
        _filter,
        bankIds: s.bankIds,
        questionIds: s.questionIds,
        knowledgePoint: s.knowledgePoint,
        window: s.window,
        recentFirst: s.recentFirst,
        includeStats: true,
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
      return;
    }
    final (path, count) = result;
    if (!mounted) return;
    if (path == null) {
      messenger.showSnackBar(const SnackBar(content: Text('当前范围下暂无错题')));
      return;
    }
    await _share(messenger, path, '已导出 $count 题', '猫卷错题导出');
  }

  Future<void> _exportDocx(
      _ExportScope s, DocxAnswerPlacement placement) async {
    final appState = context.read<AppState>();
    final messenger = ScaffoldMessenger.of(context);
    (String?, int) result;
    try {
      result = await appState.exportErrorQuestionsDocx(
        _filter,
        bankIds: s.bankIds,
        questionIds: s.questionIds,
        knowledgePoint: s.knowledgePoint,
        window: s.window,
        recentFirst: s.recentFirst,
        placement: placement,
        subtitle: s.label,
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
      return;
    }
    final (path, count) = result;
    if (!mounted) return;
    if (path == null) {
      messenger.showSnackBar(const SnackBar(content: Text('当前范围下暂无错题')));
      return;
    }
    final where =
        placement == DocxAnswerPlacement.underQuestion ? '答案在题目下方' : '答案在最后一页';
    await _share(messenger, path, '已导出 $count 题（$where）', '猫卷错题练习');
  }

  Future<void> _share(ScaffoldMessengerState messenger, String path,
      String okText, String subject) async {
    var shared = true;
    try {
      await Share.shareXFiles([XFile(path)], subject: subject);
    } catch (e) {
      shared = false;
      if (mounted) {
        messenger.showSnackBar(SnackBar(
          content: Text('分享失败：$e\n文件已保存：${ExportStorage.fileNameOf(path)}'),
          duration: const Duration(seconds: 6),
        ));
      }
    }
    if (!mounted) return;
    messenger.showSnackBar(SnackBar(
      duration: const Duration(seconds: 8),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(shared ? okText : '$okText（已保存，未分享）'),
          const SizedBox(height: 3),
          Text('保存位置：${ExportStorage.folderOf(path)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: MaoType.microStyle
                  .copyWith(color: Colors.white.withOpacity(0.85))),
        ],
      ),
      action: SnackBarAction(
        label: '复制路径',
        onPressed: () {
          Clipboard.setData(ClipboardData(text: path));
          messenger.hideCurrentSnackBar();
          messenger.showSnackBar(const SnackBar(
            content: Text('已复制文件完整路径'),
            duration: Duration(seconds: 2),
          ));
        },
      ),
    ));
  }

  /// 顶部简洁概览卡：用一张说人话的卡片替代原 4 张重复 KPI + 进度条 + 3 个重名战术按钮。
  Widget _buildOverviewCard(AppThemeColors ac, DateTime now) {
    final total = _selectedBanks.isEmpty ? _totalCount : _totalSelected;
    final dueCount = _items.where((e) => e.isDueAt(now)).length;
    final stubborn = _items.where((e) => e.isStubborn).length;
    final bookmarked = _items.where((e) => e.isBookmarked).length;
    final wrongCount = _items.where((e) => e.wrong > 0).length;
    final scopeTitle = _selectedBanks.isEmpty
        ? '当前待复习错题'
        : '已选 ${_selectedBanks.length} 个题库';

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  scopeTitle,
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                ),
                const SizedBox(height: 4),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    MaoAnimatedNumber(
                      total,
                      size: 34,
                      weight: FontWeight.w700,
                      color: total > 0 ? ac.accent : ac.textPrimary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '题',
                      style: MaoType.captionStyle
                          .copyWith(color: ac.textSecondary),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text(
                      '需复习 $dueCount',
                      style: MaoType.microStyle.copyWith(
                        color: dueCount > 0 ? ac.danger : ac.textSecondary,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                    Text(
                      '多次做错 $stubborn',
                      style: MaoType.microStyle.copyWith(
                        color: stubborn > 0 ? ac.info : ac.textSecondary,
                        fontFeatures: MaoType.tabular,
                      ),
                    ),
                    if (bookmarked > 0)
                      Text(
                        '已收藏 $bookmarked',
                        style: MaoType.microStyle.copyWith(
                          color: ac.textSecondary,
                          fontFeatures: MaoType.tabular,
                        ),
                      ),
                    if (_recent24hItems.isNotEmpty)
                      InkWell(
                        onTap: () => setState(
                          () => _viewMode = _ErrorViewMode.recent24h,
                        ),
                        borderRadius: MaoRadius.chipBorder,
                        child: Text(
                          '近24h错 ${_recent24hItems.length} 题 →',
                          style: MaoType.microStyle.copyWith(
                            color: ac.accent,
                            fontWeight: FontWeight.w600,
                            fontFeatures: MaoType.tabular,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          if (wrongCount > 0) ...[
            const SizedBox(width: MaoSpace.sm),
            OutlinedButton(
              onPressed: _startStubbornSprint,
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: ac.accent.withOpacity(0.6)),
                foregroundColor: ac.accent,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.local_fire_department_outlined,
                          size: 15, color: ac.accent),
                      const SizedBox(width: 4),
                      Text(
                        '高频错题',
                        style: MaoType.captionStyle.copyWith(
                          color: ac.accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '练前 ${math.min(20, wrongCount)} 题',
                    style: MaoType.microStyle.copyWith(
                      color: ac.textSecondary,
                      fontFeatures: MaoType.tabular,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildControlBar(AppThemeColors ac, bool wide) {
    final viewSeg = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: MJSegmentedControl<_ErrorViewMode>(
        dense: true,
        value: _viewMode,
        segments: [
          (_ErrorViewMode.overview, '按题库浏览'),
          (_ErrorViewMode.deck, '逐题清单 (${_items.length})'),
          (_ErrorViewMode.recent24h, '近24h错题 (${_recent24hItems.length})'),
        ],
        onChanged: (v) => setState(() => _viewMode = v),
      ),
    );

    if (_viewMode == _ErrorViewMode.recent24h) {
      return Align(alignment: Alignment.centerLeft, child: viewSeg);
    }

    // 用清晰不挤压的 MJChip 行替代旧版「Flexible(MJSegmentedControl) + Spacer」——
    // 彻底杜绝窄屏下把文字挤没成空白红黑块的渲染 Bug。
    final filterChips = GuideAnchor(
      id: GuideAnchorIds.errorbookFilter,
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final (key, label) in _filters)
            MJChip(
              dense: true,
              label: label,
              selected: _filter == key,
              onTap: () => _switchFilter(key),
            ),
        ],
      ),
    );

    final selectAllBtn = _viewMode == _ErrorViewMode.overview
        ? TextButton(
            onPressed: _toggleSelectAll,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: Text(
              _allSelected ? '取消全选' : '全选题库',
              style: MaoType.captionStyle.copyWith(color: ac.accent),
            ),
          )
        : null;

    if (wide) {
      return Row(
        children: [
          viewSeg,
          const SizedBox(width: MaoSpace.md),
          Expanded(child: filterChips),
          if (selectAllBtn != null) ...[
            const SizedBox(width: MaoSpace.xs),
            selectAllBtn,
          ],
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(alignment: Alignment.centerLeft, child: viewSeg),
        const SizedBox(height: MaoSpace.xs + 2),
        Row(
          children: [
            Expanded(child: filterChips),
            if (selectAllBtn != null) selectAllBtn,
          ],
        ),
      ],
    );
  }

  Widget _buildRecent24hBanner(
    AppThemeColors ac,
    List<ErrorQuestionItem> filteredItems,
    int totalBanks,
  ) {
    final unresolvedCount =
        _recent24hItems.where((e) => e.latestIsCorrect != true).length;
    final bankChoices = <int, String>{};
    for (final it in _recent24hItems) {
      bankChoices[it.question.bankId] = it.bankName;
    }

    return MJSurface(
      accentEdge: !ac.isTelemetry,
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: MaoSpace.sm,
            runSpacing: MaoSpace.sm,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.bolt_rounded, size: 17, color: ac.accent),
                      const SizedBox(width: 4),
                      Text(
                        '近 24 小时错题速刷',
                        style: MaoType.h3Style.copyWith(
                          color: ac.textPrimary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '共 ${filteredItems.length} 题 · 涉及 $totalBanks 个题库 · 不受 FSRS 排期限制，考前可反复重刷',
                    style: MaoType.microStyle.copyWith(
                      color: ac.textSecondary,
                      fontFeatures: MaoType.tabular,
                    ),
                  ),
                ],
              ),
              if (filteredItems.isNotEmpty)
                MJButton(
                  dense: true,
                  expand: false,
                  kind: MJButtonKind.secondary,
                  label: '一键重刷',
                  icon: Icons.play_arrow_rounded,
                  onPressed: _startPrimaryReview,
                ),
            ],
          ),
          if (_recent24hItems.isNotEmpty) ...[
            const SizedBox(height: MaoSpace.sm),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                MJChip(
                  dense: true,
                  label: '全部 (${_recent24hItems.length})',
                  selected: !_recent24hOnlyUnresolved,
                  onTap: () =>
                      setState(() => _recent24hOnlyUnresolved = false),
                ),
                MJChip(
                  dense: true,
                  label: '仍未订正 ($unresolvedCount)',
                  selected: _recent24hOnlyUnresolved,
                  onTap: () =>
                      setState(() => _recent24hOnlyUnresolved = true),
                ),
              ],
            ),
            if (bankChoices.length >= 2) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  MJChip(
                    dense: true,
                    label: '全部题库',
                    selected: _recent24hBankFilter == null,
                    onTap: () =>
                        setState(() => _recent24hBankFilter = null),
                  ),
                  for (final entry in bankChoices.entries)
                    MJChip(
                      dense: true,
                      label: entry.value,
                      selected: _recent24hBankFilter == entry.key,
                      onTap: () => setState(
                        () => _recent24hBankFilter = entry.key,
                      ),
                    ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildRecent24hBankGroup(
    AppThemeColors ac,
    DateTime now,
    ({int bankId, String bankName, String? latestWrongAt, List<ErrorQuestionItem> items}) group,
  ) {
    final collapsed = _collapsedRecentBanks.contains(group.bankId);
    final latestLabel = _relativeWrongTime(group.latestWrongAt, now);
    return Padding(
      padding: const EdgeInsets.only(bottom: MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MJSurface(
            tone: MJTone.alt,
            padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm,
              vertical: MaoSpace.xs + 2,
            ),
            child: Row(
              children: [
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() {
                      if (!_collapsedRecentBanks.remove(group.bankId)) {
                        _collapsedRecentBanks.add(group.bankId);
                      }
                    }),
                    child: Row(
                      children: [
                        AnimatedRotation(
                          turns: collapsed ? -0.25 : 0.0,
                          duration: MaoMotion.effective(context, MaoMotion.tap),
                          curve: MaoMotion.standard,
                          child: Icon(
                            Icons.expand_more,
                            size: 18,
                            color: ac.textSecondary,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                group.bankName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MaoType.h3Style.copyWith(
                                  color: ac.textPrimary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                [
                                  '错 ${group.items.length} 题',
                                  if (latestLabel != null) '最近出错：$latestLabel',
                                ].join(' · '),
                                style: MaoType.microStyle.copyWith(
                                  color: ac.textSecondary,
                                  fontFeatures: MaoType.tabular,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: MaoSpace.xs),
                MJButton(
                  dense: true,
                  expand: false,
                  kind: MJButtonKind.secondary,
                  label: '重刷本库',
                  icon: Icons.play_arrow_rounded,
                  onPressed: () => _launchQuestions(
                    [for (final it in group.items) it.question],
                    sessionMode: 'recent_24h_review',
                    shuffle: _shuffleReview,
                  ),
                ),
              ],
            ),
          ),
          MJCollapse(
            expanded: !collapsed,
            child: Padding(
              padding: const EdgeInsets.only(top: MaoSpace.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < group.items.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: MaoSpace.xs),
                      child: _ErrorQuestionTile(
                        item: group.items[i],
                        now: now,
                        expanded: _expandedIds.contains(
                            group.items[i].question.id ??
                                -(group.bankId * 10000 + i)),
                        onToggleExpand: () {
                          final qid = group.items[i].question.id ??
                              -(group.bankId * 10000 + i);
                          setState(() {
                            if (!_expandedIds.remove(qid)) {
                              _expandedIds.add(qid);
                            }
                          });
                        },
                        onPracticeOne: () => _launchQuestions(
                          [group.items[i].question],
                          sessionMode: 'recent_24h_review',
                          shuffle: false,
                        ),
                        onMaster: () => _masterQuestion(group.items[i]),
                        onToggleBookmark: () =>
                            _toggleBookmark(group.items[i]),
                        onEdit: () => _editQuestion(group.items[i].question),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeakKpPanel(AppThemeColors ac, bool wide) {
    if (_kpStats.isEmpty) return const SizedBox.shrink();
    final maxCnt = math.max(
        1,
        _kpStats
            .map((e) => (e['cnt'] as int?) ?? 0)
            .fold<int>(0, (a, b) => a > b ? a : b));
    final visible = _showAllKps ? _kpStats : _kpStats.take(8).toList();

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '薄弱知识点',
                      style: MaoType.h3Style.copyWith(color: ac.textPrimary),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '点选知识点可查看或单独重刷该类错题',
                      style:
                          MaoType.microStyle.copyWith(color: ac.textTertiary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: MaoSpace.xs),
              MaoPressScale(
                enabled: !_adviceLoading,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(
                        horizontal: MaoSpace.sm, vertical: 0),
                    side: BorderSide(color: ac.accent, width: MaoLine.width),
                    foregroundColor: ac.accent,
                  ),
                  icon: _adviceLoading
                      ? SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                              strokeWidth: 1.8, color: ac.accent),
                        )
                      : const Icon(Icons.auto_awesome, size: 14),
                  label: Text(
                    _adviceLoading ? '诊断中...' : '生成建议',
                    style: MaoType.captionStyle.copyWith(
                        color: ac.accent, fontWeight: FontWeight.w600),
                  ),
                  onPressed: _adviceLoading ? null : _generateAdvice,
                ),
              ),
            ],
          ),
          const SizedBox(height: MaoSpace.sm),
          const MJDivider(),
          const SizedBox(height: MaoSpace.sm),
          LayoutBuilder(
            builder: (ctx, box) {
              final twoCols = wide && box.maxWidth >= 620;
              if (!twoCols) {
                return Column(
                  children: [
                    for (var i = 0; i < visible.length; i++)
                      _KpHeatRow(
                        rank: i + 1,
                        name: visible[i]['kp'] as String,
                        count: (visible[i]['cnt'] as int?) ?? 0,
                        ratio: ((visible[i]['cnt'] as int?) ?? 0) / maxCnt,
                        onTap: () =>
                            _showKpQuestions(visible[i]['kp'] as String),
                      ),
                  ],
                );
              }
              final half = (visible.length + 1) ~/ 2;
              final left = visible.take(half).toList();
              final right = visible.skip(half).toList();
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        for (var i = 0; i < left.length; i++)
                          _KpHeatRow(
                            rank: i + 1,
                            name: left[i]['kp'] as String,
                            count: (left[i]['cnt'] as int?) ?? 0,
                            ratio: ((left[i]['cnt'] as int?) ?? 0) / maxCnt,
                            onTap: () =>
                                _showKpQuestions(left[i]['kp'] as String),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: MaoSpace.lg),
                  Expanded(
                    child: Column(
                      children: [
                        for (var i = 0; i < right.length; i++)
                          _KpHeatRow(
                            rank: half + i + 1,
                            name: right[i]['kp'] as String,
                            count: (right[i]['cnt'] as int?) ?? 0,
                            ratio: ((right[i]['cnt'] as int?) ?? 0) / maxCnt,
                            onTap: () =>
                                _showKpQuestions(right[i]['kp'] as String),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
          if (_kpStats.length > 8) ...[
            const SizedBox(height: MaoSpace.xs),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => setState(() => _showAllKps = !_showAllKps),
                child: Text(
                  _showAllKps
                      ? '收起'
                      : '展开全部 ${_kpStats.length} 个知识点',
                  style: MaoType.captionStyle.copyWith(color: ac.textSecondary),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDeckControls(AppThemeColors ac) {
    final presentTypes = <String>{
      for (final it in _items) it.question.questionType,
    };
    final hasMaterial = _items.any((it) => it.question.hasMaterial);

    const typeOrder = [
      ('single_choice', '单选'),
      ('multi_choice', '多选'),
      ('true_false', '判断'),
      ('fill_blank', '填空'),
      ('cloze', '挖空'),
      ('calc', '计算'),
      ('image_occlusion', '图遮'),
      ('ming_jie', '名解'),
      ('jian_da', '简答'),
      ('jie_da', '问答'),
    ];

    return MJSurface(
      padding: const EdgeInsets.all(MaoSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            decoration: InputDecoration(
              hintText: '搜索题干、知识点、章节、题库名或答案…',
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _searchQuery.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () {
                        _searchCtrl.clear();
                        setState(() => _searchQuery = '');
                      },
                    ),
            ),
            onChanged: (v) => setState(() => _searchQuery = v),
          ),
          const SizedBox(height: MaoSpace.sm),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (key, label) in const [
                ('all', '全部状态'),
                ('due', '待复习'),
                ('stubborn', '多次做错'),
                ('bookmark', '已收藏'),
              ])
                MJChip(
                  dense: true,
                  label: label,
                  selected: _urgencyFilter == key,
                  onTap: () => setState(() => _urgencyFilter = key),
                ),
            ],
          ),
          if (presentTypes.length > 1 || hasMaterial) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                MJChip(
                  dense: true,
                  label: '全部题型',
                  selected: _typeFilter == 'all',
                  onTap: () => setState(() => _typeFilter = 'all'),
                ),
                for (final (k, lbl) in typeOrder)
                  if (presentTypes.contains(k))
                    MJChip(
                      dense: true,
                      label: lbl,
                      selected: _typeFilter == k,
                      onTap: () => setState(() => _typeFilter = k),
                    ),
                if (hasMaterial)
                  MJChip(
                    dense: true,
                    label: '材料题',
                    selected: _typeFilter == 'material',
                    onTap: () => setState(() => _typeFilter = 'material'),
                  ),
              ],
            ),
          ],
          const SizedBox(height: MaoSpace.xs),
          Row(
            children: [
              Text('排序',
                  style: MaoType.microStyle.copyWith(color: ac.textTertiary)),
              const SizedBox(width: MaoSpace.xs),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final (sort, label) in const [
                      (_DeckSort.urgency, '优先复习'),
                      (_DeckSort.mostWrong, '错得最多'),
                      (_DeckSort.lowestAcc, '正确率低'),
                      (_DeckSort.recent, '最近做过'),
                    ])
                      MJChip(
                        dense: true,
                        label: label,
                        selected: _deckSort == sort,
                        onTap: () => setState(() => _deckSort = sort),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _bankCard(int i, AppThemeColors ac) {
    final s = _stats![i];
    final bankId = s['bank_id'] as int;
    final due = s['due_count'] as int? ?? 0;
    final bookmark = s['bookmark_count'] as int? ?? 0;
    final allCount = s['all_count'] as int? ?? 0;
    final count = s[_countKey] as int? ?? 0;
    final selected = _selectedBanks.contains(bankId);
    return _BankErrorCard(
      bankName: s['bank_name'] as String,
      count: count,
      due: due,
      bookmark: bookmark,
      allCount: allCount,
      nextDueAt: s['next_due_at'] as String?,
      selected: selected,
      index: i,
      ac: ac,
      onTap: () {
        setState(() {
          if (selected) {
            _selectedBanks.remove(bankId);
          } else {
            _selectedBanks.add(bankId);
          }
        });
        _loadScopedData(context.read<AppState>());
      },
      onQuickPlay: count > 0 ? () => _startBankQuickReview(bankId) : null,
    );
  }

  Widget _buildBottomConsole(
    AppThemeColors ac,
    DateTime now, {
    required List<ErrorQuestionItem> deckItems,
    required List<ErrorQuestionItem> recentItems,
  }) {
    final int targetCount = _viewMode == _ErrorViewMode.recent24h
        ? recentItems.length
        : _viewMode == _ErrorViewMode.deck
            ? deckItems.length
            : (_selectedBanks.isEmpty ? _totalCount : _totalSelected);
    final int launchCount = _reviewLimit != null
        ? math.min(targetCount, _reviewLimit!)
        : targetCount;

    final String primaryLabel;
    if (_viewMode == _ErrorViewMode.recent24h) {
      primaryLabel = _reviewLimit != null && targetCount > _reviewLimit!
          ? '一键重刷近24h（$launchCount / $targetCount 题）'
          : '一键重刷近24h（共 $targetCount 题）';
    } else if (_viewMode == _ErrorViewMode.deck) {
      primaryLabel = _reviewLimit != null && targetCount > _reviewLimit!
          ? '按筛选开刷（$launchCount / $targetCount 题）'
          : '按筛选开刷（共 $targetCount 题）';
    } else if (_selectedBanks.isEmpty) {
      primaryLabel = _reviewLimit != null && targetCount > _reviewLimit!
          ? '全题库重刷（$launchCount / $_totalCount 题）'
          : '全题库重刷（共 $_totalCount 题）';
    } else {
      primaryLabel = _reviewLimit != null && targetCount > _reviewLimit!
          ? '开始重刷（$launchCount / $_totalSelected 题）'
          : '开始重刷（已选 $_totalSelected 题）';
    }

    return Container(
      decoration: BoxDecoration(
        color: ac.surface,
        border: Border(top: BorderSide(color: ac.border, width: MaoLine.width)),
      ),
      child: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1.0,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1080),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                  MaoSpace.md, MaoSpace.sm, MaoSpace.md, MaoSpace.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('每次刷',
                          style: MaoType.microStyle
                              .copyWith(color: ac.textSecondary)),
                      const SizedBox(width: MaoSpace.xs),
                      for (final (limit, lbl) in const [
                        (null, '全部'),
                        (15, '15 题'),
                        (30, '30 题'),
                      ]) ...[
                        MJChip(
                          dense: true,
                          label: lbl,
                          selected: _reviewLimit == limit,
                          onTap: () => setState(() => _reviewLimit = limit),
                        ),
                        if (limit != 30) const SizedBox(width: 6),
                      ],
                    ],
                  ),
                  MJChip(
                    dense: true,
                    label: _shuffleReview
                        ? '随机打乱'
                        : (_viewMode == _ErrorViewMode.recent24h
                            ? '最近出错优先'
                            : '优先复习'),
                    selected: _shuffleReview,
                    onTap: () =>
                        setState(() => _shuffleReview = !_shuffleReview),
                  ),
                ],
              ),
              const SizedBox(height: MaoSpace.xs),
              Row(
                children: [
                  MJButton(
                    label: '背题',
                    kind: MJButtonKind.secondary,
                    icon: Icons.menu_book_outlined,
                    onPressed: targetCount == 0
                        ? null
                        : () =>
                            _startPrimaryReview(quizMode: QuizMode.memorize),
                  ),
                  const SizedBox(width: MaoSpace.sm),
                  Expanded(
                    child: FilledButton(
                      onPressed: targetCount == 0 ? null : _startPrimaryReview,
                      child: Text(
                        primaryLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: MaoType.h3),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final wide = isWideLayout(context);
    final now = DateTime.now();
    final deckItems = _viewMode == _ErrorViewMode.deck
        ? _filteredDeckItems(now)
        : const <ErrorQuestionItem>[];
    final recentItems = _viewMode == _ErrorViewMode.recent24h
        ? _filteredRecent24hItems()
        : const <ErrorQuestionItem>[];
    final recentGroups = _viewMode == _ErrorViewMode.recent24h
        ? _groupRecent24hByBank(recentItems)
        : const <({int bankId, String bankName, String? latestWrongAt, List<ErrorQuestionItem> items})>[];
    final allEmpty =
        (_stats == null || _stats!.isEmpty) && _recent24hItems.isEmpty;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (_viewMode == _ErrorViewMode.deck) {
            _searchFocus.requestFocus();
          }
        },
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_viewMode == _ErrorViewMode.deck && _searchCtrl.text.isNotEmpty) {
            _searchCtrl.clear();
            setState(() => _searchQuery = '');
          } else {
            Navigator.of(context).maybePop();
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
      backgroundColor: ac.background,
      appBar: AppBar(
        leadingWidth: 56,
        leading: const GuideAnchor(
          id: GuideAnchorIds.errorbookBack,
          child: BackButton(),
        ),
        title: const Text('错题本'),
        titleSpacing: 0,
        actions: [
          IconButton(
            tooltip: '导出错题',
            icon: const Icon(Icons.file_download_outlined),
            onPressed: _showExportOptions,
          ),
        ],
      ),
      body: ResponsivePage(
        maxWidth: isWideLayout(context) ? 1080 : 0,
        alignTop: true,
        child: _loading
            ? const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MJSkeleton(width: 180),
                    SizedBox(height: MaoSpace.sm),
                    MJSkeleton(width: 120),
                  ],
                ),
              )
            : allEmpty
                ? MJEmptyState(
                    icon: Icons.check_circle_outline,
                    title: _emptyText,
                    description: '继续刷题积累吧！',
                    action: FilledButton.icon(
                      icon: const Icon(Icons.bolt),
                      label: const Text('去刷题'),
                      onPressed: () {
                        final guide = GuideScope.maybeOf(context);
                        Navigator.of(context).popUntil((r) => r.isFirst);
                        guide?.requestTab(kQuickStartTabIndex);
                      },
                    ),
                  )
                : Column(
                    children: [
                      Expanded(
                        child: CustomScrollView(
                          slivers: [
                            SliverPadding(
                              padding: const EdgeInsets.fromLTRB(
                                  MaoSpace.md, MaoSpace.md, MaoSpace.md, 0),
                              sliver: SliverToBoxAdapter(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (_viewMode != _ErrorViewMode.recent24h) ...[
                                      _buildOverviewCard(ac, now),
                                      const SizedBox(height: MaoSpace.sm),
                                    ],
                                    _buildControlBar(ac, wide),
                                    const SizedBox(height: MaoSpace.sm),
                                    if (_viewMode == _ErrorViewMode.overview)
                                      _buildWeakKpPanel(ac, wide)
                                    else if (_viewMode ==
                                        _ErrorViewMode.recent24h)
                                      _buildRecent24hBanner(
                                        ac,
                                        recentItems,
                                        recentGroups.length,
                                      )
                                    else
                                      _buildDeckControls(ac),
                                  ],
                                ),
                              ),
                            ),
                            if (_viewMode == _ErrorViewMode.overview) ...[
                              SliverPadding(
                                padding: const EdgeInsets.fromLTRB(
                                    MaoSpace.md, MaoSpace.md, MaoSpace.md, 0),
                                sliver: SliverToBoxAdapter(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      MJSectionHeader(
                                        title: '按题库筛选',
                                        trailing: Text(
                                          _selectedBanks.isEmpty
                                              ? '全部 ${_stats!.length} 个题库'
                                              : '已选 ${_selectedBanks.length} / ${_stats!.length}',
                                          style: MaoType.microStyle.copyWith(
                                              color: ac.textSecondary),
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.only(
                                            bottom: MaoSpace.xs),
                                        child: Text(
                                          '勾选可多库合并重刷，点右侧播放按钮直接开刷该题库',
                                          style: MaoType.microStyle.copyWith(
                                              color: ac.textTertiary),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              SliverPadding(
                                padding: const EdgeInsets.fromLTRB(
                                    MaoSpace.md, 0, MaoSpace.md, MaoSpace.md),
                                sliver: wide
                                    ? SliverLayoutBuilder(
                                        builder: (context, constraints) =>
                                            SliverGrid(
                                          gridDelegate:
                                              SliverGridDelegateWithFixedCrossAxisCount(
                                            crossAxisCount:
                                                constraints.crossAxisExtent >=
                                                        1000
                                                    ? 3
                                                    : 2,
                                            crossAxisSpacing: MaoSpace.sm,
                                            mainAxisSpacing: MaoSpace.xs,
                                            mainAxisExtent: 128,
                                          ),
                                          delegate: SliverChildBuilderDelegate(
                                            (context, i) => _bankCard(i, ac),
                                            childCount: _stats!.length,
                                          ),
                                        ),
                                      )
                                    : SliverList(
                                        delegate: SliverChildBuilderDelegate(
                                          (context, i) => _bankCard(i, ac),
                                          childCount: _stats!.length,
                                        ),
                                      ),
                              ),
                            ] else if (_viewMode ==
                                _ErrorViewMode.recent24h) ...[
                              if (recentGroups.isEmpty)
                                SliverFillRemaining(
                                  hasScrollBody: false,
                                  child: MJEmptyState(
                                    icon: Icons.check_circle_outline,
                                    title: _recent24hItems.isEmpty
                                        ? '最近 24 小时没有新错题'
                                        : '当前筛选下没有匹配的错题',
                                    description: _recent24hItems.isEmpty
                                        ? '今天发挥不错！可以切回按题库浏览复习到期题。'
                                        : '切回「全部」或清空题库筛选试试',
                                  ),
                                )
                              else
                                SliverPadding(
                                  padding: const EdgeInsets.all(MaoSpace.md),
                                  sliver: SliverList(
                                    delegate: SliverChildBuilderDelegate(
                                      (ctx, i) => _buildRecent24hBankGroup(
                                        ac,
                                        now,
                                        recentGroups[i],
                                      ),
                                      childCount: recentGroups.length,
                                    ),
                                  ),
                                ),
                            ] else ...[
                              if (_itemsLoading && _items.isEmpty)
                                const SliverFillRemaining(
                                  hasScrollBody: false,
                                  child: Center(
                                    child: MJSkeleton(width: 220, height: 14),
                                  ),
                                )
                              else if (deckItems.isEmpty)
                                const SliverFillRemaining(
                                  hasScrollBody: false,
                                  child: MJEmptyState(
                                    icon: Icons.filter_list_off,
                                    title: '当前筛选没有匹配的题目',
                                    description: '清空搜索词或放宽状态/题型筛选试试',
                                  ),
                                )
                              else
                                SliverPadding(
                                  padding: const EdgeInsets.all(MaoSpace.md),
                                  sliver: SliverList(
                                    delegate: SliverChildBuilderDelegate(
                                      (ctx, i) {
                                        final item = deckItems[i];
                                        final qid = item.question.id ?? -i;
                                        return Padding(
                                          padding: const EdgeInsets.only(
                                              bottom: MaoSpace.xs),
                                          child: _ErrorQuestionTile(
                                            item: item,
                                            now: now,
                                            expanded:
                                                _expandedIds.contains(qid),
                                            onToggleExpand: () => setState(() {
                                              if (!_expandedIds.remove(qid)) {
                                                _expandedIds.add(qid);
                                              }
                                            }),
                                            onPracticeOne: () =>
                                                _launchQuestions(
                                              [item.question],
                                              shuffle: false,
                                            ),
                                            onMaster: () =>
                                                _masterQuestion(item),
                                            onToggleBookmark: () =>
                                                _toggleBookmark(item),
                                            onEdit: () =>
                                                _editQuestion(item.question),
                                          ),
                                        );
                                      },
                                      childCount: deckItems.length,
                                    ),
                                  ),
                                ),
                            ],
                            const SliverToBoxAdapter(
                                child: SizedBox(height: MaoSpace.md)),
                          ],
                        ),
                      ),
                      _buildBottomConsole(
                        ac,
                        now,
                        deckItems: deckItems,
                        recentItems: recentItems,
                      ),
                    ],
                  ),
      ),
        ),
      ),
    );
  }
}

class _KpHeatRow extends StatelessWidget {
  const _KpHeatRow({
    required this.rank,
    required this.name,
    required this.count,
    required this.ratio,
    required this.onTap,
  });

  final int rank;
  final String name;
  final int count;
  final double ratio;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final rankText = rank.toString().padLeft(2, '0');
    final isTop = rank <= 3;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  rankText,
                  style: MaoType.microStyle.copyWith(
                    color: isTop ? ac.accent : ac.textTertiary,
                    fontWeight: FontWeight.w600,
                    fontFeatures: MaoType.tabular,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MaoType.bodyStyle.copyWith(
                      color: ac.textPrimary,
                      fontWeight: isTop ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$count 题',
                  style: MaoType.captionStyle.copyWith(
                    color: isTop ? ac.accent : ac.textSecondary,
                    fontWeight: FontWeight.w600,
                    fontFeatures: MaoType.tabular,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(Icons.chevron_right_sharp,
                    size: 15, color: ac.textTertiary),
              ],
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 3,
              child: ColoredBox(
                color: ac.surfaceAlt,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                    widthFactor: ratio.clamp(0.06, 1.0),
                    child: ColoredBox(
                      color: isTop ? ac.accent : ac.info.withOpacity(0.65),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BankErrorCard extends StatelessWidget {
  final String bankName;
  final int count;
  final int due;
  final int bookmark;
  final int allCount;
  final String? nextDueAt;
  final bool selected;
  final int index;
  final AppThemeColors ac;
  final VoidCallback onTap;
  final VoidCallback? onQuickPlay;

  const _BankErrorCard({
    required this.bankName,
    required this.count,
    required this.due,
    required this.bookmark,
    required this.allCount,
    this.nextDueAt,
    required this.selected,
    this.index = 0,
    required this.ac,
    required this.onTap,
    this.onQuickPlay,
  });

  @override
  Widget build(BuildContext context) {
    final dueRatio = allCount > 0 ? (due / allCount).clamp(0.0, 1.0) : 0.0;
    return GestureDetector(
      onSecondaryTapUp: isDesktopPlatform(context)
          ? (d) async {
              final act = await showMaoContextMenu<String>(
                context: context,
                globalPosition: d.globalPosition,
                items: [
                  if (onQuickPlay != null)
                    const MaoMenuItem(
                      value: 'play',
                      label: '直接重刷该题库',
                      icon: Icons.play_arrow_outlined,
                    ),
                  MaoMenuItem(
                    value: 'toggle',
                    label: selected ? '取消勾选' : '勾选该题库',
                    icon: selected
                        ? Icons.check_box_outlined
                        : Icons.check_box_outline_blank,
                  ),
                ],
              );
              if (!context.mounted) return;
              if (act == 'play') {
                onQuickPlay?.call();
              } else if (act == 'toggle') {
                onTap();
              }
            }
          : null,
      child: MaoPressScale(
        scale: 0.985,
        child: InkWell(
          onTap: onTap,
          hoverColor: ac.accent.withOpacity(0.04),
          child: Container(
            margin: const EdgeInsets.only(bottom: MaoSpace.xs),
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
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 瑞士方形勾选块
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Container(
                        width: 18,
                        height: 18,
                        decoration: BoxDecoration(
                          color: selected ? ac.accent : Colors.transparent,
                          border: Border.all(
                            color: selected ? ac.accent : ac.border,
                            width: MaoLine.width,
                          ),
                        ),
                        child: selected
                            ? Icon(Icons.check, size: 13, color: ac.onAccent)
                            : null,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            bankName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: MaoType.h3Style.copyWith(
                              color: ac.textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 6,
                            runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (due > 0)
                                Text('$due 题到期',
                                    style: MaoType.captionStyle
                                        .copyWith(color: ac.danger)),
                              if (due > 0 && bookmark > 0)
                                Text('·',
                                    style: MaoType.captionStyle
                                        .copyWith(color: ac.textTertiary)),
                              Text('$bookmark 收藏',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.textSecondary)),
                              if (nextDueAt != null) ...[
                                Text('·',
                                    style: MaoType.captionStyle
                                        .copyWith(color: ac.textTertiary)),
                                Text(
                                  '最早到期：${relativeDayLabel(DateTime.parse(nextDueAt!))}',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.danger),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        MaoNumber(
                          '$count',
                          size: 18,
                          color: ac.accent,
                          suffix: ' 题',
                        ),
                        if (onQuickPlay != null) ...[
                          const SizedBox(width: 4),
                          MJIconButton(
                            icon: Icons.play_arrow_rounded,
                            tooltip: '直接重刷该题库',
                            size: 17,
                            onPressed: onQuickPlay,
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 2,
                  child: ColoredBox(
                    color: ac.surfaceAlt,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: dueRatio.clamp(0.0, 1.0),
                        child: ColoredBox(
                          color: due > 0 ? ac.danger : ac.info,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 逐题清单条目：支持点击行内展开答案/解析 + 单题重做 / 斩题 / 收藏 / 编辑。
class _ErrorQuestionTile extends StatelessWidget {
  const _ErrorQuestionTile({
    required this.item,
    required this.now,
    required this.expanded,
    required this.onToggleExpand,
    required this.onPracticeOne,
    required this.onMaster,
    required this.onToggleBookmark,
    required this.onEdit,
  });

  final ErrorQuestionItem item;
  final DateTime now;
  final bool expanded;
  final VoidCallback onToggleExpand;
  final VoidCallback onPracticeOne;
  final VoidCallback onMaster;
  final VoidCallback onToggleBookmark;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final q = item.question;
    final overdue = item.isOverdueAt(now);
    final dueToday = item.isDueTodayAt(now);
    final edgeColor = overdue
        ? ac.danger
        : dueToday
            ? ac.warning
            : ac.info;

    final cleanTitle = ClozeParser.stripSyntax(stripImageTokens(q.title));
    final dueText = item.card != null
        ? relativeDayLabel(item.card!.nextReviewAt, now: now)
        : null;
    final accText = item.accuracy == null
        ? null
        : '${(item.accuracy! * 100).round()}%';

    final cardRadius =
        ac.isTelemetry ? BorderRadius.circular(16) : MaoRadius.cardBorder;
    return ClipRRect(
      borderRadius: cardRadius,
      child: Container(
        decoration: BoxDecoration(
          color: ac.surface,
          borderRadius: cardRadius,
          border: Border.all(color: ac.border, width: MaoLine.width),
        ),
        child: Stack(
        children: [
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 3,
            child: ColoredBox(color: edgeColor),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                InkWell(
                  onTap: onToggleExpand,
                  child: Padding(
                    padding: const EdgeInsets.all(MaoSpace.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            MJTag(q.typeLabel, tone: MJTagTone.neutral),
                            if (q.hasMaterial)
                              const MJTag('材料题',
                                  tone: MJTagTone.warning, filled: false),
                            if (q.knowledgePoint != null &&
                                q.knowledgePoint!.isNotEmpty)
                              MJTag(q.knowledgePoint!,
                                  tone: MJTagTone.accent, filled: false),
                            if (dueText != null)
                              MJTag(
                                overdue ? '逾期 · $dueText' : '复习：$dueText',
                                tone: overdue
                                    ? MJTagTone.danger
                                    : dueToday
                                        ? MJTagTone.warning
                                        : MJTagTone.neutral,
                              ),
                            if (item.recentWrongCount > 0)
                              MJTag(
                                '24h 错 ${item.recentWrongCount} 次',
                                tone: MJTagTone.danger,
                              ),
                            if (item.recentWrongCount > 0 &&
                                _relativeWrongTime(item.lastWrongAt, now) !=
                                    null)
                              Text(
                                _relativeWrongTime(item.lastWrongAt, now)!,
                                style: MaoType.microStyle.copyWith(
                                  color: ac.textTertiary,
                                  fontFeatures: MaoType.tabular,
                                ),
                              ),
                            if (item.recentWrongCount > 0 &&
                                item.latestIsCorrect != null)
                              MJTag(
                                item.latestIsCorrect! ? '已订正' : '待巩固',
                                tone: item.latestIsCorrect!
                                    ? MJTagTone.success
                                    : MJTagTone.warning,
                                filled: false,
                              ),
                            if (item.isBookmarked)
                              Icon(Icons.bookmark, size: 14, color: ac.accent),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: MathTextRenderer.buildText(
                                cleanTitle,
                                textDirection: detectTextDirection(cleanTitle),
                                maxLines: expanded ? null : 2,
                                overflow: expanded
                                    ? TextOverflow.visible
                                    : TextOverflow.ellipsis,
                                style: MaoType.bodyStyle.copyWith(
                                  color: ac.textPrimary,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Icon(
                              expanded
                                  ? Icons.expand_less
                                  : Icons.expand_more,
                              size: 18,
                              color: ac.textTertiary,
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 10,
                          runSpacing: 2,
                          children: [
                            Text(item.bankName,
                                style: MaoType.microStyle
                                    .copyWith(color: ac.textTertiary)),
                            if (item.answered > 0)
                              Text(
                                '错 ${item.wrong}/${item.answered}${accText == null ? '' : ' · 正确率 $accText'}',
                                style: MaoType.microStyle.copyWith(
                                  color: item.wrong >= 2
                                      ? ac.danger
                                      : ac.textSecondary,
                                  fontFeatures: MaoType.tabular,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                if (expanded) ...[
                  const MJDivider(),
                  Container(
                    color: ac.surfaceAlt.withOpacity(0.55),
                    padding: const EdgeInsets.all(MaoSpace.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (q.hasMaterial) ...[
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(MaoSpace.xs),
                            margin: const EdgeInsets.only(bottom: MaoSpace.xs),
                            decoration: BoxDecoration(
                              color: ac.surface,
                              border: Border.all(color: ac.border),
                            ),
                            child: MathTextRenderer.buildText(
                              '材料：${stripImageTokens(q.material!)}',
                              style: MaoType.captionStyle
                                  .copyWith(color: ac.textSecondary),
                            ),
                          ),
                        ],
                        if (q.options.isNotEmpty) ...[
                          for (var i = 0; i < q.options.length; i++)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 3),
                              child: MathTextRenderer.buildText(
                                '${String.fromCharCode(65 + i)}. ${stripImageTokens(q.options[i])}',
                                style: MaoType.captionStyle.copyWith(
                                  color: q.correctAnswer
                                          .toUpperCase()
                                          .contains(String.fromCharCode(65 + i))
                                      ? ac.success
                                      : ac.textSecondary,
                                  fontWeight: q.correctAnswer
                                          .toUpperCase()
                                          .contains(String.fromCharCode(65 + i))
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                          const SizedBox(height: 4),
                        ],
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const MJTag('答案', tone: MJTagTone.success),
                            const SizedBox(width: 8),
                            Expanded(
                              child: MathTextRenderer.buildText(
                                q.correctAnswer.isEmpty
                                    ? '（未填写）'
                                    : q.correctAnswer,
                                style: MaoType.captionStyle.copyWith(
                                  color: ac.success,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (q.analysis != null &&
                            q.analysis!.trim().isNotEmpty) ...[
                          const SizedBox(height: 6),
                          AiResponseWidget(
                            text: stripImageTokens(q.analysis!),
                            fontSize: MaoType.caption,
                            color: ac.textSecondary,
                          ),
                        ],
                        const SizedBox(height: MaoSpace.sm),
                        Wrap(
                          spacing: MaoSpace.xs,
                          runSpacing: MaoSpace.xs,
                          children: [
                            MJButton(
                              dense: true,
                              label: '单题重做',
                              icon: Icons.play_arrow_rounded,
                              onPressed: onPracticeOne,
                            ),
                            if (item.isDueAt(now))
                              MJButton(
                                dense: true,
                                label: '已掌握',
                                kind: MJButtonKind.secondary,
                                icon: Icons.check_rounded,
                                onPressed: onMaster,
                              ),
                            MJButton(
                              dense: true,
                              label: item.isBookmarked ? '取消收藏' : '收藏',
                              kind: MJButtonKind.secondary,
                              icon: item.isBookmarked
                                  ? Icons.bookmark_remove_outlined
                                  : Icons.bookmark_add_outlined,
                              onPressed: onToggleBookmark,
                            ),
                            MJButton(
                              dense: true,
                              label: '编辑',
                              kind: MJButtonKind.ghost,
                              icon: Icons.edit_outlined,
                              onPressed: onEdit,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }
}

/// 导出选项行（底部弹窗用）：图标 + 标题 + 副标题。
class _ExportOption extends StatelessWidget {
  const _ExportOption({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: MaoRadius.controlBorder,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: MaoSpace.xs),
        child: Row(
          children: [
            Icon(icon, size: 20, color: ac.accent),
            const SizedBox(width: MaoSpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: MaoType.bodyStyle.copyWith(
                          fontWeight: FontWeight.w600, color: ac.textPrimary)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          MaoType.microStyle.copyWith(color: ac.textSecondary)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: ac.textTertiary),
          ],
        ),
      ),
    );
  }
}

/// 相对出错时间标签（如「刚刚 / 15 分钟前 / 3 小时前 / 昨天 21:30」）。
String? _relativeWrongTime(String? iso, DateTime now) {
  if (iso == null || iso.isEmpty) return null;
  final dt = DateTime.tryParse(iso);
  if (dt == null) return null;
  final diff = now.difference(dt);
  if (diff.inSeconds < 60) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24 && dt.day == now.day && dt.month == now.month) {
    return '${diff.inHours} 小时前';
  }
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  final todayStart = DateTime(now.year, now.month, now.day);
  final thatDay = DateTime(dt.year, dt.month, dt.day);
  if (todayStart.difference(thatDay).inDays == 1) return '昨天 $hh:$mm';
  return '${dt.month}/${dt.day} $hh:$mm';
}

/// 逐题统计一行：`做过 N 次 · 正确率 P% · FSRS 复习 M 轮 · 下次复习：X`
String questionStatLine(
    ({Question question, int answered, int correct, FSRSCardState? card}) it) {
  final parts = <String>['做过 ${it.answered} 次'];
  if (it.answered > 0) {
    parts.add('正确率 ${(it.correct / it.answered * 100).toStringAsFixed(0)}%');
  }
  final card = it.card;
  if (card != null) {
    if (card.reviewCount > 0) parts.add('FSRS 复习 ${card.reviewCount} 轮');
    parts.add('下次复习：${relativeDayLabel(card.nextReviewAt)}');
  }
  return parts.join(' · ');
}

class _ExportScope {
  const _ExportScope({
    this.bankIds,
    this.questionIds,
    this.knowledgePoint,
    this.window,
    this.recentFirst = false,
    required this.label,
  });

  final Set<int>? bankIds;
  final Set<int>? questionIds;
  final String? knowledgePoint;
  final String? window;
  final bool recentFirst;
  final String label;
}

class _AnswerStylePreview extends StatefulWidget {
  const _AnswerStylePreview();

  @override
  State<_AnswerStylePreview> createState() => _AnswerStylePreviewState();
}

class _AnswerStylePreviewState extends State<_AnswerStylePreview>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _morph;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 5200));
    _morph = _ctrl.drive(TweenSequence<double>([
      TweenSequenceItem(tween: ConstantTween(0.0), weight: 16),
      TweenSequenceItem(
          tween: Tween(begin: 0.0, end: 1.0)
              .chain(CurveTween(curve: Curves.easeInOutCubic)),
          weight: 22),
      TweenSequenceItem(tween: ConstantTween(1.0), weight: 18),
      TweenSequenceItem(
          tween: Tween(begin: 1.0, end: 0.0)
              .chain(CurveTween(curve: Curves.easeInOutCubic)),
          weight: 22),
      TweenSequenceItem(tween: ConstantTween(0.0), weight: 22),
    ]));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      _ctrl.stop();
      _ctrl.value = 0;
    } else if (!_ctrl.isAnimating && _ctrl.value == 0) {
      _ctrl.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Container(
      height: 176,
      width: double.infinity,
      decoration: BoxDecoration(
        color: ac.surfaceAlt,
        borderRadius: BorderRadius.circular(MaoRadius.small),
        border: Border.all(color: ac.border, width: MaoLine.width),
      ),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
      child: AnimatedBuilder(
        animation: _morph,
        builder: (context, _) {
          final atEnd = _morph.value > 0.5;
          return Column(
            children: [
              Expanded(
                child: CustomPaint(
                  size: Size.infinite,
                  painter: _AnswerStylePainter(
                    t: _morph.value,
                    paper: ac.surface,
                    border: ac.border,
                    questionInk: ac.textSecondary.withOpacity(0.55),
                    answerInk: ac.accent,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _modeDot(ac, '答案在题目下方', active: !atEnd),
                  const SizedBox(width: 14),
                  _modeDot(ac, '答案在最后一页', active: atEnd),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _modeDot(AppThemeColors ac, String label, {required bool active}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: active ? ac.accent : ac.border,
          ),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: MaoType.microStyle.copyWith(
            color: active ? ac.accent : ac.textSecondary,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ],
    );
  }
}

class _AnswerStylePainter extends CustomPainter {
  const _AnswerStylePainter({
    required this.t,
    required this.paper,
    required this.border,
    required this.questionInk,
    required this.answerInk,
  });

  final double t;
  final Color paper;
  final Color border;
  final Color questionInk;
  final Color answerInk;

  @override
  void paint(Canvas canvas, Size size) {
    final paperW = (size.width * 0.62).clamp(110.0, 210.0);
    final paperLeft = (size.width - paperW) / 2;
    final paperRect = Rect.fromLTWH(paperLeft, 0, paperW, size.height);

    canvas.drawRect(paperRect, Paint()..color = paper);
    canvas.drawRect(
      paperRect,
      Paint()
        ..color = border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );

    final innerL = paperLeft + 14;
    final innerW = paperW - 28;
    final qPaint = Paint()..color = questionInk;
    final aPaint = Paint()..color = answerInk;

    const qCount = 3;
    const lineH = 5.0;
    const ansH = 4.5;
    final topPad = size.height * 0.08;
    final spreadStep = size.height * 0.28;
    final compactStep = size.height * 0.175;
    final footerTop = size.height * 0.68;

    if (t > 0.05) {
      final dashPaint = Paint()
        ..color = border.withOpacity((t * 1.4).clamp(0.0, 1.0))
        ..strokeWidth = 1;
      for (double x = innerL; x < innerL + innerW; x += 8) {
        canvas.drawLine(
          Offset(x, footerTop - 6),
          Offset((x + 4).clamp(innerL, innerL + innerW), footerTop - 6),
          dashPaint,
        );
      }
    }

    for (var i = 0; i < qCount; i++) {
      final qY = topPad + (spreadStep + (compactStep - spreadStep) * t) * i;
      canvas.drawRect(Rect.fromLTWH(innerL, qY, innerW * 0.88, lineH), qPaint);
      canvas.drawRect(
          Rect.fromLTWH(innerL, qY + lineH + 4, innerW * 0.62, lineH), qPaint);

      final inlineY = qY + lineH * 2 + 9;
      final endY = footerTop + i * 10.0;
      final ansY = inlineY + (endY - inlineY) * t;
      final ansW = innerW * (0.48 - 0.10 * t);
      canvas.drawRect(Rect.fromLTWH(innerL, ansY, ansW, ansH), aPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _AnswerStylePainter old) =>
      old.t != t ||
      old.paper != paper ||
      old.border != border ||
      old.questionInk != questionInk ||
      old.answerInk != answerInk;
}
