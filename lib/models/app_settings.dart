import '../services/api_endpoint.dart';
import '../services/key_crypto.dart';

/// 预设供应商（v1.28）：一键填入端点 + 模型，降低第三方接入门槛。
/// 所有条目均为 OpenAI 兼容协议；用户也可手动填任意官方/第三方地址。
class ApiPreset {
  final String name;
  final String endpoint;
  final String model;
  final String hint;

  /// 自定义项：不自动填端点/模型，仅把焦点交给输入框（用户手填任意地址）
  final bool isCustom;

  const ApiPreset(this.name, this.endpoint, this.model, this.hint,
      {this.isCustom = false});
}

/// 常见供应商预设（端点写基址即可，运行时会自动补全 /chat/completions）
const List<ApiPreset> kApiPresets = [
  ApiPreset('DeepSeek 官方', 'https://api.deepseek.com/v1', 'deepseek-chat',
      '国内直连，性价比高'),
  ApiPreset('阿里云百炼（通义）', 'https://dashscope.aliyuncs.com/compatible-mode/v1',
      'qwen-plus', '阿里云百炼，OpenAI 兼容模式'),
  ApiPreset('硅基流动', 'https://api.siliconflow.cn/v1', 'deepseek-ai/DeepSeek-V3',
      '聚合多家开源模型'),
  ApiPreset('智谱 GLM', 'https://open.bigmodel.cn/api/paas/v4', 'glm-4-flash',
      '清华智谱，有免费额度'),
  ApiPreset(
      '月之暗面 Kimi', 'https://api.moonshot.cn/v1', 'moonshot-v1-8k', '长文本见长'),
  ApiPreset('OpenAI 官方', 'https://api.openai.com/v1', 'gpt-4o-mini', '需自备网络环境'),
  ApiPreset('OpenRouter', 'https://openrouter.ai/api/v1',
      'deepseek/deepseek-chat', '聚合全球模型（含免费额度）'),
  ApiPreset('OpenCode Go', 'https://opencode.ai/zen/go/v1', 'glm-5.3-flash',
      'Go 订阅（\$10/月），点「选择模型」可列出全部'),
  ApiPreset(
      '本地 Ollama', 'http://localhost:11434/v1', 'llama3.1', '本地部署，需自行启动服务'),
  // 自定义：不自动填端点/模型，用户手填任意官方或第三方地址
  ApiPreset('自定义', '', '', '手动填写接口地址', isCustom: true),
];

/// 常见多模态视觉模型预设（支持图片转写 / 拍草稿判步骤）。
const List<ApiPreset> kVisionPresets = [
  ApiPreset('通义 Qwen-VL', 'https://dashscope.aliyuncs.com/compatible-mode/v1',
      'qwen-vl-plus', '阿里云百炼，中文公式识别稳定'),
  ApiPreset('智谱 GLM-4V', 'https://open.bigmodel.cn/api/paas/v4',
      'glm-4v-flash', '有免费额度，轻量快速'),
  ApiPreset('硅基流动', 'https://api.siliconflow.cn/v1',
      'Qwen/Qwen2.5-VL-72B-Instruct', '开源视觉旗舰，手写公式强'),
  ApiPreset('OpenRouter', 'https://openrouter.ai/api/v1',
      'google/gemini-2.0-flash-001', '聚合全球多模态模型'),
  ApiPreset('OpenAI 官方', 'https://api.openai.com/v1', 'gpt-4o-mini', '需自备网络环境'),
  ApiPreset(
      '本地 Ollama', 'http://localhost:11434/v1', 'qwen2.5vl', '本地部署，无需联网'),
  ApiPreset('自定义', '', '', '手动填写视觉接口地址', isCustom: true),
];

/// 多模态判分时机
enum MultimodalGradeTiming {
  /// 提交作答图片/草稿后立刻调用 AI 判分
  instant,

  /// 刷题时先暂存作答图并切下一题，进入结算页后统一批量判分
  onSummary;

