import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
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

  final String id;
  final Color dayPrimary, dayBrass, nightPrimary, nightBrass;

  static const List<BistreAccentOption> presets = <BistreAccentOption>[
    BistreAccentOption(
      id: 'brass',
      dayPrimary: Color(0xFF764A0E),
      dayBrass: Color(0xFF6F400F),
      nightPrimary: Color(0xFFE5B581),
      nightBrass: Color(0xFFE5BC80),
    ),
    BistreAccentOption(
      id: 'wax',
      dayPrimary: Color(0xFF9B3A18),
      dayBrass: Color(0xFF875708),
      nightPrimary: Color(0xFFE8875E),
      nightBrass: Color(0xFFE6BC72),
    ),
    BistreAccentOption(
      id: 'umber',
      dayPrimary: Color(0xFF643B21),
      dayBrass: Color(0xFF74491A),
      nightPrimary: Color(0xFFE7B38E),
      nightBrass: Color(0xFFE1B382),
    ),
    BistreAccentOption(
      id: 'ochre',
      dayPrimary: Color(0xFF795001),
      dayBrass: Color(0xFF714415),
      nightPrimary: Color(0xFFE1B775),
      nightBrass: Color(0xFFE4C586),
    ),
    BistreAccentOption(
      id: 'pine',
      dayPrimary: Color(0xFF22583C),
      dayBrass: Color(0xFF245D48),
      nightPrimary: Color(0xFF8ECBA3),
      nightBrass: Color(0xFF93D2B4),
    ),
    BistreAccentOption(
      id: 'cobalt',
      dayPrimary: Color(0xFF214A7C),
      dayBrass: Color(0xFF21557E),
      nightPrimary: Color(0xFF8EC2F7),
      nightBrass: Color(0xFF8EC6F0),
    ),
    BistreAccentOption(
      id: 'slate',
      dayPrimary: Color(0xFF3D4C5A),
      dayBrass: Color(0xFF415966),
      nightPrimary: Color(0xFFABC1D2),
      nightBrass: Color(0xFFA8C5D4),
    ),
    BistreAccentOption(
      id: 'plum',
      dayPrimary: Color(0xFF62355C),
      dayBrass: Color(0xFF644169),
      nightPrimary: Color(0xFFE1ADDC),
      nightBrass: Color(0xFFD7AFDD),
    ),
  ];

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

  BistreThemeData copyWith({
    bool? isDark,
    Color? bgCanvas,
    Color? bgSurface,
    Color? bgElevated,
    Color? inkPrimary,
    Color? inkSecondary,
    Color? inkMuted,
    Color? accentWax,
    Color? onAccentWax,
    Color? accentBrass,
    Color? statusOk,
    Color? statusWarn,
    Color? statusErr,
    Color? borderHairline,
    Color? borderControl,
    Color? selectionFill,
    Color? hoverTint,
    Color? scrim,
    Color? windowBorder,
    BistreTypographyConfig? typography,
    bool? reducedEffects,
    String? syntaxThemeId,
    Color? codeBg,
  }) => BistreThemeData(
    isDark: isDark ?? this.isDark,
    bgCanvas: bgCanvas ?? this.bgCanvas,
    bgSurface: bgSurface ?? this.bgSurface,
    bgElevated: bgElevated ?? this.bgElevated,
    inkPrimary: inkPrimary ?? this.inkPrimary,
    inkSecondary: inkSecondary ?? this.inkSecondary,
    inkMuted: inkMuted ?? this.inkMuted,
    accentWax: accentWax ?? this.accentWax,
    onAccentWax: onAccentWax ?? this.onAccentWax,
    accentBrass: accentBrass ?? this.accentBrass,
    statusOk: statusOk ?? this.statusOk,
    statusWarn: statusWarn ?? this.statusWarn,
    statusErr: statusErr ?? this.statusErr,
    borderHairline: borderHairline ?? this.borderHairline,
    borderControl: borderControl ?? _borderControl,
    selectionFill: selectionFill ?? this.selectionFill,
    hoverTint: hoverTint ?? this.hoverTint,
    scrim: scrim ?? this.scrim,
    windowBorder: windowBorder ?? this.windowBorder,
    typography: typography ?? this.typography,
    reducedEffects: reducedEffects ?? this.reducedEffects,
    syntaxThemeId: syntaxThemeId ?? this.syntaxThemeId,
    codeBg: codeBg ?? this.codeBg,
  );

  /// Resolves a complete theme combining color preset, accent, typography, and contrast overrides.
  static BistreThemeData resolve({
    required bool isDark,
    String themeId = '',
    String accentPreset = 'preset',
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

  static final BoundedByteLruCache<(bool, bool, Color, Color), List<BoxShadow>>
  _shadowCache =
      BoundedByteLruCache<(bool, bool, Color, Color), List<BoxShadow>>(
        name: 'theme_shadows',
        maxEntries: 16,
        maxBytes: 4 * 1024,
      );

  List<BoxShadow> _cachedShadow(
    bool floating,
    (double, double, double) dark,
    (double, double, double) light,
  ) {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (floating, isDark, scrim, inkPrimary);
    if (_shadowCache.get(key) case final cached?) return cached;
    final s = isDark ? dark : light;
    final color = (isDark ? scrim : inkPrimary).withValues(alpha: s.$1);
    final shadows = List<BoxShadow>.unmodifiable(<BoxShadow>[
      BoxShadow(color: color, blurRadius: s.$2, offset: Offset(0, s.$3)),
    ]);
    _shadowCache.put(key, shadows, bytes: 128);
    return shadows;
  }

  List<BoxShadow> get floatingShadow =>
      _cachedShadow(true, (0.36, 16, 6), (0.09, 16, 6));

  static const BistreThemeData warmSepia = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFFCF9F2),
    bgSurface: Color(0xFFEAE2D3),
    bgElevated: Color(0xFFFFFDF9),
    inkPrimary: Color(0xFF17120E),
    inkSecondary: Color(0xFF453B33),
    inkMuted: Color(0xFF5A5047),
    accentWax: Color(0xFF9B3A18),
    onAccentWax: Color(0xFFFFFDF9),
    accentBrass: Color(0xFF875708),
    statusOk: Color(0xFF21593C),
    statusWarn: Color(0xFF7D4C0A),
    statusErr: Color(0xFF8E2829),
    borderHairline: Color(0x2E17120E),
    borderControl: Color(0xFF655B52),
    selectionFill: Color(0x33C88B2E),
    hoverTint: Color(0x0F17120E),
    scrim: Color(0x4A17120E),
    windowBorder: Color(0xFFD8CEBE),
    codeBg: Color(0xFFE6DFD2),
  );

  static const BistreThemeData warmDark = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF1A1714),
    bgSurface: Color(0xFF110F0D),
    bgElevated: Color(0xFF24201C),
    inkPrimary: Color(0xFFEFE8DE),
    inkSecondary: Color(0xFFC6BEB4),
    inkMuted: Color(0xFFA59D92),
    accentWax: Color(0xFFE8875E),
    onAccentWax: Color(0xFF14100D),
    accentBrass: Color(0xFFE6BC72),
    statusOk: Color(0xFF88CBA0),
    statusWarn: Color(0xFFE0B06A),
    statusErr: Color(0xFFFAA29A),
    borderHairline: Color(0x56EFE8DE),
    borderControl: Color(0xFF948C83),
    selectionFill: Color(0x3DE6BC72),
    hoverTint: Color(0x14EFE8DE),
    scrim: Color(0xA6080706),
    windowBorder: Color(0xFF332E29),
    codeBg: Color(0xFF12100E),
  );

  Color contextSegmentColor(String kind) =>
      Color(BistreContrast.contextSegmentArgb(kind, isDark: isDark));

  Color storageSegmentColor(String kind) =>
      Color(BistreContrast.storageSegmentArgb(kind, isDark: isDark));

  Color get contextRingTrack => reducedEffects
      ? borderControl
      : Color(
          BistreContrast.ensureBorderContrast(
            isDark ? 0xFF827B72 : 0xFF9B9082,
            <int>[
              bgCanvas.toARGB32(),
              bgSurface.toARGB32(),
              bgElevated.toARGB32(),
              if (codeBg case final code?) code.toARGB32(),
            ],
            isDark: isDark,
          ),
        );

  Color recessedSurfaceOn(
    Color hostSurface, {
    double lightDepth = 0.055,
    double darkDepth = 0.42,
  }) {
    if (!isDark) {
      return Color.lerp(hostSurface, inkPrimary, lightDepth)!;
    }
    final ok = BistreHsv.oklchFromColor(hostSurface);
    // Near-black surfaces (Pure Black bgCanvas) lift slightly so wells stay perceptible;
    // higher dark surfaces step down cleanly without colliding with bgCanvas.
    final step = (darkDepth * 0.075).clamp(0.018, 0.045);
    final nextL = ok.l < 0.16
        ? (ok.l + 0.038).clamp(0.0, 1.0)
        : (ok.l - step).clamp(0.08, 1.0);
    return BistreHsv.oklchToColor(ok.withLightness(nextL));
  }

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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreThemeData &&
          other.isDark == isDark &&
          other.bgCanvas == bgCanvas &&
          other.bgSurface == bgSurface &&
          other.bgElevated == bgElevated &&
          other.inkPrimary == inkPrimary &&
          other.inkSecondary == inkSecondary &&
          other.inkMuted == inkMuted &&
          other.accentWax == accentWax &&
          other.onAccentWax == onAccentWax &&
          other.accentBrass == accentBrass &&
          other.statusOk == statusOk &&
          other.statusWarn == statusWarn &&
          other.statusErr == statusErr &&
          other.borderHairline == borderHairline &&
          other.borderControl == borderControl &&
          other.selectionFill == selectionFill &&
          other.hoverTint == hoverTint &&
          other.scrim == scrim &&
          other.windowBorder == windowBorder &&
          other.typography == typography &&
          other.reducedEffects == reducedEffects &&
          other.syntaxThemeId == syntaxThemeId &&
          other.codeBg == codeBg);

  @override
  int get hashCode => Object.hash(
    Object.hash(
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
    ),
    hoverTint,
    scrim,
    windowBorder,
    typography,
    reducedEffects,
    syntaxThemeId,
    codeBg,
  );
}

