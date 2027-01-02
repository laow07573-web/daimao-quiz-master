import '../utils/design_tokens.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../models/question.dart';
import '../services/ai_service.dart';
import '../services/api_endpoint.dart';
import '../services/app_state.dart';
import '../services/debug_log_service.dart';
import '../services/keepalive_service.dart';
import '../services/online_file_parse_service.dart';
import '../services/reminder_service.dart';
import '../models/app_settings.dart';
import '../services/device_service.dart';
import '../services/sync/sync_engine.dart';
import '../services/theme_service.dart';
import '../services/update_service.dart';
import '../utils/app_constants.dart';
import '../utils/math_text_renderer.dart';
import '../utils/responsive.dart';
import '../widgets/kit/mj_kit.dart';
import '../widgets/kit/mj_logo.dart';
import '../widgets/kit/telemetry_kit.dart';
import '../widgets/update_dialog.dart';
import '../services/sync/sync_code.dart';
import '../services/sync/sync_pair_payload.dart';
import '../widgets/sync_qr_view.dart';
import 'backup_screen.dart';
import 'sync_scan_screen.dart';

/// 设置分组：设置页按组拆成多个子页，由 [SettingsHubScreen] 分发。
///
/// 这样设置不再是一条 2000 行的长滚动，而是「中心页 → 分组子页」的两级结构。
enum SettingsGroup {
  /// 全部（保留给直接进入的旧路径）
  all,

  /// AI 接口配置、回答风格、保存
  ai,

  /// 主题外观、深色模式
  appearance,

  /// 局域网同步、寒暑假模式、提醒与复习
  sync,

  /// 打标签、音效、电池优化、调试日志、使用说明
  advanced;

  String get label => switch (this) {
        SettingsGroup.all => '设置',
        SettingsGroup.ai => 'AI 接口',
        SettingsGroup.appearance => '外观',
        SettingsGroup.sync => '同步与提醒',
        SettingsGroup.advanced => '高级',
      };

  String get subtitle => switch (this) {
        SettingsGroup.all => '全部设置',
        SettingsGroup.ai => 'API Key、模型、回答风格',
        SettingsGroup.appearance => '三套纸品主题、界面风格、深色模式',
        SettingsGroup.sync => '局域网、假期、每日提醒',
        SettingsGroup.advanced => '标签、音效、日志、更新',
      };

  /// 该组包含的 sections 顶层索引（与 build 中 sections 字面量顺序一致）
  List<int> get indices => switch (this) {
        SettingsGroup.all => const [],
        SettingsGroup.ai => const [0, 1, 2, 3, 4, 5, 6, 7],
        SettingsGroup.appearance =>
          const [20, 21, 22, 23, 24, 25, 26, 27, 32, 33, 34, 35],
        SettingsGroup.sync => const [12, 13, 14, 15, 16, 17, 31],
        SettingsGroup.advanced => const [8, 9, 10, 11, 18, 19, 28, 29, 30],
      };
}

/// Platform reminder operations, injectable for settings interaction tests.
class SettingsReminderActions {
  const SettingsReminderActions();

  Future<bool> hasPermission() =>
      ReminderService.instance.hasNotificationPermission();
  Future<bool> requestPermission() =>
      ReminderService.instance.requestNotificationPermission();
  Future<void> syncSchedule() => ReminderService.instance.syncSchedule();
}

class SettingsScreen extends StatefulWidget {
  /// [group] 为 null / all 时显示全部（旧行为）；否则只显示该分组。
  const SettingsScreen({
    super.key,
    this.group = SettingsGroup.all,
    this.reminderActions = const SettingsReminderActions(),
  });