  String get label => switch (this) {
        MultimodalGradeTiming.instant => '即时判分',
        MultimodalGradeTiming.onSummary => '结算统一判分',
      };

  String get hint => switch (this) {
        MultimodalGradeTiming.instant => '提交作答图后立即识图并给出评分与错因',
        MultimodalGradeTiming.onSummary => '刷题时不打断节奏，结束本轮后在小结页批量判分',
      };
}

/// F6 在线文件解析服务商通道。
enum OnlineOcrProvider {
  /// DeepSeek 官方瞬时 OCR（POST /v1/tools/ocr）
  deepseek,

  /// 月之暗面 Kimi 文件提取（POST /v1/files → GET /v1/files/{id}/content）
  moonshot,

  /// 智谱 BigModel 免费 Lite 异步文件解析（POST /files/parser/create）
  zhipu,

  /// 自定义 OpenAI file-extract 兼容通道
  custom;

  String get label => switch (this) {
        OnlineOcrProvider.deepseek => 'DeepSeek 官方 OCR',
        OnlineOcrProvider.moonshot => 'Kimi（Moonshot）',
        OnlineOcrProvider.zhipu => '智谱 BigModel',
        OnlineOcrProvider.custom => '自定义兼容通道',
      };

  String get defaultBaseUrl => switch (this) {
        OnlineOcrProvider.deepseek => 'https://api.deepseek.com',
        OnlineOcrProvider.moonshot => 'https://api.moonshot.cn/v1',
        OnlineOcrProvider.zhipu => 'https://open.bigmodel.cn/api/paas/v4',
        OnlineOcrProvider.custom => '',
      };

  int get maxFileSizeBytes => switch (this) {
        OnlineOcrProvider.zhipu => 50 * 1024 * 1024,
        _ => 100 * 1024 * 1024,
      };

  String get hint => switch (this) {
        OnlineOcrProvider.deepseek =>
          '调用 DeepSeek 官方 /v1/tools/ocr（text_recognition，≤100MB），服务端瞬时识别不留存文件',
        OnlineOcrProvider.moonshot =>
          '调用 Kimi /v1/files（file-extract，≤100MB）提取文档正文，提取完成后自动删除云端文件',
        OnlineOcrProvider.zhipu =>
          '调用智谱 BigModel 文件解析 Lite 免费通道（≤50MB）异步提取纯文本，支持 PDF/DOCX/扫描件',
        OnlineOcrProvider.custom =>
          '兼容 OpenAI file-extract 协议（POST /files → GET /files/{id}/content → DELETE），请填写安全基址与 Key',
      };
}

/// AI 解析/追问的回答详细程度（v1.28）
enum AnalysisDetail {
  /// 简洁：总字数 ≤150，每项 ≤2 句（默认）
  brief,

  /// 标准：总字数 ≤300
  standard,

  /// 详细：不设上限（原行为）
  detailed;

  String get label => switch (this) {
        AnalysisDetail.brief => '简洁',
        AnalysisDetail.standard => '标准',
        AnalysisDetail.detailed => '详细',
      };

  String get hint => switch (this) {
        AnalysisDetail.brief => '约 150 字，只讲最易混的点',
        AnalysisDetail.standard => '约 300 字，讲主要干扰项',
        AnalysisDetail.detailed => '不限制，逐个讲透',
      };
}

class AppSettings {
  static const String defaultApiEndpoint =
      'https://api.deepseek.com/v1/chat/completions';
  static const String defaultModel = 'deepseek-chat';

  String apiKey;
  String apiEndpoint;
  String model;
  bool soundEnabled;
  String nickname; // v1.0.2 对齐里程碑：昵称（首页专属问候）
  bool autoSync; // 局域网同步：自动同步开关（开启后广播信标并自动与发现的设备同步）
  String deviceName; // 局域网同步：本机设备名（缺省由 DeviceService 生成「猫卷-平台」）
  AnalysisDetail analysisDetail; // AI 回答详细程度（默认简洁）
  bool keywordHighlight; // AI 回答关键词高亮（默认开启）

