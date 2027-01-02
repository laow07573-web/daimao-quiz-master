import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/design_tokens.dart';

/// 界面气质风格（设置 → 外观 → 界面风格）
///
/// - [swiss]：默认瑞士精密（克制、高辨识度红块品牌标识、极简线性图标）
/// - [warmPaper]：温暖纸品（保留 0 圆角网格，融入猫耳顶栏标志与手绘纸品空态细节）
/// - [telemetry]：精密仪表（Nothing 风点阵大数、1px 细线微图表与圆角暗房卡片）
enum AppUiStyle {
  swiss,
  warmPaper,
  telemetry,
}

/// 主题枚举（v1.28 全新设计语言：5 套精简为 3 套，各自独立纸面与墨色性格）
enum AppTheme {
  /// 清蓝（默认）：清爽专业
  clear,

  /// 松绿：护眼低疲劳
  sage,

  /// 墨黑：深色优先
  ink,
}

/// 全局主题「Mao Des」
///
/// 设计语言：显式定义 12 个语义色位，不再依赖 Material 3 的
/// `fromSeed` 自动生成 secondary/tertiary（那是旧版"色相过载"的根源）。
/// 组件视觉（按钮/输入框/弹窗/底部导航/卡片…）全部在此统一定义，
/// 页面侧不得再裸用 Material 默认样式。
class ThemeService extends ChangeNotifier {
  static const _prefsKey = 'app_theme';
  static const _modePrefsKey = 'app_theme_mode';
  static const _stylePrefsKey = 'app_ui_style';

  AppTheme _current = AppTheme.clear;
  AppTheme get current => _current;

  ThemeMode _mode = ThemeMode.system;
  ThemeMode get themeMode => _mode;

  AppUiStyle _uiStyle = AppUiStyle.swiss;
  AppUiStyle get uiStyle => _uiStyle;

  ThemeData? _cachedLightTheme;
  ThemeData? _cachedDarkTheme;

  void _invalidateThemeCache() {
    _cachedLightTheme = null;
    _cachedDarkTheme = null;
  }

