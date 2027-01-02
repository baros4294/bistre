import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import '../motion/bistre_motion_widgets.dart' show CriticallyDampedSpringCurve;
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
      nightBrass: Color(0xFFE8B876),
    ),
    BistreAccentOption(
      id: 'wax',
      dayPrimary: Color(0xFF724424),
      dayBrass: Color(0xFF7A4A26),
      nightPrimary: Color(0xFFD9A372),
      nightBrass: Color(0xFFE0AE7D),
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
  static final BoundedByteLruCache<int, Color> _ringTrackCache =
      BoundedByteLruCache<int, Color>(
        name: 'theme_ring_track',
        maxEntries: 16,
        maxBytes: 2 * 1024,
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
    bgCanvas: Color(0xFF201B16),
    bgSurface: Color(0xFF181411),
    bgElevated: Color(0xFF2A231C),
    inkPrimary: Color(0xFFF4EFE7),
    inkSecondary: Color(0xFFC9BFB1),
    inkMuted: Color(0xFFAAA092),
    accentWax: Color(0xFFE0A862),
    onAccentWax: Color(0xFF16110C),
    accentBrass: Color(0xFFE8B876),
    statusOk: Color(0xFF84CCA0),
    statusWarn: Color(0xFFE3B26B),
    statusErr: Color(0xFFFFA9A0),
    borderHairline: Color(0x5CEAD2AE),
    borderControl: Color(0xFF94897C),
    selectionFill: Color(0x36E0A862),
    hoverTint: Color(0x14F4EFE7),
    scrim: Color(0x9E13100D),
    windowBorder: Color(0xFF362D25),
    codeBg: Color(0xFF1B1713),
  );

  Color contextSegmentColor(String kind) =>
      Color(BistreContrast.contextSegmentArgb(kind, isDark: isDark));

  Color storageSegmentColor(String kind) =>
      Color(BistreContrast.storageSegmentArgb(kind, isDark: isDark));

  Color get contextRingTrack {
    if (reducedEffects) return borderControl;
    final key = Object.hash(
      isDark,
      bgCanvas.toARGB32(),
      bgSurface.toARGB32(),
      bgElevated.toARGB32(),
      codeBg?.toARGB32() ?? 0,
    );
    if (_ringTrackCache.get(key) case final cached?) return cached;
    final resolved = Color(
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
    _ringTrackCache.put(key, resolved, bytes: 64);
    return resolved;
  }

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

  /// Smoothly interpolates all color tokens between [a] and [b] for twilight
  /// Light <-> Dark and accent crossfades.
  static BistreThemeData lerp(BistreThemeData a, BistreThemeData b, double t) {
    if (t <= 0.0) return a;
    if (t >= 1.0) return b;
    Color c(Color x, Color y) => Color.lerp(x, y, t) ?? y;
    final aCode = a.codeBg ?? a.bgSurface;
    final bCode = b.codeBg ?? b.bgSurface;
    return BistreThemeData(
      isDark: t < 0.45 ? a.isDark : b.isDark,
      bgCanvas: c(a.bgCanvas, b.bgCanvas),
      bgSurface: c(a.bgSurface, b.bgSurface),
      bgElevated: c(a.bgElevated, b.bgElevated),
      inkPrimary: c(a.inkPrimary, b.inkPrimary),
      inkSecondary: c(a.inkSecondary, b.inkSecondary),
      inkMuted: c(a.inkMuted, b.inkMuted),
      accentWax: c(a.accentWax, b.accentWax),
      onAccentWax: c(a.onAccentWax, b.onAccentWax),
      accentBrass: c(a.accentBrass, b.accentBrass),
      statusOk: c(a.statusOk, b.statusOk),
      statusWarn: c(a.statusWarn, b.statusWarn),
      statusErr: c(a.statusErr, b.statusErr),
      borderHairline: c(a.borderHairline, b.borderHairline),
      borderControl: c(a.borderControl, b.borderControl),
      selectionFill: c(a.selectionFill, b.selectionFill),
      hoverTint: c(a.hoverTint, b.hoverTint),
      scrim: c(a.scrim, b.scrim),
      windowBorder: c(a.windowBorder, b.windowBorder),
      typography: b.typography,
      reducedEffects: b.reducedEffects,
      syntaxThemeId: b.syntaxThemeId,
      codeBg: c(aCode, bCode),
    );
  }
}

/// Curated color themes with plain everyday names and WCAG-verified contrast ratios.
@immutable
class BistreThemePreset {
  const BistreThemePreset({required this.id, required this.theme});

  final String id;
  final BistreThemeData theme;

  static const List<BistreThemePreset> presets = <BistreThemePreset>[
    BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
    BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
  ];

  static String normalizePresetId(String id) => id == 'night' ? 'night' : 'day';

  static BistreThemePreset? tryById(String id) =>
      presets.where((p) => p.id == id).firstOrNull;

  static BistreThemePreset resolvePreset(
    String themeId, {
    required bool isDark,
  }) => tryById(activePresetId(themeId, isDark: isDark))!;

  static bool isDarkFor(String themeId, {required bool systemIsDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? systemIsDark
      : tryById(normalizePresetId(themeId))!.theme.isDark;

  static String activePresetId(String themeId, {required bool isDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? (isDark ? 'night' : 'day')
      : normalizePresetId(themeId);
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

/// Critically damped twilight theme crossfade host (`BistreMotion.themeCrossfade`)
/// with zero idle tickers and instant `0 ms` snap under reduced motion or High Contrast.
class AnimatedBistreTheme extends StatefulWidget {
  const AnimatedBistreTheme({
    super.key,
    required this.data,
    required this.builder,
    this.reduceMotion = false,
  });

  final BistreThemeData data;
  final bool reduceMotion;
  final Widget Function(BuildContext context, BistreThemeData theme) builder;

  @override
  State<AnimatedBistreTheme> createState() => _AnimatedBistreThemeState();
}

class _AnimatedBistreThemeState extends State<AnimatedBistreTheme>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  late BistreThemeData _begin = widget.data;
  late BistreThemeData _end = widget.data;

  BistreThemeData get _current {
    final ctrl = _ctrl;
    if (ctrl == null || !ctrl.isAnimating) return _end;
    final eased = CriticallyDampedSpringCurve.open.transform(
      ctrl.value.clamp(0.0, 1.0),
    );
    return BistreThemeData.lerp(_begin, _end, eased);
  }

  @override
  void didUpdateWidget(covariant AnimatedBistreTheme oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data == widget.data) return;
    final snap =
        widget.reduceMotion ||
        widget.data.reducedEffects ||
        oldWidget.data.reducedEffects ||
        oldWidget.data.typography != widget.data.typography ||
        !TickerMode.valuesOf(context).enabled;
    if (snap) {
      _ctrl?.stop();
      _begin = _end = widget.data;
      return;
    }
    _begin = _current;
    _end = widget.data;
    final ctrl = _ctrl ??= AnimationController(
      vsync: this,
      duration: BistreMotion.themeCrossfade,
    );
    unawaited(ctrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    if (ctrl == null) {
      return BistreTheme(data: _end, child: widget.builder(context, _end));
    }
    return AnimatedBuilder(
      animation: ctrl,
      builder: (ctx, _) {
        final theme = _current;
        return BistreTheme(data: theme, child: widget.builder(ctx, theme));
      },
    );
  }
}
