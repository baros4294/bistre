import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import 'bistre_layout_tokens.dart';
import 'bistre_theme.dart' show BistreTheme;
import 'lazy_font_gate.dart';

export 'bistre_decorations.dart'
    show
        BistreBreakpoints,
        BistreWindowClass,
        ViewportLayoutAspect,
        ViewportLayoutData,
        ViewportLayoutScope,
        isCompactHeight,
        isCompactViewport,
        isPhoneWidth,
        isTabletWidth,
        isTouchViewport,
        kPhoneBreakpoint;
export 'bistre_layout_tokens.dart';

/// Dynamic typography and reading geometry owned by the end user.
@immutable
class BistreTypographyConfig {
  const BistreTypographyConfig({
    this.proseFontFamily = 'Inter',
    this.monoFontFamily = 'JetBrainsMono',
    this.baseFontSizePx = 14.0,
    this.lineHeightFactor = 1.6,
    this.readingWidthPx = BistreSpacing.readingWidthDefault,
  });

  final String proseFontFamily, monoFontFamily;
  final double baseFontSizePx, lineHeightFactor, readingWidthPx;

  static const BistreTypographyConfig defaults = BistreTypographyConfig();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreTypographyConfig &&
          other.proseFontFamily == proseFontFamily &&
          other.monoFontFamily == monoFontFamily &&
          other.baseFontSizePx == baseFontSizePx &&
          other.lineHeightFactor == lineHeightFactor &&
          other.readingWidthPx == readingWidthPx);

  @override
  int get hashCode => Object.hash(
    proseFontFamily,
    monoFontFamily,
    baseFontSizePx,
    lineHeightFactor,
    readingWidthPx,
  );
}

/// Dynamic typography role factory honoring user-chosen local fonts and exact px size.
class BistreTypography {
  const BistreTypography._();

  static const String fontProse = 'Inter',
      fontEditorial = 'Newsreader',
      fontMono = 'JetBrainsMono';
  static const List<String> _proseTail = <String>[
    'Segoe UI',
    'Noto Sans Arabic',
    'Tahoma',
    'Arial',
  ];
  static const List<String> _proseFallbackBase = <String>[
    'Inter',
    ..._proseTail,
  ];
  static const List<String> _proseFallbackArabic = <String>[
    'Inter',
    'BistreArabicFallback',
    ..._proseTail,
  ];
  static const List<String> _editorialFallbackBase = <String>[
    'Newsreader',
    'Inter',
    ..._proseTail,
  ];
  static const List<String> _editorialFallbackArabic = <String>[
    'Newsreader',
    'Inter',
    'BistreArabicFallback',
    ..._proseTail,
  ];
  static const List<String> _monoCore = <String>[
    'Cascadia Mono',
    'Consolas',
    'DejaVu Sans Mono',
    'Liberation Mono',
    'Noto Sans Mono',
    'Inter',
  ];
  static const List<String> _monoFallbackLoaded = <String>[
    'JetBrainsMono',
    ..._monoCore,
  ];
  static const List<String> _monoFallbackArabic = <String>[
    ..._monoCore,
    'BistreArabicFallback',
  ];
  static const List<String> _monoFallbackBoth = <String>[
    'JetBrainsMono',
    ..._monoCore,
    'BistreArabicFallback',
  ];

  static List<String> _resolveFallback({
    required bool mono,
    required bool editorial,
  }) {
    final arabicReady = LazyFontGate.arabic.isLoaded;
    if (editorial) {
      return arabicReady ? _editorialFallbackArabic : _editorialFallbackBase;
    }
    if (!mono) {
      return arabicReady ? _proseFallbackArabic : _proseFallbackBase;
    }
    final monoReady = LazyFontGate.mono.isLoaded;
    if (monoReady && arabicReady) return _monoFallbackBoth;
    if (monoReady) return _monoFallbackLoaded;
    return arabicReady ? _monoFallbackArabic : _monoCore;
  }

  static const _tabular = <FontFeature>[FontFeature.tabularFigures()];
  static const _d = BistreTypographyConfig.defaults;
  static final BoundedByteLruCache<
    (
      int,
      BistreTypographyConfig,
      double,
      double,
      FontWeight,
      bool,
      bool,
      double?,
      bool,
      bool,
      bool,
      bool,
    ),
    TextStyle
  >
  _styleCache =
      BoundedByteLruCache<
        (
          int,
          BistreTypographyConfig,
          double,
          double,
          FontWeight,
          bool,
          bool,
          double?,
          bool,
          bool,
          bool,
          bool,
        ),
        TextStyle
      >(name: 'typography_style', maxEntries: 96, maxBytes: 24 * 1024);

  static void clearCache() => _styleCache.clear();

  static TextStyle _style(
    Color color,
    BistreTypographyConfig c,
    double size,
    double height, {
    FontWeight weight = FontWeight.w400,
    bool mono = false,
    bool editorial = false,
    double? letterSpacing,
    bool tabularFigures = false,
    bool isRtl = false,
  }) {
    final monoReady = LazyFontGate.mono.isLoaded;
    final arabicReady = LazyFontGate.arabic.isLoaded;
    final key = (
      color.toARGB32(),
      c,
      size,
      height,
      weight,
      mono,
      editorial,
      letterSpacing,
      tabularFigures,
      isRtl,
      monoReady,
      arabicReady,
    );
    if (_styleCache.get(key) case final cached?) return cached;
    final configured = (mono ? c.monoFontFamily : c.proseFontFamily).trim();
    final requested = editorial
        ? fontEditorial
        : (configured.isEmpty ? (mono ? fontMono : fontProse) : configured);
    final family = mono && requested == fontMono && !monoReady
        ? null
        : requested;
    final style = TextStyle(
      fontFamily: family,
      fontFamilyFallback: _resolveFallback(mono: mono, editorial: editorial),
      fontSize: size,
      height: height,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: weight,
      color: color,
      letterSpacing: isRtl && !mono ? 0.0 : letterSpacing,
      fontFeatures: tabularFigures ? _tabular : null,
      fontVariations: editorial
          ? <FontVariation>[FontVariation('opsz', size.clamp(12.0, 72.0))]
          : null,
    );
    _styleCache.put(key, style, bytes: 192);
    return style;
  }

