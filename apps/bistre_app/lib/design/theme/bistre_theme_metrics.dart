import 'package:flutter/widgets.dart';

import 'bistre_theme.dart' show BistreTheme;
import 'lazy_font_gate.dart';

export 'bistre_decorations.dart'
    show
        BistreBreakpoints,
        ViewportLayoutAspect,
        ViewportLayoutData,
        ViewportLayoutScope,
        isCompactHeight,
        isCompactViewport,
        isPhoneWidth,
        isTabletWidth,
        isTouchViewport,
        kPhoneBreakpoint,
        tonalAccentSurface;

/// Dynamic typography & reading geometry owned by the end user (zero forced presets).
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

/// Dynamic typography role factory honoring user-chosen local fonts & exact px size.
class BistreTypography {
  const BistreTypography._();

  static const String fontProse = 'Inter', fontMono = 'JetBrainsMono';
  static const List<String> _proseFallbackBase = <String>[
    'Inter',
    'Segoe UI',
    'Noto Sans Arabic',
    'Tahoma',
    'Arial',
  ];
  static const List<String> _proseFallbackArabic = <String>[
    'Inter',
    'BistreArabicFallback',
    'Segoe UI',
    'Noto Sans Arabic',
    'Tahoma',
    'Arial',
  ];
  static const List<String> _monoFallbackBase = <String>[
    'Cascadia Mono',
    'Consolas',
    'DejaVu Sans Mono',
    'Liberation Mono',
    'Noto Sans Mono',
    'Inter',
  ];
  static const List<String> _monoFallbackLoaded = <String>[
    'JetBrainsMono',
    'Cascadia Mono',
    'Consolas',
    'DejaVu Sans Mono',
    'Liberation Mono',
    'Noto Sans Mono',
    'Inter',
  ];
  static const List<String> _monoFallbackArabic = <String>[
    'Cascadia Mono',
    'Consolas',
    'DejaVu Sans Mono',
    'Liberation Mono',
    'Noto Sans Mono',
    'Inter',
    'BistreArabicFallback',
  ];
  static const List<String> _monoFallbackBoth = <String>[
    'JetBrainsMono',
    'Cascadia Mono',
    'Consolas',
    'DejaVu Sans Mono',
    'Liberation Mono',
    'Noto Sans Mono',
    'Inter',
    'BistreArabicFallback',
  ];

  static List<String> _resolveFallback({required bool mono}) {
    final arabicReady = LazyFontGate.arabic.isLoaded;
    if (!mono) {
      return arabicReady ? _proseFallbackArabic : _proseFallbackBase;
    }
    final monoReady = LazyFontGate.mono.isLoaded;
    if (monoReady && arabicReady) return _monoFallbackBoth;
    if (monoReady) return _monoFallbackLoaded;
    if (arabicReady) return _monoFallbackArabic;
    return _monoFallbackBase;
  }

  static const _tabular = [FontFeature.tabularFigures()];

  static TextStyle _style(
    Color color,
    BistreTypographyConfig c,
    double size,
    double height, {
    FontWeight weight = FontWeight.w400,
    bool mono = false,
    double? letterSpacing,
    bool tabularFigures = false,
    bool isRtl = false,
  }) {
    final configured = (mono ? c.monoFontFamily : c.proseFontFamily).trim();
    final requested = configured.isEmpty
        ? (mono ? fontMono : fontProse)
        : configured;
    final family = mono && requested == fontMono && !LazyFontGate.mono.isLoaded
        ? null
        : requested;
    final effectiveTracking = isRtl && !mono ? 0.0 : letterSpacing;
    return TextStyle(
      fontFamily: family,
      fontFamilyFallback: _resolveFallback(mono: mono),
      fontSize: size,
      height: height,
      leadingDistribution: TextLeadingDistribution.even,
      fontWeight: weight,
      color: color,
      letterSpacing: effectiveTracking,
      fontFeatures: tabularFigures ? _tabular : null,
    );
  }

  static const _d = BistreTypographyConfig.defaults;