  /// 启动时恢复上次选择。旧版本存档 5 套主题名 → 平滑映射到新 3 套，
  /// 老用户升级不会丢失主题偏好。
  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(_prefsKey);
      if (name != null) {
        final direct = AppTheme.values.where((t) => t.name == name).firstOrNull;
        _current = direct ?? _migrateLegacyTheme(name);
      }
      final modeName = prefs.getString(_modePrefsKey);
      if (modeName != null) {
        _mode = ThemeMode.values.firstWhere((m) => m.name == modeName,
            orElse: () => ThemeMode.system);
      }
      final styleName = prefs.getString(_stylePrefsKey);
      if (styleName != null) {
        _uiStyle = AppUiStyle.values.firstWhere((s) => s.name == styleName,
            orElse: () => AppUiStyle.swiss);
      }
      _invalidateThemeCache();
    } catch (_) {}
  }

  /// 旧 5 套 → 新 3 套的映射（按色相接近度）
  static AppTheme _migrateLegacyTheme(String legacy) => switch (legacy) {
        'brand' || 'oceanGalaxy' => AppTheme.clear,
        'eyeCare' || 'minimal' => AppTheme.sage,
        'starVoyage' => AppTheme.ink,
        _ => AppTheme.clear,
      };

  ThemeData get themeData => _cachedLightTheme ??= _buildFor(dark: false);
  ThemeData get darkThemeData => _cachedDarkTheme ??= _buildFor(dark: true);

  ThemeData _buildFor({required bool dark}) {
    final base = dark ? _darkOf(_current) : _lightOf(_current);
    final colors = _uiStyle == AppUiStyle.telemetry
        ? _applyTelemetrySurface(base, dark: dark)
        : base.copyWith(uiStyle: _uiStyle);
    return _buildTheme(colors, dark: dark);
  }

  /// 精密仪表风格的表层调校：保留当前主题的强调色与语义色，
  /// 将画布/卡片/边线收拢到 Nothing OS 式纯黑暗房（深色）或浅灰硬件面板（浅色）。
  static AppThemeColors _applyTelemetrySurface(
    AppThemeColors base, {
    required bool dark,
  }) {
    if (dark) {
      return base.copyWith(
        background: const Color(0xFF000000),
        surface: const Color(0xFF141414),
        surfaceAlt: const Color(0xFF1F1F1F),
        border: const Color(0xFF282828),
        textPrimary: const Color(0xFFF5F5F5),
        textSecondary: const Color(0xFF9A9A9A),
        textTertiary: const Color(0xFF5E5E5E),
        navBackground: const Color(0xFF000000),
        navForeground: const Color(0xFFF5F5F5),
        uiStyle: AppUiStyle.telemetry,
      );
    }
    return base.copyWith(
      background: const Color(0xFFEFEFEF),
      surface: const Color(0xFFFFFFFF),
      surfaceAlt: const Color(0xFFE5E5E5),
      border: const Color(0xFFD8D8D8),
      textPrimary: const Color(0xFF111111),
      textSecondary: const Color(0xFF606060),
      textTertiary: const Color(0xFF969696),
      navBackground: const Color(0xFFEFEFEF),
      navForeground: const Color(0xFF111111),
      uiStyle: AppUiStyle.telemetry,
    );
  }

  Future<void> switchTo(AppTheme theme) async {
    if (_current == theme) return;
    _current = theme;
    _invalidateThemeCache();
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, theme.name);
    } catch (_) {}
  }

  Future<void> switchThemeMode(ThemeMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_modePrefsKey, mode.name);
    } catch (_) {}
  }

  Future<void> switchUiStyle(AppUiStyle style) async {
    if (_uiStyle == style) return;
    _uiStyle = style;
    _invalidateThemeCache();
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_stylePrefsKey, style.name);
    } catch (_) {}
  }

  static String labelOf(AppTheme t) => switch (t) {
        AppTheme.clear => '朱砂纸白',
        AppTheme.sage => '松烟蓝墨',
        AppTheme.ink => '宣纸纯白',
      };

  static String descOf(AppTheme t) => switch (t) {
        AppTheme.clear => '温润米白 · 经典瑞士朱红',
        AppTheme.sage => '冷灰书页 · 钴墨蓝长读护眼',
        AppTheme.ink => '高反差纯白 · 利落黑红',
      };

  static String styleLabelOf(AppUiStyle s) => switch (s) {
        AppUiStyle.swiss => '瑞士精密',
        AppUiStyle.warmPaper => '温暖纸品',
        AppUiStyle.telemetry => '精密仪表',
      };

  static String styleDescOf(AppUiStyle s) => switch (s) {
        AppUiStyle.swiss => '极简方正、克制冷静的工程仪表质感',
        AppUiStyle.warmPaper => '保留清晰网格，融入猫耳标志与纸面手绘细节',
        AppUiStyle.telemetry => '点阵大数、细线几何微图表与圆角暗房仪表质感',
      };

  /// 主题选择行的色板预览（背景 / 卡片 / 强调色）
  static List<Color> previewColorsOf(AppTheme t) {
    final c = _lightOf(t);
    return [c.background, c.surface, c.accent];
  }

  // ======================== 三套主题色板（Mao Des 2.0 · 精密） ========================
  //
  // 六套色板的共同规则（精密暗色的地基）：
  //   1. 背景 ↔ 面板 ↔ 次级面 之间只差 2~4 级明度，层级靠极小的明度差 + 描边
  //   2. 描边是唯一的分隔手段：暗色 #23xxxx 级、浅色 #E4xxxx 级
  //   3. 文字三级层次拉开（主 100% / 次 ~50% / 弱 ~30%），但都压在冷灰上
  //   4. 语义色（success/danger/warning）跨主题保持认知一致，只换深浅

  static AppThemeColors _lightOf(AppTheme t) => switch (t) {
        // 朱砂纸白（默认）：温润米白纸面 + 黑墨 + 瑞士朱红 + 钴蓝知识点色
        AppTheme.clear => const AppThemeColors(
            background: Color(0xFFF2EFE9),
            surface: Color(0xFFF2EFE9),
            surfaceAlt: Color(0xFFE8E4D9),
            border: Color(0xFFCFC8B8),
            textPrimary: Color(0xFF121211),
            textSecondary: Color(0xFF56534C),
            textTertiary: Color(0xFF8B8579),
            accent: Color(0xFFDA291C),
            accentSoft: Color(0xFFF3DBD7),
            onAccent: Color(0xFFF7F4EE),
            navBackground: Color(0xFFF2EFE9),
            navForeground: Color(0xFF121211),
            success: Color(0xFF1B6E3A),
            successSoft: Color(0xFFDDE9DE),
            danger: Color(0xFFC21B10),
            dangerSoft: Color(0xFFF6DCD8),
            warning: Color(0xFF8A5300),
            warningSoft: Color(0xFFF1E4C8),
            info: Color(0xFF1A4B8C),
            infoSoft: Color(0xFFDCE6F2),
          ),
        // 松烟蓝墨：冷灰书页 + 深墨 + 钴墨蓝强调色（长时间阅读更柔和）
        AppTheme.sage => const AppThemeColors(
            background: Color(0xFFEAECE8),
            surface: Color(0xFFEAECE8),
            surfaceAlt: Color(0xFFDFE3DD),
            border: Color(0xFFC2C9BF),
            textPrimary: Color(0xFF121614),
            textSecondary: Color(0xFF4F5752),
            textTertiary: Color(0xFF7D8680),
            accent: Color(0xFF1B4F8A),
            accentSoft: Color(0xFFD8E4F0),
            onAccent: Color(0xFFF6F8FA),
            navBackground: Color(0xFFEAECE8),
            navForeground: Color(0xFF121614),
            success: Color(0xFF1B6E3A),
            successSoft: Color(0xFFD9E6DA),
            danger: Color(0xFFC21B10),
            dangerSoft: Color(0xFFF4D8D4),
            warning: Color(0xFF8A5300),
            warningSoft: Color(0xFFEEE0C4),
            info: Color(0xFF1B4F8A),
            infoSoft: Color(0xFFD8E4F0),
          ),
        // 宣纸纯白：白纸 + 黑墨 + 朱红（最高对比）
        AppTheme.ink => const AppThemeColors(
            background: Color(0xFFFFFFFF),
            surface: Color(0xFFFFFFFF),
            surfaceAlt: Color(0xFFF0EDE5),
            border: Color(0xFFD2CCBF),
            textPrimary: Color(0xFF101010),
            textSecondary: Color(0xFF56534C),
            textTertiary: Color(0xFF8B8579),
            accent: Color(0xFFDA291C),
            accentSoft: Color(0xFFF7E1DE),
            onAccent: Color(0xFFFFFFFF),
            navBackground: Color(0xFFFFFFFF),
            navForeground: Color(0xFF101010),
            success: Color(0xFF1B6E3A),
            successSoft: Color(0xFFDDE9DE),
            danger: Color(0xFFC21B10),
            dangerSoft: Color(0xFFF6DCD8),
            warning: Color(0xFF8A5300),
            warningSoft: Color(0xFFF1E4C8),
            info: Color(0xFF1A4B8C),
            infoSoft: Color(0xFFE0EAF7),
          ),
      };

  static AppThemeColors _darkOf(AppTheme t) => switch (t) {
        // 朱砂夜：近黑纸面 + 米白字 + 瑞士朱红 + 亮钴蓝知识点色
        AppTheme.clear => const AppThemeColors(
            background: Color(0xFF0E0E0D),
            surface: Color(0xFF0E0E0D),
            surfaceAlt: Color(0xFF191917),
            border: Color(0xFF2E2D29),
            textPrimary: Color(0xFFF2EFE9),
            textSecondary: Color(0xFFB3ADA1),
            textTertiary: Color(0xFF7B756A),
            accent: Color(0xFFDA291C),
            accentSoft: Color(0xFF2C1512),
            onAccent: Color(0xFFF7F4EE),
            navBackground: Color(0xFF0E0E0D),
            navForeground: Color(0xFFF2EFE9),
            success: Color(0xFF4FB36B),
            successSoft: Color(0xFF122418),
            danger: Color(0xFFF05A4A),
            dangerSoft: Color(0xFF2C1512),
            warning: Color(0xFFD6A64A),
            warningSoft: Color(0xFF272115),
            info: Color(0xFF6BA6FF),
            infoSoft: Color(0xFF132238),
          ),
        // 松烟夜墨：冷炭灰 + 钴蓝强调色（护眼夜读）
        AppTheme.sage => const AppThemeColors(
            background: Color(0xFF101312),
            surface: Color(0xFF101312),
            surfaceAlt: Color(0xFF191F1D),
            border: Color(0xFF2C3532),
            textPrimary: Color(0xFFEDF1EE),
            textSecondary: Color(0xFFAAB4AE),
            textTertiary: Color(0xFF727D77),
            accent: Color(0xFF6BA6FF),
            accentSoft: Color(0xFF14253D),
            onAccent: Color(0xFF0B121D),
            navBackground: Color(0xFF101312),
            navForeground: Color(0xFFEDF1EE),
            success: Color(0xFF4FB36B),
            successSoft: Color(0xFF122418),
            danger: Color(0xFFF05A4A),
            dangerSoft: Color(0xFF2C1712),
            warning: Color(0xFFD6A64A),
            warningSoft: Color(0xFF272115),
            info: Color(0xFF6BA6FF),
            infoSoft: Color(0xFF14253D),
          ),
        // 宣纸纯黑：OLED 级纯黑 + 瑞士朱红
        AppTheme.ink => const AppThemeColors(
            background: Color(0xFF000000),
            surface: Color(0xFF000000),
            surfaceAlt: Color(0xFF141413),
            border: Color(0xFF2A2A27),
            textPrimary: Color(0xFFF7F4EE),
            textSecondary: Color(0xFFB3ADA1),
            textTertiary: Color(0xFF7B756A),
            accent: Color(0xFFDA291C),
            accentSoft: Color(0xFF2C1210),
            onAccent: Color(0xFFF7F4EE),
            navBackground: Color(0xFF000000),
            navForeground: Color(0xFFF7F4EE),
            success: Color(0xFF4FB36B),
            successSoft: Color(0xFF122418),
            danger: Color(0xFFF05A4A),
            dangerSoft: Color(0xFF2C1210),
            warning: Color(0xFFD6A64A),
            warningSoft: Color(0xFF272115),
            info: Color(0xFF6BA6FF),
            infoSoft: Color(0xFF102038),
          ),
      };

  // ======================== ThemeData 组装 ========================

  static ThemeData _buildTheme(AppThemeColors c, {required bool dark}) {
    final brightness = dark ? Brightness.dark : Brightness.light;

    // ColorScheme 显式构造（不用 fromSeed），避免自动生成不受控的色相
    final scheme = ColorScheme(
      brightness: brightness,
      primary: c.accent,
      onPrimary: c.onAccent,
      primaryContainer: c.accentSoft,
      onPrimaryContainer: c.accent,
      secondary: c.textSecondary,
      onSecondary: c.surface,
      secondaryContainer: c.surfaceAlt,
      onSecondaryContainer: c.textPrimary,
      tertiary: c.accent,
      onTertiary: c.onAccent,
      error: c.danger,
      onError: c.onAccent,
      errorContainer: c.dangerSoft,
      onErrorContainer: c.danger,
      surface: c.background,
      onSurface: c.textPrimary,
      onSurfaceVariant: c.textSecondary,
      surfaceContainerHighest: c.surfaceAlt,
      surfaceContainerHigh: c.surfaceAlt,
      surfaceContainer: c.surface,
      surfaceContainerLow: c.surface,
      surfaceContainerLowest: c.surface,
      outline: c.border,
      outlineVariant: c.border,
      shadow: const Color(0x1A000000),
      scrim: const Color(0x80000000),
      inverseSurface: c.textPrimary,
      onInverseSurface: c.background,
      inversePrimary: c.accent,
    );

    // 统一字体 + 字阶
    final textTheme = _buildTextTheme(c.textPrimary, c.textSecondary);
    final cardRadius =
        c.isTelemetry ? BorderRadius.circular(20) : MaoRadius.cardBorder;
    final controlRadius =
        c.isTelemetry ? BorderRadius.circular(14) : MaoRadius.controlBorder;
    final buttonRadius =
        c.isTelemetry ? BorderRadius.circular(999) : MaoRadius.controlBorder;
    final dialogRadius =
        c.isTelemetry ? BorderRadius.circular(24) : MaoRadius.largeBorder;
    final sheetRadius = c.isTelemetry
        ? const BorderRadius.vertical(top: Radius.circular(24))
        : const BorderRadius.vertical(top: Radius.circular(MaoRadius.large));
    final chipRadius = c.isTelemetry
        ? BorderRadius.circular(999)
        : BorderRadius.circular(MaoRadius.chip);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: 'MiSans',
      fontFamilyFallback: kMathFontFallback,
      colorScheme: scheme,
      scaffoldBackgroundColor: c.background,
      textTheme: textTheme,
      extensions: [c],

      // ---- 导航栏：与页面同色 + 底部 hairline（精密暗色的分隔靠这条线） ----
      appBarTheme: AppBarTheme(
        backgroundColor: c.navBackground,
        foregroundColor: c.navForeground,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleSpacing: MaoSpace.lg,
        toolbarHeight: 56,
        titleTextStyle: MaoType.h2Style.copyWith(
          fontFamily: 'MiSans',
          fontFamilyFallback: kMathFontFallback,
          fontSize: MaoType.h1,
          color: c.navForeground,
        ),
        iconTheme: IconThemeData(color: c.navForeground, size: 20),
        shape:
            Border(bottom: BorderSide(color: c.border, width: MaoLine.width)),
      ),

      // ---- 卡片：默认直角细线；精密仪表态为 20px 圆角暗房面板 ----
      cardTheme: CardTheme(
        elevation: 0,
        color: c.surface,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: cardRadius,
          side: BorderSide(color: c.border, width: MaoShadow.hairline),
        ),
      ),

      // ---- 按钮：三级层次（精密仪表态走胶囊圆角） ----
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: c.accent,
          foregroundColor: c.onAccent,
          disabledBackgroundColor: c.surfaceAlt,
          disabledForegroundColor: c.textTertiary,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: MaoSpace.lg),
          shape: RoundedRectangleBorder(borderRadius: buttonRadius),
          textStyle: MaoType.h3Style.copyWith(color: c.onAccent),
          elevation: 0,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: c.textPrimary,
          foregroundColor: c.background,
          disabledBackgroundColor: c.surfaceAlt,
          disabledForegroundColor: c.textTertiary,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: MaoSpace.lg),
          shape: RoundedRectangleBorder(borderRadius: buttonRadius),
          textStyle: MaoType.h3Style.copyWith(color: c.background),
          elevation: 0,
          shadowColor: Colors.transparent,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: c.textPrimary,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: MaoSpace.lg),
          side: BorderSide(color: c.textPrimary, width: MaoLine.width),
          shape: RoundedRectangleBorder(borderRadius: buttonRadius),
          textStyle: MaoType.h3Style.copyWith(color: c.textPrimary),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: c.accent,
          padding: const EdgeInsets.symmetric(
              horizontal: MaoSpace.sm, vertical: MaoSpace.xs),
          shape: RoundedRectangleBorder(
              borderRadius: c.isTelemetry
                  ? BorderRadius.circular(999)
                  : MaoRadius.smallBorder),
          textStyle: MaoType.h3Style.copyWith(color: c.accent),
        ),
      ),

      // ---- 输入框：细 focus 环 ----
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: c.surfaceAlt,
        contentPadding: const EdgeInsets.symmetric(
            horizontal: MaoSpace.sm, vertical: MaoSpace.sm),
        hintStyle: MaoType.bodyStyle.copyWith(color: c.textTertiary),
        border: OutlineInputBorder(
          borderRadius: controlRadius,
          borderSide: BorderSide(color: c.border, width: MaoLine.width),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: controlRadius,
          borderSide: BorderSide(color: c.border, width: MaoLine.width),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: controlRadius,
          borderSide: BorderSide(color: c.accent, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: controlRadius,
          borderSide: BorderSide(color: c.danger, width: MaoLine.width),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: controlRadius,
          borderSide: BorderSide(color: c.danger, width: 1.5),
        ),
      ),

      // ---- 弹窗：发丝描边 ----
      dialogTheme: DialogTheme(
        backgroundColor: c.surface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: dialogRadius,
          side: BorderSide(color: c.border, width: MaoLine.width),
        ),
        titleTextStyle: MaoType.h2Style
            .copyWith(fontFamily: 'MiSans', color: c.textPrimary),
        contentTextStyle:
            MaoType.bodyStyle.copyWith(color: c.textSecondary, fontSize: 14),
      ),

      // ---- 底部弹层 ----
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: c.surface,
        elevation: 0,
        modalElevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: sheetRadius,
          side: BorderSide(color: c.border, width: MaoLine.width),
        ),
        showDragHandle: true,
        dragHandleColor: c.border,
      ),

      // ---- SnackBar：浮动 ----
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: dark ? c.surfaceAlt : c.textPrimary,
        contentTextStyle: MaoType.bodyStyle
            .copyWith(color: dark ? c.textPrimary : c.surface, fontSize: 13),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: controlRadius,
          side: BorderSide(color: c.border, width: MaoLine.width),
        ),
        insetPadding: const EdgeInsets.all(MaoSpace.md),
      ),

      // ---- 底部导航 ----
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: c.navBackground,
        elevation: 0,
        height: 58,
        indicatorColor: c.accentSoft,
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MaoRadius.small),
        ),
        surfaceTintColor: Colors.transparent,
        labelTextStyle: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected)
                ? MaoType.microStyle
                    .copyWith(color: c.accent, fontWeight: FontWeight.w600)
                : MaoType.microStyle.copyWith(color: c.textTertiary)),
        iconTheme: WidgetStateProperty.resolveWith((states) => IconThemeData(
              size: 24,
              color: states.contains(WidgetState.selected)
                  ? c.accent
                  : c.textTertiary,
            )),
      ),

      // ---- 侧边导航（宽屏） ----
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: c.navBackground,
        indicatorColor: c.accentSoft,
        selectedIconTheme: IconThemeData(color: c.accent, size: 24),
        unselectedIconTheme: IconThemeData(color: c.textTertiary, size: 24),
        selectedLabelTextStyle: MaoType.microStyle
            .copyWith(color: c.accent, fontWeight: FontWeight.w600),
        unselectedLabelTextStyle:
            MaoType.microStyle.copyWith(color: c.textTertiary),
      ),

      // ---- Chip：小圆角，与卡片语言统一 ----
      chipTheme: ChipThemeData(
        backgroundColor: c.surfaceAlt,
        selectedColor: c.accentSoft,
        side: BorderSide(color: c.border, width: 1),
        labelStyle: MaoType.captionStyle.copyWith(color: c.textSecondary),
        secondaryLabelStyle: MaoType.captionStyle
            .copyWith(color: c.accent, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: chipRadius),
        padding: const EdgeInsets.symmetric(
            horizontal: MaoSpace.xs, vertical: MaoSpace.xxs),
        elevation: 0,
        pressElevation: 0,
      ),

      // ---- 列表 / 分隔线 / 进度条 / 图标 ----
      listTileTheme: ListTileThemeData(
        contentPadding: const EdgeInsets.symmetric(horizontal: MaoSpace.md),
        iconColor: c.textSecondary,
        titleTextStyle: MaoType.h3Style.copyWith(color: c.textPrimary),
        subtitleTextStyle:
            MaoType.captionStyle.copyWith(color: c.textSecondary),
      ),
      dividerTheme: DividerThemeData(
        color: c.border,
        thickness: MaoLine.width,
        space: MaoLine.width,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: c.accent,
        linearTrackColor: c.surfaceAlt,
        circularTrackColor: Colors.transparent,
        linearMinHeight: MaoLine.barHeight,
      ),
      iconTheme: IconThemeData(color: c.textSecondary, size: 20),

      // ---- 页面转场：淡入 + 极轻上移（自定义 builder，见 [_MaoPageTransitionsBuilder]） ----
      pageTransitionsTheme: const PageTransitionsTheme(builders: {
        TargetPlatform.android: _MaoPageTransitionsBuilder(),
        TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        TargetPlatform.windows: _MaoPageTransitionsBuilder(),
        TargetPlatform.macOS: _MaoPageTransitionsBuilder(),
        TargetPlatform.linux: _MaoPageTransitionsBuilder(),
      }),

      // ---- 开关 / 勾选：iOS / ColorOS 式清脆对比与 1px 描边 ----
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return c.textTertiary;
          if (states.contains(WidgetState.selected)) return c.onAccent;
          return c.textSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return c.surfaceAlt;
          if (states.contains(WidgetState.selected)) return c.accent;
          return c.surfaceAlt;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return Colors.transparent;
          return c.border;
        }),
        trackOutlineWidth: const WidgetStatePropertyAll(MaoLine.width),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return c.accent;
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(c.onAccent),
        side: BorderSide(color: c.border, width: 1.2),
        shape: RoundedRectangleBorder(borderRadius: chipRadius),
      ),

      // ---- 水波 / 悬停 / 聚焦反馈颜色（柔化触控 sheen，清晰键盘聚焦态） ----
      splashColor: c.accent.withOpacity(0.06),
      highlightColor: c.accent.withOpacity(0.035),
      hoverColor: c.textPrimary.withOpacity(0.045),
      focusColor: c.accent.withOpacity(0.10),
      scrollbarTheme: ScrollbarThemeData(
        radius: Radius.circular(c.isTelemetry ? 999 : 0),
        thickness: WidgetStateProperty.resolveWith((s) =>
            (s.contains(WidgetState.hovered) || s.contains(WidgetState.dragged))
                ? 8.0
                : 6.0),
        thumbColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.dragged)
                ? c.textSecondary
                : (s.contains(WidgetState.hovered)
                    ? c.textTertiary
                    : c.border)),
        trackColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.hovered)
                ? c.surfaceAlt.withOpacity(0.45)
                : Colors.transparent),
        trackBorderColor: const WidgetStatePropertyAll(Colors.transparent),
        interactive: true,
        crossAxisMargin: 2,
        mainAxisMargin: 2,
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 420),
        showDuration: const Duration(milliseconds: 1600),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        textStyle: MaoType.captionStyle.copyWith(
          fontFamily: 'MiSans',
          fontFamilyFallback: kMathFontFallback,
          color: c.textPrimary,
        ),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: chipRadius,
          border: Border.all(color: c.border, width: MaoLine.width),
        ),
      ),
      // InkSparkle 的粒子水波与「发丝线 + 明度分层」的精密语言冲突，
      // 归一到 InkSplash：一层安静的圆形水波即可。
      splashFactory: InkSplash.splashFactory,
    );
  }

  /// 字阶注入 TextTheme，页面即便用 `Theme.of(context).textTheme` 也一致。
  static TextTheme _buildTextTheme(Color primary, Color secondary) => TextTheme(
        displayLarge: MaoType.displayStyle.copyWith(color: primary),
        displayMedium: MaoType.displayStyle.copyWith(color: primary),
        displaySmall: MaoType.h1Style.copyWith(color: primary),
        headlineLarge: MaoType.h1Style.copyWith(color: primary),
        headlineMedium: MaoType.h1Style.copyWith(color: primary),
        headlineSmall: MaoType.h2Style.copyWith(color: primary),
        titleLarge: MaoType.h1Style.copyWith(color: primary),
        titleMedium: MaoType.h2Style.copyWith(color: primary),
        titleSmall: MaoType.h3Style.copyWith(color: primary),
        bodyLarge: MaoType.bodyStyle.copyWith(color: primary, fontSize: 15),
        bodyMedium: MaoType.bodyStyle.copyWith(color: primary),
        bodySmall: MaoType.captionStyle.copyWith(color: secondary),
        labelLarge: MaoType.h3Style.copyWith(color: primary),
        labelMedium: MaoType.captionStyle.copyWith(color: secondary),
        labelSmall: MaoType.microStyle.copyWith(color: secondary),
      ).apply(
        fontFamily: 'MiSans',
        fontFamilyFallback: kMathFontFallback,
      );
}