  final SettingsGroup group;
  final SettingsReminderActions reminderActions;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsRail extends StatelessWidget {
  const _SettingsRail({required this.active, required this.onSelect});

  final SettingsGroup active;
  final ValueChanged<SettingsGroup> onSelect;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    const groups = [
      SettingsGroup.ai,
      SettingsGroup.appearance,
      SettingsGroup.sync,
      SettingsGroup.advanced,
    ];
    return SizedBox(
      width: 240,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'SETTINGS',
            style: MaoType.microStyle.copyWith(
              color: ac.textTertiary,
              letterSpacing: 1.8,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          const SizedBox(height: 18),
          Container(height: 1, color: ac.border),
          const SizedBox(height: 10),
          for (var i = 0; i < groups.length; i++)
            _SettingsRailItem(
              index: i + 1,
              group: groups[i],
              selected: active == groups[i],
              onTap: () => onSelect(groups[i]),
            ),
          const SizedBox(height: 18),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.only(left: 14),
            child: Text(
              '修改会保存在本机；跨设备同步在「同步与提醒」。',
              style: MaoType.microStyle.copyWith(
                color: ac.textTertiary,
                height: 1.6,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsRailItem extends StatelessWidget {
  const _SettingsRailItem({
    required this.index,
    required this.group,
    required this.selected,
    required this.onTap,
  });

  final int index;
  final SettingsGroup group;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(MaoRadius.small),
          hoverColor: ac.accent.withOpacity(0.05),
          onTap: onTap,
          child: AnimatedContainer(
            duration: MaoMotion.effective(context, MaoMotion.fast),
            curve: MaoMotion.standard,
            padding: const EdgeInsets.fromLTRB(14, 11, 10, 11),
            decoration: BoxDecoration(
              color: selected ? ac.accentSoft : Colors.transparent,
              borderRadius: BorderRadius.circular(MaoRadius.small),
              border: Border(
                left: BorderSide(
                  color: selected ? ac.accent : Colors.transparent,
                  width: 3,
                ),
              ),
            ),
            child: Row(
              children: [
                Text(
                  index.toString().padLeft(2, '0'),
                  style: MaoType.microStyle.copyWith(
                    color: selected ? ac.accent : ac.textTertiary,
                    letterSpacing: 0.6,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    group.label,
                    style: MaoType.bodyStyle.copyWith(
                      color: selected ? ac.accent : ac.textSecondary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                if (selected)
                  Icon(Icons.arrow_forward, size: 14, color: ac.accent),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_reminderChanging) {
      _checkReminderPermission();
    }
  }

  final _apiKeyController = TextEditingController();
  final _endpointController = TextEditingController();
  final _modelController = TextEditingController();
  final _nicknameController = TextEditingController();
  final _dsOfficialKeyCtrl = TextEditingController();
  final _onlineOcrEndpointCtrl = TextEditingController();
  final _customPromptController = TextEditingController();
  final _visionEndpointController = TextEditingController();
  final _visionApiKeyController = TextEditingController();
  final _visionModelController = TextEditingController();
  bool _useIndependentVision = false;
  bool _obscureVisionKey = true;
  bool _visionTesting = false;
  bool _saving = false;
  bool _visionTestOk = false;
  String? _visionTestResult;
  bool _obscureOnlineOcrKey = true;
  bool _onlineOcrTesting = false;
  bool _onlineOcrTestOk = false;
  String? _onlineOcrTestResult;
  int _onlineOcrTestSeq = 0;
  MultimodalGradeTiming _multimodalTiming = MultimodalGradeTiming.instant;

  /// 对端识别码输入框（2026-10-08：接入端必须输入识别码才能同步）
  final _peerCodeController = TextEditingController();
  final _directAddrController = TextEditingController();

  /// 仅驱动 PopScope 的脏状态通知器，输入文字不再重建整页表单。
  final ValueNotifier<bool> _dirtyNotifier = ValueNotifier<bool>(false);
  Animation<double>? _routeAnim;
  bool _asyncInitScheduled = false;
  bool _loadedBalance = false;
  bool _loadedKeepalive = false;
  bool _loadedUntagged = false;
  bool _loadedReminderPerm = false;
  final _endpointFocus = FocusNode();
  bool _obscureKey = true;
  bool _debugEnabled = false;
  double? _balance;
  int _estimated = -1;
  bool _balanceLoading = false;
  // v1.0.2 设计审查修复（简化保活）：移除无障碍状态，仅保留电池优化
  // v1.0.2 修复：初始为 false（未知状态），加载真实值前不误导"已豁免"
  bool _batteryIgnored = false;
  int _untaggedCount = 0;
  bool _syncChanging = false;
  bool _reminderChanging = false;
  bool? _notificationGranted;
  String? _syncError;
  String? _reminderError;

  // 版本与更新状态
  bool _checkingUpdate = false;
  bool _loadedIgnoredUpdate = false;
  String? _ignoredUpdateVersion;
  String? _updateStatusText;

  Future<void> _loadIgnoredUpdate() async {
    final v = await UpdateService.instance.getIgnoredVersion();
    if (!mounted) return;
    setState(() => _ignoredUpdateVersion = v);
  }

  Future<void> _handleCheckUpdate() async {
    if (_checkingUpdate) return;
    setState(() {
      _checkingUpdate = true;
      _updateStatusText = null;
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      final res = await UpdateService.instance.checkForUpdate(manual: true);
      if (!mounted) return;
      switch (res.status) {
        case UpdateCheckStatus.available:
        case UpdateCheckStatus.ignored:
          if (res.info != null) {
            setState(() {
              _updateStatusText = '发现新版本 v${res.info!.version}';
            });
            await showAppUpdateDialog(
              context,
              res.info!,
              currentVersion: res.currentVersion,
              isManual: true,
              wasIgnored: res.wasIgnored,
            );
            if (mounted) await _loadIgnoredUpdate();
          }
        case UpdateCheckStatus.upToDate:
          setState(() {
            _updateStatusText = '当前已是最新版本（${res.currentVersion}）';
          });
          messenger.showSnackBar(
            SnackBar(content: Text('当前已是最新版本（${res.currentVersion}）')),
          );
        case UpdateCheckStatus.error:
          final msg = res.errorMessage ?? '无法连接更新服务器，请稍后重试';
          setState(() => _updateStatusText = msg);
          messenger.showSnackBar(SnackBar(content: Text(msg)));
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _changeAutoSync(bool enabled) async {
    if (_syncChanging) return;
    final app = context.read<AppState>();
    final sync = context.read<SyncEngine>();
    final previous = app.settings.autoSync;
    setState(() {
      _syncChanging = true;
      _syncError = null;
    });
    try {
      if (!sync.started) {
        await sync.start(autoSync: enabled);
      } else {
        await sync.applyAutoSync(enabled);
      }
      await app.updateSettings(app.settings.copyWith(autoSync: enabled));
    } catch (error) {
      var message = '自动同步设置失败，请重试：$error';
      try {
        await sync.applyAutoSync(previous);
      } catch (_) {
        message += '（恢复同步服务失败）';
      }
      try {
        await app.updateSettings(app.settings.copyWith(autoSync: previous));
      } catch (_) {
        message += '（恢复原设置失败，请重新检查同步状态）';
      }
      if (mounted) setState(() => _syncError = message);
    } finally {
      if (mounted) setState(() => _syncChanging = false);
    }
  }

  Future<void> _checkReminderPermission() async {
    try {
      final granted = await widget.reminderActions.hasPermission();
      if (mounted) setState(() => _notificationGranted = granted);
    } catch (_) {
      if (mounted) setState(() => _notificationGranted = false);
    }
  }

  Future<void> _changeReminder(bool enabled) async {
    if (_reminderChanging) return;
    final app = context.read<AppState>();
    final previous = app.reminderEnabled;
    final previousTime = app.reminderTime;
    setState(() {
      _reminderChanging = true;
      _reminderError = null;
    });
    try {
      if (enabled) {
        await widget.reminderActions.requestPermission();
        final granted = await widget.reminderActions.hasPermission();
        if (mounted) setState(() => _notificationGranted = granted);
        if (!granted) {
          await app.setReminderSettings(enabled: false);
          await widget.reminderActions.syncSchedule();
          if (mounted) {
            setState(() => _reminderError = '通知权限未开启，提醒未开启。请到系统设置中允许本应用的通知权限。');
          }
          return;
        }
      }
      final now = DateTime.now();
      await app.setReminderSettings(
        enabled: enabled,
        time: previousTime ?? DateTime(now.year, now.month, now.day, 20),
      );
      await widget.reminderActions.syncSchedule();
    } catch (error) {
      var message = '提醒设置失败，请重试：$error';
      try {
        await app.setReminderSettings(
          enabled: previous && _notificationGranted == true,
          time: previousTime,
        );
        await widget.reminderActions.syncSchedule();
      } catch (_) {
        message += '（恢复原设置失败，请重新检查提醒状态）';
      }
      if (mounted) setState(() => _reminderError = message);
    } finally {
      if (mounted) setState(() => _reminderChanging = false);
    }
  }

  // v1.28 连接测试状态
  bool _testing = false;
  bool _testOk = false;
  String? _testResult;

  // v1.28 模型列表（从接口拉取供选择）
  bool _modelsLoading = false;
  List<String> _modelOptions = const [];
  String? _modelsError;

  // v1.28 AI 回答风格（未保存的本地态，保存时写入设置）
  AnalysisDetail _detail = AnalysisDetail.brief;
  bool _keywordHighlight = true;

  /// 宽屏设置页的分组导航。进入时取入口分组，切换只改本地筛选，
  /// 不重新压栈，因此未保存的输入不会丢。
  late SettingsGroup _group;

  /// 从当前端点拉取模型列表（OpenAI 兼容 GET /models）
  Future<void> _loadModels() async {
    if (_modelsLoading) return;
    final key = _apiKeyController.text.trim();
    if (key.isEmpty) {
      setState(() {
        _modelsError = '请先填写 API Key';
        _modelOptions = const [];
      });
      return;
    }
    setState(() {
      _modelsLoading = true;
      _modelsError = null;
    });

    final temp = AppSettings(
      apiKey: key,
      apiEndpoint: _endpointController.text.trim().isEmpty
          ? AppSettings.defaultApiEndpoint
          : _endpointController.text.trim(),
      model: _modelController.text.trim().isEmpty
          ? AppSettings.defaultModel
          : _modelController.text.trim(),
    );
    final svc = AIService(temp);
    try {
      final (models, err) = await svc.fetchModels();
      if (!mounted) return;
      setState(() {
        _modelsLoading = false;
        _modelOptions = models;
        _modelsError = err;
        // 只有一个模型时直接填入，省一次点击
        if (models.length == 1) _modelController.text = models.first;
      });
    } finally {
      svc.dispose();
    }
  }

  /// 当前填写的地址是否命中某个预设（用于高亮）
  /// v1.28：「自定义」在地址为空或不匹配任何已知预设时高亮
  bool _isPresetActive(ApiPreset p) {
    final cur = _endpointController.text.trim();
    if (p.isCustom) {
      return cur.isEmpty ||
          !kApiPresets.any((q) => !q.isCustom && _matchesPreset(cur, q));
    }
    return _matchesPreset(cur, p);
  }

  bool _matchesPreset(String cur, ApiPreset p) {
    if (cur.isEmpty || p.endpoint.isEmpty) return false;
    return cur == p.endpoint ||
        cur.startsWith('${p.endpoint}/') ||
        cur == '${p.endpoint}/chat/completions';
  }

  /// 一键应用预设（端点 + 模型），并清空上一次测试结果
  /// v1.28：「自定义」清空两个输入框并聚焦，方便直接填写自己的地址
  void _applyPreset(ApiPreset p) {
    setState(() {
      if (p.isCustom) {
        _endpointController.clear();
        _modelController.clear();
      } else {
        _endpointController.text = p.endpoint;
        _modelController.text = p.model;
      }
      _testResult = null;
    });
    if (p.isCustom) {
      _endpointFocus.requestFocus();
    }
  }

  /// 连接测试：用当前「未保存」的输入直接验证，避免必须先保存再试
  Future<void> _testConnection() async {
    if (_testing) return;
    final appState = context.read<AppState>();
    final key = _apiKeyController.text.trim();
    if (key.isEmpty) {
      setState(() {
        _testOk = false;
        _testResult = '请先填写 API Key';
      });
      return;
    }
    setState(() {
      _testing = true;
      _testResult = null;
    });

    // 先用临时设置构造 AIService（无需保存即可测试）
    // v1.28：以当前设置为底 copyWith，避免测试成功后把回答风格等字段冲回默认值
    final temp = appState.settings.copyWith(
      apiKey: key,
      apiEndpoint: _endpointController.text.trim().isEmpty
          ? AppSettings.defaultApiEndpoint
          : _endpointController.text.trim(),
      model: _modelController.text.trim().isEmpty
          ? AppSettings.defaultModel
          : _modelController.text.trim(),
      nickname: _nicknameController.text.trim(),
      analysisDetail: _detail,
      keywordHighlight: _keywordHighlight,
      customAnalysisPrompt: _customPromptController.text.trim(),
    );
    final svc = AIService(temp);
    try {
      final (ok, msg) = await svc.testConnection();
      if (!mounted) return;
      setState(() {
        _testing = false;
        _testOk = ok;
        _testResult = msg;
      });
      // 测试成功顺带刷新余额显示
      if (ok) {
        await appState.updateSettings(temp);
        if (mounted) _fetchBalance();
      }
    } finally {
      svc.dispose();
    }
  }

  bool _computeDirty(AppSettings settings) {
    final normEndpoint = _endpointController.text.trim().isEmpty
        ? AppSettings.defaultApiEndpoint
        : _endpointController.text.trim();
    final normModel = _modelController.text.trim().isEmpty
        ? AppSettings.defaultModel
        : _modelController.text.trim();
    return _apiKeyController.text.trim() != settings.apiKey.trim() ||
        normEndpoint != settings.apiEndpoint.trim() ||
        normModel != settings.model.trim() ||
        _nicknameController.text.trim() != settings.nickname.trim() ||
        (settings.onlineOcrEnabled &&
            _dsOfficialKeyCtrl.text.trim() !=
                settings.deepseekOfficialKey.trim()) ||
        (settings.onlineOcrEnabled &&
            settings.onlineOcrProvider == OnlineOcrProvider.custom &&
            _onlineOcrEndpointCtrl.text.trim() !=
                settings.onlineOcrEndpoint.trim()) ||
        _detail != settings.analysisDetail ||
        _keywordHighlight != settings.keywordHighlight ||
        _customPromptController.text.trim() !=
            settings.customAnalysisPrompt.trim() ||
        _useIndependentVision != settings.useIndependentVisionModel ||
        _visionEndpointController.text.trim() !=
            settings.visionApiEndpoint.trim() ||
        _visionApiKeyController.text.trim() != settings.visionApiKey.trim() ||
        _visionModelController.text.trim() != settings.visionModel.trim() ||
        _multimodalTiming != settings.multimodalGradeTiming;
  }

  void _refreshDirty() {
    if (!mounted) return;
    final next = _computeDirty(context.read<AppState>().settings);
    if (_dirtyNotifier.value != next) {
      _dirtyNotifier.value = next;
    }
  }

  /// 纯文本输入仅更新 PopScope 脏标记，避免每次按键重建整页设置表单。
  void _onFieldChanged() {
    if (mounted) _refreshDirty();
  }

  void _syncControllersFromSettings(AppSettings settings) {
    _apiKeyController.text = settings.apiKey;
    _endpointController.text = settings.apiEndpoint;
    _modelController.text = settings.model;
    _nicknameController.text = settings.nickname;
    _dsOfficialKeyCtrl.text = settings.deepseekOfficialKey;
    _onlineOcrEndpointCtrl.text = settings.onlineOcrEndpoint;
    _customPromptController.text = settings.customAnalysisPrompt;
    _visionEndpointController.text = settings.visionApiEndpoint;
    _visionApiKeyController.text = settings.visionApiKey;
    _visionModelController.text = settings.visionModel;
    if (!mounted) return;
    setState(() {
      _detail = settings.analysisDetail;
      _keywordHighlight = settings.keywordHighlight;
      _useIndependentVision = settings.useIndependentVisionModel;
      _multimodalTiming = settings.multimodalGradeTiming;
    });
    _refreshDirty();
  }

  void _onRouteAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && mounted) {
      _routeAnim?.removeStatusListener(_onRouteAnimStatus);
      _routeAnim = null;
      _ensureGroupAsyncLoaded(_group);
    }
  }

  void _ensureGroupAsyncLoaded(SettingsGroup group) {
    if (!mounted) return;
    final needAll = group == SettingsGroup.all;
    if ((needAll || group == SettingsGroup.ai) && !_loadedBalance) {
      _loadedBalance = true;
      _fetchBalance();
    }
    if (needAll || group == SettingsGroup.advanced) {
      if (!_loadedKeepalive) {
        _loadedKeepalive = true;
        _loadKeepaliveStatus();
      }
      if (!_loadedUntagged) {
        _loadedUntagged = true;
        _loadUntaggedCount();
      }
      if (!_loadedIgnoredUpdate) {
        _loadedIgnoredUpdate = true;
        _loadIgnoredUpdate();
      }
    }
    if ((needAll || group == SettingsGroup.sync) && !_loadedReminderPerm) {
      _loadedReminderPerm = true;
      _checkReminderPermission();
    }
  }

  @override
  void initState() {
    super.initState();
    _group = widget.group;
    WidgetsBinding.instance.addObserver(this);
    _debugEnabled = DebugLogService.instance.enabled;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final settings = context.read<AppState>().settings;
      _syncControllersFromSettings(settings);
      _apiKeyController.addListener(_onFieldChanged);
      _endpointController.addListener(_onFieldChanged);
      _modelController.addListener(_onFieldChanged);
      _nicknameController.addListener(_onFieldChanged);
      _dsOfficialKeyCtrl.addListener(_onFieldChanged);
      _onlineOcrEndpointCtrl.addListener(_onFieldChanged);
      _customPromptController.addListener(_onFieldChanged);
      _visionEndpointController.addListener(_onFieldChanged);
      _visionApiKeyController.addListener(_onFieldChanged);
      _visionModelController.addListener(_onFieldChanged);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_asyncInitScheduled) return;
    _asyncInitScheduled = true;
    final anim = ModalRoute.of(context)?.animation;
    if (anim != null && !anim.isCompleted) {
      _routeAnim = anim;
      anim.addStatusListener(_onRouteAnimStatus);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _ensureGroupAsyncLoaded(_group);
      });
    }
  }

  Future<void> _loadKeepaliveStatus() async {
    final bat =
        await KeepAliveService.instance.isIgnoringBatteryOptimizations();
    if (!mounted) return;
    setState(() {
      _batteryIgnored = bat;
    });
  }

  Future<void> _loadUntaggedCount() async {
    final count = await context.read<AppState>().getUntaggedQuestionCount();
    if (!mounted) return;
    setState(() => _untaggedCount = count);
  }

  bool _isVisionPresetActive(ApiPreset p) {
    final cur = _visionEndpointController.text.trim();
    final curModel = _visionModelController.text.trim();
    if (p.isCustom) {
      return cur.isEmpty ||
          !kVisionPresets.any((x) =>
              !x.isCustom && x.endpoint == cur && x.model == curModel);
    }
    return cur == p.endpoint && curModel == p.model;
  }

  void _applyVisionPreset(ApiPreset p) {
    setState(() {
      if (p.isCustom) {
        _visionEndpointController.clear();
        _visionModelController.clear();
      } else {
        _visionEndpointController.text = p.endpoint;
        _visionModelController.text = p.model;
      }
      _visionTestResult = null;
    });
  }

  Future<void> _testVisionConnection() async {
    if (_visionTesting) return;
    final appState = context.read<AppState>();
    setState(() {
      _visionTesting = true;
      _visionTestResult = null;
    });
    final ep = _endpointController.text.trim();
    final model = _modelController.text.trim();
    final temp = appState.settings.copyWith(
      apiKey: _apiKeyController.text.trim(),
      apiEndpoint: ep.isEmpty ? AppSettings.defaultApiEndpoint : ep,
      model: model.isEmpty ? AppSettings.defaultModel : model,
      useIndependentVisionModel: _useIndependentVision,
      visionApiEndpoint: _visionEndpointController.text.trim(),
      visionApiKey: _visionApiKeyController.text.trim(),
      visionModel: _visionModelController.text.trim(),
    );
    final svc = AIService(temp);
    try {
      final (ok, msg) = await svc.testVisionConnection();
      if (!mounted) return;
      setState(() {
        _visionTesting = false;
        _visionTestOk = ok;
        _visionTestResult = msg;
      });
    } finally {
      svc.dispose();
    }
  }

  /// F6：保存当前在线解析配置（专用 Key + 自定义兼容基址）
  Future<void> _saveOnlineOcrConfig(
      AppState appState, BuildContext ctx) async {
    final messenger = ScaffoldMessenger.of(ctx);
    final provider = appState.settings.onlineOcrProvider;
    final key = _dsOfficialKeyCtrl.text.trim();
    final endpoint = _onlineOcrEndpointCtrl.text.trim();
    if (provider == OnlineOcrProvider.custom &&
        endpoint.isNotEmpty &&
        !ApiEndpoint.isSafeEndpoint(endpoint)) {
      messenger.showSnackBar(const SnackBar(
        content: Text('自定义解析地址不安全或格式无效（仅支持 HTTPS 或本机回环地址）'),
        duration: Duration(seconds: 3),
      ));
      return;
    }
    await appState.updateSettings(appState.settings.copyWith(
      deepseekOfficialKey: key,
      onlineOcrEndpoint:
          provider == OnlineOcrProvider.custom ? endpoint : appState.settings.onlineOcrEndpoint,
    ));
    if (!mounted) return;
    _refreshDirty();
    messenger.showSnackBar(SnackBar(
      content: Text(
        key.isEmpty && !appState.settings.canReuseMainKeyForOnlineOcr
            ? '已保存在线解析配置（当前未填 Key，导入将回退本地解析）'
            : '已保存 ${provider.label} 解析配置',
      ),
      duration: const Duration(seconds: 2),
    ));
  }

  /// F6：轻量测试在线解析通道连通性（不上传文件，零解析费用）
  Future<void> _testOnlineOcrConnection(AppState appState) async {
    if (_onlineOcrTesting) return;
    final settings = appState.settings;
    final provider = settings.onlineOcrProvider;
    final customEndpoint = _onlineOcrEndpointCtrl.text.trim();
    final temp = settings.copyWith(
      deepseekOfficialKey: _dsOfficialKeyCtrl.text.trim(),
      onlineOcrEndpoint: customEndpoint,
    );
    final effectiveKey = temp.effectiveOnlineOcrKey;
    if (effectiveKey.isEmpty) {
      setState(() {
        _onlineOcrTestOk = false;
        _onlineOcrTestResult = '请先填写 ${provider.label} 的 API Key';
      });
      return;
    }
    setState(() {
      _onlineOcrTesting = true;
      _onlineOcrTestResult = null;
    });
    final seq = ++_onlineOcrTestSeq;
    final svc = OnlineFileParseService(
      provider: provider,
      apiKey: effectiveKey,
      customBaseUrl: customEndpoint,
    );
    try {
      final (ok, msg) = await svc.testConnection();
      if (!mounted || seq != _onlineOcrTestSeq) return;
      setState(() {
        _onlineOcrTesting = false;
        _onlineOcrTestOk = ok;
        _onlineOcrTestResult = msg;
      });
    } finally {
      svc.dispose();
    }
  }

  Future<void> _fetchBalance() async {
    if (_balanceLoading) return;
    setState(() => _balanceLoading = true);
    final appState = context.read<AppState>();
    final balance = await appState.fetchAIBalance();
    if (mounted) {
      setState(() {
        _balance = balance;
        _estimated = appState.getEstimatedRemainingQuestions();
        _balanceLoading = false;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _apiKeyController.removeListener(_onFieldChanged);
    _endpointController.removeListener(_onFieldChanged);
    _modelController.removeListener(_onFieldChanged);
    _nicknameController.removeListener(_onFieldChanged);
    _apiKeyController.dispose();
    _endpointController.dispose();
    _modelController.dispose();
    _nicknameController.dispose();
    _dsOfficialKeyCtrl.removeListener(_onFieldChanged);
    _dsOfficialKeyCtrl.dispose();
    _onlineOcrEndpointCtrl.removeListener(_onFieldChanged);
    _onlineOcrEndpointCtrl.dispose();
    _customPromptController.removeListener(_onFieldChanged);
    _customPromptController.dispose();
    _visionEndpointController.removeListener(_onFieldChanged);
    _visionApiKeyController.removeListener(_onFieldChanged);
    _visionModelController.removeListener(_onFieldChanged);
    _visionEndpointController.dispose();
    _visionApiKeyController.dispose();
    _visionModelController.dispose();
    _peerCodeController.dispose();
    _directAddrController.dispose();
    _routeAnim?.removeStatusListener(_onRouteAnimStatus);
    _dirtyNotifier.dispose();
    _endpointFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final gutter = workbenchPageGutter(context);
    final titleSpacing = (((viewportWidth - MaoWorkbench.maxWidth)
                    .clamp(0.0, double.infinity) /
                2) +
            gutter -
            56.0)
        .clamp(0.0, double.infinity);
    // v1.0.2: 未保存修改拦截（仅订阅 settings，dirty 状态局部通知 PopScope）
    final settings = context.select<AppState, AppSettings>((s) => s.settings);
    if (_computeDirty(settings) != _dirtyNotifier.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshDirty();
      });
    }
    final scaffoldWidget = Scaffold(
        backgroundColor: ac.background,
        appBar: AppBar(
          title: const Text('设置'),
          titleSpacing: titleSpacing,
        ),
        // 设置是表单，不是仪表盘：与一级页同一条 1760 网格，
        // 左侧固定分组导航，右侧内容区两列等宽；手机退回单列。
        body: ResponsivePage(
          maxWidth: MaoWorkbench.maxWidth,
          alignTop: true,
          child: LayoutBuilder(builder: (context, constraints) {
            final wide = constraints.maxWidth >= 1000;
            final content = SingleChildScrollView(
              padding: EdgeInsets.all(wide ? 24 : 16),
              child: Builder(builder: (context) {
                final needAi =
                    _group == SettingsGroup.all || _group == SettingsGroup.ai;
                final needAppearance = _group == SettingsGroup.all ||
                    _group == SettingsGroup.appearance;
                final needSync =
                    _group == SettingsGroup.all || _group == SettingsGroup.sync;
                final needAdvanced = _group == SettingsGroup.all ||
                    _group == SettingsGroup.advanced;
                // 按分组懒构造（严格保持 SettingsGroup.indices 顺序与内容一致）
                final sections = <Widget>[
                  if (needAi) ...[
                  // API 配置卡片
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.api, color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('AI 接口配置',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '默认使用 DeepSeek API，填写你的 API Key 即可使用。'
                          '也支持任意 OpenAI 兼容的官方或第三方接口。',
                          style: TextStyle(
                              fontSize: MaoType.body, color: ac.textSecondary),
                        ),
                        const SizedBox(height: MaoSpace.md),

                        // v1.28 预设供应商：一键填入端点 + 模型
                        Text('快速选择服务商',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary)),
                        const SizedBox(height: MaoSpace.xs),
                        Wrap(
                          spacing: MaoSpace.xs,
                          runSpacing: MaoSpace.xs,
                          children: [
                            for (final p in kApiPresets)
                              InkWell(
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.pill),
                                onTap: () => _applyPreset(p),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: MaoSpace.sm + 2,
                                      vertical: MaoSpace.xs - 1),
                                  decoration: BoxDecoration(
                                    color: _isPresetActive(p)
                                        ? ac.accentSoft
                                        : ac.surface,
                                    borderRadius:
                                        BorderRadius.circular(MaoRadius.pill),
                                    border: Border.all(
                                      color: _isPresetActive(p)
                                          ? ac.accent
                                          : ac.border,
                                      width: _isPresetActive(p) ? 1.4 : 1,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (p.isCustom) ...[
                                        Icon(Icons.tune,
                                            size: 13,
                                            color: _isPresetActive(p)
                                                ? ac.accent
                                                : ac.textSecondary),
                                        const SizedBox(width: 4),
                                      ],
                                      Text(p.name,
                                          style: MaoType.captionStyle.copyWith(
                                            color: _isPresetActive(p)
                                                ? ac.accent
                                                : ac.textSecondary,
                                            fontWeight: _isPresetActive(p)
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          )),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: MaoSpace.md),

                        // API Key
                        Text('API Key',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary)),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _apiKeyController,
                          obscureText: _obscureKey,
                          decoration: InputDecoration(
                            hintText: 'sk-xxxxxxxxxxxxxxxxxxxxxxxx',
                            border: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.small)),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12),
                            suffixIcon: IconButton(
                              icon: Icon(
                                  _obscureKey
                                      ? Icons.visibility_off
                                      : Icons.visibility,
                                  size: 20),
                              onPressed: () =>
                                  setState(() => _obscureKey = !_obscureKey),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),

                        // 余额展示
                        if (_balance != null) ...[
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: ac.accentSoft.withOpacity(0.4),
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small),
                            ),
                            child: Row(
                              children: [
                                // v1.0.2 设计审查修复：硬编码色 → 主题语义色
                                Icon(Icons.account_balance_wallet,
                                    size: 18,
                                    color: AppThemeColors.of(context).warning),
                                const SizedBox(width: 8),
                                Text('剩余 ¥${_balance!.toStringAsFixed(2)}',
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        fontWeight: FontWeight.w600,
                                        color: ac.accent)),
                                if (_estimated > 0) ...[
                                  const SizedBox(width: 8),
                                  Text('≈ $_estimated 题',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.accent.withOpacity(0.7))),
                                ],
                                const Spacer(),
                                _balanceLoading
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2))
                                    : IconButton(
                                        icon:
                                            const Icon(Icons.refresh, size: 18),
                                        onPressed: _fetchBalance,
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(),
                                      ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                        ],

                        // v1.0.2 对齐里程碑：余额不足提示
                        if (_balance != null && _balance! < 1) ...[
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: ac.danger.withOpacity(0.1),
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small),
                            ),
                            child: Row(
                              children: [
                                // v1.0.2 设计审查修复：硬编码色 → 主题错误色
                                Icon(Icons.warning_amber,
                                    size: 16, color: ac.danger),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text('API 余额不足 ¥1，建议尽快充值以免影响使用',
                                      style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.danger)),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                        ],

                        // API Endpoint
                        Text('API 地址',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary)),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _endpointController,
                          focusNode: _endpointFocus,
                          // v1.0.2 UI 审查修复：长 API 地址单行截断，
                          // 改为最多 2 行换行完整显示
                          minLines: 1,
                          maxLines: 2,
                          keyboardType: TextInputType.url,
                          decoration: InputDecoration(
                            hintText: AppSettings.defaultApiEndpoint,
                            border: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.small)),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12),
                          ),
                          style: const TextStyle(fontSize: MaoType.body),
                        ),
                        const SizedBox(height: 14),

                        // v1.28 连接测试：填完 Key/地址后可直接验证是否可用
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _testing ? null : _testConnection,
                                icon: _testing
                                    ? const SizedBox(
                                        width: 15,
                                        height: 15,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2))
                                    : const Icon(Icons.bolt_outlined, size: 18),
                                label: Text(_testing ? '测试中…' : '测试连接'),
                              ),
                            ),
                          ],
                        ),
                        if (_testResult != null) ...[
                          const SizedBox(height: MaoSpace.xs),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(MaoSpace.sm),
                            decoration: BoxDecoration(
                              color: (_testOk ? ac.success : ac.danger)
                                  .withOpacity(0.10),
                              borderRadius: MaoRadius.smallBorder,
                              border: Border.all(
                                  color: (_testOk ? ac.success : ac.danger)
                                      .withOpacity(0.45)),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(
                                    _testOk
                                        ? Icons.check_circle_outline
                                        : Icons.error_outline,
                                    size: 17,
                                    color: _testOk ? ac.success : ac.danger),
                                const SizedBox(width: MaoSpace.xs),
                                Expanded(
                                  child: Text(_testResult!,
                                      style: MaoType.captionStyle.copyWith(
                                          color:
                                              _testOk ? ac.success : ac.danger,
                                          height: 1.5)),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 14),

                        // Model
                        Row(
                          children: [
                            Text('模型名称',
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    fontWeight: FontWeight.w500,
                                    color: ac.textPrimary)),
                            const Spacer(),
                            // v1.28：从接口拉取模型列表供选择（第三方网关模型名各异，
                            // 手填易错；能拉取的供应商直接点选）
                            TextButton.icon(
                              onPressed: _modelsLoading ? null : _loadModels,
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: MaoSpace.xs, vertical: 2),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              icon: _modelsLoading
                                  ? const SizedBox(
                                      width: 13,
                                      height: 13,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2))
                                  : const Icon(Icons.list_alt_rounded,
                                      size: 15),
                              label: Text(_modelsLoading ? '拉取中…' : '选择模型',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.accent)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _modelController,
                          decoration: InputDecoration(
                            hintText: AppSettings.defaultModel,
                            border: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.small)),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12),
                          ),
                        ),
                        if (_modelsError != null) ...[
                          const SizedBox(height: MaoSpace.xs),
                          Text(_modelsError!,
                              style: MaoType.captionStyle
                                  .copyWith(color: ac.danger)),
                        ],
                        if (_modelOptions.isNotEmpty) ...[
                          const SizedBox(height: MaoSpace.sm),
                          // 模型选择：点击即填入（超过 12 个时缩略为可横向滚动）
                          Container(
                            constraints: const BoxConstraints(maxHeight: 168),
                            decoration: BoxDecoration(
                              color: ac.surface,
                              borderRadius: MaoRadius.smallBorder,
                              border: Border.all(
                                  color: ac.border, width: MaoShadow.hairline),
                            ),
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.all(MaoSpace.xs),
                              child: Wrap(
                                spacing: MaoSpace.xs,
                                runSpacing: MaoSpace.xs,
                                children: [
                                  for (final m in _modelOptions)
                                    InkWell(
                                      borderRadius:
                                          BorderRadius.circular(MaoRadius.pill),
                                      onTap: () => setState(() {
                                        _modelController.text = m;
                                        _testResult = null;
                                      }),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: MaoSpace.sm,
                                            vertical: MaoSpace.xxs + 1),
                                        decoration: BoxDecoration(
                                          color:
                                              _modelController.text.trim() == m
                                                  ? ac.accentSoft
                                                  : ac.surfaceAlt,
                                          borderRadius: BorderRadius.circular(
                                              MaoRadius.pill),
                                          border: Border.all(
                                            color:
                                                _modelController.text.trim() ==
                                                        m
                                                    ? ac.accent
                                                    : Colors.transparent,
                                          ),
                                        ),
                                        child: Text(m,
                                            style: MaoType.microStyle.copyWith(
                                              color: _modelController.text
                                                          .trim() ==
                                                      m
                                                  ? ac.accent
                                                  : ac.textSecondary,
                                              fontWeight: _modelController.text
                                                          .trim() ==
                                                      m
                                                  ? FontWeight.w600
                                                  : FontWeight.w400,
                                            )),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 14),

                        // v1.0.2 对齐里程碑：昵称（首页专属问候）
                        Text('你的昵称',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary)),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _nicknameController,
                          decoration: InputDecoration(
                            hintText: '设置后，首页会显示对你的专属问候。',
                            border: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.small)),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12),
                          ),
                          style: const TextStyle(fontSize: MaoType.body),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // v1.28 AI 回答风格：篇幅档位 + 关键词高亮开关
                  // 「先试一下吧，或者在设置里面加一个切换的开关」
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.auto_awesome,
                                color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('AI 回答风格',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                          ],
                        ),
                        const SizedBox(height: 12),

