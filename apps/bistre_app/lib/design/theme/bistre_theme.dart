import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import 'bistre_contrast.dart';
import 'bistre_palettes.dart';
import 'bistre_theme_metrics.dart';

export 'bistre_contrast.dart';
export 'bistre_oklch.dart';
export 'bistre_palettes.dart';
export 'bistre_theme_metrics.dart';

/// Curated Sepia Atelier accent presets plus custom user hex support.
@immutable
class BistreAccentOption {
  const BistreAccentOption({
    required this.id,
    required this.dayPrimary,
    required this.dayBrass,
    required this.nightPrimary,
    required this.nightBrass,
  });

  factory BistreAccentOption._p(String id, String hex) {
    final c = parseHexColorCsv(hex);
    return BistreAccentOption(
      id: id,
      dayPrimary: c[0],
      dayBrass: c[1],
      nightPrimary: c[2],
      nightBrass: c[3],
    );
  }

  final String id;
  final Color dayPrimary, dayBrass, nightPrimary, nightBrass;

  static final List<BistreAccentOption> presets =
      List<BistreAccentOption>.unmodifiable(<BistreAccentOption>[
        BistreAccentOption._p('brass', 'FF764A0E,FF6F400F,FFD8A875,FFE5BC80'),
        BistreAccentOption._p('wax', 'FF57351C,FF794B0B,FFD6A675,FFE5BC80'),
        BistreAccentOption._p('umber', 'FF643B21,FF74491A,FFD29F7B,FFE1B382'),
        BistreAccentOption._p('ochre', 'FF795001,FF714415,FFE0B675,FFE4C586'),
        BistreAccentOption._p('pine', 'FF22583C,FF245D48,FF87C49D,FF93D2B4'),
        BistreAccentOption._p('cobalt', 'FF214A7C,FF21557E,FF81B4E9,FF8EC6F0'),
        BistreAccentOption._p('slate', 'FF3D4C5A,FF415966,FFA0B5C6,FFA8C5D4'),
        BistreAccentOption._p('plum', 'FF62355C,FF644169,FFD09DCB,FFD7AFDD'),
      ]);

  static BistreAccentOption byId(String id) =>
      presets.firstWhere((p) => p.id == id, orElse: () => presets.first);

  static Color? tryParseHex(String raw) {
    final argb = BistreContrast.tryParseHexArgb(raw);
    return argb == null ? null : Color(argb);
  }

  static Color highContrastInkOn(Color bg) =>
      Color(BistreContrast.bestOnFill(bg.toARGB32()));

  static Color opaqueStateFill(
    Color fill, {
    required Color onFill,
    double amount = 0.14,
    double minRatio = 4.5,
  }) => Color(
    BistreContrast.opaqueStateFill(
      fill.toARGB32(),
      onFillArgb: onFill.toARGB32(),
      amount: amount,
      minRatio: minRatio,
    ),
  );

  static double contrastRatio(Color a, Color b) =>
      BistreContrast.contrastRatio(a.toARGB32(), b.toARGB32());

  static double apcaAbsLc(Color text, Color background) =>
      BistreContrast.apcaAbsLc(text.toARGB32(), background.toARGB32());

  static Color readableInk(
    Color ink,
    List<Color> surfaces,
    Color toward, {
    double minRatio = 4.5,
  }) => Color(
    BistreContrast.ensureContrast(
      ink.toARGB32(),
      <int>[for (final s in surfaces) s.toARGB32()],
      towardArgb: toward.toARGB32(),
      minRatio: minRatio,
    ),
  );
}

/// Calibrated Sepia Book color tokens anchored to `apps/bistre_app/assets/icons/bistre-icon.svg`.
/// Every text/background pair is mathematically verified WCAG AA (>=4.5:1) or AAA (>=7.5:1).
@immutable
class BistreThemeData {
  const BistreThemeData({
    required this.isDark,
    required this.bgCanvas,
    required this.bgSurface,
    required this.bgElevated,
    required this.inkPrimary,
    required this.inkSecondary,
    required this.inkMuted,
    required this.accentWax,
    required this.onAccentWax,
    required this.accentBrass,
    required this.statusOk,
    required this.statusWarn,
    required this.statusErr,
    required this.borderHairline,
    Color? borderControl,
    required this.selectionFill,
    required this.hoverTint,
    required this.scrim,
    required this.windowBorder,
    this.typography = BistreTypographyConfig.defaults,
    this.reducedEffects = false,
    this.syntaxThemeId = '',
    this.codeBg,
  }) : _borderControl = borderControl;

  factory BistreThemeData._p(bool isDark, String hex) {
    final c = parseHexColorCsv(hex);
    return BistreThemeData(
      isDark: isDark,
      bgCanvas: c[0],
      bgSurface: c[1],
      bgElevated: c[2],
      inkPrimary: c[3],
      inkSecondary: c[4],
      inkMuted: c[5],
      accentWax: c[6],
      onAccentWax: c[7],
      accentBrass: c[8],
      statusOk: c[9],
      statusWarn: c[10],
      statusErr: c[11],
      borderHairline: c[12],
      borderControl: c[13],
      selectionFill: c[14],
      hoverTint: c[15],
      scrim: c[16],
      windowBorder: c[17],
      codeBg: c[18],
    );
  }