  /// 老吴模式：点 Logo 不弹语录、改放一段音频（2026-10-09 用户需求）
  bool laoWuMode;

  /// F2 导入校对：导入完成后 AI 自动检查可疑题，默认关闭
  bool importProofread;

  /// F6 在线解析：使用云端文件解析 / OCR 通道提取 PDF/DOCX 正文，默认关闭
  bool onlineOcrEnabled;

  /// F6 在线解析专用 API Key（沿用历史字段名以保持 Keystore 与备份兼容）
  String deepseekOfficialKey;

  /// F6 在线解析服务商通道（默认 DeepSeek 官方 OCR）
  OnlineOcrProvider onlineOcrProvider;

  /// F6 自定义兼容通道基址（仅 [OnlineOcrProvider.custom] 使用）
  String onlineOcrEndpoint;

  /// 刷题交互：答对后自动跳下一题（默认开启；关闭后停留当前题方便看解析）
  bool autoAdvanceOnCorrect;

  /// 刷题交互：答题后自动展示题库自带的本地解析（默认关闭；独立展示，不被 AI 解析遮盖）
  bool autoShowLocalAnalysis;

  /// AI 解析自定义提示词（留空时使用官方默认权威教辅解析提示词）
  String customAnalysisPrompt;

  /// 多模态判分时机（默认即时判分；可选结算页统一批量判分）
  MultimodalGradeTiming multimodalGradeTiming;

  /// 是否启用独立视觉模型（开启后：图片先由独立视觉模型纯视觉转写，再交主模型判分）
  bool useIndependentVisionModel;

  /// 独立视觉模型接口地址（留空时复用主接口地址）
  String visionApiEndpoint;

  /// 独立视觉模型 API Key（留空时复用主 API Key；单独安全存储）
  String visionApiKey;

  /// 独立视觉模型名称（留空时复用主模型名）
  String visionModel;

  AppSettings({
    this.apiKey = '',
    this.apiEndpoint = defaultApiEndpoint,
    this.model = defaultModel,
    this.soundEnabled = true,
    this.nickname = '',
    this.autoSync = false,
    this.deviceName = '',
    this.analysisDetail = AnalysisDetail.brief,
    this.keywordHighlight = true,
    this.laoWuMode = false,
    this.importProofread = false,
    this.onlineOcrEnabled = false,
    this.deepseekOfficialKey = '',
    this.onlineOcrProvider = OnlineOcrProvider.deepseek,
    this.onlineOcrEndpoint = '',
    this.autoAdvanceOnCorrect = true,
    this.autoShowLocalAnalysis = false,
    this.customAnalysisPrompt = '',
    this.multimodalGradeTiming = MultimodalGradeTiming.instant,
    this.useIndependentVisionModel = false,
    this.visionApiEndpoint = '',
    this.visionApiKey = '',
    this.visionModel = '',
  });

  bool get isConfigured => apiKey.isNotEmpty;

  String get effectiveVisionEndpoint =>
      visionApiEndpoint.trim().isNotEmpty ? visionApiEndpoint.trim() : apiEndpoint;

  String get effectiveVisionApiKey =>
      visionApiKey.trim().isNotEmpty ? visionApiKey.trim() : apiKey;

  String get effectiveVisionModel =>
      visionModel.trim().isNotEmpty ? visionModel.trim() : model;

  bool get isVisionConfigured => useIndependentVisionModel
      ? (effectiveVisionApiKey.isNotEmpty &&
          effectiveVisionModel.trim().isNotEmpty)
      : isConfigured;

  static bool _httpsHostMatches(Uri uri, String domain) {
    final host = uri.host.toLowerCase();
    return uri.scheme == 'https' &&
        (host == domain || host.endsWith('.$domain'));
  }