/// 数学与特殊符号跨平台字体回退链（覆盖 MiSans 缺失的箭头、集合、微积分、
/// 双线体与希腊变体字符）。
const List<String> kMathFontFallback = [
  'Segoe UI Symbol',
  'Cambria Math',
  'Noto Sans Math',
  'Noto Sans Symbols 2',
  'Noto Sans Symbols',
  'Apple Symbols',
  'Roboto',
  'sans-serif',
];

/// 出场压缩曲线：把运动压进路由窗口的前一段走完，随后保持落定值。
///
/// 为什么需要：页面/弹窗路由的进出场窗口写死在 Flutter 路由里（Material
/// 页面固定 300ms，弹窗 = 进场时长），而 [CurvedAnimation.reverseCurve]
/// 作用在**递减**的 t 上——直接用 [Interval] 会把「提前落定」翻成
/// 「延迟开始」。本映射把出场运动压缩到 motion/window 段内走完，
/// 是「时长对齐 MaoMotion 令牌」在固定路由窗口下的等价手段。
class MaoExitCurve extends Curve {
  MaoExitCurve({
    required Duration window,
    required Duration motion,
    this.curve = MaoMotion.standard,
  })  : assert(window > Duration.zero),
        assert(motion > Duration.zero && motion <= window),
        share = motion.inMicroseconds / window.inMicroseconds;

