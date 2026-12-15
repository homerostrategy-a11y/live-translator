import 'dart:ui' show FontFeature, lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/settings.dart';

const segmentStyle = ButtonStyle(
  visualDensity: VisualDensity.standard, tapTargetSize: MaterialTapTargetSize.padded,
  minimumSize: WidgetStatePropertyAll(Size.square(44)),
  padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 4, vertical: 3)),
);

/// Complete semantic visual token set for one [AppSkinId] look, interpolated smoothly by
/// [AnimatedTheme] whenever the user switches skins.
@immutable
class AppSkinPalette extends ThemeExtension<AppSkinPalette> {
  final AppSkinId skinId;
  final Brightness brightness;
  final bool isTrueOled;
  final bool useEditorialSerif;

  // Canvas & layered surfaces
  final Color bg;
  final Color bgSecondary;
  final Color paneHeardBg;
  final Color paneTranslationBg;
  final Color surface;
  final Color surfaceAlt;
  final Color border;
  final Color borderStrong;

  // Semantic accents & interactive tokens
  final Color accentPrimary;
  final Color accentYou;
  final Color accentThem;
  final Color accentWarn;
  final Color accentDanger;
  final Color errorText;
  final Color startButtonBg;
  final Color startButtonFg;
  final Color stopButtonBg;
  final Color stopButtonFg;
  final Color finishingButtonBg;
  final Color finishingButtonFg;

  // Typography
  final Color textPrimary;
  final Color textSecondary;

  // Geometry
  final double cardRadius;
  final double pillRadius;

  const AppSkinPalette({
    required this.skinId,
    required this.brightness,
    this.isTrueOled = false,
    this.useEditorialSerif = false,
    required this.bg,
    required this.bgSecondary,
    required this.paneHeardBg,
    required this.paneTranslationBg,
    required this.surface,
    required this.surfaceAlt,
    required this.border,
    required this.borderStrong,
    required this.accentPrimary,
    required this.accentYou,
    required this.accentThem,
    required this.accentWarn,
    required this.accentDanger,
    required this.errorText,
    required this.startButtonBg,
    required this.startButtonFg,
    required this.stopButtonBg,
    required this.stopButtonFg,
    required this.finishingButtonBg,
    required this.finishingButtonFg,
    required this.textPrimary,
    required this.textSecondary,
    this.cardRadius = 14.0,
    this.pillRadius = 9.0,
  });

  bool get isLight => brightness == Brightness.light;

  String? get headingFontFamily => useEditorialSerif ? 'Georgia' : null;

  List<String>? get headingFontFallback => useEditorialSerif
      ? const ['Noto Serif CJK SC', 'Noto Serif SC', 'Songti SC', 'SimSun', 'serif']
      : null;