                        // 篇幅档位（三选一）
                        Text('回答详细程度',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary)),
                        const SizedBox(height: 8),
                        Row(
                          children: AnalysisDetail.values.map((d) {
                            final active = _detail == d;
                            return Expanded(
                              child: Padding(
                                padding: EdgeInsets.only(
                                    right: d == AnalysisDetail.values.last
                                        ? 0
                                        : 8),
                                child: GestureDetector(
                                  onTap: () => setState(() => _detail = d),
                                  child: AnimatedContainer(
                                    duration: MaoMotion.effective(
                                        context, MaoMotion.fast),
                                    curve: MaoMotion.standard,
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 10),
                                    decoration: BoxDecoration(
                                      color:
                                          active ? ac.accentSoft : ac.surface,
                                      borderRadius: BorderRadius.circular(
                                          MaoRadius.small),
                                      border: Border.all(
                                        color: active ? ac.accent : ac.border,
                                        width: active ? 1.4 : 1,
                                      ),
                                    ),
                                    child: Center(
                                      child: Text(d.label,
                                          style: TextStyle(
                                            fontSize: MaoType.body,
                                            color: active
                                                ? ac.accent
                                                : ac.textSecondary,
                                            fontWeight: active
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          )),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 6),
                        Text(_detail.hint,
                            style: TextStyle(
                                fontSize: MaoType.caption,
                                color: ac.textTertiary,
                                height: 1.4)),

                        const SizedBox(height: 14),
                        Divider(height: 1, color: ac.border),

                        // 关键词高亮开关
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          value: _keywordHighlight,
                          onChanged: (v) =>
                              setState(() => _keywordHighlight = v),
                          title: Text(
                              _keywordHighlight ? '关键词高亮已开启' : '关键词高亮已关闭',
                              style: TextStyle(
                                  fontSize: MaoType.h3, color: ac.textPrimary)),
                          subtitle: Text(
                            '开启后，AI 会用颜色标出决定答案的关键词和易错陷阱，一眼抓重点。',
                            style: TextStyle(
                                fontSize: MaoType.caption,
                                color: ac.textSecondary,
                                height: 1.4),
                          ),
                          secondary: Icon(
                            _keywordHighlight
                                ? Icons.format_color_text
                                : Icons.format_color_reset,
                            color:
                                _keywordHighlight ? ac.accent : ac.textTertiary,
                          ),
                        ),

                        const SizedBox(height: 14),
                        Divider(height: 1, color: ac.border),
                        const SizedBox(height: 14),

                        // 自定义 AI 解析提示词（留空使用官方默认）
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              '自定义 AI 解析提示词',
                              style: TextStyle(
                                fontSize: MaoType.body,
                                fontWeight: FontWeight.w500,
                                color: ac.textPrimary,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: _customPromptController.text
                                        .trim()
                                        .isEmpty
                                    ? ac.surface
                                    : ac.accentSoft,
                                borderRadius:
                                    BorderRadius.circular(MaoRadius.small),
                                border: Border.all(
                                  color: _customPromptController.text
                                          .trim()
                                          .isEmpty
                                      ? ac.border
                                      : ac.accent,
                                  width: MaoLine.width,
                                ),
                              ),
                              child: Text(
                                _customPromptController.text.trim().isEmpty
                                    ? '官方默认'
                                    : '自定义生效中',
                                style: MaoType.microStyle.copyWith(
                                  color: _customPromptController.text
                                          .trim()
                                          .isEmpty
                                      ? ac.textSecondary
                                      : ac.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (_customPromptController.text
                                .trim()
                                .isNotEmpty)
                              TextButton(
                                onPressed: () => setState(
                                    () => _customPromptController.clear()),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 6),
                                ),
                                child: Text(
                                  '恢复官方默认',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.accent),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _customPromptController,
                          maxLines: 5,
                          minLines: 3,
                          style: MaoType.captionStyle.copyWith(
                            color: ac.textPrimary,
                            height: 1.5,
                          ),
                          decoration: InputDecoration(
                            hintText:
                                '留空则使用官方默认「高等教育权威教辅风格」提示词。\n可写自己的讲解风格，也支持占位符：{{title}}、{{options}}、{{answer}}、{{subject}}、{{material}}。',
                            hintStyle: MaoType.microStyle.copyWith(
                              color: ac.textTertiary,
                              height: 1.5,
                            ),
                            filled: true,
                            fillColor: ac.surface,
                            contentPadding: const EdgeInsets.all(10),
                            border: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small),
                              borderSide: BorderSide(color: ac.border),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small),
                              borderSide: BorderSide(color: ac.border),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(MaoRadius.small),
                              borderSide:
                                  BorderSide(color: ac.accent, width: 1.4),
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '仅对新生成或重新生成的 AI 解析生效，不会改动已缓存的历史解析。',
                          style: MaoType.microStyle
                              .copyWith(color: ac.textTertiary),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // 独立视觉模型配置（多模态作答判分：可选「先识图转写，再交主模型判分」）
                  MJSurface(
                    padding: const EdgeInsets.all(MaoSpace.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.document_scanner_outlined,
                                color: ac.info, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '独立视觉模型（多模态识图）',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: MaoType.h3,
                                  color: ac.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            _useIndependentVision ? '已启用独立视觉模型' : '使用主模型多模态能力',
                            style: TextStyle(
                              fontSize: MaoType.body,
                              fontWeight: FontWeight.w500,
                              color: ac.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            _useIndependentVision
                                ? '开启后，图片先由独立视觉模型纯视觉转写为文本/LaTeX，再交给主模型判分'
                                : '关闭时直接使用上方主模型的多模态能力识图并判分',
                            style: MaoType.captionStyle
                                .copyWith(color: ac.textSecondary),
                          ),
                          value: _useIndependentVision,
                          onChanged: (v) =>
                              setState(() => _useIndependentVision = v),
                        ),
                        MJCollapse(
                          expanded: _useIndependentVision,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  for (final p in kVisionPresets)
                                    MJChip(
                                      dense: true,
                                      label: p.name,
                                      selected: _isVisionPresetActive(p),
                                      onTap: () => _applyVisionPreset(p),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              TextField(
                                controller: _visionEndpointController,
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    color: ac.textPrimary),
                                decoration: InputDecoration(
                                  labelText: '视觉接口地址',
                                  hintText: '留空则复用上方主接口地址',
                                  border: OutlineInputBorder(
                                    borderRadius:
                                        BorderRadius.circular(MaoRadius.small),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: _visionApiKeyController,
                                obscureText: _obscureVisionKey,
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    color: ac.textPrimary),
                                decoration: InputDecoration(
                                  labelText: '视觉 API Key',
                                  hintText: '留空则复用上方主 API Key',
                                  suffixIcon: IconButton(
                                    icon: Icon(
                                      _obscureVisionKey
                                          ? Icons.visibility_outlined
                                          : Icons.visibility_off_outlined,
                                      size: 18,
                                    ),
                                    onPressed: () => setState(() =>
                                        _obscureVisionKey = !_obscureVisionKey),
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius:
                                        BorderRadius.circular(MaoRadius.small),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: _visionModelController,
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    color: ac.textPrimary),
                                decoration: InputDecoration(
                                  labelText: '视觉模型名称',
                                  hintText: '如 qwen-vl-plus / glm-4v-flash',
                                  border: OutlineInputBorder(
                                    borderRadius:
                                        BorderRadius.circular(MaoRadius.small),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: MJButton(
                                  label:
                                      _visionTesting ? '测试中…' : '测试视觉连接',
                                  kind: MJButtonKind.secondary,
                                  dense: true,
                                  icon: Icons.wifi_tethering,
                                  onPressed: _visionTesting
                                      ? null
                                      : _testVisionConnection,
                                ),
                              ),
                              if (_visionTestResult != null) ...[
                                const SizedBox(height: 8),
                                Text(
                                  _visionTestResult!,
                                  style: MaoType.captionStyle.copyWith(
                                    color: _visionTestOk
                                        ? ac.success
                                        : ac.danger,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // 保存按钮
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: _saving
                          ? null
                          : () async {
                              setState(() => _saving = true);
                              final curSettings =
                                  context.read<AppState>().settings;
                              final customOcrEp =
                                  _onlineOcrEndpointCtrl.text.trim();
                              if (curSettings.onlineOcrEnabled &&
                                  curSettings.onlineOcrProvider ==
                                      OnlineOcrProvider.custom &&
                                  customOcrEp.isNotEmpty &&
                                  !ApiEndpoint.isSafeEndpoint(customOcrEp)) {
                                setState(() => _saving = false);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                        '自定义解析地址不安全或格式无效（仅支持 HTTPS 或本机回环地址）'),
                                  ),
                                );
                                return;
                              }
                              final newSettings = curSettings.copyWith(
                                        apiKey: _apiKeyController.text.trim(),
                                        apiEndpoint: _endpointController.text
                                                .trim()
                                                .isEmpty
                                            ? AppSettings.defaultApiEndpoint
                                            : _endpointController.text.trim(),
                                        model: _modelController.text
                                                .trim()
                                                .isEmpty
                                            ? AppSettings.defaultModel
                                            : _modelController.text.trim(),
                                        nickname:
                                            _nicknameController.text.trim(),
                                        deepseekOfficialKey:
                                            curSettings.onlineOcrEnabled
                                                ? _dsOfficialKeyCtrl.text.trim()
                                                : curSettings
                                                    .deepseekOfficialKey,
                                        onlineOcrEndpoint: curSettings
                                                    .onlineOcrEnabled &&
                                                curSettings.onlineOcrProvider ==
                                                    OnlineOcrProvider.custom
                                            ? customOcrEp
                                            : curSettings.onlineOcrEndpoint,
                                        analysisDetail: _detail,
                                        keywordHighlight: _keywordHighlight,
                                        customAnalysisPrompt:
                                            _customPromptController.text.trim(),
                                        useIndependentVisionModel:
                                            _useIndependentVision,
                                        visionApiEndpoint:
                                            _visionEndpointController.text
                                                .trim(),
                                        visionApiKey:
                                            _visionApiKeyController.text.trim(),
                                        visionModel:
                                            _visionModelController.text.trim(),
                                        multimodalGradeTiming:
                                            _multimodalTiming,
                                      );
                              // v1.0.2 修复：等待保存完成再提示/返回（此前 fire-and-forget）
                              // 先同步取 messenger / navigator，避免 await 之后跨异步使用 context
                              final messenger = ScaffoldMessenger.of(context);
                              final nav = Navigator.of(context);
                              final route = ModalRoute.of(context);
                              try {
                                await context
                                    .read<AppState>()
                                    .updateSettings(newSettings);
                                if (!mounted) return;
                                messenger.showSnackBar(
                                  SnackBar(
                                    content: const Text('设置已保存'),
                                    backgroundColor: ac.accent,
                                  ),
                                );
                                if (route == null || route.isCurrent) {
                                  nav.pop();
                                }
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                      child: Text(_saving ? '保存中...' : '保存设置',
                          style: const TextStyle(fontSize: MaoType.h3)),
                    ),
                  ),

                  const SizedBox(height: 24),
                  ],

                  if (needAdvanced) ...[
                  // v1.0.2 对齐里程碑：为剩余题目打标签
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.sell_outlined,
                                color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text('为剩余题目打标签',
                                  style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: MaoType.h3,
                                      color: ac.textPrimary)),
                            ),
                            if (_untaggedCount > 0)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 2),
                                decoration: BoxDecoration(
                                  color: ac.danger.withOpacity(0.12),
                                  borderRadius:
                                      BorderRadius.circular(MaoRadius.small),
                                ),
                                child: Text('$_untaggedCount 题未打标签',
                                    style: TextStyle(
                                        fontSize: MaoType.caption,
                                        color: ac.danger)),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        // v1.0.2 对齐里程碑：打标签用途说明（覆盖全库，含模板导入题）
                        Text(
                          '按知识点统计题目分布、错题本按章节分组；模板导入的题也在此补齐。',
                          style: TextStyle(
                              fontSize: MaoType.body,
                              color: ac.textSecondary,
                              height: 1.4),
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.tonalIcon(
                            icon: const Icon(Icons.auto_awesome, size: 16),
                            label: Text(
                                _untaggedCount > 0 ? '开始打标签' : '暂无未打标签题目',
                                style: const TextStyle(fontSize: MaoType.body)),
                            onPressed: (_untaggedCount > 0 &&
                                    context
                                        .read<AppState>()
                                        .settings
                                        .isConfigured)
                                ? () => _startTagging()
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // 音效开关
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.music_note, color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('音效',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text('答对/答错时播放提示音',
                            style: TextStyle(
                                fontSize: MaoType.body,
                                color: ac.textSecondary)),
                        const SizedBox(height: 8),
                        Consumer<AppState>(
                          builder: (context, appState, _) => Column(
                            children: [
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                    appState.settings.soundEnabled
                                        ? '音效已开启'
                                        : '音效已关闭',
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        color: ac.textPrimary)),
                                value: appState.settings.soundEnabled,
                                onChanged: (v) {
                                  appState.updateSettings(appState.settings
                                      .copyWith(soundEnabled: v));
                                },
                              ),
                              // 刷题跳题与本地解析控制（可折叠总开关组）
                              Theme(
                                data: Theme.of(context)
                                    .copyWith(dividerColor: Colors.transparent),
                                child: ExpansionTile(
                                  tilePadding: EdgeInsets.zero,
                                  childrenPadding:
                                      const EdgeInsets.only(left: 8, bottom: 4),
                                  leading: Icon(
                                    Icons.tune_rounded,
                                    color: ac.accent,
                                  ),
                                  title: Text(
                                    '刷题跳题与解析行为',
                                    style: TextStyle(
                                      fontSize: MaoType.body,
                                      fontWeight: FontWeight.w600,
                                      color: ac.textPrimary,
                                    ),
                                  ),
                                  subtitle: Text(
                                    '${appState.settings.autoAdvanceOnCorrect ? '答对自动跳题' : '答对停留本题'} · '
                                    '${appState.settings.autoShowLocalAnalysis ? '自动展示本地解析' : '手动点开本地解析'} · '
                                    '多模态${appState.settings.multimodalGradeTiming.label}',
                                    style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.textSecondary,
                                    ),
                                  ),
                                  children: [
                                    SwitchListTile(
                                      contentPadding: EdgeInsets.zero,
                                      title: Text(
                                        appState.settings.autoAdvanceOnCorrect
                                            ? '答对后自动跳下一题'
                                            : '已关闭答对自动跳题',
                                        style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textPrimary,
                                        ),
                                      ),
                                      subtitle: Text(
                                        '关闭后答对不会自动切题，方便停留看解析或记笔记',
                                        style: TextStyle(
                                          fontSize: MaoType.caption,
                                          color: ac.textSecondary,
                                        ),
                                      ),
                                      value: appState
                                          .settings.autoAdvanceOnCorrect,
                                      onChanged: (v) {
                                        appState.updateSettings(
                                          appState.settings.copyWith(
                                            autoAdvanceOnCorrect: v,
                                          ),
                                        );
                                      },
                                    ),
                                    SwitchListTile(
                                      contentPadding: EdgeInsets.zero,
                                      title: Text(
                                        appState.settings.autoShowLocalAnalysis
                                            ? '答题后自动展示本地解析'
                                            : '自动展示本地解析已关闭',
                                        style: TextStyle(
                                          fontSize: MaoType.body,
                                          color: ac.textPrimary,
                                        ),
                                      ),
                                      subtitle: Text(
                                        '开启后，只要题库自带本地解析就自动展开（独立于 AI 解析，不消耗额度）',
                                        style: TextStyle(
                                          fontSize: MaoType.caption,
                                          color: ac.textSecondary,
                                        ),
                                      ),
                                      value: appState
                                          .settings.autoShowLocalAnalysis,
                                      onChanged: (v) {
                                        appState.updateSettings(
                                          appState.settings.copyWith(
                                            autoShowLocalAnalysis: v,
                                          ),
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 6),
                                    Divider(height: 1, color: ac.border),
                                    const SizedBox(height: 10),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        '多模态判分时机',
                                        style: TextStyle(
                                          fontSize: MaoType.body,
                                          fontWeight: FontWeight.w500,
                                          color: ac.textPrimary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: SingleChildScrollView(
                                        scrollDirection: Axis.horizontal,
                                        child: MJSegmentedControl<
                                            MultimodalGradeTiming>(
                                          dense: true,
                                          value: appState
                                              .settings.multimodalGradeTiming,
                                          segments: const [
                                            (
                                              MultimodalGradeTiming.instant,
                                              '即时判分'
                                            ),
                                            (
                                              MultimodalGradeTiming.onSummary,
                                              '结算统一判分'
                                            ),
                                          ],
                                          onChanged: (v) {
                                            setState(
                                                () => _multimodalTiming = v);
                                            appState.updateSettings(
                                              appState.settings.copyWith(
                                                multimodalGradeTiming: v,
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        appState
                                            .settings.multimodalGradeTiming.hint,
                                        style: TextStyle(
                                          fontSize: MaoType.caption,
                                          color: ac.textSecondary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                ),
                              ),
                              // 老吴模式（2026-10-09 用户需求）：开启后点首页/我的页的
                              // Logo 不再弹语录，改放一段音频
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                    appState.settings.laoWuMode
                                        ? '老吴模式已开启'
                                        : '老吴模式已关闭',
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        color: ac.textPrimary)),
                                subtitle: Text('开启后点猫卷 Logo 不弹语录、改放一段音频',
                                    style: TextStyle(
                                        fontSize: MaoType.caption,
                                        color: ac.textSecondary)),
                                value: appState.settings.laoWuMode,
                                onChanged: (v) {
                                  appState.updateSettings(
                                      appState.settings.copyWith(laoWuMode: v));
                                },
                              ),
                              // F2 导入校对：导入完成后 AI 自动检查可疑题
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                    appState.settings.importProofread
                                        ? '导入校对已开启'
                                        : '导入校对已关闭',
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        color: ac.textPrimary)),
                                subtitle: Text(
                                    '开启后，导入题库时 AI 会自动检测答案异常、格式错误等问题，并提示你确认修复。',
                                    style: TextStyle(
                                        fontSize: MaoType.caption,
                                        color: ac.textSecondary)),
                                secondary: Icon(
                                  appState.settings.importProofread
                                      ? Icons.spellcheck
                                      : Icons.spellcheck_outlined,
                                  color: appState.settings.importProofread
                                      ? ac.accent
                                      : ac.textTertiary,
                                ),
                                value: appState.settings.importProofread,
                                onChanged: (v) {
                                  appState.updateSettings(appState.settings
                                      .copyWith(importProofread: v));
                                },
                              ),
                              // F6 在线解析：多通道云端文件解析 / OCR
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                    appState.settings.onlineOcrEnabled
                                        ? '在线解析已开启'
                                        : '在线解析已关闭',
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        color: ac.textPrimary)),
                                subtitle: Text(
                                    '使用云端文件解析 / OCR 通道提取 PDF/DOCX 正文（含扫描件），关闭时走本地解析（保留题目配图）。',
                                    style: TextStyle(
                                        fontSize: MaoType.caption,
                                        color: ac.textSecondary)),
                                secondary: Icon(
                                  appState.settings.onlineOcrEnabled
                                      ? Icons.cloud_done
                                      : Icons.cloud_off,
                                  color: appState.settings.onlineOcrEnabled
                                      ? ac.accent
                                      : ac.textTertiary,
                                ),
                                value: appState.settings.onlineOcrEnabled,
                                onChanged: (v) {
                                  appState.updateSettings(appState.settings
                                      .copyWith(onlineOcrEnabled: v));
                                },
                              ),
                              MJCollapse(
                                expanded: appState.settings.onlineOcrEnabled,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                      left: 4, right: 4, bottom: 12),
                                  child: Builder(
                                    builder: (ctx) {
                                      final s = appState.settings;
                                      final provider = s.onlineOcrProvider;
                                      final effectiveHint = s
                                              .canReuseMainKeyForOnlineOcr
                                          ? '留空将自动复用主 API Key'
                                          : '填写 ${provider.label} 的 API Key';
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          const SizedBox(height: 6),
                                          Wrap(
                                            spacing: 6,
                                            runSpacing: 6,
                                            children: [
                                              for (final p
                                                  in OnlineOcrProvider.values)
                                                MJChip(
                                                  dense: true,
                                                  label: p.label,
                                                  selected: provider == p,
                                                  onTap: () {
                                                    if (p == provider) return;
                                                    // 切换在线解析通道时清空旧专用 Key 并作废在途测试，防止旧密钥被带到第三方 custom 通道
                                                    setState(() {
                                                      _onlineOcrTestSeq++;
                                                      _onlineOcrTesting = false;
                                                      _onlineOcrTestResult =
                                                          null;
                                                      _dsOfficialKeyCtrl
                                                          .clear();
                                                    });
                                                    appState.updateSettings(
                                                      s.copyWith(
                                                        onlineOcrProvider: p,
                                                        deepseekOfficialKey: '',
                                                      ),
                                                    );
                                                    _refreshDirty();
                                                  },
                                                ),
                                            ],
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            provider.hint,
                                            style: MaoType.captionStyle
                                                .copyWith(
                                                    color: ac.textSecondary),
                                          ),
                                          if (provider ==
                                              OnlineOcrProvider.custom) ...[
                                            const SizedBox(height: 10),
                                            TextField(
                                              key: const ValueKey(
                                                  'online-ocr-endpoint-field'),
                                              controller:
                                                  _onlineOcrEndpointCtrl,
                                              style: TextStyle(
                                                fontSize: MaoType.body,
                                                color: ac.textPrimary,
                                              ),
                                              decoration: InputDecoration(
                                                labelText: '自定义解析基址',
                                                hintText:
                                                    '如 https://example.com/v1',
                                                border: OutlineInputBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          MaoRadius.control),
                                                ),
                                                isDense: true,
                                              ),
                                            ),
                                          ],
                                          const SizedBox(height: 10),
                                          TextField(
                                            key: const ValueKey(
                                                'online-ocr-key-field'),
                                            controller: _dsOfficialKeyCtrl,
                                            obscureText: _obscureOnlineOcrKey,
                                            decoration: InputDecoration(
                                              labelText: '在线解析 API Key',
                                              hintText: effectiveHint,
                                              border: OutlineInputBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          MaoRadius.control)),
                                              isDense: true,
                                              suffixIcon: IconButton(
                                                icon: Icon(
                                                  _obscureOnlineOcrKey
                                                      ? Icons
                                                          .visibility_outlined
                                                      : Icons
                                                          .visibility_off_outlined,
                                                  size: 18,
                                                ),
                                                tooltip: _obscureOnlineOcrKey
                                                    ? '显示密钥'
                                                    : '隐藏密钥',
                                                onPressed: () => setState(() =>
                                                    _obscureOnlineOcrKey =
                                                        !_obscureOnlineOcrKey),
                                              ),
                                            ),
                                            style: TextStyle(
                                              fontSize: MaoType.body,
                                              color: ac.textPrimary,
                                            ),
                                            onSubmitted: (_) =>
                                                _saveOnlineOcrConfig(
                                                    appState, ctx),
                                          ),
                                          if (!s.isOnlineOcrReady) ...[
                                            const SizedBox(height: 8),
                                            Text(
                                              '当前未填写有效密钥或地址，导入文档时将自动回退本地解析',
                                              style: MaoType.microStyle
                                                  .copyWith(color: ac.warning),
                                            ),
                                          ],
                                          const SizedBox(height: 10),
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 8,
                                            children: [
                                              MJButton(
                                                label: '保存解析配置',
                                                dense: true,
                                                icon: Icons.save_outlined,
                                                onPressed: () =>
                                                    _saveOnlineOcrConfig(
                                                        appState, ctx),
                                              ),
                                              MJButton(
                                                label: _onlineOcrTesting
                                                    ? '测试中…'
                                                    : '测试在线解析',
                                                kind: MJButtonKind.secondary,
                                                dense: true,
                                                icon: Icons.wifi_tethering,
                                                onPressed: _onlineOcrTesting
                                                    ? null
                                                    : () =>
                                                        _testOnlineOcrConnection(
                                                            appState),
                                              ),
                                            ],
                                          ),
                                          if (_onlineOcrTestResult != null) ...[
                                            const SizedBox(height: 8),
                                            Text(
                                              _onlineOcrTestResult!,
                                              style:
                                                  MaoType.captionStyle.copyWith(
                                                color: _onlineOcrTestOk
                                                    ? ac.success
                                                    : ac.danger,
                                              ),
                                            ),
                                          ],
                                        ],
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),
                  ],

                  if (needSync) ...[
                  // 局域网同步（v11：纯本地、无云端，同一局域网设备间同步）
                  Consumer2<AppState, SyncEngine>(
                    builder: (context, appState, sync, _) {
                      final syncSettings = appState.settings;
                      final displayName = syncSettings.deviceName.isEmpty
                          ? DeviceService.instance.defaultDeviceName
                          : syncSettings.deviceName;
                      return Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: ac.surfaceAlt,
                          borderRadius:
                              BorderRadius.circular(MaoRadius.control),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.sync, color: ac.accent, size: 20),
                                const SizedBox(width: 8),
                                Text('局域网同步',
                                    style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: MaoType.h3,
                                        color: ac.textPrimary)),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '同一局域网内的设备自动发现并同步题库、刷题记录、错题与批注，'
                              '纯本地传输、无云端。批注按设备各自保留，刷题页只显示本机批注。'
                              '若发现不了设备：确认双方接同一 Wi-Fi、对端应用在前台，'
                              'Windows 首次运行需在防火墙弹窗中允许本应用联网。',
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary,
                                  height: 1.4),
                            ),
                            const SizedBox(height: 8),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                  syncSettings.autoSync ? '自动同步已开启' : '自动同步已关闭',
                                  style: TextStyle(
                                      fontSize: MaoType.body,
                                      color: ac.textPrimary)),
                              subtitle: Text(
                                  '开启后接入同一局域网自动发现并同步；'
                                  '关闭时设备仍可互相发现，用「立即同步」手动触发',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.textSecondary)),
                              value: syncSettings.autoSync,
                              onChanged: _syncChanging ? null : _changeAutoSync,
                            ),
                            if (_syncChanging) const Text('正在应用同步设置…'),
                            if (_syncError != null)
                              Text(_syncError!,
                                  style: TextStyle(color: ac.danger)),
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              leading:
                                  const Icon(Icons.devices_other, size: 20),
                              title: Text('设备名：$displayName',
                                  style:
                                      const TextStyle(fontSize: MaoType.body)),
                              trailing: const Icon(Icons.edit, size: 18),
                              onTap: () => _editDeviceName(displayName),
                            ),
                            const Divider(height: 24),
                            // ── 识别码（2026-10-08）──
                            // 用户要求：识别码分两种——短数字临时码（位数见
                            // SyncCode.tempCodeLength，不在这里写死）用于临时分享；
                            // 长字符串由设备码派生，可复制/生成二维码，另一台设备
                            // 扫码或输入后才能与本机同步。避免同步到不想同步的设备。
                            Text('识别码',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.body,
                                    color: ac.textPrimary)),
                            const SizedBox(height: 4),
                            Text(
                              '同步前双方要核对识别码：没有识别码的设备连不上本机，'
                              '本机也不会把数据推给它。识别码只在局域网内校验，'
                              '传输仍是明文，它用来防误连、不是加密。',
                              style: TextStyle(
                                  fontSize: MaoType.caption,
                                  color: ac.textSecondary,
                                  height: 1.4),
                            ),
                            const SizedBox(height: 8),
                            // 设备码（长期）
                            Row(
                              children: [
                                Expanded(
                                  child: SelectableText(
                                    sync.deviceCode.isEmpty
                                        ? '正在生成…'
                                        : SyncCode.formatDeviceCode(
                                            sync.deviceCode),
                                    style: TextStyle(
                                        fontSize: MaoType.body,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: 1.2,
                                        color: ac.textPrimary),
                                  ),
                                ),
                                IconButton(
                                  tooltip: '复制本机识别码',
                                  icon: const Icon(Icons.copy, size: 18),
                                  onPressed: sync.deviceCode.isEmpty
                                      ? null
                                      : () async {
                                          await Clipboard.setData(ClipboardData(
                                              text: sync.deviceCode));
                                          if (!context.mounted) return;
                                          ScaffoldMessenger.of(context)
                                              .showSnackBar(const SnackBar(
                                                  content: Text('本机识别码已复制')));
                                        },
                                ),
                                IconButton(
                                  tooltip: '显示配对二维码',
                                  icon: const Icon(Icons.qr_code_2, size: 20),
                                  onPressed: sync.deviceCode.isEmpty
                                      ? null
                                      : () => _showPairQr(sync),
                                ),
                              ],
                            ),
                            Text('本机识别码（长期有效，交给要同步的设备）',
                                style: TextStyle(
                                    fontSize: MaoType.caption,
                                    color: ac.textSecondary)),
                            const SizedBox(height: 8),
                            // 临时码（位数 SyncCode.tempCodeLength，有效期
                            // SyncCode.tempCodeTtl；两处都引用常量，不写死数字）
                            if (sync.tempCodeAlive)
                              Row(
                                children: [
                                  Flexible(
                                    flex: 2,
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        sync.tempCode,
                                        style: TextStyle(
                                            fontSize: 22,
                                            fontWeight: FontWeight.bold,
                                            letterSpacing: 4,
                                            color: ac.accent),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: _TempCodeCountdown(
                                      expiry: sync.tempExpiry,
                                      style: TextStyle(
                                          fontSize: MaoType.caption,
                                          color: ac.textSecondary),
                                      onExpired: () {
                                        if (mounted) setState(() {});
                                      },
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: sync.clearTempCode,
                                    child: const Text('作废'),
                                  ),
                                ],
                              )
                            else
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton.icon(
                                  onPressed: sync.generateTempCode,
                                  icon: const Icon(Icons.pin, size: 18),
                                  // 位数与有效期都取自 SyncCode（单一来源）——这里曾写死
                                  // 「6 位」，t4 把长度提到 8 位后文案就失真了
                                  label: Text('生成 ${SyncCode.tempCodeLength} 位'
                                      '临时码（${SyncCode.tempCodeTtl.inMinutes} 分钟有效）'),
                                ),
                              ),
                            // 对端码输入（窄屏换行，保证输入框完整宽度不被按钮挤压）
                            Builder(builder: (context) {
                              final peerField = TextField(
                                controller: _peerCodeController,
                                decoration: InputDecoration(
                                  isDense: true,
                                  labelText: '对端识别码',
                                  hintText: '粘贴长码或输入 '
                                      '${SyncCode.tempCodeLength} 位临时码',
                                  helperText: sync.paired
                                      ? '已配对：${sync.peerCode.length > 8 ? '${sync.peerCode.substring(0, 8)}…' : sync.peerCode}'
                                      : '未配对，不会自动同步',
                                ),
                              );
                              final peerActions = Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  IconButton.filledTonal(
                                    tooltip: '扫码配对',
                                    icon: const Icon(Icons.qr_code_scanner,
                                        size: 20),
                                    onPressed: () => _scanToPair(sync),
                                  ),
                                  FilledButton(
                                    onPressed: () {
                                      sync.applyPeerCode(
                                          _peerCodeController.text);
                                      _peerCodeController.clear();
                                    },
                                    child: const Text('配对'),
                                  ),
                                  if (sync.paired)
                                    IconButton(
                                      tooltip: '解除配对',
                                      icon:
                                          const Icon(Icons.link_off, size: 18),
                                      onPressed: () {
                                        sync.applyPeerCode('');
                                        _peerCodeController.clear();
                                      },
                                    ),
                                ],
                              );
                              if (MediaQuery.sizeOf(context).width < 420) {
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    peerField,
                                    const SizedBox(height: 6),
                                    peerActions,
                                  ],
                                );
                              }
                              return Row(
                                children: [
                                  Expanded(child: peerField),
                                  const SizedBox(width: 8),
                                  peerActions,
                                ],
                              );
                            }),
                            const SizedBox(height: 8),
                            // 手动直连地址（UDP 发现被校园网/AP 隔离拦掉时的兜底）
                            Builder(builder: (context) {
                              final directField = TextField(
                                controller: _directAddrController,
                                decoration: InputDecoration(
                                  isDense: true,
                                  labelText: '对端直连地址（可选）',
                                  hintText: '例：192.168.1.8:51630',
                                  helperText: sync.directAddressLabel != null
                                      ? '当前直连：${sync.directAddressLabel}'
                                      : '发现 0 台设备时可填对端二维码里显示的 IP:端口',
                                ),
                              );
                              final directActions = Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  OutlinedButton(
                                    onPressed: () {
                                      final err = sync.setDirectAddress(
                                          _directAddrController.text);
                                      if (err != null) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                                SnackBar(content: Text(err)));
                                      } else {
                                        _directAddrController.clear();
                                      }
                                    },
                                    child: const Text('设定'),
                                  ),
                                  if (sync.hasDirectPeer)
                                    IconButton(
                                      tooltip: '清除直连地址',
                                      icon: const Icon(Icons.close, size: 18),
                                      onPressed: () {
                                        sync.setDirectAddress('');
                                        _directAddrController.clear();
                                      },
                                    ),
                                ],
                              );
                              if (MediaQuery.sizeOf(context).width < 420) {
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    directField,
                                    const SizedBox(height: 6),
                                    directActions,
                                  ],
                                );
                              }
                              return Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(child: directField),
                                  const SizedBox(width: 8),
                                  directActions,
                                ],
                              );
                            }),
                            const SizedBox(height: 4),
                            // 同步范围：整库 / 仅题库
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              title: Text('只同步题库（分享给别人用）',
                                  style: TextStyle(
                                      fontSize: MaoType.body,
                                      color: ac.textPrimary)),
                              subtitle: Text(
                                  '开启后只发题库与题目，不带刷题记录、错题与批注；'
                                  '适合把题库分享给同学',
                                  style: TextStyle(
                                      fontSize: MaoType.caption,
                                      color: ac.textSecondary)),
                              value: sync.banksOnly,
                              onChanged: sync.applyBanksOnly,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              sync.syncing
                                  ? '同步中...'
                                  : '已发现 ${sync.peers.length} 台设备'
                                      '${sync.lastSyncAt != null ? ' · 上次同步 ${_fmtTime(sync.lastSyncAt)}' : ''}'
                                      '${sync.statusMessage.isNotEmpty ? '\n${sync.statusMessage}' : ''}',
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary,
                                  height: 1.5),
                            ),
                            const SizedBox(height: 12),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.tonalIcon(
                                icon: sync.syncing
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2))
                                    : const Icon(Icons.sync, size: 16),
                                label: Text(sync.syncing ? '同步中...' : '立即同步',
                                    style: const TextStyle(
                                        fontSize: MaoType.body)),
                                onPressed: sync.syncing ? null : _syncNow,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),

                  const SizedBox(height: 16),

                  // 假期模式（v1.0.2）
                  Consumer<AppState>(
                    builder: (context, appState, _) {
                      final now = DateTime.now();
                      return Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: ac.surfaceAlt,
                          borderRadius:
                              BorderRadius.circular(MaoRadius.control),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.beach_access,
                                    color: ac.danger, size: 20),
                                const SizedBox(width: 8),
                                Text('寒暑假模式',
                                    style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: MaoType.h3,
                                        color: ac.textPrimary)),
                              ],
                            ),
                            const SizedBox(height: 8),
                            // v1.0.2 对齐里程碑：寒暑假模式说明文案
                            Text(
                              '作用：开启后暂停每日提醒、错题 FSRS 复习与答题练习，本周战绩日历自动标注假期区间；连击冻结，假期不刷题也不断卡。',
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary,
                                  height: 1.4),
                            ),
                            // v1.0.2 修复：提示默认区间为当前自然月，需按实际假期调整
                            Text(
                              '默认区间为当前自然月，请开启后按实际假期调整起止日期。',
                              style: TextStyle(
                                  fontSize: MaoType.caption,
                                  color: ac.textSecondary.withOpacity(0.8)),
                            ),
                            const SizedBox(height: 8),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                  appState.vacationModeEnabled ? '已开启' : '已关闭',
                                  style: TextStyle(
                                      fontSize: MaoType.body,
                                      color: ac.textPrimary)),
                              value: appState.vacationModeEnabled,
                              onChanged: (v) async {
                                final now = DateTime.now();
                                final start = appState.vacationStartDate ??
                                    DateTime(now.year, now.month, 1);
                                final end = appState.vacationEndDate ??
                                    DateTime(now.year, now.month + 1, 0);
                                await appState.setVacationMode(
                                    enabled: v, start: start, end: end);
                                // v1.0.2: 假期切换同步提醒启停
                                await ReminderService.instance.syncSchedule();
                              },
                            ),
                            if (appState.vacationModeEnabled) ...[
                              // 起止日期联动：选开始上限=结束日，选结束下限=开始日。
                              // v1.0.2 设计审查修复：选择范围收窄为前后 1 年
                              // （此前 2000~2100 可产生 3.6 万个假期日期）
                              Row(
                                children: [
                                  Expanded(
                                    child: _DateField(
                                      // v1.0.2 对齐里程碑：选择假期开始日期
                                      label: '选择假期开始日期',
                                      value: appState.vacationStartDate,
                                      firstDate: DateTime(
                                          now.year - 1, now.month, now.day),
                                      lastDate: appState.vacationEndDate ??
                                          DateTime(
                                              now.year + 1, now.month, now.day),
                                      onChanged: (d) async {
                                        await appState.setVacationMode(
                                            enabled: true,
                                            start: d,
                                            end: appState.vacationEndDate);
                                        await ReminderService.instance
                                            .syncSchedule();
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: _DateField(
                                      // v1.0.2 对齐里程碑：选择假期结束日期
                                      label: '选择假期结束日期',
                                      value: appState.vacationEndDate,
                                      firstDate: appState.vacationStartDate ??
                                          DateTime(
                                              now.year - 1, now.month, now.day),
                                      lastDate: DateTime(
                                          now.year + 1, now.month, now.day),
                                      onChanged: (d) async {
                                        await appState.setVacationMode(
                                            enabled: true,
                                            start: appState.vacationStartDate,
                                            end: d);
                                        await ReminderService.instance
                                            .syncSchedule();
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),

                  const SizedBox(height: 16),

                  // 每日提醒（v1.0.2）
                  Consumer<AppState>(
                    builder: (context, appState, _) => Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: ac.surfaceAlt,
                        borderRadius: BorderRadius.circular(MaoRadius.control),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.notifications_outlined,
                                  color: ac.accent, size: 20),
                              const SizedBox(width: 8),
                              // v1.0.2 对齐里程碑：提醒与复习
                              Text('提醒与复习',
                                  style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: MaoType.h3,
                                      color: ac.textPrimary)),
                            ],
                          ),
                          const SizedBox(height: 8),
                          // v1.0.2 对齐里程碑：到点会提醒你刷题打卡，保持连胜
                          Text('到点会提醒你刷题打卡，保持连胜',
                              style: TextStyle(
                                  fontSize: MaoType.body,
                                  color: ac.textSecondary)),
                          const SizedBox(height: 8),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            key: const ValueKey('settings-reminder-switch'),
                            title: Text(
                                _notificationGranted == null
                                    ? '正在检查通知权限…'
                                    : appState.reminderEnabled &&
                                            _notificationGranted!
                                        ? '已开启'
                                        : '已关闭',
                                style: TextStyle(
                                    fontSize: MaoType.body,
                                    color: ac.textPrimary)),
                            value: appState.reminderEnabled &&
                                _notificationGranted == true,
                            onChanged: _reminderChanging ||
                                    _notificationGranted == null
                                ? null
                                : _changeReminder,
                          ),
                          if (_reminderChanging) const Text('正在应用提醒设置…'),
                          if (_reminderError != null)
                            Text(_reminderError!,
                                style: TextStyle(color: ac.danger)),
                          if (_notificationGranted == false &&
                              _reminderError == null)
                            const Text('通知权限未开启，提醒不可用。请到系统设置允许通知权限。'),
                          if (appState.reminderEnabled &&
                              _notificationGranted == true)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              leading: const Icon(Icons.schedule, size: 20),
                              title: Text(
                                '提醒时间：${_fmtTime(appState.reminderTime)}',
                                style: const TextStyle(fontSize: MaoType.body),
                              ),
                              trailing: const Icon(Icons.edit, size: 18),
                              onTap: () async {
                                final now = DateTime.now();
                                final current = appState.reminderTime ??
                                    DateTime(now.year, now.month, now.day, 20);
                                final picked = await showTimePicker(
                                  context: context,
                                  initialTime: TimeOfDay.fromDateTime(current),
                                );
                                if (picked != null) {
                                  await appState.setReminderSettings(
                                      enabled: true,
                                      time: DateTime(
                                          current.year,
                                          current.month,
                                          current.day,
                                          picked.hour,
                                          picked.minute));
                                  await ReminderService.instance.syncSchedule();
                                }
                              },
                            ),
                          const SizedBox(height: 4),
                          // v1.0.2 对齐里程碑：测试通知
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              icon: const Icon(Icons.notifications_active,
                                  size: 16),
                              label: const Text('发送测试通知',
                                  style: TextStyle(fontSize: MaoType.body)),
                              onPressed: () async {
                                // 先同步取 messenger，避免 await 之后跨异步使用 context
                                final messenger = ScaffoldMessenger.of(context);
                                // v1.0.2 修复：Android 13+ 先请求通知权限，再发测试通知
                                await ReminderService.instance
                                    .requestNotificationPermission();
                                final sent = await ReminderService.instance
                                    .sendTestNotification();
                                if (!mounted) return;
                                messenger.showSnackBar(
                                  SnackBar(
                                      content: Text(sent
                                          ? '测试通知已发送，下拉通知栏查看'
                                          // v1.0.2 设计审查修复：按真实原因提示
                                          : (Platform.isAndroid
                                              ? '通知权限未开启，请到系统设置允许通知权限'
                                              : '当前平台不支持发送测试通知'))),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 16),
                  ],

                  if (needAdvanced) ...[
                  // v1.0.2 设计审查修复（简化保活）：移除无障碍保活
                  // （过度保活 + 商店合规风险），保留电池优化豁免
                  // （前台提醒服务不被系统激进清理）
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.battery_charging_full,
                                color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('电池优化',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                            const Spacer(),
                            Icon(
                              _batteryIgnored
                                  ? Icons.check_circle
                                  : Icons.error_outline,
                              size: 18,
                              color: _batteryIgnored ? ac.accent : ac.danger,
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _batteryIgnored ? '电池优化：已豁免' : '电池优化：未豁免',
                          style: TextStyle(
                              fontSize: MaoType.body,
                              color: _batteryIgnored ? ac.accent : ac.danger),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '允许忽略电池优化，防止系统在后台清理每日提醒服务',
                          style: TextStyle(
                              fontSize: MaoType.body,
                              color: ac.textSecondary,
                              height: 1.4),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '若仍收不到提醒：最近任务中长按本应用并锁定',
                          style: TextStyle(
                              fontSize: MaoType.body,
                              color: ac.textSecondary,
                              height: 1.4),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                icon: const Icon(Icons.battery_alert, size: 16),
                                label: Text(
                                    _batteryIgnored ? '电池优化：已豁免' : '请求忽略电池优化',
                                    style: const TextStyle(
                                        fontSize: MaoType.caption)),
                                onPressed: _batteryIgnored
                                    ? null
                                    : () async {
                                        await KeepAliveService.instance
                                            .requestIgnoreBatteryOptimizations();
                                        await _loadKeepaliveStatus();
                                      },
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),
                  ],

                  if (needAppearance) ...[
                  // 主题切换
                  Text('主题外观',
                      style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: MaoType.h3,
                          color: ac.textPrimary)),
                  const SizedBox(height: 8),
                  Consumer<ThemeService>(
                    builder: (context, themeService, _) => Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(children: [
                          ...AppTheme.values.map((t) {
                            final label = ThemeService.labelOf(t);
                            // v1.0.2 UI 审查修复：主题选择行加三色预览
                            // （导航/背景/强调），降低切换决策成本
                            final previews = ThemeService.previewColorsOf(t);
                            return RadioListTile<AppTheme>(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Row(
                                children: [
                                  ...previews.map((c) => Padding(
                                        padding:
                                            const EdgeInsets.only(right: 4),
                                        child: Container(
                                          width: 13,
                                          height: 13,
                                          decoration: BoxDecoration(
                                            color: c,
                                            borderRadius: MaoRadius.chipBorder,
                                            border: Border.all(
                                                color: ac.textPrimary
                                                    .withOpacity(0.22),
                                                width: 0.8),
                                          ),
                                        ),
                                      )),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(label,
                                            style: const TextStyle(
                                                fontSize: MaoType.body,
                                                fontWeight: FontWeight.w500)),
                                        Text(ThemeService.descOf(t),
                                            style: MaoType.microStyle.copyWith(
                                                color: ac.textSecondary)),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              value: t,
                              groupValue: themeService.current,
                              onChanged: (v) => themeService.switchTo(v!),
                            );
                          }),
                        ]),
                      ),
                    ),
                  ),

                  const SizedBox(height: 16),

                  // v1.0.2 七项改进：深色模式（跟随系统/浅色/深色）
                  Text('深色模式',
                      style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: MaoType.h3,
                          color: ac.textPrimary)),
                  const SizedBox(height: 8),
                  Consumer<ThemeService>(
                    builder: (context, themeService, _) => Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(children: [
                          for (final (mode, label) in [
                            (ThemeMode.system, '跟随系统'),
                            (ThemeMode.light, '浅色'),
                            (ThemeMode.dark, '深色'),
                          ])
                            RadioListTile<ThemeMode>(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(label,
                                  style:
                                      const TextStyle(fontSize: MaoType.body)),
                              value: mode,
                              groupValue: themeService.themeMode,
                              onChanged: (v) =>
                                  themeService.switchThemeMode(v!),
                            ),
                        ]),
                      ),
                    ),
                  ),

                  const SizedBox(height: 16),
                  ],

                  if (needAdvanced) ...[
                  // 调试日志
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                      // v1.0.2 UI 审查修复：星际穿越等主题下卡片与页面背景
                      // 对比微弱，加细边框分隔
                      border: Border.all(color: ac.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.bug_report,
                                color: ac.textSecondary, size: 20),
                            const SizedBox(width: 8),
                            Text('调试日志',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '开启后记录 AI 渲染链路、答案提交等关键数据，帮助排查前端 Bug。',
                          style: TextStyle(
                              fontSize: MaoType.body, color: ac.textSecondary),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                  _debugEnabled ? '日志已开启' : '日志已关闭',
                                  style: TextStyle(
                                      fontSize: MaoType.body,
                                      color: ac.textPrimary),
                                ),
                                value: _debugEnabled,
                                onChanged: (v) {
                                  setState(() => _debugEnabled = v);
                                  if (v) {
                                    DebugLogService.instance.enable();
                                  } else {
                                    DebugLogService.instance.disable();
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            OutlinedButton.icon(
                              icon: const Icon(Icons.file_download, size: 16),
                              label: const Text('导出日志',
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TextStyle(fontSize: MaoType.body)),
                              style: OutlinedButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () async {
                                // 先同步取 messenger，避免 await 之后跨异步使用 context
                                final messenger = ScaffoldMessenger.of(context);
                                try {
                                  if (!DebugLogService.instance.enabled) {
                                    DebugLogService.instance.enable();
                                  }
                                  final file = await DebugLogService.instance
                                      .exportToFile();
                                  if (mounted) {
                                    messenger.showSnackBar(
                                      SnackBar(
                                        content: Text('日志已导出到: ${file.path}'),
                                        backgroundColor: ac.accent,
                                        duration: const Duration(seconds: 4),
                                      ),
                                    );
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    messenger.showSnackBar(
                                      SnackBar(
                                        content: Text('导出失败: $e'),
                                        backgroundColor: ac.danger,
                                      ),
                                    );
                                  }
                                }
                              },
                            ),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.delete_outline, size: 16),
                              label: const Text('清空',
                                  style: TextStyle(fontSize: MaoType.body)),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: ac.danger,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () {
                                DebugLogService.instance.clear();
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: const Text('日志已清空'),
                                      backgroundColor: ac.textSecondary,
                                    ),
                                  );
                                }
                              },
                            ),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.share, size: 16),
                              label: const Text('分享',
                                  style: TextStyle(fontSize: MaoType.body)),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: ac.accent,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () async {
                                // 先同步取 messenger，避免 await 之后跨异步使用 context
                                final messenger = ScaffoldMessenger.of(context);
                                try {
                                  if (!DebugLogService.instance.enabled) {
                                    DebugLogService.instance.enable();
                                  }
                                  final file = await DebugLogService.instance
                                      .exportToFile();
                                  if (mounted) {
                                    await Share.shareXFiles(
                                      [XFile(file.path)],
                                      subject: '猫卷调试日志',
                                    );
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    messenger.showSnackBar(
                                      SnackBar(
                                          content: Text('分享失败: $e'),
                                          backgroundColor: ac.danger),
                                    );
                                  }
                                }
                              },
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),

                  // 版本与更新（手动检查无视忽略状态，非强制更新）
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(
                        ac.isTelemetry ? 14 : MaoRadius.control,
                      ),
                      border: Border.all(
                        color: ac.border,
                        width: MaoLine.width,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.system_update_alt_rounded,
                                color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('版本与更新',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                            const Spacer(),
                            Text(
                              kAppVersion,
                              style: MaoType.microStyle.copyWith(
                                color: ac.textSecondary,
                                fontFeatures: MaoType.tabular,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _updateStatusText ?? '应用启动后将在空闲时静默检查新版本（非强制）。',
                          style: TextStyle(
                            fontSize: MaoType.body,
                            color: ac.textSecondary,
                            height: 1.45,
                          ),
                        ),
                        if (_ignoredUpdateVersion != null &&
                            _ignoredUpdateVersion!.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '已忽略版本：v$_ignoredUpdateVersion',
                                  style: MaoType.captionStyle
                                      .copyWith(color: ac.textSecondary),
                                ),
                              ),
                              TextButton(
                                onPressed: () async {
                                  final messenger =
                                      ScaffoldMessenger.of(context);
                                  await UpdateService.instance
                                      .clearIgnoredVersion();
                                  if (!mounted) return;
                                  setState(() {
                                    _ignoredUpdateVersion = null;
                                    _updateStatusText = null;
                                  });
                                  messenger.showSnackBar(
                                    const SnackBar(
                                        content: Text('已恢复该版本的更新提醒')),
                                  );
                                },
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(0, 44),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10),
                                  visualDensity: VisualDensity.compact,
                                ),
                                child: Text(
                                  '取消忽略',
                                  style: MaoType.captionStyle.copyWith(
                                    color: ac.accent,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              icon: _checkingUpdate
                                  ? SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 1.8,
                                        color: ac.accent,
                                      ),
                                    )
                                  : const Icon(Icons.refresh_rounded, size: 16),
                              label: Text(_checkingUpdate ? '检查中…' : '检查更新'),
                              onPressed:
                                  _checkingUpdate ? null : _handleCheckUpdate,
                            ),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.open_in_new_rounded,
                                  size: 15),
                              label: const Text('打开官网'),
                              onPressed: () async {
                                final messenger = ScaffoldMessenger.of(context);
                                const siteUrl = AppUpdateInfo.defaultWebsiteUrl;
                                final ok = await UpdateService.instance
                                    .openUpdateUrl(siteUrl);
                                if (!ok) {
                                  await Clipboard.setData(
                                      const ClipboardData(text: siteUrl));
                                  messenger.showSnackBar(
                                    const SnackBar(
                                        content: Text('已复制官网地址，请在浏览器中打开')),
                                  );
                                }
                              },
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),

                  // 使用说明
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('使用说明',
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: MaoType.h3,
                                color: ac.textPrimary)),
                        const SizedBox(height: 12),
                        _HelpItem(
                          icon: Icons.lock_outline,
                          text: 'API Key 仅保存在本地，不会上传到任何服务器',
                          ac: ac,
                        ),
                        _HelpItem(
                          icon: Icons.shield_outlined,
                          // v1.0.2 设计审查修复：如实说明保护强度（本地混淆存储，非强加密）
                          text: 'API Key 本地混淆存储（防随手翻看，非强加密保护）',
                          ac: ac,
                        ),
                        _HelpItem(
                          icon: Icons.cached,
                          text: 'AI 解析结果会本地缓存，同一道题不会重复消耗 Token',
                          ac: ac,
                        ),
                        _HelpItem(
                          icon: Icons.file_present,
                          text: '支持导入 DOC/DOCX 格式题库文件，自动识别题目和选项',
                          ac: ac,
                        ),
                        _HelpItem(
                          icon: Icons.phone_android,
                          // v1.0.2 只做 Android 端（Windows 平台工程已移除）
                          text: '支持 Android 与 Windows 桌面端，并支持局域网同步',
                          ac: ac,
                        ),
                      ],
                    ),
                  ),
                  ],

                  if (needSync) ...[
                  // 数据库备份（2026-10-08：从开发者选项移入普通设置——整库备份/恢复
                  // 是常规数据管理能力，不该藏在开发者模式里）
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: ac.surfaceAlt,
                      borderRadius: BorderRadius.circular(MaoRadius.control),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.backup_outlined,
                                color: ac.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('数据库备份',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: MaoType.h3,
                                    color: ac.textPrimary)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '整库备份与恢复：换机、重装或留档时使用。'
                          '备份包含题库、刷题记录、错题与批注；导出时可选是否包含 API Key。',
                          style: TextStyle(
                              fontSize: MaoType.body,
                              color: ac.textSecondary,
                              height: 1.4),
                        ),
                        const SizedBox(height: 12),
                        MJButton(
                          label: '打开备份与恢复',
                          expand: true,
                          onPressed: () async {
                            final appState = context.read<AppState>();
                            final beforeRev = appState.settingsReloadRevision;
                            await Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => const BackupScreen()),
                            );
                            if (mounted &&
                                appState.settingsReloadRevision != beforeRev) {
                              _syncControllersFromSettings(appState.settings);
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                  ],

                  if (needAppearance) ...[
                  // 索引 32..35：界面风格（瑞士精密 / 温暖纸品独立切换）
                  const SizedBox(height: 16),
                  Text('界面风格',
                      style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: MaoType.h3,
                          color: ac.textPrimary)),
                  const SizedBox(height: 8),
                  Consumer<ThemeService>(
                    builder: (context, themeService, _) => Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(children: [
                          for (final style in AppUiStyle.values)
                            RadioListTile<AppUiStyle>(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(ThemeService.styleLabelOf(style),
                                      style: const TextStyle(
                                          fontSize: MaoType.body,
                                          fontWeight: FontWeight.w500)),
                                  const SizedBox(height: 2),
                                  Text(ThemeService.styleDescOf(style),
                                      style: MaoType.microStyle.copyWith(
                                          color: ac.textSecondary)),
                                ],
                              ),
                              value: style,
                              groupValue: themeService.uiStyle,
                              secondary: switch (style) {
                                AppUiStyle.swiss => Container(
                                    width: 14,
                                    height: 14,
                                    color: ac.accent,
                                  ),
                                AppUiStyle.warmPaper =>
                                  MJLogo(size: 18, color: ac.accent),
                                AppUiStyle.telemetry =>
                                  const TelemetryBrandMark(size: 18),
                              },
                              onChanged: (v) => themeService.switchUiStyle(v!),
                            ),
                        ]),
                      ),
                    ),
                  ),
                  ],
                ];
                // 单调断点：<1000 单列无侧栏 → 1000–1099 单列带侧栏 → ≥1100 双列带侧栏（杜绝来回翻转）
                final twoColumns = wide && constraints.maxWidth >= 1100;
                if (!twoColumns) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: sections,
                  );
                }
                final contentCards = <Widget>[];
                final saveActions = <Widget>[];
                for (var i = 0; i < sections.length; i++) {
                  final section = sections[i];
                  if (section is SizedBox && section.width == double.infinity) {
                    saveActions.add(section);
                    continue;
                  }
                  if (section is SizedBox) continue;
                  // 标题 + 间距 + 卡片必须作为一组进入同一列，
                  // 否则宽屏分列会把「主题外观」标题和选项卡拆到两边。
                  if (section is Text &&
                      i + 2 < sections.length &&
                      sections[i + 1] is SizedBox &&
                      (sections[i + 1] as SizedBox).width == null) {
                    contentCards.add(Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [section, sections[i + 1], sections[i + 2]],
                    ));
                    i += 2;
                    continue;
                  }
                  contentCards.add(section);
                }
                final left = <Widget>[];
                final right = <Widget>[];
                for (var i = 0; i < contentCards.length; i++) {
                  final card = Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: contentCards[i],
                  );
                  (i.isEven ? left : right).add(card);
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: Column(children: left)),
                        const SizedBox(width: 16),
                        Expanded(child: Column(children: right)),
                      ],
                    ),
                    ...saveActions,
                  ],
                );
              }),
            );
            if (!wide) return content;
            return SizedBox(
              width: constraints.maxWidth,
              height: constraints.maxHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      workbenchPageGutter(context),
                      MaoSpace.xl,
                      0,
                      MaoSpace.xl,
                    ),
                    child: _SettingsRail(
                      active: _group,
                      onSelect: (group) {
                        setState(() => _group = group);
                        _ensureGroupAsyncLoaded(group);
                      },
                    ),
                  ),
                  const SizedBox(width: 32),
                  Expanded(
                    child: MJSwitchFade(
                      switchKey: _group,
                      animateSize: false,
                      slideDistance: 10,
                      duration: MaoMotion.contentSwap,
                      child: content,
                    ),
                  ),
                ],
              ),
            );
          }),
        ),
      );
    return ValueListenableBuilder<bool>(
      valueListenable: _dirtyNotifier,
      child: scaffoldWidget,
      builder: (context, dirty, child) => PopScope(
        canPop: !dirty,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          // 先同步取 Navigator，避免 await 之后跨异步使用 context
          final nav = Navigator.of(context);
          final leave = await showMaoDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('有未保存的设置修改'),
              // v1.0.2 对齐里程碑：退出后将丢失
              content: const Text('有未保存的设置修改，退出后将丢失。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('继续编辑')),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text('离开',
                      style:
                          TextStyle(color: AppThemeColors.of(context).danger)),
                ),
              ],
            ),
          );
          if (leave == true && mounted) nav.pop();
        },
        child: child!,
      ),
    );
  }

  String _fmtTime(DateTime? t) {
    if (t == null) return '20:00';
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  /// 显示本机配对二维码（对方用猫卷扫码即可连上）
  Future<void> _showPairQr(SyncEngine sync) async {
    final ac = AppThemeColors.of(context);
    final payload = await sync.buildPairPayload();
    if (!mounted) return;
    final data = payload.encode();
    await showMaoDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('扫码配对'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SyncQrView(data: data),
            const SizedBox(height: MaoSpace.sm),
            Text(
                '让对方打开「设置 → 同步与提醒 → 扫码配对」对着这个二维码扫一下，'
                '就会自动配对并同步一次。',
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: MaoType.caption, color: ac.textSecondary)),
            const SizedBox(height: MaoSpace.xs),
            Text(
                payload.hasAddress
                    ? '二维码里带了当前局域网地址（${payload.ip}:${payload.port}）'
                    : '当前没有可用的局域网地址，对方扫码后会在发现设备时同步',
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: MaoType.caption, color: ac.textTertiary)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: payload.code));
              if (!ctx.mounted) return;
              // 先取 messenger 再关弹窗，避免跨 async gap 使用外层 context
              final messenger = ScaffoldMessenger.of(ctx);
              Navigator.pop(ctx);
              messenger.showSnackBar(const SnackBar(content: Text('识别码已复制')));
            },
            child: const Text('复制识别码'),
          ),
          FilledButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  /// 扫码配对：扫到后先弹窗确认对端设备名与局域网地址，确认后才保存识别码并同步
  Future<void> _scanToPair(SyncEngine sync) async {
    final payload = await Navigator.push<SyncPairPayload>(
      context,
      MaterialPageRoute(builder: (_) => const SyncScanScreen()),
    );
    if (!mounted || payload == null) return;
    final peerLabel =
        payload.deviceName.isEmpty ? '对端设备' : payload.deviceName;
    final addrLine = payload.hasAddress
        ? '\n地址：${payload.ip}:${payload.port}'
        : '\n（未附带局域网地址，将等待局域网自动发现）';
    final confirmed = await showMaoDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认配对设备'),
        content: Text('确定与「$peerLabel」配对并同步数据吗？$addrLine'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认配对'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final ok = await sync.pairFromScan(payload);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? '已与「$peerLabel」配对'
          : '已保存识别码，但首次同步失败：${sync.statusMessage}'),
    ));
  }

  Future<void> _syncNow() async {
    final appState = context.read<AppState>();
    final engine = context.read<SyncEngine>();
    // 先同步取 messenger 与错误色，避免多次 await 之后跨异步使用 context
    final messenger = ScaffoldMessenger.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    if (engine.syncing) return;
    try {
      if (!engine.started) {
        await engine.start(autoSync: appState.settings.autoSync);
      }
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(SyncErrorCode.unknown.format('同步服务启动失败：$e')),
          backgroundColor: errorColor,
        ),
      );
      return;
    }
    if (engine.peers.isEmpty && !engine.hasDirectPeer) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(SyncErrorCode.noPeerFound.format()),
          backgroundColor: errorColor,
        ),
      );
      return;
    }
    final (tried, ok) = await engine.manualSync();
    if (!mounted) return;
    final detail = engine.statusMessage.isNotEmpty
        ? engine.statusMessage
        : SyncErrorCode.unknown.format();
    messenger.showSnackBar(
      SnackBar(
        content: Text(ok > 0 ? '同步完成：$ok/$tried 台设备成功' : detail),
        backgroundColor: ok > 0 ? null : errorColor,
      ),
    );
  }

  /// 编辑设备名（空值回落缺省名「猫卷-平台」）
  Future<void> _editDeviceName(String current) async {
    final controller = TextEditingController(text: current);
    // 先同步取 messenger，避免 await 之后跨异步使用 context
    final messenger = ScaffoldMessenger.of(context);
    final newName = await showMaoDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设备名'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '如：我的手机 / 平板',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (newName == null || !mounted) return;
    final appState = context.read<AppState>();
    await appState
        .updateSettings(appState.settings.copyWith(deviceName: newName));
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
          content: Text(newName.isEmpty ? '设备名已恢复缺省值' : '设备名已保存：$newName')),
    );
  }

  /// v1.0.2 对齐里程碑：为剩余题目打标签（进度 + 暂停/继续 + 预览确认）
  Future<void> _startTagging() async {
    final appState = context.read<AppState>();
    final ai = appState.aiService;
    if (ai == null) return;
    // 先同步取 messenger 与三次色，避免多次 await 之后跨异步使用 context
    final messenger = ScaffoldMessenger.of(context);
    final tertiaryColor = Theme.of(context).colorScheme.tertiary;
    final questions = await appState.getUntaggedQuestions();
    if (!mounted || questions.isEmpty) return;
    final applied = await showMaoDialog<({int applied, int skipped})>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _TaggingDialog(questions: questions, ai: ai, appState: appState),
    );
    if (!mounted) return;
    if (applied != null && applied.applied > 0) {
      final msg = applied.skipped > 0
          // v1.0.2 修复：跳过 AI 失败标记，不把失败串当作知识点入库
          ? '已应用 ${applied.applied} 道标签，跳过 ${applied.skipped} 道失败标记'
          // v1.0.2 对齐里程碑：全部题目已打标签完成
          : '全部题目已打标签完成';
      messenger.showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: tertiaryColor,
        ),
      );
    }
    await _loadUntaggedCount();
  }
}

