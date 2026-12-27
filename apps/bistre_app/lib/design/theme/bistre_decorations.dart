import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Rubric bar width and dual-focus ring widths (W3C C40 / G195).
const double kRubricMarkWidth = 3,
    kDualFocusInnerWidth = 1.5,
    kDualFocusOuterWidth = 2.0;

/// Picks the higher-contrast inner halo (`onAccentWax` or `bgCanvas`) against both accents.
Color dualFocusHaloColor(BistreThemeData theme) {
  double minRatio(Color c) => math.min(
    BistreAccentOption.contrastRatio(c, theme.accentWax),
    BistreAccentOption.contrastRatio(c, theme.accentBrass),
  );
  return minRatio(theme.onAccentWax) >= minRatio(theme.bgCanvas)
      ? theme.onAccentWax
      : theme.bgCanvas;
}

/// Resolves the WCAG 2.2 AA Focus Appearance ring color (`accentWax`, or `borderControl` in High Contrast).
Color focusRingColor(BistreThemeData theme) =>
    theme.reducedEffects ? theme.borderControl : theme.accentWax;

/// Pure-Widgets dual-color focus ring (`BoxShadow` spread rings, zero `saveLayer`, W3C C40 / G195).
List<BoxShadow> dualFocusRingShadows(
  BistreThemeData theme, {
  List<BoxShadow> baseShadows = const [],
}) => <BoxShadow>[
  ...baseShadows,
  BoxShadow(
    color: focusRingColor(theme),
    spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
  ),
  BoxShadow(
    color: dualFocusHaloColor(theme),
    spreadRadius: kDualFocusInnerWidth,
  ),
];

/// Subtle engraved bottom lip bevel for shortcut keycaps (empty in `reducedEffects` / High Contrast).
List<BoxShadow> keycapBevelShadows(
  BistreThemeData theme, {
  bool highlighted = false,
}) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final lipColor = highlighted
      ? theme.accentWax.withValues(alpha: theme.isDark ? 0.50 : 0.30)
      : (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
          alpha: theme.isDark ? 0.48 : 0.12,
        );
  return <BoxShadow>[BoxShadow(color: lipColor, offset: const Offset(0, 1.0))];
}

/// Multi-layer warm ambient elevation for the composer dock and anchored popovers.
/// Returns empty in `reducedEffects` / High Contrast mode (zero shadows).
List<BoxShadow> folioFloatingShadows(
  BistreThemeData theme, {
  bool focused = false,
}) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final tint = theme.isDark ? theme.scrim : theme.inkPrimary;
  return <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.38 : 0.045),
      blurRadius: theme.isDark ? 6 : 4,
      offset: Offset(0, theme.isDark ? 2 : 1),
    ),
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.54 : 0.08),
      blurRadius: theme.isDark ? 28 : 18,
      spreadRadius: theme.isDark ? -6 : -4,
      offset: Offset(0, theme.isDark ? 14 : 8),
    ),
    if (focused) ...<BoxShadow>[
      BoxShadow(
        color: theme.accentBrass.withValues(alpha: theme.isDark ? 0.34 : 0.20),
        spreadRadius: 2.0,
      ),
      BoxShadow(
        color: theme.accentBrass.withValues(alpha: theme.isDark ? 0.22 : 0.11),
        blurRadius: theme.isDark ? 20 : 14,
        offset: Offset(0, theme.isDark ? 4 : 2),
      ),
    ],
  ];
}

/// Tightened architectural elevation shadow for Command Palette, Shortcuts Overlay,
/// and Composer trigger popovers (`blurRadius <= 16.0`, empty in `reducedEffects`).
List<BoxShadow> paletteElevatedShadows(BistreThemeData theme) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final tint = theme.isDark ? theme.scrim : theme.inkPrimary;
  return <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.34 : 0.05),
      blurRadius: 4,
      offset: const Offset(0, 1),
    ),
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.46 : 0.09),
      blurRadius: 16,
      spreadRadius: theme.isDark ? -4 : -3,
      offset: Offset(0, theme.isDark ? 8 : 6),
    ),
  ];
}

/// Subtle warm micro-elevation for selected sidebar cards, floating pills, and emblem medallions.
/// Returns empty in `reducedEffects` / High Contrast mode (zero shadows).
List<BoxShadow> folioCardShadows(BistreThemeData theme) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final tint = theme.isDark ? theme.scrim : theme.inkPrimary;
  return <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.30 : 0.04),
      blurRadius: theme.isDark ? 3 : 2,
      offset: const Offset(0, 1),
    ),
    BoxShadow(
      color: tint.withValues(alpha: theme.isDark ? 0.36 : 0.055),
      blurRadius: theme.isDark ? 12 : 8,
      spreadRadius: -2,
      offset: Offset(0, theme.isDark ? 4 : 3),
    ),
  ];
}