  /// 是否允许在未填写专用在线解析 Key 时自动复用主 API Key（严格匹配官方 HTTPS 域名）。
  /// 禁止经过 [ApiEndpoint.resolve] 的 fallback 逻辑，避免空地址/私有 HTTP 网关的主 Key 泄露至 DeepSeek。
  bool get canReuseMainKeyForOnlineOcr {
    if (apiKey.trim().isEmpty) return false;
    final raw = apiEndpoint.trim();
    if (raw.isEmpty || !ApiEndpoint.isSafeEndpoint(raw)) return false;
    final normalized = raw.contains('://') ? raw : 'https://$raw';
    final mainUri = Uri.tryParse(normalized);
    if (mainUri == null || mainUri.scheme != 'https') return false;
    return switch (onlineOcrProvider) {
      OnlineOcrProvider.deepseek => ApiEndpoint.isDeepSeek(mainUri),
      OnlineOcrProvider.moonshot => _httpsHostMatches(mainUri, 'moonshot.cn') ||
          _httpsHostMatches(mainUri, 'moonshot.ai'),
      OnlineOcrProvider.zhipu => _httpsHostMatches(mainUri, 'bigmodel.cn'),
      OnlineOcrProvider.custom => false,
    };
  }

  /// 实际生效的在线解析 Key：优先使用专用 Key；留空且官方域名匹配时复用主 Key。
  String get effectiveOnlineOcrKey {
    final dedicated = deepseekOfficialKey.trim();
    if (dedicated.isNotEmpty) return dedicated;
    return canReuseMainKeyForOnlineOcr ? apiKey.trim() : '';
  }

  /// 当前在线解析是否已满足发起请求的条件。
  bool get isOnlineOcrReady =>
      onlineOcrEnabled &&
      effectiveOnlineOcrKey.isNotEmpty &&
      (onlineOcrProvider != OnlineOcrProvider.custom ||
          (onlineOcrEndpoint.trim().isNotEmpty &&
              ApiEndpoint.isSafeEndpoint(onlineOcrEndpoint)));

  Map<String, String> toMap() {
    return {
      'api_key': KeyCrypto.encrypt(apiKey),
      'api_endpoint': apiEndpoint,
      'model': model,
      'sound_enabled': soundEnabled ? '1' : '0',
      'lao_wu_mode': laoWuMode ? '1' : '0',
      'import_proofread': importProofread ? '1' : '0',
      'online_ocr_enabled': onlineOcrEnabled ? '1' : '0',
      'deepseek_official_key': KeyCrypto.encrypt(deepseekOfficialKey),
      'online_ocr_provider': onlineOcrProvider.name,
      'online_ocr_endpoint': onlineOcrEndpoint,
      'nickname': nickname,
      'auto_sync': autoSync ? '1' : '0',
      'device_name': deviceName,
      'analysis_detail': analysisDetail.name,
      'keyword_highlight': keywordHighlight ? '1' : '0',
      'auto_advance_on_correct': autoAdvanceOnCorrect ? '1' : '0',
      'auto_show_local_analysis': autoShowLocalAnalysis ? '1' : '0',
      'custom_analysis_prompt': customAnalysisPrompt,
      'multimodal_grade_timing': multimodalGradeTiming.name,
      'use_independent_vision_model': useIndependentVisionModel ? '1' : '0',
      'vision_api_endpoint': visionApiEndpoint,
      'vision_api_key': KeyCrypto.encrypt(visionApiKey),
      'vision_model': visionModel,
    };
  }