/// 打标签进度对话框：逐题调用 AI，支持暂停/继续，完成后预览确认应用
class _TaggingDialog extends StatefulWidget {
  final List<Question> questions;
  final AIService ai;
  final AppState appState;

  const _TaggingDialog({
    required this.questions,
    required this.ai,
    required this.appState,
  });

  @override
  State<_TaggingDialog> createState() => _TaggingDialogState();
}

class _TaggingDialogState extends State<_TaggingDialog> {
  int _done = 0;
  bool _paused = false;
  bool _finished = false;
  bool _applying = false;
  bool _cancelled = false;
  Completer<void>? _resumeCompleter;
  final List<(Question, String, bool)> _labels = [];

  static bool _isTagError(String kp) =>
      kp.isEmpty ||
      kp.startsWith('AI请求失败') ||
      kp.startsWith('AI服务返回错误') ||
      kp.startsWith('AI解析生成失败');

  void _completeResumeIfPending() {
    final c = _resumeCompleter;
    _resumeCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    _cancelled = true;
    _completeResumeIfPending();
    super.dispose();
  }

  Future<void> _run() async {
    try {
      for (final q in widget.questions) {
        if (_cancelled) break;
        while (_paused) {
          final c = _resumeCompleter;
          if (c == null) break;
          await c.future;
        }
        if (_cancelled) break;
        String kp;
        bool failed;
        try {
          kp = await widget.ai.tagKnowledgePoint(q);
          failed = _isTagError(kp);
        } catch (e) {
          kp = 'AI请求失败';
          failed = true;
        }
        if (_cancelled) break;
        _labels.add((q, kp, failed));
        if (mounted) setState(() => _done++);
      }
    } finally {
      if (mounted) {
        setState(() => _finished = true);
      }
    }
  }