/// Opaque pressed/hovered fill for primary controls meeting WCAG >= [minRatio] (W3C G18).
Color opaqueStateFill(
  Color fill, {
  required Color onFill,
  double amount = 0.14,
  double minRatio = 4.5,
}) => BistreAccentOption.opaqueStateFill(
  fill,
  onFill: onFill,
  amount: amount,
  minRatio: minRatio,
);

/// 2 px keyboard focus border for menu/dropdown items (`borderControl` in High Contrast).
Border menuFocusBorder(BistreThemeData theme, {required bool focused}) {
  final ring = theme.reducedEffects ? theme.borderControl : theme.accentBrass;
  return Border.all(
    color: focused ? ring : ring.withValues(alpha: 0),
    width: 2,
  );
}

/// Single-source responsive layout contract across all OS targets.
abstract final class BistreBreakpoints {
  /// Compact tablet / unfolded foldable floor (600-900 dp tablet ergonomics band).
  static const double tablet = 600.0;

  /// Below 720 dp: phone / narrow split-screen (overlay drawer, bottom-sheet pickers, 12 dp gutters).
  static const double phone = 720.0;

  /// Upper bound of the tablet touch-ergonomics band (600-900 dp).
  static const double tabletMax = 900.0;

  /// Below 480 dp total height: landscape phone / short viewport (non-docked sidebar, compact chrome).
  static const double shortViewportHeight = 480.0;

  /// Below 420 dp usable height above keyboard/system insets: compact vertical chrome and deferred banners.
  static const double compactHeight = 420.0;

  /// Below 520 dp: compact single-column form rows & auto-soft-wrap for code blocks.
  static const double compactPane = 520.0;

  /// Minimum available content width to expose Split (side-by-side) diff mode.
  static const double splitDiffMin = 620.0;

  /// Minimum width to dock the right-hand Inspector inline alongside the chat column.
  static const double inspectorDock = 960.0;

  /// Hysteresis band preventing pane dock/undock oscillation during live desktop window resize.
  static const double dockHysteresis = 40.0;
}

/// Single canonical phone/narrow-window breakpoint across shell, feed, composer, and settings.
const double kPhoneBreakpoint = BistreBreakpoints.phone;

/// Discrete viewport breakpoint aspects published by [ViewportLayoutScope].
enum ViewportLayoutAspect {
  isWide,
  canDockInspector,
  isPhone,
  isTightPhone,
  isTablet,
  isTouchViewport,
  isCompactHeight,
  isCompactViewport,
  keyboardOpen,
  tallEnoughToCenterEmpty,
  canShowNavRail,
  isCompactCodeWrap,
}

/// Snapshot of discrete viewport breakpoint flags so resize ticks within a
/// single breakpoint trigger zero descendant widget rebuilds.
@immutable
class ViewportLayoutData {
  const ViewportLayoutData({
    required this.isWide,
    required this.canDockInspector,
    required this.isPhone,
    required this.isTightPhone,
    required this.isTablet,
    required this.isTouchViewport,
    required this.isCompactHeight,
    required this.isCompactViewport,
    required this.keyboardOpen,
    required this.tallEnoughToCenterEmpty,
    required this.canShowNavRail,
    required this.isCompactCodeWrap,
  });

  final bool isWide;
  final bool canDockInspector;
  final bool isPhone;
  final bool isTightPhone;
  final bool isTablet;
  final bool isTouchViewport;
  final bool isCompactHeight;
  final bool isCompactViewport;
  final bool keyboardOpen;
  final bool tallEnoughToCenterEmpty;
  final bool canShowNavRail;
  final bool isCompactCodeWrap;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ViewportLayoutData &&
          other.isWide == isWide &&
          other.canDockInspector == canDockInspector &&
          other.isPhone == isPhone &&
          other.isTightPhone == isTightPhone &&
          other.isTablet == isTablet &&
          other.isTouchViewport == isTouchViewport &&
          other.isCompactHeight == isCompactHeight &&
          other.isCompactViewport == isCompactViewport &&
          other.keyboardOpen == keyboardOpen &&
          other.tallEnoughToCenterEmpty == tallEnoughToCenterEmpty &&
          other.canShowNavRail == canShowNavRail &&
          other.isCompactCodeWrap == isCompactCodeWrap);

  @override
  int get hashCode => Object.hash(
    isWide,
    canDockInspector,
    isPhone,
    isTightPhone,
    isTablet,
    isTouchViewport,
    isCompactHeight,
    isCompactViewport,
    keyboardOpen,
    tallEnoughToCenterEmpty,
    canShowNavRail,
    isCompactCodeWrap,
  );
}

