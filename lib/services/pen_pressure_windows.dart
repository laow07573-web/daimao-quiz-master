import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// 数位板笔压（Windows Wintab）。
///
/// 为什么需要它：Flutter 3.24 的 Windows 嵌入层（`flutter_window.cc` /
/// `flutter_windows_view.cc`）既不处理笔事件，也从不填
/// `FlutterPointerEvent.pressure`，Dart 侧 `PointerEvent.pressure` 在
/// Windows 上恒为 0，所以只能绕开引擎直接用 Wintab（Photoshop / Krita /
/// SAI 用的同一套 API；Wacom、Huion、XP-Pen 驱动都提供 wintab32.dll）。
///
/// 实现要点：
/// - 只取压力，不取坐标 —— 坐标仍由 Flutter 的指针事件提供，避免 DPI /
///   ScreenToClient 换算，也不需要替换绘制输入；
/// - 用 `WTInfoA(WTI_DEFCONTEXT)` 拿系统默认上下文再改包字段，避免自己
///   构造 LOGCONTEXT 时布局出错；返回的尺寸不等于预期就放弃；
/// - 任何一步失败（没装驱动、32/64 位不匹配、没有设备）都静默返回 null，
///   调用方退回到「速度模拟」。
class WintabPressure {
  WintabPressure._(this._hctx, this._hwnd, this._ownWindow, this._ctx,
      this._packets, this._maxPressure, this._wtPacketsGet, this._wtOpenA,
      this._wtClose);

  /// LOGCONTEXTW 是 212，LOGCONTEXT（A 版，char lcName[40]）是 172；
  /// 我们用 A 版接口，尺寸不符说明布局假设不成立，直接放弃以防越界写。
  static const int _kLogContextSize = 172;
  static const int _kLogContextBuffer = 512;

  static const int _kPkStatus = 0x0002;
  static const int _kPkNormalPressure = 0x0400;

  static const int _kWtiDefContext = 3;
  static const int _kWtiDevices = 100;
  static const int _kDvcNormalPressure = 15;

  // LOGCONTEXTA 内部偏移（4 字节对齐，逐字段累加）
  static const int _offPktRate = 60;
  static const int _offPktData = 64;
  static const int _offPktMode = 68;
  static const int _offMoveMask = 72;

  /// 每个包 2 个 DWORD：status、normal pressure（按 PK_ 位从低到高排列）
  static const int _kPacketBytes = 8;
  static const int _kPacketWords = 2;

  /// 一次最多取 512 个包（100Hz 下约 5 秒的积压），取最后一个即当前压力
  static const int _kMaxPackets = 512;

  /// 换用应用窗口的最小间隔（每个指针事件都查前台窗口没必要）
  static const int _kUpgradeIntervalMs = 300;

  static WintabPressure? _instance;
  static bool _probed = false;
  static int _lastProbeMs = 0;
  static const int _retryCooldownMs = 3000;
  static String _status = '未探测';

  // Win32 函数指针（探测时填充，供后续换窗口复用）
  static _GetForegroundWindowDart? _getForegroundWindow;
  static _GetForegroundWindowDart? _getActiveWindow;
  static _GetForegroundWindowDart? _getDesktopWindow;
  static _GetWindowThreadProcessIdDart? _getWindowThreadProcessId;
  static _GetCurrentProcessIdDart? _getCurrentProcessId;

  /// 探测结论（调试日志 / 诊断用）
  static String get status => _status;

  /// 全局单例；首次访问时探测，失败返回 null（不抛出）。
  /// 探测失败后每 [_retryCooldownMs] 允许重试一次 —— 首次落笔时窗口
  /// 未必已经是前台窗口，不能因为一次失败就永久关闭压感。
  static WintabPressure? get instance {
    final now = DateTime.now().millisecondsSinceEpoch;
    final ready =
        _instance == null && now - _lastProbeMs >= (_probed ? _retryCooldownMs : 0);
    if (ready) {
      _probed = true;
      _lastProbeMs = now;
      final before = _status;
      try {
        _instance = _probe();
      } catch (e) {
        _status = '探测异常：$e';
        _instance = null;
      }
      if (kDebugMode && _status != before) debugPrint('[Wintab] $_status');
    }
    return _instance;
  }

  Pointer<Void> _hctx;
  int _hwnd;
  bool _ownWindow;
  final Pointer<Uint8> _ctx;
  final Pointer<Uint8> _packets;
  final int _maxPressure;
  final _WtPacketsGetDart _wtPacketsGet;
  final _WtOpenADart _wtOpenA;
  final _WtCloseDart _wtClose;
  static _WtGetADart? _wtGetA;

  double _last = 0;
  int _lastMs = 0;
  int _packetCount = 0;
  int _lastUpgradeMs = 0;
  bool _disposed = false;