  void _togglePause() {
    if (_paused) {
      setState(() => _paused = false);
      _completeResumeIfPending();
    } else {
      _resumeCompleter = Completer<void>();
      setState(() => _paused = true);
    }
  }

  Future<void> _apply() async {
    setState(() => _applying = true);
    var skipped = 0;
    for (final (q, kp, failed) in _labels) {
      if (failed) {
        // 失败标记（AI请求失败/AI服务返回错误/AI解析生成失败）不写入知识点；
        // 合法的 "AI 伦理" / "AI 算法" 等知识点照常写入。
        skipped++;
        continue;
      }
      if (q.id != null) {
        await widget.appState.updateQuestionKnowledgePoint(q.id!, kp);
      }
    }
    if (!mounted) return;
    Navigator.pop(
        context, (applied: _labels.length - skipped, skipped: skipped));
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    // v1.0.2 修复：系统返回键关闭对话框时终止打标签循环（不再后台白跑浪费额度）
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _cancelled = true;
        _completeResumeIfPending();
        Navigator.pop(context, (applied: 0, skipped: 0));
      },
      child: AlertDialog(
        title: Text(_finished
            ? '预览确认'
            : _paused
                ? '打标签已暂停，可随时继续'
                : '正在打标签：已打 $_done/${widget.questions.length} 道题目，请预览确认'),
        content: SizedBox(
          width: 340,
          height: (MediaQuery.sizeOf(context).height * 0.55).clamp(200.0, 340.0),
          child: _finished
              ? ListView.builder(
                  itemCount: _labels.length,
                  itemBuilder: (context, i) {
                    final (q, kp, failed) = _labels[i];
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                          failed ? Icons.warning_amber : Icons.label_outline,
                          size: 16,
                          color: failed ? ac.danger : ac.accent),
                      title: MathTextRenderer.buildText(
                        q.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: MaoType.caption),
                      ),
                      trailing: Text(kp,
                          style: TextStyle(
                              fontSize: MaoType.body,
                              fontWeight: FontWeight.w600,
                              color: failed ? ac.danger : ac.accent)),
                    );
                  },
                )
              : Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(
                        width: 32,
                        height: 32,
                        child: CircularProgressIndicator(strokeWidth: 3)),
                    const SizedBox(height: 16),
                    Text(
                      _paused ? '已暂停，可随时继续' : '正在逐题识别知识点...',
                      style: TextStyle(
                          fontSize: MaoType.body, color: ac.textSecondary),
                    ),
                  ],
                ),
        ),
        actions: _finished
            ? [
                TextButton(
                  onPressed: () =>
                      Navigator.pop(context, (applied: 0, skipped: 0)),
                  child: const Text('放弃'),
                ),
                TextButton(
                  onPressed: _applying ? null : _apply,
                  child: _applying
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('确认应用'),
                ),
              ]
            : [
                TextButton(
                  onPressed: () {
                    _cancelled = true;
                    _completeResumeIfPending();
                    Navigator.pop(context, (applied: 0, skipped: 0));
                  },
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: _togglePause,
                  child: Text(_paused ? '继续' : '暂停'),
                ),
              ],
      ),
    );
  }
}