  /// 运动占路由窗口的比例
  final double share;

  /// 运动段内使用的曲线
  final Curve curve;

  @override
  double transformInternal(double t) {
    if (t <= 1 - share) return 0;
    return 1 - curve.transform((1 - t) / share);
  }
}

/// 页面转场：淡入 + 极轻上移（Mao Des 精密版 FadeUpwards）。
///
/// 为什么自定义：M2 [FadeUpwardsPageTransitionsBuilder] 一次推进 0.25 屏，
/// 在发丝线 + 明度分层的精密界面里显得"飘"。这里把进入位移收到 0.06 屏，
/// 进/出时长对齐层级令牌——层是「落定」不是「飘入」。
/// iOS 保留系统侧滑手势语感（Cupertino 转场），其余平台用本转场。
///
/// 2026-10-09 修正：此前进场走的是 [MaoMotion.slow]（260ms），与刚按用户定义
/// 定下的层级令牌（一级 150ms / 二级 300ms）**脱节**——规范写着 300ms，代码跑
/// 260ms。现在进场窗口直接等于 [MaoMotion.nestedPage]，倍数关系
/// （二级 = 一级 × 2.0）在代码里真正成立，而不是只在注释里成立。
class _MaoPageTransitionsBuilder extends PageTransitionsBuilder {
  const _MaoPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // 尊重系统「减弱动态效果」：直接落位，不演转场
    if (MaoMotion.reduced(context)) return child;