  static TextStyle titleLarge(
    Color color, {
    BistreTypographyConfig config = _d,
    bool tabularFigures = false,
    bool isRtl = false,
  }) => _style(
    color,
    config,
    (config.baseFontSizePx * 1.54).clamp(18.0, 36.0),
    1.28,
    weight: FontWeight.w700,
    letterSpacing: -0.45,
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
    (config.baseFontSizePx * 1.14).clamp(14.5, 26.0),
    1.34,
    weight: FontWeight.w600,
    letterSpacing: -0.22,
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

/// Frequency-aware motion policy honoring `reducedEffects` and `MediaQuery` (ADR-0011).
class BistreMotion {
  const BistreMotion._();

  /// Zero duration for press/active feedback, 100+/day interactions, and reduced motion.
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

  /// Critically damped motion timings (`docs/UI_DESIGN.md` §6):
  /// 0 ms press, 80 ms hover/focus, 140 ms open, 100 ms close, 160 ms accordion,
  /// 200 ms sidebar/drawer, and 1000 ms skeleton/spinner reveal delay.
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
      panelSlide = sidebar,
      pulsePeriod = Duration(milliseconds: 750),
      cursorPeriod = Duration(milliseconds: 700),
      progressIndeterminate = Duration(milliseconds: 1200),
      progressStep = Duration(milliseconds: 140),
      copiedFeedback = Duration(milliseconds: 1400);
  static const Curve panelSlideCurve = Cubic(0.22, 0.61, 0.36, 1.0);
  static const Curve linear = Curves.linear;

  static SpringDescription _spring(double s, [double r = 1]) =>
      SpringDescription.withDampingRatio(mass: 1, stiffness: s, ratio: r);

  /// Critically damped (ratio >= 1.0, zero overshoot) spring physics specs.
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

  static Duration _dur(BuildContext c, bool o, Duration d) =>
      shouldReduceMotion(c, reduceMotionOverride: o) ? Duration.zero : d;

  /// Press/active feedback duration (`0 ms`).
  static Duration pressDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => press;

  /// Hover/focus transition duration (`80 ms`), or zero under reduced motion.
  static Duration hoverDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, hover);

  /// Snappy micro-interaction duration (`hover` = `80 ms`), or zero under reduced motion.
  static Duration microDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, micro);

  /// Popover/menu/dialog/overlay close duration (`100 ms`), or zero under reduced motion.
  static Duration closeDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, close);

  /// `leaving` (`100 ms`), or zero under reduced motion.
  static Duration leaveDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, leaving);

  /// Popover/menu/dialog/overlay open duration (`140 ms`), or zero under reduced motion.
  static Duration openDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, open);

  /// Crisp ease-out entrance for overlays, popovers, and toasts (`140 ms`).
  static Duration overlayDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, arriving);

  /// Accordion/disclosure/collapsible trace expand/collapse duration (`160 ms`).
  static Duration accordionDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, accordion);

  /// Spatial transition duration (`travelling` = `160 ms`), or zero under reduced motion.
  static Duration travellingDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, travelling);

  /// Sidebar/drawer transition duration (`200 ms`), or zero under reduced motion.
  static Duration sidebarDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, sidebar);

  /// Smooth GPU-composited slide/fade duration for drawers and spatial panels (`200 ms`).
  static Duration panelDuration(
    BuildContext context, {
    bool reduceMotionOverride = false,
  }) => _dur(context, reduceMotionOverride, panelSlide);

  /// Deterministic zero-overshoot decelerate/accelerate curves for 60/120 Hz settle.
  static const Curve easeOut = Cubic(0.0, 0.0, 0.2, 1.0),
      easeIn = Cubic(0.4, 0.0, 1.0, 1.0);
}

/// Canonical corner radii for Bistre surfaces, cards, controls, chips, and pills.
abstract final class BistreRadius {
  static const double r4 = 4, r6 = 6, r8 = 8, r10 = 10;
  static const double r12 = 12, r14 = 14, r16 = 16, pill = 999;

  static const BorderRadius tiny = BorderRadius.all(Radius.circular(r4)),
      chip = BorderRadius.all(Radius.circular(r6)),
      control = BorderRadius.all(Radius.circular(r8)),
      card = BorderRadius.all(Radius.circular(r10)),
      surface = BorderRadius.all(Radius.circular(r12)),
      modal = BorderRadius.all(Radius.circular(r14)),
      sheet = BorderRadius.all(Radius.circular(r16)),
      full = BorderRadius.all(Radius.circular(pill));

  /// Derives a uniform [BorderRadius] from a canonical [BistreRadius] token.
  static BorderRadius circular(double r) =>
      BorderRadius.all(Radius.circular(r));

  /// Computes a concentric inner [BorderRadius] inset inside a bordered surface.
  static BorderRadius concentric(double outer, double inset) =>
      circular((outer - inset).clamp(0.0, double.infinity));
}

/// 8pt spacing scale & layout geometry constants.
class BistreSpacing {
  const BistreSpacing._();

  static const double s4 = 4, s8 = 8, s12 = 12, s16 = 16, s24 = 24, s32 = 32;
  static const double topBarHeight = 52;
  static const double sidebarWidth = 268,
      sidebarMinWidth = 220,
      sidebarMaxWidth = 420;
  static const double inspectorWidth = 312,
      workbenchWidth = 320,
      workbenchMinWidth = 260,
      workbenchMaxWidth = 520;
  static const double subagentDockedWidth = 360,
      subagentDockedMinWidth = 280,
      subagentDockedMaxWidth = 520;
  static const double settingsNavMinWidth = 220, settingsNavMaxWidth = 400;

  /// Reading-column bounds and default, in logical px; core's `save_settings` clamps to
  /// the same bounds.
  static const double readingWidthMin = 600,
      readingWidthDefault = 760,
      readingWidthMax = 1120;

  static EdgeInsetsDirectional sym(double h, [double v = 0]) =>
      EdgeInsetsDirectional.symmetric(horizontal: h, vertical: v);
  static EdgeInsetsDirectional symV(double v) =>
      EdgeInsetsDirectional.symmetric(vertical: v);
  static EdgeInsetsDirectional xy(double h, double v) =>
      EdgeInsetsDirectional.symmetric(horizontal: h, vertical: v);