class _DateField extends StatelessWidget {
  final String label;
  final DateTime? value;
  final DateTime firstDate;
  final DateTime lastDate;
  final ValueChanged<DateTime> onChanged;

  const _DateField({
    required this.label,
    required this.value,
    required this.firstDate,
    required this.lastDate,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(MaoRadius.small),
      onTap: () async {
        var init = value ?? DateTime.now();
        if (init.isBefore(firstDate)) init = firstDate;
        if (init.isAfter(lastDate)) init = lastDate;
        final picked = await showDatePicker(
          context: context,
          initialDate: init,
          firstDate: firstDate,
          lastDate: lastDate,
          helpText: label,
        );
        if (picked != null) onChanged(picked);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(MaoRadius.small),
          border: Border.all(color: ac.border),
        ),
        child: Row(
          children: [
            Icon(Icons.calendar_today, size: 14, color: ac.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                value == null
                    ? label
                    : '${value!.year}-${value!.month.toString().padLeft(2, '0')}-${value!.day.toString().padLeft(2, '0')}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: MaoType.body, color: ac.textPrimary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HelpItem extends StatelessWidget {
  final IconData icon;
  final String text;
  final AppThemeColors ac;

  const _HelpItem({required this.icon, required this.text, required this.ac});

  @override
  Widget build(BuildContext context) {
    final ac = AppThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: ac.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(text,
                style: TextStyle(
                    fontSize: MaoType.body,
                    color: ac.textSecondary,
                    height: 1.4)),
          ),
        ],
      ),
    );
  }
}

/// 临时同步码 1Hz 独立倒计时叶子组件：仅每秒重绘自身文案，不再牵动整页 SettingsScreen。
class _TempCodeCountdown extends StatefulWidget {
  const _TempCodeCountdown({
    required this.expiry,
    required this.style,
    required this.onExpired,
  });