    final platform = Theme.of(context).platform;
    final isDesktop = platform == TargetPlatform.windows ||
        platform == TargetPlatform.macOS ||
        platform == TargetPlatform.linux;
    final isWide = isDesktop || MediaQuery.sizeOf(context).width >= 840;

    return _MaoRouteTransition(
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      isDesktop: isDesktop,
      isWide: isWide,
      child: child,
    );
  }
}

class _MaoRouteTransition extends StatefulWidget {
  const _MaoRouteTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.isDesktop,
    required this.isWide,
    required this.child,
  });

  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final bool isDesktop;
  final bool isWide;
  final Widget child;

  @override
  State<_MaoRouteTransition> createState() => _MaoRouteTransitionState();
}

class _MaoRouteTransitionState extends State<_MaoRouteTransition> {
  /// 与 Flutter MaterialPageRoute 默认 300ms 过渡窗口严格对齐，消除末尾不可见死等。
  static const Duration _routeWindow = Duration(milliseconds: 300);
  static const Duration _popMotion = Duration(milliseconds: 165);

  /// 移动端双层平行视差位姿。
  static const Offset _mobileEnterOffset = Offset(0.16, 0);
  static const Offset _mobileExitParallax = Offset(-0.065, 0);

  static final CurveTween _enterMotionTween =
      CurveTween(curve: MaoMotion.fluidOut);
  static final CurveTween _enterFadeTween =
      CurveTween(curve: const Interval(0.0, 0.35, curve: Curves.easeOut));
  static final CurveTween _popExitTween = CurveTween(
    curve: MaoExitCurve(
      window: _routeWindow,
      motion: _popMotion,
      curve: MaoMotion.exitCurve,
    ),
  );
  static final CurveTween _parallaxTween = CurveTween(curve: MaoMotion.fluidOut);
  static final CurveTween _parallaxReverseTween =
      CurveTween(curve: MaoMotion.fluidOut.flipped);
  static const Animation<double> _unitScale = AlwaysStoppedAnimation<double>(1.0);