  final bool isDark, reducedEffects;
  final Color bgCanvas, bgSurface, bgElevated, inkPrimary, inkSecondary;
  final Color inkMuted, accentWax, onAccentWax, accentBrass, statusOk;
  final Color statusWarn, statusErr, borderHairline;
  final Color? _borderControl, codeBg;
  final Color selectionFill, hoverTint, scrim, windowBorder;
  final BistreTypographyConfig typography;
  final String syntaxThemeId;

  Color get borderControl => _borderControl ?? borderHairline;
  String get effectiveSyntaxThemeId => syntaxThemeId;

  /// Resolves a complete theme combining color preset, accent, typography, and contrast overrides.
  static BistreThemeData resolve({
    required bool isDark,
    String themeId = '',
    String accentPreset = 'brass',
    String customAccentHex = '',
    BistreTypographyConfig typography = BistreTypographyConfig.defaults,
    bool reducedEffects = false,
    String syntaxThemeId = '',
    BistreCustomThemeOverrides customTheme = BistreCustomThemeOverrides.empty,
    bool highContrast = false,
  }) => resolveBistreThemeData(
    isDark: isDark,
    themeId: themeId,
    accentPreset: accentPreset,
    customAccentHex: customAccentHex,
    typography: typography,
    reducedEffects: reducedEffects,
    syntaxThemeId: syntaxThemeId,
    customTheme: customTheme,
    highContrast: highContrast,
  );

  static final Map<(bool, bool, Color, Color), List<BoxShadow>> _shadowCache =
      <(bool, bool, Color, Color), List<BoxShadow>>{};

  List<BoxShadow> _cachedShadow(
    bool floating,
    (double, double, double) dark,
    (double, double, double) light,
  ) {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (floating, isDark, scrim, inkPrimary);
    final cached = _shadowCache[key];
    if (cached != null) return cached;
    if (_shadowCache.length >= 16) _shadowCache.clear();
    final s = isDark ? dark : light;
    final color = (isDark ? scrim : inkPrimary).withValues(alpha: s.$1);
    return _shadowCache[key] = List<BoxShadow>.unmodifiable(<BoxShadow>[
      BoxShadow(color: color, blurRadius: s.$2, offset: Offset(0, s.$3)),
    ]);
  }

  List<BoxShadow> get cardShadow =>
      _cachedShadow(false, (0.34, 10, 3), (0.06, 10, 3));

  List<BoxShadow> get floatingShadow =>
      _cachedShadow(true, (0.36, 16, 6), (0.09, 16, 6));