  static EdgeInsetsDirectional steb(double s, double t, double e, double b) =>
      EdgeInsetsDirectional.fromSTEB(s, t, e, b);
  static EdgeInsetsDirectional only({
    double s = 0,
    double t = 0,
    double e = 0,
    double b = 0,
  }) => EdgeInsetsDirectional.only(start: s, top: t, end: e, bottom: b);
}

/// Shorthand for wrapping a widget in [Padding] without nesting boilerplate.
extension BistreEdgeInsetsPad on EdgeInsetsGeometry {
  Widget pad(Widget child) => Padding(padding: this, child: child);
}

/// Shorthand layout wrappers for [Expanded], [Flexible], and [ConstrainedBox].
extension BistreWidgetLayout on Widget {
  Widget get exp => Expanded(child: this);
  Widget get flexible => Flexible(child: this);
  Widget get centered => Center(child: this);
  Widget align(AlignmentGeometry alignment) =>
      Align(alignment: alignment, child: this);
  Widget constrain({
    double minWidth = 0,
    double maxWidth = double.infinity,
    double minHeight = 0,
    double maxHeight = double.infinity,
  }) => ConstrainedBox(
    constraints: BoxConstraints(
      minWidth: minWidth,
      maxWidth: maxWidth,
      minHeight: minHeight,
      maxHeight: maxHeight,
    ),
    child: this,
  );
}

Border? _optBorder(Color? color, double width) =>
    color == null ? null : Border.all(color: color, width: width);

/// Rounded surface decoration with optional border and shadow.
BoxDecoration bistreBox({
  Color? color,
  Color? borderColor,
  double borderWidth = 1,
  BorderRadius? radius,
  List<BoxShadow>? boxShadow,
}) => BoxDecoration(
  color: color,
  borderRadius: radius ?? BistreRadius.control,
  border: _optBorder(borderColor, borderWidth),
  boxShadow: boxShadow,
);

/// Shorthand for a [DecoratedBox] with optional color, radius, border, shadow, and padding.
Widget bistrePanel(
  Color? color, {
  Key? key,
  BorderRadiusGeometry? radius,
  Color? border,
  double borderWidth = 1,
  List<BoxShadow>? boxShadow,
  EdgeInsetsGeometry? padding,
  Widget? child,
}) => DecoratedBox(
  key: key,
  decoration: BoxDecoration(
    color: color,
    borderRadius: radius,
    border: _optBorder(border, borderWidth),
    boxShadow: boxShadow,
  ),
  child: padding != null && child != null ? padding.pad(child) : child,
);

/// Circular dot or swatch with optional border and shadow.
Widget bistreDot(
  Color color,
  double size, {
  Color? border,
  double borderWidth = 1,
  List<BoxShadow>? boxShadow,
}) => SizedBox.square(
  dimension: size,
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: color,
      shape: BoxShape.circle,
      border: _optBorder(border, borderWidth),
      boxShadow: boxShadow,
    ),
  ),
);

/// Shorthand for a [Column] (`MainAxisSize.min` by default), stretched or start-aligned.
Widget bistreColumn(
  List<Widget> children, {
  double spacing = 0,
  bool max = false,
  bool start = false,
}) => Column(
  mainAxisSize: max ? MainAxisSize.max : MainAxisSize.min,
  crossAxisAlignment: start
      ? CrossAxisAlignment.start
      : CrossAxisAlignment.stretch,
  spacing: spacing,
  children: children,
);

/// Shorthand for a tight [Row] (`MainAxisSize.min` by default).
Widget bistreRow(
  List<Widget> children, {
  double spacing = 0,
  bool max = false,
  CrossAxisAlignment crossAxisAlignment = CrossAxisAlignment.center,
}) => Row(
  mainAxisSize: max ? MainAxisSize.max : MainAxisSize.min,
  crossAxisAlignment: crossAxisAlignment,
  spacing: spacing,
  children: children,
);

/// Shared vertical list helper for growable collections (options, context references,
/// attachments, proof links) that must stack vertically rather than wrapping horizontally.
Widget bistreVerticalList(
  List<Widget> children, {
  Key? key,
  double spacing = BistreSpacing.s4,
  bool stretch = false,
  EdgeInsetsGeometry? padding,
}) {
  final list = Column(
    key: key,
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: stretch
        ? CrossAxisAlignment.stretch
        : CrossAxisAlignment.start,
    spacing: spacing,
    children: children,
  );
  return padding == null ? list : padding.pad(list);
}

/// Shorthand for a [Wrap] whose default `runSpacing` matches `spacing`.
Widget bistreWrap(
  List<Widget> children, {
  double spacing = 0,
  double? runSpacing,
  WrapAlignment alignment = WrapAlignment.start,
  bool center = false,
  WrapCrossAlignment? crossAxisAlignment,
}) => Wrap(
  spacing: spacing,
  runSpacing: runSpacing ?? spacing,
  alignment: alignment,
  crossAxisAlignment:
      crossAxisAlignment ??
      (center ? WrapCrossAlignment.center : WrapCrossAlignment.start),
  children: children,
);