  late bool _isReverse;
  late bool _bgIsReverse;
  late Animation<double> _enterOpacity;
  late Animation<Offset> _enterPosition;
  late Animation<Offset> _bgPosition;

  @override
  void initState() {
    super.initState();
    _isReverse = widget.animation.status == AnimationStatus.reverse;
    _bgIsReverse = widget.secondaryAnimation.status == AnimationStatus.reverse;
    _attachListeners(widget.animation, widget.secondaryAnimation);
    _rebuildAnimations();
  }

  void _attachListeners(Animation<double> anim, Animation<double> secondary) {
    anim.addStatusListener(_onStatusChanged);
    secondary.addStatusListener(_onBgStatusChanged);
  }

  void _detachListeners(Animation<double> anim, Animation<double> secondary) {
    anim.removeStatusListener(_onStatusChanged);
    secondary.removeStatusListener(_onBgStatusChanged);
  }

  void _onStatusChanged(AnimationStatus status) {
    final next = status == AnimationStatus.reverse;
    if (next == _isReverse || !mounted) return;
    setState(() {
      _isReverse = next;
      _rebuildEnterAnimations();
    });
  }

  void _onBgStatusChanged(AnimationStatus status) {
    final next = status == AnimationStatus.reverse;
    if (next == _bgIsReverse || !mounted) return;
    setState(() {
      _bgIsReverse = next;
      _rebuildBgAnimations();
    });
  }