class _ViewportLayoutModel extends InheritedModel<ViewportLayoutAspect> {
  const _ViewportLayoutModel({required this.data, required super.child});

  final ViewportLayoutData data;

  @override
  bool updateShouldNotify(covariant _ViewportLayoutModel oldWidget) =>
      data != oldWidget.data;

  @override
  bool updateShouldNotifyDependent(
    covariant _ViewportLayoutModel oldWidget,
    Set<ViewportLayoutAspect> dependencies,
  ) {
    final prev = oldWidget.data;
    for (final aspect in dependencies) {
      final changed = switch (aspect) {
        ViewportLayoutAspect.isWide => data.isWide != prev.isWide,
        ViewportLayoutAspect.canDockInspector =>
          data.canDockInspector != prev.canDockInspector,
        ViewportLayoutAspect.isPhone => data.isPhone != prev.isPhone,
        ViewportLayoutAspect.isTightPhone =>
          data.isTightPhone != prev.isTightPhone,
        ViewportLayoutAspect.isTablet => data.isTablet != prev.isTablet,
        ViewportLayoutAspect.isTouchViewport =>
          data.isTouchViewport != prev.isTouchViewport,
        ViewportLayoutAspect.isCompactHeight =>
          data.isCompactHeight != prev.isCompactHeight,
        ViewportLayoutAspect.isCompactViewport =>
          data.isCompactViewport != prev.isCompactViewport,
        ViewportLayoutAspect.keyboardOpen =>
          data.keyboardOpen != prev.keyboardOpen,
        ViewportLayoutAspect.tallEnoughToCenterEmpty =>
          data.tallEnoughToCenterEmpty != prev.tallEnoughToCenterEmpty,
        ViewportLayoutAspect.canShowNavRail =>
          data.canShowNavRail != prev.canShowNavRail,
        ViewportLayoutAspect.isCompactCodeWrap =>
          data.isCompactCodeWrap != prev.isCompactCodeWrap,
      };
      if (changed) return true;
    }
    return false;
  }
}

/// Root viewport breakpoint publisher that absorbs per-pixel `MediaQuery`
/// size and inset changes and notifies descendants only on discrete transitions.
class ViewportLayoutScope extends StatefulWidget {
  const ViewportLayoutScope({super.key, required this.child});

  final Widget child;

  static ViewportLayoutData? maybeOf(
    BuildContext context, {
    ViewportLayoutAspect? aspect,
  }) => InheritedModel.inheritFrom<_ViewportLayoutModel>(
    context,
    aspect: aspect,
  )?.data;

  /// Non-subscribing read for imperative event handlers (Back, shortcuts).
  static ViewportLayoutData? readOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_ViewportLayoutModel>()?.data;

  static bool isWideOf(BuildContext context) {
    final scoped = maybeOf(context, aspect: ViewportLayoutAspect.isWide);
    if (scoped != null) return scoped.isWide;
    final size = MediaQuery.sizeOf(context);
    return size.width >= BistreBreakpoints.phone &&
        size.height >= BistreBreakpoints.shortViewportHeight;
  }

  static bool canDockInspectorOf(BuildContext context) {
    final scoped = maybeOf(
      context,
      aspect: ViewportLayoutAspect.canDockInspector,
    );
    if (scoped != null) return scoped.canDockInspector;
    return MediaQuery.sizeOf(context).width >= BistreBreakpoints.inspectorDock;
  }

  static bool isPhoneOf(BuildContext context) {
    final scoped = maybeOf(context, aspect: ViewportLayoutAspect.isPhone);
    if (scoped != null) return scoped.isPhone;
    return MediaQuery.sizeOf(context).width < BistreBreakpoints.phone;
  }

  static bool isTightPhoneOf(BuildContext context) {
    final scoped = maybeOf(context, aspect: ViewportLayoutAspect.isTightPhone);
    if (scoped != null) return scoped.isTightPhone;
    return MediaQuery.sizeOf(context).width <= 360.0;
  }

  static bool isTabletOf(BuildContext context) {
    final scoped = maybeOf(context, aspect: ViewportLayoutAspect.isTablet);
    if (scoped != null) return scoped.isTablet;
    final width = MediaQuery.maybeSizeOf(context)?.width;
    return width != null &&
        width >= BistreBreakpoints.tablet &&
        width < BistreBreakpoints.tabletMax;
  }