  /// 累计收到的包数（调试 / 诊断用：0 说明驱动没往这个上下文发包）
  int get packetCount => _packetCount;

  /// 上下文是否挂在应用自己的窗口上（否则是桌面窗口兜底）
  bool get ownWindow => _ownWindow;

  /// 最近一次笔压（0~1）。超过 [maxAgeMs] 没有新包（笔离开板面）则返回 null。
  double? latest({int maxAgeMs = 300}) {
    if (_disposed) return null;
    _upgradeToOwnWindow();
    _drain();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_lastMs == 0 || now - _lastMs > maxAgeMs) return null;
    return _last > 0 ? _last : null;
  }

  /// 用桌面窗口建的上下文，驱动可能不给它发包（Wintab 通常只把数据投给
  /// 拥有焦点的那个窗口）。每次取值时若自己还不是前台窗口的上下文，就
  /// 试着换成应用窗口 —— 用户正在画，说明这时应用就是前台窗口。
  void _upgradeToOwnWindow() {
    if (_ownWindow) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastUpgradeMs < _kUpgradeIntervalMs) return;
    _lastUpgradeMs = now;
    final hwnd = _foregroundWindowOfThisProcess();
    if (hwnd == 0 || hwnd == _hwnd) return;
    final tempCtx = calloc<Uint8>(_kLogContextBuffer);
    final actualCtx = calloc<Uint8>(_kLogContextBuffer);
    Pointer<Void> newCtx = nullptr;
    try {
      for (var i = 0; i < _kLogContextBuffer; i++) {
        tempCtx[i] = _ctx[i];
      }
      newCtx = _wtOpenA(hwnd, tempCtx, 1);
      if (newCtx == nullptr) return;
      final wtGetA = _wtGetA;
      if (wtGetA == null || wtGetA(newCtx, actualCtx) == 0) {
        try {
          _wtClose(newCtx);
        } catch (_) {}
        return;
      }
      const desiredPktData = _kPkStatus | _kPkNormalPressure;
      final actualPktData = actualCtx.cast<Uint32>()[_offPktData ~/ 4];
      if (actualPktData != desiredPktData) {
        try {
          _wtClose(newCtx);
        } catch (_) {}
        return;
      }
    } finally {
      calloc.free(tempCtx);
      calloc.free(actualCtx);
    }
    try {
      _wtClose(_hctx);
    } catch (_) {}
    _hctx = newCtx;
    _hwnd = hwnd;
    _ownWindow = true;
    _status = '已连接数位板（满量程 $_maxPressure，应用窗口）';
    if (kDebugMode) debugPrint('[Wintab] $_status');
  }

  /// 取走积压的包，只保留最后一个（绘制只关心当前压力）。
  void _drain() {
    if (_disposed) return;
    var count = _wtPacketsGet(_hctx, _kMaxPackets, _packets);
    if (count <= 0) return;
    if (count > _kMaxPackets) count = _kMaxPackets;
    _packetCount += count;
    // 队列塞满说明还有积压，再取一次；若第二次返回 0 则保留第一次的末尾包，不丢失整批数据
    if (count == _kMaxPackets) {
      final words = _packets.cast<Uint32>();
      final prevLastPressure =
          normalizePressure(words[(count - 1) * _kPacketWords + 1], _maxPressure);
      final nextCount = _wtPacketsGet(_hctx, _kMaxPackets, _packets);
      if (nextCount > 0) {
        final clamped = nextCount > _kMaxPackets ? _kMaxPackets : nextCount;
        _packetCount += clamped;
        _last = normalizePressure(
            words[(clamped - 1) * _kPacketWords + 1], _maxPressure);
      } else {
        _last = prevLastPressure;
      }
      _lastMs = DateTime.now().millisecondsSinceEpoch;
      return;
    }
    final words = _packets.cast<Uint32>();
    _last = normalizePressure(words[(count - 1) * _kPacketWords + 1], _maxPressure);
    _lastMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// Wintab 原始压力（0~axMax）→ 0~1
  @visibleForTesting
  static double normalizePressure(int raw, int maxPressure) {
    if (maxPressure <= 0) return 0;
    return (raw / maxPressure).clamp(0.0, 1.0).toDouble();
  }

  /// 若当前已有活跃的 Wintab 实例则释放其原生缓冲与上下文（不主动触发探测）。
  static void disposeIfActive() {
    _instance?.dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (identical(_instance, this)) {
      _instance = null;
    }
    try {
      if (_hctx != nullptr) {
        _wtClose(_hctx);
      }
    } catch (_) {}
    _hctx = nullptr;
    calloc.free(_ctx);
    calloc.free(_packets);
  }

  // ======================== 探测 ========================

  static WintabPressure? _probe() {
    if (!Platform.isWindows) {
      _status = '非 Windows 平台，跳过 Wintab';
      return null;
    }

    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final getSystemDirectoryW = kernel32.lookupFunction<
        Uint32 Function(Pointer<Utf16>, Uint32),
        int Function(Pointer<Utf16>, int)>('GetSystemDirectoryW');
    final sysBuf = calloc<Uint16>(32768).cast<Utf16>();
    String? wintabPath;
    try {
      final len = getSystemDirectoryW(sysBuf, 32768);
      if (len > 0 && len < 32768) {
        final sysDir = sysBuf.toDartString(length: len);
        wintabPath = '$sysDir\\wintab32.dll';
      }
    } finally {
      calloc.free(sysBuf.cast<Uint16>());
    }
    if (wintabPath == null || !File(wintabPath).existsSync()) {
      _status = '未找到 System32\\wintab32.dll（数位板驱动未安装 Wintab 组件）';
      return null;
    }

    final DynamicLibrary wintab;
    try {
      wintab = DynamicLibrary.open(wintabPath);
    } catch (_) {
      _status = '无法加载 $wintabPath';
      return null;
    }

    final wtInfoA =
        wintab.lookupFunction<_WtInfoANative, _WtInfoADart>('WTInfoA');
    final wtOpenA =
        wintab.lookupFunction<_WtOpenANative, _WtOpenADart>('WTOpenA');
    final wtPacketsGet = wintab
        .lookupFunction<_WtPacketsGetNative, _WtPacketsGetDart>('WTPacketsGet');
    final wtClose =
        wintab.lookupFunction<_WtCloseNative, _WtCloseDart>('WTClose');
    _WtGetADart? wtGetA;
    try {
      wtGetA = wintab.lookupFunction<_WtGetANative, _WtGetADart>('WTGetA');
    } catch (_) {
      _status = 'wintab32.dll 缺少 WTGetA，放弃以免越界';
      return null;
    }
    _wtGetA = wtGetA;

    final user32 = DynamicLibrary.open('user32.dll');
    _getForegroundWindow = user32.lookupFunction<_GetForegroundWindowNative,
        _GetForegroundWindowDart>('GetForegroundWindow');
    _getActiveWindow = user32.lookupFunction<_GetForegroundWindowNative,
        _GetForegroundWindowDart>('GetActiveWindow');
    _getDesktopWindow = user32.lookupFunction<_GetForegroundWindowNative,
        _GetForegroundWindowDart>('GetDesktopWindow');
    _getWindowThreadProcessId =
        user32.lookupFunction<_GetWindowThreadProcessIdNative,
            _GetWindowThreadProcessIdDart>('GetWindowThreadProcessId');
    _getCurrentProcessId = DynamicLibrary.open('kernel32.dll').lookupFunction<
        _GetCurrentProcessIdNative, _GetCurrentProcessIdDart>(
      'GetCurrentProcessId',
    );

    // 窗口句柄：优先本进程窗口，拿不到时退回桌面窗口。
    // Wintab 的 HWND 只决定消息投递目标，数据是轮询取的；实测桌面句柄也能
    // 成功建上下文，这样即使探测时应用还没获得焦点也不会白等。
    var hwnd = _foregroundWindowOfThisProcess();
    final ownWindow = hwnd != 0;
    if (!ownWindow) hwnd = _getDesktopWindow?.call() ?? 0;

    final ctx = calloc<Uint8>(_kLogContextBuffer);
    final axis = calloc<Uint8>(64);
    var keepCtx = false;
    Pointer<Void> hctx = nullptr;
    var keepHctx = false;
    try {
      // 先查所需缓冲区大小，严防驱动写入越界
      final reqCtxSize = wtInfoA(_kWtiDefContext, 0, nullptr);
      if (reqCtxSize != _kLogContextSize || reqCtxSize > _kLogContextBuffer) {
        _status = 'LOGCONTEXT 尺寸异常（$reqCtxSize，预期 $_kLogContextSize），放弃以免越界';
        return null;
      }
      final ctxSize = wtInfoA(_kWtiDefContext, 0, ctx);
      if (ctxSize != _kLogContextSize) {
        _status = 'LOGCONTEXT 尺寸异常（$ctxSize，预期 $_kLogContextSize），放弃以免越界';
        return null;
      }

      // 改写包字段：只要状态 + 法向压力，绝对模式，100Hz；保留不可变副本供 _upgradeToOwnWindow 使用
      final u32 = ctx.cast<Uint32>();
      const desiredPktData = _kPkStatus | _kPkNormalPressure;
      u32[_offPktRate ~/ 4] = 100;
      u32[_offPktData ~/ 4] = desiredPktData;
      u32[_offPktMode ~/ 4] = 0;
      u32[_offMoveMask ~/ 4] = _kPkNormalPressure;

      final openCtx = calloc<Uint8>(_kLogContextBuffer);
      try {
        for (var i = 0; i < _kLogContextBuffer; i++) {
          openCtx[i] = ctx[i];
        }
        hctx = wtOpenA(hwnd, openCtx, 1);
      } finally {
        calloc.free(openCtx);
      }
      if (hctx == nullptr) {
        _status = 'WTOpenA 失败（可能无设备或 32/64 位不匹配）';
        return null;
      }

      // 严格 fail-closed 校验驱动实际生效的 lcPktData（防止驱动锁定额外字段导致 WTPacketsGet 越界写）
      final actualCtx = calloc<Uint8>(_kLogContextBuffer);
      try {
        if (wtGetA(hctx, actualCtx) == 0) {
          _status = 'WTGetA 校验失败，放弃以免越界';
          return null;
        }
        final actualPktData = actualCtx.cast<Uint32>()[_offPktData ~/ 4];
        if (actualPktData != desiredPktData) {
          _status = '驱动未接受精简包格式（lcPktData=0x${actualPktData.toRadixString(16)}），放弃以免越界';
          return null;
        }
      } finally {
        calloc.free(actualCtx);
      }

      var maxPressure = 1023;
      try {
        final reqAxisSize = wtInfoA(_kWtiDevices, _kDvcNormalPressure, nullptr);
        if (reqAxisSize >= 8 && reqAxisSize <= 64) {
          final axisSize = wtInfoA(_kWtiDevices, _kDvcNormalPressure, axis);
          if (axisSize >= 8) {
            final max = axis.cast<Int32>()[1]; // AXIS.axMax
            if (max > 0) maxPressure = max;
          }
        }
      } catch (_) {}

      final packets = calloc<Uint8>(_kMaxPackets * _kPacketBytes);
      _status = ownWindow
          ? '已连接数位板（满量程 $maxPressure）'
          : '已连接数位板（满量程 $maxPressure，桌面句柄）';
      keepCtx = true;
      keepHctx = true;
      return WintabPressure._(hctx, hwnd, ownWindow, ctx, packets, maxPressure,
          wtPacketsGet, wtOpenA, wtClose);
    } finally {
      if (!keepHctx && hctx != nullptr) {
        try {
          wtClose(hctx);
        } catch (_) {}
      }
      if (!keepCtx) calloc.free(ctx);
      calloc.free(axis);
    }
  }

  /// 当前属于本进程的前台/活动窗口句柄；都没有返回 0。
  static int _foregroundWindowOfThisProcess() {
    final getForeground = _getForegroundWindow;
    final getActive = _getActiveWindow;
    final getThreadPid = _getWindowThreadProcessId;
    final getPid = _getCurrentProcessId;
    if (getForeground == null || getThreadPid == null || getPid == null) {
      return 0;
    }
    final pid = getPid();
    final pidPtr = calloc<Uint32>();
    try {
      for (final candidate in [getForeground(), getActive?.call() ?? 0]) {
        if (candidate == 0) continue;
        getThreadPid(candidate, pidPtr);
        if (pidPtr.value == pid) return candidate;
      }
    } finally {
      calloc.free(pidPtr);
    }
    return 0;
  }
}