  void _rebuildEnterAnimations() {
    final motionTween = _isReverse ? _popExitTween : _enterMotionTween;
    _enterOpacity = widget.animation.drive(
      _isReverse ? _popExitTween : _enterFadeTween,
    );
    _enterPosition = widget.animation.drive(
      Tween<Offset>(
        begin: widget.isDesktop
            ? const Offset(0, 0.018)
            : (widget.isWide ? const Offset(0, 0.022) : _mobileEnterOffset),
        end: Offset.zero,
      ).chain(motionTween),
    );
  }

  void _rebuildBgAnimations() {
    final bgTween = _bgIsReverse ? _parallaxReverseTween : _parallaxTween;
    _bgPosition = widget.secondaryAnimation.drive(
      Tween<Offset>(
        begin: Offset.zero,
        end: widget.isWide ? Offset.zero : _mobileExitParallax,
      ).chain(bgTween),
    );
  }

  void _rebuildAnimations() {
    _rebuildEnterAnimations();
    _rebuildBgAnimations();
  }

  @override
  void didUpdateWidget(covariant _MaoRouteTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    final animChanged = oldWidget.animation != widget.animation;
    final bgChanged = oldWidget.secondaryAnimation != widget.secondaryAnimation;
    if (animChanged || bgChanged) {
      _detachListeners(oldWidget.animation, oldWidget.secondaryAnimation);
      _attachListeners(widget.animation, widget.secondaryAnimation);
      _isReverse = widget.animation.status == AnimationStatus.reverse;
      _bgIsReverse = widget.secondaryAnimation.status == AnimationStatus.reverse;
    }
    if (animChanged ||
        bgChanged ||
        oldWidget.isDesktop != widget.isDesktop ||
        oldWidget.isWide != widget.isWide) {
      _rebuildAnimations();
    }
  }

