import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, visibleForTesting;
import 'package:flutter/services.dart';

/// PC 笔压的主通道：原生侧（windows/runner/flutter_window.cpp）旁听
/// WM_POINTER，用 GetPointerPenInfo 取到真实笔压后经 MethodChannel 推过来。
///
/// 为什么需要它：Flutter 的 Windows 嵌入层从不填 PointerEvent.pressure
/// （flutter_windows_view.cc 里 FlutterPointerEvent 的 pressure 一直是 0），
/// 而 Gaomon / Huion 这类驱动工作在「Windows Ink」模式时，也不会给 Wintab
/// 上下文发包，所以只能自己从指针消息里取。
class PenChannel {
  PenChannel._();

  static const MethodChannel channel = MethodChannel('flashcard/pen');

  static double? _lastPressure;
  static int _lastMs = 0;
  static int _sampleCount = 0;
  static bool _eraserActive = false;

  /// 收到的样本总数（调试用）。
  static int get sampleCount => _sampleCount;

  /// 最近一次收到的笔压，没有或太旧则为 null。
  static double? get lastPressure => _lastPressure;

  /// 原生侧报告当前手写笔是否处于橡皮/倒置端。
  static bool get isEraserActive => _eraserActive;

  /// 注册回调；必须在 Flutter 绑定初始化之后调用（runApp 之后即可）。
  static void install() {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'pressure' && call.arguments is num) {
        final value = (call.arguments as num).toDouble();
        _sampleCount++;
        // 0 也是有效读数（笔刚接触板面时压力从 0 起跳），所以照收不误；
        // 只有超过 maxAgeMs 没新样本，才认为笔已经离开。
        _lastPressure = value;
        _lastMs = DateTime.now().millisecondsSinceEpoch;
        // 采样率约 100Hz，只在每 10 个样本打一行，避免刷屏。
        if (kDebugMode && _sampleCount % 10 == 1) {
          debugPrint('[Pen] pressure=${value.toStringAsFixed(2)} '
              '(n=$_sampleCount)');
        }
      } else if (call.method == 'penUp') {
        _lastPressure = null;
        _lastMs = 0;
        _eraserActive = false;
      } else if (call.method == 'eraser' && call.arguments is bool) {
        _eraserActive = call.arguments as bool;
      }
      return null;
    });
  }

  static double? latest({int maxAgeMs = 1000}) {
    final value = _lastPressure;
    if (value == null) return null;
    final age = DateTime.now().millisecondsSinceEpoch - _lastMs;
    if (age > maxAgeMs) return null;
    return value;
  }

  /// 仅测试用：清空采样状态。
  @visibleForTesting
  static void reset() {
    _lastPressure = null;
    _lastMs = 0;
    _sampleCount = 0;
    _eraserActive = false;
  }
}
