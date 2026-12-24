import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flashcard_app/models/answer_record.dart';
import 'package:flashcard_app/models/question.dart';
import 'package:flashcard_app/models/question_bank.dart';
import 'package:flashcard_app/models/quiz_session.dart';
import 'package:flashcard_app/services/ai_service.dart';
import 'package:flashcard_app/services/bank_file_service.dart';
import 'package:flashcard_app/services/database_service.dart';
import 'package:flashcard_app/services/fsrs_service.dart';
import 'package:flashcard_app/services/key_crypto.dart';
import 'package:flashcard_app/services/quiz_service.dart';
import 'package:flashcard_app/services/theme_service.dart';

/// 全面 Bug 修复回归测试（v1.0.2 修复批次）：
/// hidden 口径、kp+bankIds 参数绑定、AC 归一、AI 失败串判定、3字答案豁免、
/// 模拟幂等清理、备份 user_version 校验、KeyCrypto 明文回退、主题持久化
void main() {
  setUp(() async {
    await DatabaseService.instance.close();
    final dir = Directory(
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path);
    final dbPath = '${dir.path}/flashcard_app/test_bugfix.db';
    DatabaseService.overrideDbPath = dbPath;
    final f = File(dbPath);
    if (await f.exists()) await f.delete();
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.overrideDbPath = null;
  });

  Future<int> seedBank(String name, int count) async {
    final db = DatabaseService.instance;
    final now = DateTime.now().toIso8601String();
    final bankId =
        await db.insertBank(QuestionBank(name: name, createdAt: now));
    await db.insertQuestions([
      for (var i = 1; i <= count; i++)
        Question(
            bankId: bankId,
            title: '$name-题$i',
            correctAnswer: 'A',
            options: const ['A', 'B', 'C'],
            createdAt: now),
    ]);
    return bankId;
  }

  /// 把某题加入错题本并建一张已到期的复习卡
  Future<void> dueQuestion(int questionId) async {
    final db = DatabaseService.instance;
    await db.addToErrorBook(questionId);
    final card = FSRSService.initCard(questionId, DateTime.now());
    await db.upsertFSRSCard(FSRSCardState(
      questionId: card.questionId,
      stability: card.stability,
      difficulty: card.difficulty,
      reviewCount: card.reviewCount,
      lastReviewAt: card.lastReviewAt,
      nextReviewAt:
          DateTime.now().subtract(const Duration(days: 1)),
    ));
  }

  test('hidden 口径：累计刷题量/整体正确率排除隐藏记录', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('H', 2);
    final qs = await db.getQuestionsByBank(bankId);
    final now = DateTime.now().toIso8601String();
    final sessionId = await db.insertSession(QuizSession(
      bankIds: '$bankId',
      mode: 'single',
      totalQuestions: 2,
      startTime: now,
    ));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[0].id!,
        sessionId: sessionId,
        userAnswer: 'A',
        isCorrect: true,
        answeredAt: now));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[1].id!,
        sessionId: sessionId,
        userAnswer: 'B',
        isCorrect: false,
        answeredAt: now));

    expect(await db.getTotalQuestionsAnswered(), 2);
    expect(await db.getOverallAccuracy(), 50);

    await db.hideTodayRecords();
    expect(await db.getTotalQuestionsAnswered(), 0);
    expect(await db.getOverallAccuracy(), 0);
  });

  test('getFullQuestionsByKnowledgePoint：kp + bankIds 参数绑定组合', () async {
    final db = DatabaseService.instance;
    final bankA = await seedBank('A', 4);
    final bankB = await seedBank('B', 4);
    final qsA = await db.getQuestionsByBank(bankA);
    final qsB = await db.getQuestionsByBank(bankB);
    // A 库前两题打「细菌的形态结构」，B 库前两题打「免疫应答」
    await db.updateQuestionKnowledgePoint(qsA[0].id!, '细菌的形态结构');
    await db.updateQuestionKnowledgePoint(qsA[1].id!, '细菌的形态结构');
    await db.updateQuestionKnowledgePoint(qsB[0].id!, '免疫应答');
    await db.updateQuestionKnowledgePoint(qsB[1].id!, '免疫应答');
    // 全部进错题本 + 到期（all 口径）
    for (final q in [...qsA, ...qsB]) {
      await dueQuestion(q.id!);
    }
    // 只选 A 库 + 「细菌的形态结构」：应精确返回 A 库 2 题（此前参数错位返回空/错位）
    final result = await db.getFullQuestionsByKnowledgePoint(
        '细菌的形态结构', 'all',
        bankIds: {bankA});
    expect(result.length, 2);
    for (final q in result) {
      expect(q.bankId, bankA);
      expect(q.knowledgePoint, '细菌的形态结构');
    }
    // 只选 B 库 + 「细菌的形态结构」：应为 0
    final none = await db.getFullQuestionsByKnowledgePoint(
        '细菌的形态结构', 'all',
        bankIds: {bankB});
    expect(none, isEmpty);
  });

  test('JSON 多选答案 "AC" 归一为 A,C（含类型判定与去前缀）', () async {
    final dir = Directory.systemTemp.createTempSync('bank_import');
    final file = File('${dir.path}/multi.json');
    await file.writeAsString('''{
  "format": "maojuan-quiz-questions",
  "name": "多选",
  "questions": [
    {"title": "q1", "options": ["A. 甲", "B. 乙", "C. 丙"],
     "correct_answer": "AC", "question_type": "multi_choice"},
    {"title": "q2", "options": "A. 甲 B. 乙 C. 丙",
     "correct_answer": "A, C"}
  ]
}''');
    final (groups, err) = await BankFileService.parseJsonFile(file.path);
    expect(err, isNull);
    final qs = groups.values.first;
    expect(qs.length, 2);
    // "AC" → A,C
    expect(qs[0].correctAnswer, 'A,C');
    expect(qs[0].questionType, 'multi_choice');
    // "A. 甲 B. 乙 C. 丙" 同行拆分 + 逐项去前缀
    expect(qs[1].options, ['甲', '乙', '丙']);
    // 导入后判定正确
    expect(QuizService.judgeAnswer(qs[0], 'A,C'), isTrue);
    expect(QuizService.judgeAnswer(qs[0], 'C,A'), isTrue);
    expect(QuizService.judgeAnswer(qs[0], 'A,B'), isFalse);
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('JSON 填空答案保留原文大小写与分隔符（P2-2）', () async {
    final dir = Directory.systemTemp.createTempSync('bank_import_fill');
    final file = File('${dir.path}/fill.json');
    await file.writeAsString('''{
  "format": "maojuan-quiz-questions",
  "name": "填空",
  "questions": [
    {"title": "q1", "correct_answer": "YELLOW,TCBS", "question_type": "fill_blank"},
    {"title": "q2", "correct_answer": "A、C", "question_type": "single_choice",
     "options": ["甲", "乙", "丙"]},
    {"title": "q3", "correct_answer": "血红蛋白、红细胞", "question_type": "fill_blank"}
  ]
}''');
    final (groups, err) = await BankFileService.parseJsonFile(file.path);
    expect(err, isNull);
    final qs = groups.values.first;
    // 旧实现：所有题型答案都 toUpperCase 并把「；」替换成 ','（再按 ',' 判多选），
    // 填空答案的原文大小写/分隔符被破坏，与判分侧口径不一致 → 恒判错。
    expect(qs[0].correctAnswer, 'YELLOW,TCBS');
    expect(qs[2].correctAnswer, '血红蛋白、红细胞');
    // 选择题仍做归一（A、C → A,C），题型判定不变
    expect(qs[1].correctAnswer, 'A,C');
    // 用户按提示写「yellow；TCBS」应判对
    expect(QuizService.judgeAnswer(qs[0], 'yellow；TCBS'), isTrue);
  });

  test('改名兼容：旧 format 标记（daimao-flashcard-questions）文件仍可导入', () async {
    final dir = Directory.systemTemp.createTempSync('legacy_format');
    final file = File('${dir.path}/legacy.json');
    await file.writeAsString('''{
  "format": "daimao-flashcard-questions",
  "name": "旧版导出",
  "questions": [
    {"title": "q1", "correct_answer": "A"}
  ]
}''');
    final (groups, err) = await BankFileService.parseJsonFile(file.path);
    expect(err, isNull);
    expect(groups.keys.first, '旧版导出');
    expect(groups.values.first.length, 1);
    // 缺标记文件仍拒绝
    final bad = File('${dir.path}/bad.json');
    await bad.writeAsString(
        '{"name":"无标记","questions":[{"title":"q","correct_answer":"A"}]}');
    final (_, err2) = await BankFileService.parseJsonFile(bad.path);
    expect(err2, isNotNull);
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('AI 失败串判定：不写入解析缓存', () async {
    expect(AIService.isAiError('AI请求失败: SocketException'), isTrue);
    expect(AIService.isAiError('AI服务返回错误 (401)，请检查API配置。'), isTrue);
    expect(AIService.isAiError('AI解析生成失败'), isTrue);
    expect(AIService.isAiError('解析生成失败，请检查网络或 API 配置后重试。'), isTrue);
    expect(AIService.isAiError('这是一段正常解析内容'), isFalse);
  });

  test('名解/简答 3 字正确答案精确相等判对（细胞壁）', () async {
    final q = Question(
        bankId: 1,
        title: '植物细胞壁的主要成分？',
        correctAnswer: '细胞壁',
        questionType: 'ming_jie',
        createdAt: 'now');
    expect(QuizService.judgeAnswer(q, '细胞壁'), isTrue);
    expect(QuizService.judgeAnswer(q, ' 细胞壁 '), isTrue);
    expect(QuizService.judgeAnswer(q, '细胞膜'), isFalse);
    // 长答案包含匹配仍生效
    final q2 = Question(
        bankId: 1,
        title: 't',
        correctAnswer: '细菌的形态结构',
        questionType: 'jian_da',
        createdAt: 'now');
    expect(QuizService.judgeAnswer(q2, '细菌的形态结构包括球菌、杆菌'), isTrue);
  });

  test('模拟幂等：重复执行 fsrs_cards/error_book 数量不变，手动收藏与卡片保留', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('S', 10);
    final qs = await db.getQuestionsByBank(bankId);
    // 用户真实数据：手动收藏 + 一张复习卡（题库内题目）
    await db.addToErrorBook(qs[9].id!);
    await db.upsertFSRSCard(FSRSService.initCard(qs[9].id!, DateTime.now()));

    final r1 = await db.simulateLongTermUse(days: 30);
    expect(r1.error, isNull);
    final cards1 = await db.countAllFsrsCards();
    final errors1 = await db.getFullErrorCount('all');

    final r2 = await db.simulateLongTermUse(days: 30);
    expect(r2.error, isNull);
    expect(await db.countAllFsrsCards(), cards1); // 卡片数不随重复执行漂移
    expect(await db.getFullErrorCount('all'), errors1); // 错题数不漂移
    expect(cards1, greaterThan(0));
    // 用户真实数据未被模拟清理（卡片可能被 replace，但必须仍在）
    expect(await db.getFSRSCard(qs[9].id!), isNotNull);
    expect(await db.isInErrorBook(qs[9].id!), isTrue);
  });

  test('备份导入：拒绝 user_version 非法（0）的库', () async {
    final db = DatabaseService.instance;
    await seedBank('B', 3);
    final dir = Directory.systemTemp.createTempSync('backup_check');
    final backup = '${dir.path}/backup.db';
    final exported = await db.exportBackup(backup);
    expect(exported, isNull);
    // 打开副本把 user_version 重置为 0（模拟外部工具重置版本）
    final tmp = await databaseFactory.openDatabase(backup);
    await tmp.execute('PRAGMA user_version = 0');
    await tmp.close();
    final err = await db.validateBackupFile(backup);
    expect(err, isNotNull); // 拒绝导入，避免 onUpgrade(0→6) 破坏性重建清空题目
    // 恢复版本号后仍可正常导入
    final tmp2 = await databaseFactory.openDatabase(backup);
    await tmp2.execute('PRAGMA user_version = 6');
    await tmp2.close();
    final ok = await db.importBackup(backup);
    expect(ok, isNull);
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('KeyCrypto：符合 base64 字符集的明文不被误当 v1 密文', () async {
    const plain16 = '1234567890123456'; // 16 位数字：严格 base64 字符集 + 长度%4==0
    expect(KeyCrypto.decrypt(plain16), plain16);
    const sk = 'sk-abc1234567890xyz';
    expect(KeyCrypto.decrypt(sk), sk);
    // v1 密文（XOR）仍能解
    final v1Cipher = _xorEncrypt('sk-legacy-key-123');
    expect(KeyCrypto.decrypt(v1Cipher), 'sk-legacy-key-123');
  });

  test('KeyCrypto 改名 v3：新密文 round-trip + 旧 v2 密文仍可解（数据兼容）', () {
    // v3 round-trip
    final v3 = KeyCrypto.encrypt('sk-v3-roundtrip-key');
    expect(v3, startsWith('v3:'));
    expect(KeyCrypto.decrypt(v3), 'sk-v3-roundtrip-key');
    // v2 历史密文（改名前的算法 + 旧盐生成，升级后必须仍能解出）
    const v2Legacy = 'v2:RGZ98RP7rJLCUvIURRbYfRvegORpfMyV8eD0397wpai2DU9EY37/+yjR6yupIvGh';
    expect(KeyCrypto.decrypt(v2Legacy), 'sk-test-renaming-123');
    // 篡改检测：v3 密文被改一个字符 → 解出空串
    final tampered = 'v3:RGZ98RP7rJLCUvIURRbYfRvegORpfMyV8eD0397wpai2DU9EY37/+yjR6yupIvGh';
    expect(KeyCrypto.decrypt(tampered), isEmpty);
  });

  test('重新作答：更新原记录不新增，会话统计差量修正', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('R', 3);
    final qs = await db.getQuestionsByBank(bankId);
    // 手动构造会话并加载题目
    final session = QuizSession(
        bankIds: '$bankId', mode: 'single', totalQuestions: 3,
        startTime: DateTime.now().toIso8601String());
    final sessionWithId = QuizSession(
        id: await db.insertSession(session),
        bankIds: session.bankIds,
        mode: session.mode,
        totalQuestions: session.totalQuestions,
        startTime: session.startTime);
    final quizService = QuizService();
    quizService.loadQuiz(questions: qs, session: sessionWithId);

    // 首次答错（正确 A，选 B）
    final r1 = await quizService.submitAnswer('B');
    expect(r1.isCorrect, isFalse);
    expect(await db.getTotalQuestionsAnswered(), 1);

    // 重新作答答对 → 更新原记录（同一 id），不新增记录
    final r2 = await quizService.resubmitAnswer('A');
    expect(r2.isCorrect, isTrue);
    expect(r2.id, r1.id);
    expect(await db.getTotalQuestionsAnswered(), 1);
    // 会话统计差量修正：0对1错 → 1对0错
    final s1 = await db.getSessionById(sessionWithId.id!);
    expect(s1!.correctCount, 1);
    expect(s1.wrongCount, 0);

    // 再改回答错 → 0对1错
    final r3 = await quizService.resubmitAnswer('C');
    expect(r3.isCorrect, isFalse);
    expect(r3.id, r1.id);
    expect(await db.getTotalQuestionsAnswered(), 1);
    final s2 = await db.getSessionById(sessionWithId.id!);
    expect(s2!.correctCount, 0);
    expect(s2.wrongCount, 1);

    // 首次未答的题走正常提交（新增记录）
    final r4 = await quizService.nextQuestion();
    expect(r4, isTrue);
    final r5 = await quizService.submitAnswer('A');
    expect(r5.isCorrect, isTrue);
    expect(await db.getTotalQuestionsAnswered(), 2);
  });

  test('清除模拟数据：模拟数据归零且幂等，无模拟时不动真实数据', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('C', 10);
    final qs = await db.getQuestionsByBank(bankId);

    // 场景1：模拟 → 清除（v1.0.2 设计审查：模拟数据带 source='simulation'，
    // 不进入真实统计口径；清理验证用原始表直查）
    final r = await db.simulateLongTermUse(days: 30);
    expect(r.error, isNull);
    final rawDb = await db.database;
    final rawRecords = await rawDb.rawQuery(
        "SELECT COUNT(*) as c FROM answer_records WHERE source = 'simulation'");
    expect(rawRecords.first['c'], greaterThan(0));
    // 真实统计口径不包含模拟数据
    expect(await db.getTotalQuestionsAnswered(), 0);
    final removed = await db.clearSimulatedData();
    expect(removed, greaterThan(0));
    expect(await db.getTotalQuestionsAnswered(), 0);
    expect(await db.countAllFsrsCards(), 0);
    expect((await db.getAllSessions()).length, 0);
    expect(await db.getFullErrorCount('all'), 0);
    final rawAfter = await rawDb.rawQuery(
        "SELECT COUNT(*) as c FROM answer_records WHERE source = 'simulation'");
    expect(rawAfter.first['c'], 0);
    // 幂等：再次清除无操作
    expect(await db.clearSimulatedData(), 0);

    // 场景2：真实收藏与复习卡**先于模拟存在**（v1.0.2 设计审查回归：
    // 此前模拟会把已有复习卡 replace 覆盖、把已有收藏记入锚点，
    // 「清除模拟数据」按题号删除会误删真实错题数据）
    await db.addToErrorBook(qs[0].id!);
    await db.upsertFSRSCard(FSRSService.initCard(qs[0].id!, DateTime.now()));
    final cardBefore = await db.getFSRSCard(qs[0].id!);
    final r2 = await db.simulateLongTermUse(days: 30);
    expect(r2.error, isNull);
    // 模拟期间真实复习卡不被覆盖
    final cardDuring = await db.getFSRSCard(qs[0].id!);
    expect(cardDuring, isNotNull);
    expect(cardDuring!.reviewCount, cardBefore!.reviewCount);
    await db.clearSimulatedData();
    // 清除模拟数据后真实收藏与复习卡仍在
    expect(await db.isInErrorBook(qs[0].id!), isTrue);
    expect(await db.getFSRSCard(qs[0].id!), isNotNull);
    // 无模拟锚点时再次清除仍不影响真实数据
    await db.clearSimulatedData();
    expect(await db.isInErrorBook(qs[0].id!), isTrue);
    expect(await db.getFSRSCard(qs[0].id!), isNotNull);
  });

  test('主题切换持久化：重启（新实例）后保留', () async {
    SharedPreferences.setMockInitialValues({});
    final ts = ThemeService();
    await ts.init();
    expect(ts.current, AppTheme.clear);
    await ts.switchTo(AppTheme.sage);
    final ts2 = ThemeService();
    await ts2.init();
    expect(ts2.current, AppTheme.sage);
  });

  test('旧版 5 套主题存档可平滑迁移到新 3 套', () async {
    // 老用户升级：存档里是旧枚举名（brand/minimal/starVoyage…），
    // 不应导致主题丢失或回退默认。
    SharedPreferences.setMockInitialValues({'app_theme': 'minimal'});
    final tsA = ThemeService();
    await tsA.init();
    expect(tsA.current, AppTheme.sage, reason: 'minimal（青绿）应迁移到松绿');

    SharedPreferences.setMockInitialValues({'app_theme': 'starVoyage'});
    final tsB = ThemeService();
    await tsB.init();
    expect(tsB.current, AppTheme.ink, reason: 'starVoyage（深紫）应迁移到墨黑');

    SharedPreferences.setMockInitialValues({'app_theme': 'brand'});
    final tsC = ThemeService();
    await tsC.init();
    expect(tsC.current, AppTheme.clear, reason: 'brand（蓝）应迁移到清蓝');

    SharedPreferences.setMockInitialValues({'app_theme': 'oceanGalaxy'});
    final tsD = ThemeService();
    await tsD.init();
    expect(tsD.current, AppTheme.clear, reason: 'oceanGalaxy（蓝）应迁移到清蓝');
  });

  test('空题库 startQuiz 不产生 0 题幽灵会话', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('E', 0); // 空题库
    final quizService = QuizService();
    await quizService.startQuiz(
      bankIds: [bankId],
      mode: 'single',
      questionCount: 50,
    );
    expect(quizService.currentSession, isNull);
    expect(quizService.questions, isEmpty);
    expect((await db.getAllSessions()).length, 0);
    // 非空题库正常建会话
    final bankId2 = await seedBank('E2', 3);
    await quizService.startQuiz(
      bankIds: [bankId2],
      mode: 'single',
      questionCount: 50,
    );
    expect(quizService.currentSession, isNotNull);
    expect(quizService.questions.length, 3);
  });

  test('getQuestionsByBanks limit 下推：随机抽取不超过 limit 且不重复', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('L', 50);
    final qs = await db.getQuestionsByBanks([bankId], limit: 10);
    expect(qs.length, 10);
    final ids = qs.map((q) => q.id).toSet();
    expect(ids.length, 10); // 无重复
    // limit 大于题库量 → 全量返回
    final all = await db.getQuestionsByBanks([bankId], limit: 999);
    expect(all.length, 50);
  });

  test('隐藏今日：会话历史/详情派生计数与统计口径一致', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('HD', 2);
    final qs = await db.getQuestionsByBank(bankId);
    final now = DateTime.now().toIso8601String();
    final sessionId = await db.insertSession(QuizSession(
      bankIds: '$bankId',
      mode: 'single',
      totalQuestions: 2,
      correctCount: 1,
      wrongCount: 1,
      startTime: now,
    ));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[0].id!, sessionId: sessionId, userAnswer: 'A',
        isCorrect: true, answeredAt: now));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[1].id!, sessionId: sessionId, userAnswer: 'B',
        isCorrect: false, answeredAt: now));

    // 隐藏前：历史会话派生 1对1错
    final s1 = await db.getSessionById(sessionId);
    expect(s1!.correctCount, 1);
    expect(s1.wrongCount, 1);
    expect((await db.getSessionDetail(sessionId)).length, 2);

    // 隐藏今日后：派生计数归零（存储快照不直接展示）
    await db.hideTodayRecords();
    final s2 = await db.getSessionById(sessionId);
    expect(s2!.correctCount, 0);
    expect(s2.wrongCount, 0);
    expect((await db.getSessionDetail(sessionId)).length, 0);

    // 恢复后还原
    await db.restoreTodayRecords();
    final s3 = await db.getSessionById(sessionId);
    expect(s3!.correctCount, 1);
    expect(s3.wrongCount, 1);
  });

  test('未完成会话（计数快照为 0）历史列表展示派生真实计数', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('UF', 3);
    final qs = await db.getQuestionsByBank(bankId);
    final now = DateTime.now().toIso8601String();
    // 进程被杀场景：会话计数未写回（0），但已有作答记录
    final sessionId = await db.insertSession(QuizSession(
      bankIds: '$bankId', mode: 'single', totalQuestions: 3,
      startTime: now));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[0].id!, sessionId: sessionId, userAnswer: 'A',
        isCorrect: true, answeredAt: now));
    await db.insertAnswerRecord(AnswerRecord(
        questionId: qs[1].id!, sessionId: sessionId, userAnswer: 'B',
        isCorrect: false, answeredAt: now));
    final s = await db.getSessionById(sessionId);
    expect(s!.correctCount, 1); // 派生自 answer_records，而非存储的 0
    expect(s.wrongCount, 1);
    final sessions = await db.getAllSessions(limit: 5);
    expect(sessions.single.correctCount, 1);
  });

  // ══════════════════════════════════════════════════════════════
  // P1-3 半迁移防护：user_version 被外部改小后不能再「假装已是最新」
  // ══════════════════════════════════════════════════════════════

  Future<int> userVersion(Database db) async =>
      (await db.rawQuery('PRAGMA user_version')).first.values.first as int;

  Future<bool> hasIndex(Database db, String name) async =>
      (await db.rawQuery(
              "SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?",
              [name]))
          .isNotEmpty;

  Future<Set<String>> tableNames(Database db) async =>
      (await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'"))
          .map((r) => r['name'] as String)
          .toSet();

  /// 打开库文件原始句柄（不带版本，不会触发 onCreate/onUpgrade），
  /// 用来人为制造半迁移状态
  Future<Database> rawDb() async =>
      databaseFactory.openDatabase(DatabaseService.overrideDbPath!);

  test('P1-3 版本号被改回 1 且缺表/缺列/缺索引 → 走正常迁移补齐，不再半迁移', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('半迁移', 3);
    await db.close();

    // 人为制造半迁移：缺 v12 表、缺 v9 表、批注表退回 v10 形态（缺 device_id 列）、
    // 缺一个 v11 索引，并把版本号改回 1（外部工具/装回旧版本都会这么干）
    final raw = await rawDb();
    await raw.execute('DROP TABLE question_images');
    await raw.execute('DROP TABLE follow_up_messages');
    await raw.execute('DROP TABLE question_annotations');
    await raw.execute('''
      CREATE TABLE question_annotations (
        question_id INTEGER PRIMARY KEY,
        data TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await raw.execute('DROP INDEX idx_question_banks_uid');
    await raw.execute('PRAGMA user_version = 1');
    await raw.close();

    final reopened = await DatabaseService.instance.database;
    expect(await userVersion(reopened), 13);
    final tables = await tableNames(reopened);
    for (final t in ['question_images', 'follow_up_messages', 'question_annotations']) {
      expect(tables.contains(t), isTrue, reason: '缺表 $t 必须被迁移补齐');
    }
    // 缺列补齐：v10 形态的批注表要升到 (question_id, device_id)
    final anCols = (await reopened
            .rawQuery('PRAGMA table_info(question_annotations)'))
        .map((r) => r['name'] as String)
        .toSet();
    expect(anCols.contains('device_id'), isTrue,
        reason: '缺列也必须补（否则批注查询直接 no such column）');
    // 缺索引补齐
    expect(await hasIndex(reopened, 'idx_question_banks_uid'), isTrue);
    // 修复半迁移不是重建库：题目数据仍在
    expect((await DatabaseService.instance.getQuestionsByBank(bankId)).length, 3);
  });

  test('P1-3 版本号被重置为 0（sqflite 走 onCreate）→ 老库仍能打开、数据保留', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('版本归零', 2);
    final before =
        (await db.getQuestionsByBank(bankId)).map((q) => q.title).toList();
    await db.close();

    final raw = await rawDb();
    await raw.execute('PRAGMA user_version = 0');
    await raw.close();

    // 修复前：sqflite 对 user_version == 0 一律回调 onCreate，按「空库」重建时
    // 第一条 CREATE TABLE 就抛 table question_banks already exists，库直接打不开
    final reopened = await DatabaseService.instance.database;
    expect(await userVersion(reopened), 13);
    expect(
        (await DatabaseService.instance.getQuestionsByBank(bankId))
            .map((q) => q.title)
            .toList(),
        before);
    expect(await hasIndex(reopened, 'idx_question_images_slot'), isTrue);
  });

  test('P1-3 版本号为 0 且结构也不全 → onCreate 走幂等补齐而不是建表报错', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('归零+缺表', 2);
    await db.close();

    final raw = await rawDb();
    await raw.execute('DROP TABLE question_images');
    await raw.execute('DROP TABLE fsrs_cards');
    await raw.execute('PRAGMA user_version = 0');
    await raw.close();

    final reopened = await DatabaseService.instance.database;
    expect(await userVersion(reopened), 13);
    final tables = await tableNames(reopened);
    expect(tables.contains('question_images'), isTrue);
    expect(tables.contains('fsrs_cards'), isTrue);
    expect((await DatabaseService.instance.getQuestionsByBank(bankId)).length, 2);
  });

  test('P1-3 迁移可重复执行安全：只缺一个索引也会补，且 v11 重建不重跑', () async {
    final db = DatabaseService.instance;
    final bankId = await seedBank('幂等', 2);
    final qs = await db.getQuestionsByBank(bankId);
    await db.addToErrorBook(qs.first.id!);
    final raw0 = await db.database;
    final before =
        (await raw0.rawQuery('SELECT id, uid, origin_device FROM error_book'))
            .single;
    expect(before['uid'], isNotNull);
    await db.close();

    final raw = await rawDb();
    await raw.execute('DROP INDEX idx_follow_up_question'); // 结构只差一个索引
    await raw.execute('PRAGMA user_version = 1');
    await raw.close();

    final reopened = await DatabaseService.instance.database;
    expect(await userVersion(reopened), 13);
    expect(await hasIndex(reopened, 'idx_follow_up_question'), isTrue);
    // 关键：v11 的 error_book 重建若被重跑，既有行的 uid 会被换成新 uuid
    // （同步身份丢失），origin_device 也会被改写成本机
    final after =
        (await reopened.rawQuery('SELECT id, uid, origin_device FROM error_book'))
            .single;
    expect(after['uid'], before['uid'],
        reason: '已经在 v11 形态的表不能被重复重建');
    expect(after['origin_device'], before['origin_device']);
    expect((await DatabaseService.instance.getQuestionsByBank(bankId)).length, 2);
  });

  test('P1-3 连基础表都缺（question_banks/quiz_sessions/settings）也能补齐到 v12', () async {
    final db = DatabaseService.instance;
    await seedBank('基础表', 1);
    await db.close();

    final raw = await rawDb();
    await raw.execute('DROP TABLE question_banks');
    await raw.execute('DROP TABLE quiz_sessions');
    await raw.execute('DROP TABLE settings');
    await raw.execute('PRAGMA user_version = 1');
    await raw.close();

    // 修复前：v7 迁移里的 _createIndexes 会先撞 `no such table: quiz_sessions`，
    // 整个 onUpgrade 失败，库直接打不开
    final reopened = await DatabaseService.instance.database;
    expect(await userVersion(reopened), 13);
    final tables = await tableNames(reopened);
    for (final t in ['question_banks', 'quiz_sessions', 'settings']) {
      expect(tables.contains(t), isTrue, reason: '缺表 $t 必须被迁移补齐');
    }
  });

  test('结构体检清单与新建库实际结构一致（新增 schema 必须同步清单）', () async {
    final raw = await DatabaseService.instance.database; // 全新库 = v12 结构
    final tables = (await raw.rawQuery(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%'"))
        .map((r) => r['name'] as String)
        .toSet();
    final listed = DatabaseService.requiredSchemaColumns.keys.toSet();
    expect(tables.difference(listed), isEmpty,
        reason: '新建库出现了清单没收录的表：新增 schema 时必须同步 '
            'DatabaseService.requiredSchemaColumns，否则结构体检会把半迁移的老库'
            '误判成「已是最新」（P1-3 就是这么复发的）');
    expect(listed.difference(tables), isEmpty, reason: '清单里的表新建库必须都有');

    final indexes = (await raw.rawQuery(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND name NOT LIKE 'sqlite_%'"))
        .map((r) => r['name'] as String)
        .toSet();
    final missing =
        DatabaseService.requiredSchemaIndexes.where((i) => !indexes.contains(i));
    expect(missing, isEmpty, reason: '清单索引新建库必须都有');
  });
}

/// 复刻 v1 XOR 加密（测试解密回退链用）
String _xorEncrypt(String plain) {
  final random = Random(0x5EEDC0DE);
  final bytes = plain.codeUnits;
  final key = List.generate(bytes.length, (_) => random.nextInt(256));
  return base64Encode([
    for (var i = 0; i < bytes.length; i++) bytes[i] ^ key[i],
  ]);
}