  @override
  void dispose() {
    _detachListeners(widget.animation, widget.secondaryAnimation);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 始终保持同一组件树结构，避免过渡首尾重挂触发整页 GlobalKey 掉帧。
    // ScaleTransition 统一使用恒定 1.0 避免 Skia 逐帧缩放重栅格化，同时保留树契约。
    return ClipRect(
      child: SlideTransition(
        position: _bgPosition,
        child: ScaleTransition(
          scale: _unitScale,
          child: FadeTransition(
            opacity: _enterOpacity,
            child: SlideTransition(
              position: _enterPosition,
              child: ScaleTransition(
                scale: _unitScale,
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 主题语义色扩展「Mao Des」
///
/// 12 个色位全部显式定义，页面通过 `AppThemeColors.of(context)` 取用；
/// 禁止在页面里硬编码色值。
@immutable
class AppThemeColors extends ThemeExtension<AppThemeColors> {
  /// 页面背景
  final Color background;

  /// 卡片 / 主要表面
  final Color surface;

  /// 次级表面（输入框底、标签底、分区底）
  final Color surfaceAlt;

  /// 描边（hairline）
  final Color border;

  /// 主文字
  final Color textPrimary;

  /// 次文字
  final Color textSecondary;

  /// 三级文字 / 占位
  final Color textTertiary;

  /// 强调色
  final Color accent;

  /// 强调色浅底（选中态、标签底）
  final Color accentSoft;

  /// 强调色上的文字
  final Color onAccent;

  /// 导航栏背景
  final Color navBackground;

  /// 导航栏前景（标题/图标）
  final Color navForeground;

  // ===== 语义色（判题对错等，跨主题保持一致认知） =====

  /// 成功/正确
  final Color success;

  /// 成功浅底
  final Color successSoft;

  /// 危险/错误
  final Color danger;

  /// 危险浅底
  final Color dangerSoft;

  /// 警告
  final Color warning;

  /// 警告浅底（与 dangerSoft 同一用法：浅底承载警告标签/提示块）
  final Color warningSoft;

  /// 知识点/题眼高亮色（钴墨蓝，避免与瑞士红避坑警示撞色）
  final Color info;

  /// 知识点浅底
  final Color infoSoft;

  /// 界面风格（瑞士精密 / 温暖纸品 / 精密仪表）
  final AppUiStyle uiStyle;

  bool get isWarmPaper => uiStyle == AppUiStyle.warmPaper;
  bool get isTelemetry => uiStyle == AppUiStyle.telemetry;

  const AppThemeColors({
    required this.background,
    required this.surface,
    required this.surfaceAlt,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.accent,
    required this.accentSoft,
    required this.onAccent,
    required this.navBackground,
    required this.navForeground,
    // 浅色档默认值：白底对比度达标的深绿/深红/钴蓝
    this.success = const Color(0xFF15803D),
    this.successSoft = const Color(0xFFDCFCE7),
    this.danger = const Color(0xFFB91C1C),
    this.dangerSoft = const Color(0xFFFEE2E2),
    this.warning = const Color(0xFFD97706),
    this.warningSoft = const Color(0xFFFFF8C5),
    this.info = const Color(0xFF1A4B8C),
    this.infoSoft = const Color(0xFFDCE6F2),
    this.uiStyle = AppUiStyle.swiss,
  });

  // ---- 兼容旧字段名（页面仍在用 navBar/card/cardBorder/successContainer…） ----

  /// @deprecated 用 [navBackground]
  Color get navBar => navBackground;

  /// @deprecated 用 [surface]
  Color get card => surface;

  /// @deprecated 用 [border]
  Color get cardBorder => border;

  /// @deprecated 用 [successSoft]
  Color get successContainer => successSoft;

  /// @deprecated 用 [dangerSoft]
  Color get dangerContainer => dangerSoft;

  @override
  AppThemeColors copyWith({
    Color? background,
    Color? surface,
    Color? surfaceAlt,
    Color? border,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? accent,
    Color? accentSoft,
    Color? onAccent,
    Color? navBackground,
    Color? navForeground,
    Color? success,
    Color? successSoft,
    Color? danger,
    Color? dangerSoft,
    Color? warning,
    Color? warningSoft,
    Color? info,
    Color? infoSoft,
    AppUiStyle? uiStyle,
  }) =>
      AppThemeColors(
        background: background ?? this.background,
        surface: surface ?? this.surface,
        surfaceAlt: surfaceAlt ?? this.surfaceAlt,
        border: border ?? this.border,
        textPrimary: textPrimary ?? this.textPrimary,
        textSecondary: textSecondary ?? this.textSecondary,
        textTertiary: textTertiary ?? this.textTertiary,
        accent: accent ?? this.accent,
        accentSoft: accentSoft ?? this.accentSoft,
        onAccent: onAccent ?? this.onAccent,
        navBackground: navBackground ?? this.navBackground,
        navForeground: navForeground ?? this.navForeground,
        success: success ?? this.success,
        successSoft: successSoft ?? this.successSoft,
        danger: danger ?? this.danger,
        dangerSoft: dangerSoft ?? this.dangerSoft,
        warning: warning ?? this.warning,
        warningSoft: warningSoft ?? this.warningSoft,
        info: info ?? this.info,
        infoSoft: infoSoft ?? this.infoSoft,
        uiStyle: uiStyle ?? this.uiStyle,
      );

  @override
  AppThemeColors lerp(AppThemeColors? other, double t) {
    if (other == null) return this;
    return AppThemeColors(
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceAlt: Color.lerp(surfaceAlt, other.surfaceAlt, t)!,
      border: Color.lerp(border, other.border, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textTertiary: Color.lerp(textTertiary, other.textTertiary, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      navBackground: Color.lerp(navBackground, other.navBackground, t)!,
      navForeground: Color.lerp(navForeground, other.navForeground, t)!,
      success: Color.lerp(success, other.success, t)!,
      successSoft: Color.lerp(successSoft, other.successSoft, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      dangerSoft: Color.lerp(dangerSoft, other.dangerSoft, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      warningSoft: Color.lerp(warningSoft, other.warningSoft, t)!,
      info: Color.lerp(info, other.info, t)!,
      infoSoft: Color.lerp(infoSoft, other.infoSoft, t)!,
      uiStyle: t < 0.5 ? uiStyle : other.uiStyle,
    );
  }

  /// 便捷取用。若当前 ThemeData 未挂载扩展（如测试里用裸 ThemeData、
  /// 或第三方页面），回退为按当前 colorScheme 现算的一份配色，
  /// 保证取色永不返回 null（避免 Null check operator 崩溃）。
  static AppThemeColors of(BuildContext context) {
    final theme = Theme.of(context);
    final ext = theme.extension<AppThemeColors>();
    if (ext != null) return ext;
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return AppThemeColors(
      background: scheme.surface,
      surface: scheme.surfaceContainerLowest,
      surfaceAlt: scheme.surfaceContainerHighest,
      border: scheme.outlineVariant,
      textPrimary: scheme.onSurface,
      textSecondary: scheme.onSurfaceVariant,
      textTertiary: scheme.onSurfaceVariant.withOpacity(0.7),
      accent: scheme.primary,
      accentSoft: scheme.primaryContainer,
      onAccent: scheme.onPrimary,
      navBackground: theme.appBarTheme.backgroundColor ?? scheme.surface,
      navForeground: scheme.onSurface,
      success: dark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
      successSoft: dark ? const Color(0xFF14361F) : const Color(0xFFDCFCE7),
      danger: dark ? const Color(0xFFF87171) : const Color(0xFFB91C1C),
      dangerSoft: dark ? const Color(0xFF3B1D1D) : const Color(0xFFFEE2E2),
      warning: dark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
      warningSoft: dark ? const Color(0xFF272115) : const Color(0xFFFFF8C5),
      info: dark ? const Color(0xFF6BA6FF) : const Color(0xFF1A4B8C),
      infoSoft: dark ? const Color(0xFF132238) : const Color(0xFFDCE6F2),
    );
  }
}