  static bool isTouchViewportOf(BuildContext context) {
    final scoped = maybeOf(
      context,
      aspect: ViewportLayoutAspect.isTouchViewport,
    );
    if (scoped != null) return scoped.isTouchViewport;
    final width = MediaQuery.maybeSizeOf(context)?.width;
    return width != null && width < BistreBreakpoints.tabletMax;
  }

  static bool keyboardOpenOf(BuildContext context) {
    final scoped = maybeOf(context, aspect: ViewportLayoutAspect.keyboardOpen);
    if (scoped != null) return scoped.keyboardOpen;
    return MediaQuery.viewInsetsOf(context).bottom > 0;
  }

  static bool tallEnoughToCenterEmptyOf(BuildContext context) {
    final scoped = maybeOf(
      context,
      aspect: ViewportLayoutAspect.tallEnoughToCenterEmpty,
    );
    if (scoped != null) return scoped.tallEnoughToCenterEmpty;
    return MediaQuery.sizeOf(context).height >= 520.0;
  }

  static bool canShowNavRailOf(BuildContext context) {
    final scoped = maybeOf(
      context,
      aspect: ViewportLayoutAspect.canShowNavRail,
    );
    if (scoped != null) return scoped.canShowNavRail;
    final width = MediaQuery.sizeOf(context).width;
    final readingWidth = BistreTheme.of(context).typography.readingWidthPx
        .clamp(BistreSpacing.readingWidthMin, BistreSpacing.readingWidthMax);
    return width >= BistreBreakpoints.phone && width >= readingWidth + 88;
  }

  static bool isCompactCodeWrapOf(BuildContext context) {
    final scoped = maybeOf(
      context,
      aspect: ViewportLayoutAspect.isCompactCodeWrap,
    );
    if (scoped != null) return scoped.isCompactCodeWrap;
    final width = MediaQuery.sizeOf(context).width;
    final scale = textScaleOf(context).clamp(0.1, 10.0);
    return width / scale < BistreBreakpoints.compactPane;
  }

  @override
  State<ViewportLayoutScope> createState() => _ViewportLayoutScopeState();
}

class _ViewportLayoutScopeState extends State<ViewportLayoutScope> {
  bool _wasInspectorDocked = false;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final insetBottom = MediaQuery.viewInsetsOf(context).bottom;
    final readingWidthPx = BistreTheme.of(context).typography.readingWidthPx
        .clamp(BistreSpacing.readingWidthMin, BistreSpacing.readingWidthMax);
    final textScale = textScaleOf(context).clamp(0.1, 10.0);
    final isPhone = size.width < BistreBreakpoints.phone;
    final isTablet =
        size.width >= BistreBreakpoints.tablet &&
        size.width < BistreBreakpoints.tabletMax;
    final isTouchViewport = size.width < BistreBreakpoints.tabletMax;
    final isWide =
        !isPhone && size.height >= BistreBreakpoints.shortViewportHeight;
    final compactHeight =
        size.height - insetBottom < BistreBreakpoints.compactHeight;
    final compactViewport =
        isPhone ||
        size.height < BistreBreakpoints.shortViewportHeight ||
        compactHeight;
    const halfBand = BistreBreakpoints.dockHysteresis / 2;
    final canDockInspector = _wasInspectorDocked
        ? size.width >= BistreBreakpoints.inspectorDock - halfBand
        : size.width >= BistreBreakpoints.inspectorDock + halfBand;
    _wasInspectorDocked = canDockInspector;
    return _ViewportLayoutModel(
      data: ViewportLayoutData(
        isWide: isWide,
        canDockInspector: canDockInspector,
        isPhone: isPhone,
        isTightPhone: size.width <= 360.0,
        isTablet: isTablet,
        isTouchViewport: isTouchViewport,
        isCompactHeight: compactHeight,
        isCompactViewport: compactViewport,
        keyboardOpen: insetBottom > 0,
        tallEnoughToCenterEmpty:
            !compactViewport &&
            size.height >= 520.0 &&
            textScale < kHeaderStackTextScale,
        canShowNavRail: !isPhone && size.width >= readingWidthPx + 88,
        isCompactCodeWrap:
            size.width / textScale < BistreBreakpoints.compactPane,
      ),
      child: widget.child,
    );
  }
}

/// Whether [context]'s window width is narrower than [kPhoneBreakpoint].
bool isPhoneWidth(BuildContext context) =>
    ViewportLayoutScope.isPhoneOf(context);