// ======================== FFI 绑定 ========================

typedef _WtInfoANative = Uint32 Function(Uint32, Uint32, Pointer<Uint8>);
typedef _WtInfoADart = int Function(int, int, Pointer<Uint8>);

/// HCTX WTOpenA(HWND, LPLOGCONTEXTA, BOOL)
typedef _WtOpenANative = Pointer<Void> Function(IntPtr, Pointer<Uint8>, Int32);
typedef _WtOpenADart = Pointer<Void> Function(int, Pointer<Uint8>, int);

typedef _WtPacketsGetNative = Int32 Function(
    Pointer<Void>, Int32, Pointer<Uint8>);
typedef _WtPacketsGetDart = int Function(Pointer<Void>, int, Pointer<Uint8>);

typedef _WtCloseNative = Int32 Function(Pointer<Void>);
typedef _WtCloseDart = int Function(Pointer<Void>);

typedef _WtGetANative = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _WtGetADart = int Function(Pointer<Void>, Pointer<Uint8>);

typedef _GetForegroundWindowNative = IntPtr Function();
typedef _GetForegroundWindowDart = int Function();

typedef _GetWindowThreadProcessIdNative = Uint32 Function(
    IntPtr, Pointer<Uint32>);
typedef _GetWindowThreadProcessIdDart = int Function(int, Pointer<Uint32>);

typedef _GetCurrentProcessIdNative = Uint32 Function();
typedef _GetCurrentProcessIdDart = int Function();