  static TextStyle editorialDisplay(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx * 2.25).clamp(28.0, 44.0),
    1.24,
    weight: FontWeight.w500,
    editorial: true,
    letterSpacing: -0.55,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle editorialTitle(
    Color color, {
    BistreTypographyConfig config = _d,
    double? sizeOverride,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    sizeOverride ?? (config.baseFontSizePx * 1.48).clamp(19.0, 34.0),
    1.28,
    weight: FontWeight.w500,
    editorial: true,
    letterSpacing: -0.32,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle displayHero(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx * 1.92).clamp(24.0, 38.0),
    1.28,
    weight: FontWeight.w500,
    editorial: true,
    letterSpacing: -0.45,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle titleLarge(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx * 1.56).clamp(19.0, 36.0),
    1.28,
    weight: FontWeight.w500,
    editorial: true,
    letterSpacing: -0.34,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle titleMedium(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx * 1.15).clamp(15.0, 26.0),
    1.32,
    weight: FontWeight.w600,
    letterSpacing: -0.24,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle bodyProse(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    config.baseFontSizePx,
    config.lineHeightFactor,
    letterSpacing: -0.02,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle bodyCompact(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx - 1.0).clamp(12.0, 24.0),
    1.46,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle labelStrong(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx - 1.5).clamp(12.0, 21.0),
    1.38,
    weight: FontWeight.w600,
    letterSpacing: -0.06,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle captionMeta(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx - 2.5).clamp(11.0, 18.0),
    1.36,
    weight: FontWeight.w500,
    letterSpacing: 0.05,
    tabularFigures: tabularFigures,
    isRtl: isRtl,
  );

  static TextStyle codeBlock(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx - 1.5).clamp(10.0, 32.0),
    1.52,
    mono: true,
    tabularFigures: tabularFigures,
  );

  static TextStyle kbdKey(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = true,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx - 3.0).clamp(10.5, 16.0),
    1.22,
    weight: FontWeight.w600,
    letterSpacing: 0.15,
    tabularFigures: tabularFigures,
  );
}

/// Frequency-aware motion policy honoring `reducedEffects` and `MediaQuery`.
class BistreMotion {
  const BistreMotion._();

  static const Duration instant = Duration.zero, press = Duration.zero;

  static bool shouldReduceMotion(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) =>
      reduceMotionOverride ||
      (BistreTheme.maybeOf(context)?.reducedEffects ?? false) ||
      (MediaQuery.maybeReduceMotionOf(context) ?? false) ||
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false) ||
      (MediaQuery.maybeAccessibleNavigationOf(context) ?? false);

  static const Duration hover = Duration(milliseconds: 80),
      open = Duration(milliseconds: 140),
      close = Duration(milliseconds: 100),
      accordion = Duration(milliseconds: 160),
      sidebar = Duration(milliseconds: 200),
      loadingRevealDelay = Duration(milliseconds: 1000),
      micro = hover,
      arriving = open,
      leaving = close,
      travelling = accordion,
      pulsePeriod = Duration(milliseconds: 750),
      cursorPeriod = Duration(milliseconds: 700),
      progressIndeterminate = Duration(milliseconds: 1200),
      progressStep = Duration(milliseconds: 140),
      copiedFeedback = Duration(milliseconds: 1400);
  static const Curve panelSlideCurve = Cubic(0.22, 0.61, 0.36, 1.0);
  static const Curve linear = Curves.linear;
  static const Curve easeOut = Cubic(0.0, 0.0, 0.2, 1.0),
      easeIn = Cubic(0.4, 0.0, 1.0, 1.0);

  static SpringDescription _spring(double s, [double r = 1]) =>
      SpringDescription.withDampingRatio(mass: 1, stiffness: s, ratio: r);

  static final SpringDescription pressScaleSpring = _spring(680),
      hoverLiftSpring = _spring(560),
      sliderThumbSpring = _spring(520),
      segmentedPillSpring = _spring(520),
      disclosureSpring = _spring(420),
      toastPopSpring = _spring(580);
  static const SpringDescription drawerSettleSpring = SpringDescription(
    mass: 1.0,
    stiffness: 380.0,
    damping: 39.0,
  );
  static const Tolerance springTolerance = Tolerance(
    distance: 0.002,
    velocity: 0.02,
  );

  /// Resolves [base] or [Duration.zero] when reduced motion is active.
  static Duration duration(
    BuildContext context,
    Duration base, {
    bool reduceMotionOverride = false,
  }) => shouldReduceMotion(context, reduceMotionOverride: reduceMotionOverride)
      ? Duration.zero
      : base;

  static Duration microDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => duration(context, hover, reduceMotionOverride: reduceMotionOverride);
  static Duration openDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => duration(context, open, reduceMotionOverride: reduceMotionOverride);
  static Duration overlayDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => duration(context, open, reduceMotionOverride: reduceMotionOverride);
  static Duration accordionDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) =>
      duration(context, accordion, reduceMotionOverride: reduceMotionOverride);
  static Duration panelDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => duration(context, sidebar, reduceMotionOverride: reduceMotionOverride);
}