  List<BoxShadow> get cardShadows => isTrueOled
      ? const []
      : isLight
          ? [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.045),
                blurRadius: 10,
                offset: const Offset(0, 3),
              ),
            ]
          : [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.22),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ];

  @override
  AppSkinPalette copyWith({
    AppSkinId? skinId,
    Brightness? brightness,
    bool? isTrueOled,
    bool? useEditorialSerif,
    Color? bg,
    Color? bgSecondary,
    Color? paneHeardBg,
    Color? paneTranslationBg,
    Color? surface,
    Color? surfaceAlt,
    Color? border,
    Color? borderStrong,
    Color? accentPrimary,
    Color? accentYou,
    Color? accentThem,
    Color? accentWarn,
    Color? accentDanger,
    Color? errorText,
    Color? startButtonBg,
    Color? startButtonFg,
    Color? stopButtonBg,
    Color? stopButtonFg,
    Color? finishingButtonBg,
    Color? finishingButtonFg,
    Color? textPrimary,
    Color? textSecondary,
    double? cardRadius,
    double? pillRadius,
  }) {
    return AppSkinPalette(
      skinId: skinId ?? this.skinId,
      brightness: brightness ?? this.brightness,
      isTrueOled: isTrueOled ?? this.isTrueOled,
      useEditorialSerif: useEditorialSerif ?? this.useEditorialSerif,
      bg: bg ?? this.bg,
      bgSecondary: bgSecondary ?? this.bgSecondary,
      paneHeardBg: paneHeardBg ?? this.paneHeardBg,
      paneTranslationBg: paneTranslationBg ?? this.paneTranslationBg,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      accentPrimary: accentPrimary ?? this.accentPrimary,
      accentYou: accentYou ?? this.accentYou,
      accentThem: accentThem ?? this.accentThem,
      accentWarn: accentWarn ?? this.accentWarn,
      accentDanger: accentDanger ?? this.accentDanger,
      errorText: errorText ?? this.errorText,
      startButtonBg: startButtonBg ?? this.startButtonBg,
      startButtonFg: startButtonFg ?? this.startButtonFg,
      stopButtonBg: stopButtonBg ?? this.stopButtonBg,
      stopButtonFg: stopButtonFg ?? this.stopButtonFg,
      finishingButtonBg: finishingButtonBg ?? this.finishingButtonBg,
      finishingButtonFg: finishingButtonFg ?? this.finishingButtonFg,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      cardRadius: cardRadius ?? this.cardRadius,
      pillRadius: pillRadius ?? this.pillRadius,
    );
  }

  @override
  AppSkinPalette lerp(covariant ThemeExtension<AppSkinPalette>? other, double t) {
    if (other is! AppSkinPalette) return this;
    final pickSecond = t >= 0.5;
    return AppSkinPalette(
      skinId: pickSecond ? other.skinId : skinId,
      brightness: pickSecond ? other.brightness : brightness,
      isTrueOled: pickSecond ? other.isTrueOled : isTrueOled,
      useEditorialSerif: pickSecond ? other.useEditorialSerif : useEditorialSerif,
      bg: Color.lerp(bg, other.bg, t)!,
      bgSecondary: Color.lerp(bgSecondary, other.bgSecondary, t)!,
      paneHeardBg: Color.lerp(paneHeardBg, other.paneHeardBg, t)!,
      paneTranslationBg: Color.lerp(paneTranslationBg, other.paneTranslationBg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceAlt: Color.lerp(surfaceAlt, other.surfaceAlt, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      accentPrimary: Color.lerp(accentPrimary, other.accentPrimary, t)!,
      accentYou: Color.lerp(accentYou, other.accentYou, t)!,
      accentThem: Color.lerp(accentThem, other.accentThem, t)!,
      accentWarn: Color.lerp(accentWarn, other.accentWarn, t)!,
      accentDanger: Color.lerp(accentDanger, other.accentDanger, t)!,
      errorText: Color.lerp(errorText, other.errorText, t)!,
      startButtonBg: Color.lerp(startButtonBg, other.startButtonBg, t)!,
      startButtonFg: Color.lerp(startButtonFg, other.startButtonFg, t)!,
      stopButtonBg: Color.lerp(stopButtonBg, other.stopButtonBg, t)!,
      stopButtonFg: Color.lerp(stopButtonFg, other.stopButtonFg, t)!,
      finishingButtonBg: Color.lerp(finishingButtonBg, other.finishingButtonBg, t)!,
      finishingButtonFg: Color.lerp(finishingButtonFg, other.finishingButtonFg, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      cardRadius: lerpDouble(cardRadius, other.cardRadius, t) ?? cardRadius,
      pillRadius: lerpDouble(pillRadius, other.pillRadius, t) ?? pillRadius,
    );
  }
}

class AppTheme {
  // Legacy baseline constants preserved for fallback compatibility.
  static const Color bg = Color(0xFF0B0F17);
  static const Color surface = Color(0xFF151D2B);
  static const Color surfaceAlt = Color(0xFF1D2738);
  static const Color border = Color(0xFF293548);
  static const Color accentYou = Color(0xFF60A5FA);
  static const Color accentThem = Color(0xFF34D399);
  static const Color accentWarn = Color(0xFFFBBF24);
  static const Color accentDanger = Color(0xFFEF4444);
  static const Color textPrimary = Color(0xFFF1F5F9);
  static const Color textSecondary = Color(0xFF94A3B8);

  static const List<FontFeature> tabularNums = [FontFeature.tabularFigures()];

  static const AppSkinPalette _obsidianStudio = AppSkinPalette(
    skinId: AppSkinId.obsidianStudio,
    brightness: Brightness.dark,
    bg: Color(0xFF0B0F17),
    bgSecondary: Color(0xFF101724),
    paneHeardBg: Color(0xFF0C111A),
    paneTranslationBg: Color(0xFF111826),
    surface: Color(0xFF151D2B),
    surfaceAlt: Color(0xFF1D2738),
    border: Color(0xFF293548),
    borderStrong: Color(0xFF384860),
    accentPrimary: Color(0xFF3B82F6),
    accentYou: Color(0xFF60A5FA),
    accentThem: Color(0xFF34D399),
    accentWarn: Color(0xFFFBBF24),
    accentDanger: Color(0xFFEF4444),
    errorText: Color(0xFFFCA5A5),
    startButtonBg: Color(0xFF2563EB),
    startButtonFg: Color(0xFFFFFFFF),
    stopButtonBg: Color(0xFFB91C1C),
    stopButtonFg: Color(0xFFFFFFFF),
    finishingButtonBg: Color(0xFFF59E0B),
    finishingButtonFg: Color(0xFF0B0F17),
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFF94A3B8),
    cardRadius: 14.0,
    pillRadius: 9.0,
  );

  static const AppSkinPalette _odysseusIvory = AppSkinPalette(
    skinId: AppSkinId.odysseusIvory,
    brightness: Brightness.light,
    useEditorialSerif: true,
    bg: Color(0xFFF6F1E7),
    bgSecondary: Color(0xFFEFE8DA),
    paneHeardBg: Color(0xFFF2ECE0),
    paneTranslationBg: Color(0xFFFCF9F2),
    surface: Color(0xFFFAF6EE),
    surfaceAlt: Color(0xFFEFE9DC),
    border: Color(0xFFD8CEBC),
    borderStrong: Color(0xFFC2B49C),
    accentPrimary: Color(0xFF1B4F8C),
    accentYou: Color(0xFF1B4F8C),
    accentThem: Color(0xFFB83227),
    accentWarn: Color(0xFF9A5B00),
    accentDanger: Color(0xFFB91C1C),
    errorText: Color(0xFF991B1B),
    startButtonBg: Color(0xFF1B4F8C),
    startButtonFg: Color(0xFFFFFDF9),
    stopButtonBg: Color(0xFFA61C1C),
    stopButtonFg: Color(0xFFFFFDF9),
    finishingButtonBg: Color(0xFF8A4B00),
    finishingButtonFg: Color(0xFFFFFDF9),
    textPrimary: Color(0xFF162032),
    textSecondary: Color(0xFF4E5B6E),
    cardRadius: 12.0,
    pillRadius: 8.0,
  );

  static const AppSkinPalette _shenzhenJade = AppSkinPalette(
    skinId: AppSkinId.shenzhenJade,
    brightness: Brightness.dark,
    bg: Color(0xFF091110),
    bgSecondary: Color(0xFF0E1A18),
    paneHeardBg: Color(0xFF0B1413),
    paneTranslationBg: Color(0xFF101D1B),
    surface: Color(0xFF13221F),
    surfaceAlt: Color(0xFF1B2E2B),
    border: Color(0xFF26403B),
    borderStrong: Color(0xFF355851),
    accentPrimary: Color(0xFF2EC4B6),
    accentYou: Color(0xFFF2B84B),
    accentThem: Color(0xFF38D9A9),
    accentWarn: Color(0xFFF59F00),
    accentDanger: Color(0xFFEF4444),
    errorText: Color(0xFFFCA5A5),
    startButtonBg: Color(0xFF0F766E),
    startButtonFg: Color(0xFFF8FAFC),
    stopButtonBg: Color(0xFFB91C1C),
    stopButtonFg: Color(0xFFF8FAFC),
    finishingButtonBg: Color(0xFFF2B84B),
    finishingButtonFg: Color(0xFF091110),
    textPrimary: Color(0xFFECFDF5),
    textSecondary: Color(0xFF96B5AE),
    cardRadius: 15.0,
    pillRadius: 10.0,
  );

  static const AppSkinPalette _amoledMidnight = AppSkinPalette(
    skinId: AppSkinId.amoledMidnight,
    brightness: Brightness.dark,
    isTrueOled: true,
    bg: Color(0xFF000000),
    bgSecondary: Color(0xFF05070B),
    paneHeardBg: Color(0xFF000000),
    paneTranslationBg: Color(0xFF06090F),
    surface: Color(0xFF0A0D14),
    surfaceAlt: Color(0xFF121722),
    border: Color(0xFF1F2937),
    borderStrong: Color(0xFF334155),
    accentPrimary: Color(0xFF38BDF8),
    accentYou: Color(0xFF38BDF8),
    accentThem: Color(0xFF4ADE80),
    accentWarn: Color(0xFFFACC15),
    accentDanger: Color(0xFFF87171),
    errorText: Color(0xFFFECACA),
    startButtonBg: Color(0xFF0369A1),
    startButtonFg: Color(0xFFFFFFFF),
    stopButtonBg: Color(0xFFB91C1C),
    stopButtonFg: Color(0xFFFFFFFF),
    finishingButtonBg: Color(0xFFFACC15),
    finishingButtonFg: Color(0xFF000000),
    textPrimary: Color(0xFFF8FAFC),
    textSecondary: Color(0xFF94A3B8),
    cardRadius: 16.0,
    pillRadius: 11.0,
  );

  static const AppSkinPalette _nordicDaylight = AppSkinPalette(
    skinId: AppSkinId.nordicDaylight,
    brightness: Brightness.light,
    bg: Color(0xFFF1F5F9),
    bgSecondary: Color(0xFFE8EEF5),
    paneHeardBg: Color(0xFFF3F6FA),
    paneTranslationBg: Color(0xFFFFFFFF),
    surface: Color(0xFFFFFFFF),
    surfaceAlt: Color(0xFFEEF2F7),
    border: Color(0xFFCBD5E1),
    borderStrong: Color(0xFF94A3B8),
    accentPrimary: Color(0xFF2563EB),
    accentYou: Color(0xFF1D4ED8),
    accentThem: Color(0xFF047857),
    accentWarn: Color(0xFFB45309),
    accentDanger: Color(0xFFDC2626),
    errorText: Color(0xFF991B1B),
    startButtonBg: Color(0xFF1D4ED8),
    startButtonFg: Color(0xFFFFFFFF),
    stopButtonBg: Color(0xFFB91C1C),
    stopButtonFg: Color(0xFFFFFFFF),
    finishingButtonBg: Color(0xFF92400E),
    finishingButtonFg: Color(0xFFFFFFFF),
    textPrimary: Color(0xFF0F172A),
    textSecondary: Color(0xFF475569),
    cardRadius: 12.0,
    pillRadius: 8.0,
  );

  static const AppSkinPalette _imperialLounge = AppSkinPalette(
    skinId: AppSkinId.imperialLounge,
    brightness: Brightness.dark,
    useEditorialSerif: true,
    bg: Color(0xFF110D14),
    bgSecondary: Color(0xFF19131E),
    paneHeardBg: Color(0xFF130F17),
    paneTranslationBg: Color(0xFF1A1420),
    surface: Color(0xFF1E1726),
    surfaceAlt: Color(0xFF292033),
    border: Color(0xFF3B2E4A),
    borderStrong: Color(0xFF523F66),
    accentPrimary: Color(0xFFEAB308),
    accentYou: Color(0xFFFACC15),
    accentThem: Color(0xFF2DD4BF),
    accentWarn: Color(0xFFFB923C),
    accentDanger: Color(0xFFF43F5E),
    errorText: Color(0xFFFDA4AF),
    startButtonBg: Color(0xFFEAB308),
    startButtonFg: Color(0xFF140F1A),
    stopButtonBg: Color(0xFFBE123C),
    stopButtonFg: Color(0xFFFFF5F7),
    finishingButtonBg: Color(0xFFFB923C),
    finishingButtonFg: Color(0xFF140F1A),
    textPrimary: Color(0xFFFAF5FF),
    textSecondary: Color(0xFFB3A4C4),
    cardRadius: 16.0,
    pillRadius: 10.0,
  );

  static AppSkinPalette paletteFor(AppSkinId id) => switch (id) {
        AppSkinId.obsidianStudio => _obsidianStudio,
        AppSkinId.odysseusIvory => _odysseusIvory,
        AppSkinId.shenzhenJade => _shenzhenJade,
        AppSkinId.amoledMidnight => _amoledMidnight,
        AppSkinId.nordicDaylight => _nordicDaylight,
        AppSkinId.imperialLounge => _imperialLounge,
      };

  static AppSkinPalette of(BuildContext context) =>
      Theme.of(context).extension<AppSkinPalette>() ?? _obsidianStudio;

  static ThemeData dark() => themeFor(AppSkinId.obsidianStudio);

  // Session updates rebuild the home screen often; each skin's Material theme is immutable.
  static final _themes = <AppSkinId, ThemeData>{};
  static ThemeData themeFor(AppSkinId skinId) => _themes.putIfAbsent(skinId, () => _buildTheme(skinId));

  static ThemeData _buildTheme(AppSkinId skinId) {
    final p = paletteFor(skinId);
    final isLight = p.isLight;

    final scheme = (isLight ? ColorScheme.light : ColorScheme.dark)(
      surface: p.surface,
      primary: p.accentPrimary,
      onPrimary: p.startButtonFg,
      secondary: p.accentThem,
      onSecondary: isLight ? Colors.white : p.bg,
      error: p.accentDanger,
      onSurface: p.textPrimary,
      onSurfaceVariant: p.textSecondary,
      outline: p.border,
      outlineVariant: p.borderStrong,
      surfaceContainerHighest: p.surfaceAlt,
    );

    final overlayStyle = (isLight ? SystemUiOverlayStyle.dark : SystemUiOverlayStyle.light).copyWith(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: p.surface,
      systemNavigationBarIconBrightness: isLight ? Brightness.dark : Brightness.light,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: p.brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: p.bg,
      extensions: <ThemeExtension<dynamic>>[p],
      cardTheme: CardThemeData(
        color: p.surface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(p.cardRadius),
          side: BorderSide(color: p.border),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: p.surface,
        foregroundColor: p.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: overlayStyle,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: p.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(p.cardRadius + 6)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(p.cardRadius + 4),
          side: BorderSide(color: p.border),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(p.cardRadius - 2),
          side: BorderSide(color: p.border),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.surfaceAlt.withValues(alpha: isLight ? 0.55 : 0.45),
        labelStyle: TextStyle(color: p.textSecondary),
        hintStyle: TextStyle(color: p.textSecondary.withValues(alpha: 0.7)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(p.pillRadius + 1),
          borderSide: BorderSide(color: p.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(p.pillRadius + 1),
          borderSide: BorderSide(color: p.accentPrimary, width: 1.5),
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(p.pillRadius + 1),
          borderSide: BorderSide(color: p.border),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return p.accentPrimary.withValues(alpha: isLight ? 0.14 : 0.22);
            }
            return p.surfaceAlt.withValues(alpha: isLight ? 0.55 : 0.4);
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return isLight ? p.accentPrimary : p.textPrimary;
            }
            return p.textSecondary;
          }),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return BorderSide(color: p.accentPrimary.withValues(alpha: 0.65));
            }
            return BorderSide(color: p.border);
          }),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: p.surfaceAlt,
        selectedColor: p.accentPrimary.withValues(alpha: isLight ? 0.16 : 0.24),
        labelStyle: TextStyle(color: p.textPrimary, fontSize: 12),
        secondaryLabelStyle: TextStyle(color: p.accentPrimary, fontSize: 12, fontWeight: FontWeight.w600),
        side: BorderSide(color: p.border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(p.pillRadius)),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: isLight ? const Color(0xFF1E293B) : p.surfaceAlt,
        contentTextStyle: TextStyle(
          color: isLight ? const Color(0xFFF8FAFC) : p.textPrimary,
          fontSize: 13,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(p.pillRadius + 2),
          side: BorderSide(color: isLight ? Colors.transparent : p.borderStrong),
        ),
      ),
      dividerColor: p.border,
      dividerTheme: DividerThemeData(color: p.border, thickness: 1, space: 1),
      textTheme: TextTheme(
        titleLarge: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          color: p.textPrimary,
          fontFamily: p.headingFontFamily,
          fontFamilyFallback: p.headingFontFallback,
        ),
        titleMedium: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: p.textPrimary,
          fontFamily: p.headingFontFamily,
          fontFamilyFallback: p.headingFontFallback,
        ),
        bodyLarge: TextStyle(fontSize: 16, height: 1.4, color: p.textPrimary),
        bodyMedium: TextStyle(fontSize: 14, height: 1.4, color: p.textSecondary),
      ),
    );
  }
}