/// Whether [context]'s window width falls within the 600-900 dp tablet ergonomics band.
bool isTabletWidth(BuildContext context) =>
    ViewportLayoutScope.isTabletOf(context);

/// Whether [context]'s viewport is phone or tablet width (< 900 dp), requiring touch-grade hit targets.
bool isTouchViewport(BuildContext context) =>
    ViewportLayoutScope.isTouchViewportOf(context);

/// Whether usable height above [MediaQuery.viewInsetsOf] is below [BistreBreakpoints.compactHeight].
bool isCompactHeight(BuildContext context) {
  final scoped = ViewportLayoutScope.maybeOf(
    context,
    aspect: ViewportLayoutAspect.isCompactHeight,
  );
  if (scoped != null) return scoped.isCompactHeight;
  return MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom <
      BistreBreakpoints.compactHeight;
}

/// Whether [context]'s viewport should use compact chrome (single-row composer, simplified header):
/// true on phone widths, short landscape viewports (< 480 dp), or when usable height above the
/// keyboard is below [BistreBreakpoints.compactHeight] (420 dp).
bool isCompactViewport(BuildContext context) {
  final scoped = ViewportLayoutScope.maybeOf(
    context,
    aspect: ViewportLayoutAspect.isCompactViewport,
  );
  if (scoped != null) return scoped.isCompactViewport;
  return MediaQuery.sizeOf(context).width < BistreBreakpoints.phone ||
      MediaQuery.sizeOf(context).height <
          BistreBreakpoints.shortViewportHeight ||
      isCompactHeight(context);
}

/// Maximum growth of fixed-width columns at large text scales (`docs/DESIGN.md` §7).
const double kMaxTextScaledWidthFactor = 1.6;

/// Text scale at which phone header secondary actions stack below the title.
const double kHeaderStackTextScale = 1.35;

/// Shared internal design primitive for the four legal `rubricMark` surfaces
/// (`docs/DESIGN.md` §1.1): empty-chat intro, document-mode user prompts, selected sidebar chat,
/// and active settings category. Square-cornered on purpose when wrapping a child: Flutter
/// cannot paint a one-sided border with rounded corners.
class RubricMark extends StatelessWidget {
  const RubricMark({super.key, required this.child, this.fill, this.padding})
    : height = 0;

  /// Standalone inline start-edge rubric bar for rounded row containers where Flutter cannot
  /// paint a one-sided `BorderDirectional` alongside `borderRadius`.
  const RubricMark.bar({super.key, this.height = 18})
    : child = null,
      fill = null,
      padding = null;

  final Widget? child;
  final Color? fill;
  final EdgeInsetsGeometry? padding;
  final double height;

  @override
  Widget build(BuildContext context) {
    final accent = BistreTheme.of(context).accentWax;
    return child == null
        ? BistreSpacing.only(e: BistreSpacing.s8).pad(
            SizedBox(
              width: kRubricMarkWidth,
              height: height,
              child: bistrePanel(accent, radius: BistreRadius.tiny),
            ),
          )
        : DecoratedBox(
            decoration: BoxDecoration(
              color: fill,
              border: BorderDirectional(
                start: BorderSide(color: accent, width: kRubricMarkWidth),
              ),
            ),
            child: padding?.pad(child!) ?? child,
          );
  }
}

/// Tonal surface container used for active highlights without competing start-edge accent bars.
Widget tonalAccentSurface(
  BistreThemeData theme,
  Widget child, {
  EdgeInsetsGeometry? padding,
}) => bistrePanel(
  theme.accentWax.withValues(alpha: theme.isDark ? 0.11 : 0.07),
  radius: BistreRadius.card,
  border: theme.reducedEffects
      ? theme.accentWax
      : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.22),
  child: padding?.pad(child) ?? child,
);

/// Current text scale factor (1.0 = 100%).
double textScaleOf(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(100) / 100;

/// Largest growth of icons with the user's text size (DESIGN §7): at `200%` text an icon is
/// 1.5x its base size, so icons and icon buttons stay in proportion with the words beside them
/// without crowding dense rows.
const double kMaxIconScale = 1.5;

/// Icon size factor for the user's text size (1.0 at `100%`, at most [kMaxIconScale]).
double iconScaleOf(BuildContext context) =>
    textScaleOf(context).clamp(1.0, kMaxIconScale);

/// Scales a fixed column width with the user's text size, capped at `1.6x`, so labels in
/// sidebars and settings navigation never break mid-word at `200%` text.
double textScaledWidth(BuildContext context, double base) =>
    base * textScaleOf(context).clamp(1.0, kMaxTextScaledWidthFactor);