  factory AppSettings.fromMap(Map<String, String> map) {
    return AppSettings(
      apiKey: KeyCrypto.decrypt(map['api_key'] ?? ''),
      apiEndpoint: map['api_endpoint'] ?? defaultApiEndpoint,
      model: map['model'] ?? defaultModel,
      soundEnabled: map['sound_enabled'] != '0',
      nickname: map['nickname'] ?? '',
      autoSync: map['auto_sync'] == '1',
      deviceName: map['device_name'] ?? '',
      // 老用户无该字段 → 默认简洁；keyword_highlight 缺省为开
      analysisDetail: AnalysisDetail.values
              .where((d) => d.name == (map['analysis_detail'] ?? ''))
              .firstOrNull ??
          AnalysisDetail.brief,
      keywordHighlight: map['keyword_highlight'] != '0',
      laoWuMode: map['lao_wu_mode'] == '1',
      importProofread: map['import_proofread'] == '1',
      onlineOcrEnabled: map['online_ocr_enabled'] == '1',
      deepseekOfficialKey: KeyCrypto.decrypt(map['deepseek_official_key'] ?? ''),
      onlineOcrProvider: OnlineOcrProvider.values
              .where((p) => p.name == (map['online_ocr_provider'] ?? ''))
              .firstOrNull ??
          OnlineOcrProvider.deepseek,
      onlineOcrEndpoint: map['online_ocr_endpoint'] ?? '',
      autoAdvanceOnCorrect: map['auto_advance_on_correct'] != '0',
      autoShowLocalAnalysis: map['auto_show_local_analysis'] == '1',
      customAnalysisPrompt: map['custom_analysis_prompt'] ?? '',
      multimodalGradeTiming: MultimodalGradeTiming.values
              .where((m) => m.name == (map['multimodal_grade_timing'] ?? ''))
              .firstOrNull ??
          MultimodalGradeTiming.instant,
      useIndependentVisionModel: map['use_independent_vision_model'] == '1',
      visionApiEndpoint: map['vision_api_endpoint'] ?? '',
      visionApiKey: KeyCrypto.decrypt(map['vision_api_key'] ?? ''),
      visionModel: map['vision_model'] ?? '',
    );
  }

  AppSettings copyWith({
    String? apiKey,
    String? apiEndpoint,
    String? model,
    bool? soundEnabled,
    String? nickname,
    bool? autoSync,
    String? deviceName,
    AnalysisDetail? analysisDetail,
    bool? keywordHighlight,
    bool? laoWuMode,
    bool? importProofread,
    bool? onlineOcrEnabled,
    String? deepseekOfficialKey,
    OnlineOcrProvider? onlineOcrProvider,
    String? onlineOcrEndpoint,
    bool? autoAdvanceOnCorrect,
    bool? autoShowLocalAnalysis,
    String? customAnalysisPrompt,
    MultimodalGradeTiming? multimodalGradeTiming,
    bool? useIndependentVisionModel,
    String? visionApiEndpoint,
    String? visionApiKey,
    String? visionModel,
  }) {
    return AppSettings(
      apiKey: apiKey ?? this.apiKey,
      apiEndpoint: apiEndpoint ?? this.apiEndpoint,
      model: model ?? this.model,
      soundEnabled: soundEnabled ?? this.soundEnabled,
      nickname: nickname ?? this.nickname,
      autoSync: autoSync ?? this.autoSync,
      deviceName: deviceName ?? this.deviceName,
      analysisDetail: analysisDetail ?? this.analysisDetail,
      keywordHighlight: keywordHighlight ?? this.keywordHighlight,
      laoWuMode: laoWuMode ?? this.laoWuMode,
      importProofread: importProofread ?? this.importProofread,
      onlineOcrEnabled: onlineOcrEnabled ?? this.onlineOcrEnabled,
      deepseekOfficialKey: deepseekOfficialKey ?? this.deepseekOfficialKey,
      onlineOcrProvider: onlineOcrProvider ?? this.onlineOcrProvider,
      onlineOcrEndpoint: onlineOcrEndpoint ?? this.onlineOcrEndpoint,
      autoAdvanceOnCorrect: autoAdvanceOnCorrect ?? this.autoAdvanceOnCorrect,
      autoShowLocalAnalysis:
          autoShowLocalAnalysis ?? this.autoShowLocalAnalysis,
      customAnalysisPrompt: customAnalysisPrompt ?? this.customAnalysisPrompt,
      multimodalGradeTiming:
          multimodalGradeTiming ?? this.multimodalGradeTiming,
      useIndependentVisionModel:
          useIndependentVisionModel ?? this.useIndependentVisionModel,
      visionApiEndpoint: visionApiEndpoint ?? this.visionApiEndpoint,
      visionApiKey: visionApiKey ?? this.visionApiKey,
      visionModel: visionModel ?? this.visionModel,
    );
  }
}