  static const BistreThemeData warmSepia = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFF6F4F0),
    bgSurface: Color(0xFFEBE8E5),
    bgElevated: Color(0xFFFDFBFA),
    inkPrimary: Color(0xFF1C1814),
    inkSecondary: Color(0xFF4A433E),
    inkMuted: Color(0xFF605954),
    accentWax: Color(0xFF57351C),
    onAccentWax: Color(0xFFFCFAF7),
    accentBrass: Color(0xFF794B0B),
    statusOk: Color(0xFF285E41),
    statusWarn: Color(0xFF7E4E11),
    statusErr: Color(0xFF862A2B),
    borderHairline: Color(0x241C1814),
    borderControl: Color(0xFF6D6660),
    selectionFill: Color(0x36C8923E),
    hoverTint: Color(0x121C1814),
    scrim: Color(0x4D1C1814),
    windowBorder: Color(0xFFD5D0C8),
    codeBg: Color(0xFFEAE7E2),
  );

  static const BistreThemeData warmDark = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF1A1816),
    bgSurface: Color(0xFF24211F),
    bgElevated: Color(0xFF2E2B28),
    inkPrimary: Color(0xFFE6E1DB),
    inkSecondary: Color(0xFFC0BBB5),
    inkMuted: Color(0xFFA39E98),
    accentWax: Color(0xFFD6A675),
    onAccentWax: Color(0xFF161411),
    accentBrass: Color(0xFFE5BC80),
    statusOk: Color(0xFF86C49D),
    statusWarn: Color(0xFFDFB173),
    statusErr: Color(0xFFDF8982),
    borderHairline: Color(0x24E6E1DB),
    borderControl: Color(0xFF938E88),
    selectionFill: Color(0x3DE5BC80),
    hoverTint: Color(0x14E6E1DB),
    scrim: Color(0xA60B0A09),
    windowBorder: Color(0xFF3E3B37),
    codeBg: Color(0xFF161514),
  );

  Color contextSegmentColor(String kind) =>
      Color(BistreContrast.contextSegmentArgb(kind, isDark: isDark));

  Color storageSegmentColor(String kind) =>
      Color(BistreContrast.storageSegmentArgb(kind, isDark: isDark));

  Color get contextRingTrack => Color(isDark ? 0xFF4F4943 : 0xFFCAC0B2);

  Color recessedSurfaceOn(
    Color hostSurface, {
    double lightDepth = 0.055,
    double darkDepth = 0.42,
  }) => Color.lerp(
    hostSurface,
    isDark ? scrim.withValues(alpha: 1.0) : inkPrimary,
    isDark ? darkDepth : lightDepth,
  )!;

  Color get bgRecessed => recessedSurfaceOn(bgSurface);

  Color surfaceWash(
    Color surface, {
    required double darkAlpha,
    required double lightAlpha,
    Color? highContrastSurface,
    Color? blendOver,
  }) {
    if (reducedEffects) {
      return (highContrastSurface ?? surface).withValues(alpha: 1.0);
    }
    final tinted = surface.withValues(alpha: isDark ? darkAlpha : lightAlpha);
    return blendOver == null ? tinted : BistreHsv.blendOver(tinted, blendOver);
  }

  /// Borderless tonal active-selection fill calibrated for clear figure-ground
  /// separation on [hostSurface] across Light, Sepia, Dark, Pure Black, and HC.
  Color activeSelectionFill(Color hostSurface) => surfaceWash(
    accentWax,
    darkAlpha: 0.18,
    lightAlpha: 0.12,
    blendOver: hostSurface,
    highContrastSurface: bgElevated,
  );

  /// Disabled-control ink guaranteed to remain legible (`>= Lc 30`) across all themes.
  Color get disabledInk => reducedEffects ? inkSecondary : inkMuted;

  Color get codeCardSurface => syntaxThemeId.isEmpty
      ? (codeBg ??
            (isDark
                ? (Color.lerp(bgCanvas, bgSurface, 0.55) ?? bgSurface)
                : BistreSyntaxPalette.sepiaWarm.background))
      : BistreSyntaxPalette.forId(syntaxThemeId, isDark: isDark).background;

  List<Object?> get _props => <Object?>[
    isDark,
    bgCanvas,
    bgSurface,
    bgElevated,
    inkPrimary,
    inkSecondary,
    inkMuted,
    accentWax,
    onAccentWax,
    accentBrass,
    statusOk,
    statusWarn,
    statusErr,
    borderHairline,
    borderControl,
    selectionFill,
    hoverTint,
    scrim,
    windowBorder,
    typography,
    reducedEffects,
    syntaxThemeId,
    codeBg,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreThemeData && listEquals(_props, other._props));

  @override
  int get hashCode => Object.hashAll(_props);
}

/// Curated color themes with plain everyday names and WCAG-verified contrast ratios.
@immutable
class BistreThemePreset {
  const BistreThemePreset({required this.id, required this.theme});

  final String id;
  final BistreThemeData theme;

  static BistreThemePreset _p(String id, bool dark, String hex) =>
      BistreThemePreset(id: id, theme: BistreThemeData._p(dark, hex));

  static final List<BistreThemePreset> presets =
      List<BistreThemePreset>.unmodifiable(<BistreThemePreset>[
        const BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
        _p(
          'sepia',
          false,
          'FFF3E8DA,FFECDFD1,FFF9EFE4,FF201712,FF493B31,FF5D5046,FF532F16,FFFCF7EF,FF704205,FF235438,FF73450B,FF7C2425,30523D2B,FF67594E,3DA87028,14201712,52201712,FFCFC0B0,FFE8DCCF',
        ),
        const BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
        _p(
          'pure_black',
          true,
          'FF060606,FF141311,FF201E1C,FFDEDAD4,FFB7B3AD,FF98938D,FFD4A371,FF0A0908,FFE5BC80,FF85C39C,FFDFB070,FFDB847E,2EDEDAD4,FF8A857F,42E5BC80,1ADEDAD4,AD000000,FF2F2D2A,FF0E0E0D',
        ),
      ]);

  static String migratePresetId(String id) => switch (id) {
    'day' || 'sepia' || 'night' || 'pure_black' => id,
    _ => 'day',
  };

  static String normalizeSettingTheme(String id) =>
      id == 'system' ? 'system' : migratePresetId(id);

  static BistreThemePreset? tryById(String id) =>
      presets.where((p) => p.id == id).firstOrNull;

  static BistreThemePreset resolvePreset(
    String themeId, {
    required bool isDark,
  }) => tryById(activePresetId(themeId, isDark: isDark))!;

  static bool isDarkFor(String themeId, {required bool systemIsDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? systemIsDark
      : tryById(migratePresetId(themeId))!.theme.isDark;

  static String activePresetId(String themeId, {required bool isDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? (isDark ? 'night' : 'day')
      : migratePresetId(themeId);
}

class BistreTheme extends InheritedWidget {
  const BistreTheme({super.key, required this.data, required super.child});

  final BistreThemeData data;

  static BistreThemeData? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BistreTheme>()?.data;

  static BistreThemeData of(BuildContext context) {
    final inherited = context.dependOnInheritedWidgetOfExactType<BistreTheme>();
    assert(inherited != null, 'BistreTheme missing above context.');
    return inherited!.data;
  }

  @override
  bool updateShouldNotify(BistreTheme oldWidget) => data != oldWidget.data;
}
