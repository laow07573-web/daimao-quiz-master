import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

/// Windows 桌面原生窗口外观与侧键导航桥接（`flashcard/window`）。
///
/// 仅在 Windows 平台生效；其他平台与测试环境安全静默。
class WindowChromeWindows {
  WindowChromeWindows._();

  static const MethodChannel channel = MethodChannel('flashcard/window');

  static String? _lastSignature;

  static int _packRgb(Color c) =>
      ((c.red & 0xFF) << 16) | ((c.green & 0xFF) << 8) | (c.blue & 0xFF);

  /// 同步应用内主题色到 Win11 DWM 标题栏、文字、边框与缩放防闪背景画刷。
  static void syncTheme({
    required bool isDark,
    required Color caption,
    required Color text,
    required Color border,
    required Color background,
  }) {
    if (kIsWeb || !Platform.isWindows) return;
    final captionRgb = _packRgb(caption);
    final textRgb = _packRgb(text);
    final borderRgb = _packRgb(border);
    final bgRgb = _packRgb(background);
    final sig = '$isDark|$captionRgb|$textRgb|$borderRgb|$bgRgb';
    if (sig == _lastSignature) return;
    _lastSignature = sig;
    unawaited(
      channel.invokeMethod<void>('setTheme', <String, Object>{
        'isDark': isDark,
        'captionRgb': captionRgb,
        'textRgb': textRgb,
        'borderRgb': borderRgb,
        'bgRgb': bgRgb,
      }).catchError((_) {}),
    );
  }

  /// 注册鼠标侧键后退（`APPCOMMAND_BROWSER_BACKWARD`）回调。
  static void installBackHandler(VoidCallback? onBack) {
    if (kIsWeb || !Platform.isWindows) return;
    if (onBack == null) {
      channel.setMethodCallHandler(null);
      return;
    }
    channel.setMethodCallHandler((call) async {
      if (call.method == 'navigateBack') {
        onBack();
      }
      return null;
    });
  }
}
