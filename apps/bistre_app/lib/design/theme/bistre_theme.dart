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
      dayPrimary: Color(0xFF875220),
      dayBrass: Color(0xFF8B561F),
      nightPrimary: Color(0xFFE0A862),
      nightBrass: Color(0xFFE6B575),
    ),
    BistreAccentOption(
      id: 'wax',
      dayPrimary: Color(0xFF875220),
      dayBrass: Color(0xFF8B561F),
      nightPrimary: Color(0xFFE0A862),
      nightBrass: Color(0xFFE6B575),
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

  static final BoundedByteLruCache<(bool, Color, Color), List<BoxShadow>>
  _shadowCache = BoundedByteLruCache<(bool, Color, Color), List<BoxShadow>>(
    name: 'theme_shadows',
    maxEntries: 16,
    maxBytes: 4 * 1024,
  );

  List<BoxShadow> get floatingShadow {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (isDark, scrim, inkPrimary);
    if (_shadowCache.get(key) case final cached?) return cached;
    final color = (isDark ? scrim : inkPrimary).withValues(
      alpha: isDark ? 0.36 : 0.09,
    );
    final shadows = List<BoxShadow>.unmodifiable(<BoxShadow>[
      BoxShadow(color: color, blurRadius: 16, offset: const Offset(0, 6)),
    ]);
    _shadowCache.put(key, shadows, bytes: 128);
    return shadows;
  }

  static const BistreThemeData warmSepia = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFFAF6EE),
    bgSurface: Color(0xFFEAE0CF),
    bgElevated: Color(0xFFFFFEFC),
    inkPrimary: Color(0xFF1E1812),
    inkSecondary: Color(0xFF504338),
    inkMuted: Color(0xFF625447),
    accentWax: Color(0xFF875220),
    onAccentWax: Color(0xFFFFFDF9),
    accentBrass: Color(0xFF8B561F),
    statusOk: Color(0xFF215A3C),
    statusWarn: Color(0xFF804C13),
    statusErr: Color(0xFF942325),
    borderHairline: Color(0x2E1E1812),
    borderControl: Color(0xFF65574A),
    selectionFill: Color(0x36D49752),
    hoverTint: Color(0x0F1E1812),
    scrim: Color(0x4A1E1812),
    windowBorder: Color(0xFFD4C6B1),
    codeBg: Color(0xFFF3ECE0),
  );

  static const BistreThemeData warmDark = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF1F1A15),
    bgSurface: Color(0xFF13100D),
    bgElevated: Color(0xFF2A231D),
    inkPrimary: Color(0xFFF4EFE7),
    inkSecondary: Color(0xFFC8BEB0),
    inkMuted: Color(0xFFA89D8F),
    accentWax: Color(0xFFE0A862),
    onAccentWax: Color(0xFF16110C),
    accentBrass: Color(0xFFE6B575),
    statusOk: Color(0xFF84CCA0),
    statusWarn: Color(0xFFE3B26B),
    statusErr: Color(0xFFFFA9A0),
    borderHairline: Color(0x54F4EFE7),
    borderControl: Color(0xFF91877B),
    selectionFill: Color(0x36E0A862),
    hoverTint: Color(0x14F4EFE7),
    scrim: Color(0xAD080605),
    windowBorder: Color(0xFF362E27),
    codeBg: Color(0xFF191511),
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
    bgCanvas: Color(0xFFF2E6D1),
    bgSurface: Color(0xFFE3D2B6),
    bgElevated: Color(0xFFFBF5EA),
    inkPrimary: Color(0xFF201811),
    inkSecondary: Color(0xFF4A3B2F),
    inkMuted: Color(0xFF5B4C3F),
    accentWax: Color(0xFF7A4A18),
    onAccentWax: Color(0xFFFCF7EE),
    accentBrass: Color(0xFF82501A),
    statusOk: Color(0xFF1E4F33),
    statusWarn: Color(0xFF73450B),
    statusErr: Color(0xFF7C1F20),
    borderHairline: Color(0x38463524),
    borderControl: Color(0xFF625447),
    selectionFill: Color(0x36B8822B),
    hoverTint: Color(0x11201811),
    scrim: Color(0x50201811),
    windowBorder: Color(0xFFC7B79C),
    codeBg: Color(0xFFE9DAC0),
  );

  static const BistreThemeData _pureBlackTheme = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF000000),
    bgSurface: Color(0xFF0A0807),
    bgElevated: Color(0xFF171310),
    inkPrimary: Color(0xFFEFEAE2),
    inkSecondary: Color(0xFFC4BBAE),
    inkMuted: Color(0xFFA39A8D),
    accentWax: Color(0xFFE3AB64),
    onAccentWax: Color(0xFF080605),
    accentBrass: Color(0xFFE8B876),
    statusOk: Color(0xFF80C79B),
    statusWarn: Color(0xFFE0AF69),
    statusErr: Color(0xFFFFA9A0),
    borderHairline: Color(0x5CEFEAE2),
    borderControl: Color(0xFF8B8379),
    selectionFill: Color(0x3AE3AB64),
    hoverTint: Color(0x16EFEAE2),
    scrim: Color(0xB3000000),
    windowBorder: Color(0xFF27231E),
    codeBg: Color(0xFF100E0C),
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