  final DateTime? expiry;
  final TextStyle style;
  final VoidCallback onExpired;

  @override
  State<_TempCodeCountdown> createState() => _TempCodeCountdownState();
}

class _TempCodeCountdownState extends State<_TempCodeCountdown> {
  Timer? _timer;
  bool _expiredNotified = false;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant _TempCodeCountdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expiry != widget.expiry) {
      _expiredNotified = false;
      _syncTimer();
    }
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    final exp = widget.expiry;
    if (exp == null) return;
    if (!exp.isAfter(DateTime.now())) {
      if (!_expiredNotified) {
        _expiredNotified = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onExpired();
        });
      }
      return;
    }
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final e = widget.expiry;
      if (e == null || !e.isAfter(DateTime.now())) {
        _timer?.cancel();
        _timer = null;
        if (!_expiredNotified) {
          _expiredNotified = true;
          widget.onExpired();
        }
      }
      setState(() {});
    });
  }

  String _formatRemaining() {
    final exp = widget.expiry;
    if (exp == null) return '有效';
    final left = exp.difference(DateTime.now());
    if (left.isNegative) return '已过期';
    final m = left.inMinutes;
    final s = left.inSeconds % 60;
    return m > 0 ? '还有 $m 分 $s 秒有效' : '还有 $s 秒有效';
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Text(
      '临时码·${_formatRemaining()}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: widget.style,
    );
  }
}
