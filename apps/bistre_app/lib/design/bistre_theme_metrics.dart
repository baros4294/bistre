import 'package:flutter/widgets.dart';

/// Dynamic typography & reading geometry owned by the end user (zero forced presets).
@immutable
class BistreTypographyConfig {
  const BistreTypographyConfig({
    this.proseFontFamily = 'Inter',
    this.monoFontFamily = 'JetBrainsMono',
    this.baseFontSizePx = 15.0,
    this.lineHeightFactor = 1.6,
    this.readingWidthPx = BistreSpacing.readingWidthDefault,
  });

  final String proseFontFamily;
  final String monoFontFamily;
  final double baseFontSizePx;
  final double lineHeightFactor;
  final double readingWidthPx;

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

/// Dynamic typography role factory honoring user-chosen local fonts & exact px size.
class BistreTypography {
  const BistreTypography._();

  static const String fontProse = 'Inter';
  static const String fontMono = 'JetBrainsMono';
  static const List<String> _proseFallback = <String>[
    'Inter',
    'BistreArabicFallback',
    'Segoe UI',
    'Noto Sans Arabic',
    'Tahoma',
    'Arial',
  ];
  static const List<String> _monoFallback = <String>[
    'JetBrainsMono',
    'Cascadia Mono',
    'Consolas',
    'Inter',
  ];

  static String _proseFamily(BistreTypographyConfig cfg) =>
      cfg.proseFontFamily.trim().isEmpty ? fontProse : cfg.proseFontFamily;

  static String _monoFamily(BistreTypographyConfig cfg) =>
      cfg.monoFontFamily.trim().isEmpty ? fontMono : cfg.monoFontFamily;

  static TextStyle titleLarge(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx * 1.46).clamp(18.0, 36.0);
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: sz,
      height: 1.32,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w600,
      color: color,
      letterSpacing: -0.35,
    );
  }

  static TextStyle titleMedium(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx * 1.08).clamp(14.0, 26.0);
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: sz,
      height: 1.36,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w600,
      color: color,
      letterSpacing: -0.15,
    );
  }

  static TextStyle bodyProse(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: config.baseFontSizePx,
      height: config.lineHeightFactor,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w400,
      color: color,
    );
  }

  static TextStyle bodyCompact(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx - 1.0).clamp(12.0, 24.0);
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: sz,
      height: 1.44,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w400,
      color: color,
    );
  }

  static TextStyle labelStrong(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx - 1.5).clamp(12.0, 21.0);
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: sz,
      height: 1.38,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w600,
      color: color,
    );
  }

  static TextStyle captionMeta(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx - 2.5).clamp(11.0, 18.0);
    return TextStyle(
      fontFamily: _proseFamily(config),
      fontFamilyFallback: _proseFallback,
      fontSize: sz,
      height: 1.34,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w500,
      color: color,
    );
  }

  static TextStyle codeBlock(
    Color color, {
    BistreTypographyConfig config = BistreTypographyConfig.defaults,
  }) {
    final sz = (config.baseFontSizePx - 1.5).clamp(10.0, 32.0);
    return TextStyle(
      fontFamily: _monoFamily(config),
      fontFamilyFallback: _monoFallback,
      fontSize: sz,
      height: 1.52,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: FontWeight.w400,
      color: color,
    );
  }
}

/// Frequency-aware motion policy honoring `MediaQuery.maybeReduceMotionOf` (ADR-0011).
class BistreMotion {
  const BistreMotion._();

  /// Zero duration for 100+/day and keyboard-initiated interactions.
  static const Duration instant = Duration.zero;

  static bool shouldReduceMotion(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) {
    if (reduceMotionOverride) return true;
    final reduceMotion = MediaQuery.maybeReduceMotionOf(context) ?? false;
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final accessibleNav =
        MediaQuery.maybeAccessibleNavigationOf(context) ?? false;
    return reduceMotion || disableAnimations || accessibleNav;
  }

  /// Motion timings (`docs/design/design.md` §6): 150 ms arriving,
  /// 110 ms leaving, 180 ms travelling, 240 ms panel slide (keeps peak 60 Hz step <= ~31 px).
  static const Duration arriving = Duration(milliseconds: 150);
  static const Duration leaving = Duration(milliseconds: 110);
  static const Duration travelling = Duration(milliseconds: 180);
  static const Duration panelSlide = Duration(milliseconds: 240);
  static const Curve panelSlideCurve = Cubic(0.22, 0.61, 0.36, 1.0);
  static const Duration pulsePeriod = Duration(milliseconds: 750);
  static const Duration cursorPeriod = Duration(milliseconds: 700);
  static const Duration progressIndeterminate = Duration(milliseconds: 1200);
  static const Duration progressStep = Duration(milliseconds: 140);

  /// Shared spring physics specs (single source of truth across all design primitives).
  static final SpringDescription pressScaleSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 680, ratio: 0.78);
  static final SpringDescription hoverLiftSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 560);
  static final SpringDescription sliderThumbSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 520);
  static final SpringDescription disclosureSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 420);
  static const SpringDescription drawerSettleSpring = SpringDescription(
    mass: 1.0,
    stiffness: 380.0,
    damping: 39.0,
  );
  static final SpringDescription toastPopSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 580);

  static const Tolerance springTolerance = Tolerance(
    distance: 0.002,
    velocity: 0.02,
  );

  /// `leaving`, or zero under reduced motion.
  static Duration leaveDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => shouldReduceMotion(context, reduceMotionOverride: reduceMotionOverride)
      ? Duration.zero
      : leaving;

  /// Crisp ease-out entrance for overlays, popovers, and toasts (transform/opacity only).
  static Duration overlayDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) {
    if (shouldReduceMotion(
      context,
      reduceMotionOverride: reduceMotionOverride,
    )) {
      return Duration.zero;
    }
    return arriving;
  }

  /// Smooth GPU-composited slide/fade duration for drawers and spatial panels (transform/opacity only).
  static Duration panelDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) {
    if (shouldReduceMotion(
      context,
      reduceMotionOverride: reduceMotionOverride,
    )) {
      return Duration.zero;
    }
    return travelling;
  }

  static const Curve easeOut = Curves.easeOutCubic;
  static const Curve easeIn = Curves.easeInCubic;
  static const Curve decelerate = Curves.easeOutQuart;
}

/// 8pt spacing scale & layout geometry constants.
class BistreSpacing {
  const BistreSpacing._();

  static const double s4 = 4;
  static const double s8 = 8;
  static const double s12 = 12;
  static const double s16 = 16;
  static const double s24 = 24;
  static const double s32 = 32;
  static const double sidebarWidth = 268;
  static const double inspectorWidth = 312;

  /// Reading-column bounds and default, in logical px; core's `save_settings` clamps to
  /// the same bounds.
  static const double readingWidthMin = 600;
  static const double readingWidthDefault = 760;
  static const double readingWidthMax = 1120;
}