/// Curated color themes with plain everyday names and WCAG-verified contrast ratios.
@immutable
class BistreThemePreset {
  const BistreThemePreset({required this.id, required this.theme});

  final String id;
  final BistreThemeData theme;

  static const BistreThemeData _sepiaTheme = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFF3E7D3),
    bgSurface: Color(0xFFE2D1B8),
    bgElevated: Color(0xFFFAF1E2),
    inkPrimary: Color(0xFF1E140D),
    inkSecondary: Color(0xFF483528),
    inkMuted: Color(0xFF574538),
    accentWax: Color(0xFF943716),
    onAccentWax: Color(0xFFFDF6EB),
    accentBrass: Color(0xFF7A4B06),
    statusOk: Color(0xFF205236),
    statusWarn: Color(0xFF754409),
    statusErr: Color(0xFF842324),
    borderHairline: Color(0x3B483424),
    borderControl: Color(0xFF615143),
    selectionFill: Color(0x38B87D28),
    hoverTint: Color(0x121E140D),
    scrim: Color(0x4F1E140D),
    windowBorder: Color(0xFFCBB99F),
    codeBg: Color(0xFFDDD0BC),
  );

  static const BistreThemeData _pureBlackTheme = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF050505),
    bgSurface: Color(0xFF12110F),
    bgElevated: Color(0xFF1C1A17),
    inkPrimary: Color(0xFFE8E2DA),
    inkSecondary: Color(0xFFC0B9B0),
    inkMuted: Color(0xFFA19A91),
    accentWax: Color(0xFFEB8C64),
    onAccentWax: Color(0xFF0A0807),
    accentBrass: Color(0xFFE8BE76),
    statusOk: Color(0xFF85C39C),
    statusWarn: Color(0xFFDFB070),
    statusErr: Color(0xFFF69D96),
    borderHairline: Color(0x5CE8E2DA),
    borderControl: Color(0xFF8D8780),
    selectionFill: Color(0x42E8BE76),
    hoverTint: Color(0x1AE8E2DA),
    scrim: Color(0xAD000000),
    windowBorder: Color(0xFF2B2925),
    codeBg: Color(0xFF100F0D),
  );

  static const List<BistreThemePreset> presets = <BistreThemePreset>[
    BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
    BistreThemePreset(id: 'sepia', theme: _sepiaTheme),
    BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
    BistreThemePreset(id: 'pure_black', theme: _pureBlackTheme),
  ];

  static String migratePresetId(String id) => switch (id) {
    'day' || 'sepia' || 'night' || 'pure_black' => id,
    _ => 'day',
  };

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
