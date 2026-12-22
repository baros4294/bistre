import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Width of the single bold start-edge accent bar.
const double kRubricMarkWidth = 3;

/// Inner halo and outer focus ring widths for filled controls (W3C C40 / G195).
const double kDualFocusInnerWidth = 1.5;
const double kDualFocusOuterWidth = 2.0;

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

/// Pure-Widgets dual-color focus ring (`BoxShadow` spread rings, zero `saveLayer`, W3C C40 / G195).
List<BoxShadow> dualFocusRingShadows(
  BistreThemeData theme, {
  List<BoxShadow> baseShadows = const [],
}) => <BoxShadow>[
  ...baseShadows,
  BoxShadow(
    color: theme.accentBrass,
    spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
  ),
  BoxShadow(
    color: dualFocusHaloColor(theme),
    spreadRadius: kDualFocusInnerWidth,
  ),
];

/// Opaque pressed/hovered fill for primary controls meeting WCAG >= 4.5:1 (W3C G18).
Color opaqueStateFill(
  Color fill, {
  required Color onFill,
  double amount = 0.14,
}) => BistreAccentOption.opaqueStateFill(fill, onFill: onFill, amount: amount);

/// 2 px `accentBrass` keyboard focus border for menu/dropdown items (transparent when unfocused).
Border menuFocusBorder(BistreThemeData theme, {required bool focused}) =>
    Border.all(
      color: focused
          ? theme.accentBrass
          : theme.accentBrass.withValues(alpha: 0),
      width: 2,
    );

/// Single-source responsive layout contract across all OS targets.
abstract final class BistreBreakpoints {
  /// Below 720 dp: phone / narrow split-screen (overlay drawer, bottom-sheet pickers, 12 dp gutters).
  static const double phone = 720.0;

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

/// Whether [context]'s window width is narrower than [kPhoneBreakpoint].
bool isPhoneWidth(BuildContext context) =>
    MediaQuery.sizeOf(context).width < BistreBreakpoints.phone;

/// Whether usable height above [MediaQuery.viewInsetsOf] is below [BistreBreakpoints.compactHeight].
bool isCompactHeight(BuildContext context) =>
    MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom <
    BistreBreakpoints.compactHeight;

/// Whether [context]'s viewport should use compact chrome (single-row composer, simplified header):
/// true on phone widths, short landscape viewports (< 480 dp), or when usable height above the
/// keyboard is below [BistreBreakpoints.compactHeight] (420 dp).
bool isCompactViewport(BuildContext context) =>
    MediaQuery.sizeOf(context).width < BistreBreakpoints.phone ||
    MediaQuery.sizeOf(context).height < BistreBreakpoints.shortViewportHeight ||
    isCompactHeight(context);

/// Maximum growth of fixed-width columns at large text scales (`docs/DESIGN.md` §7).
const double kMaxTextScaledWidthFactor = 1.6;

/// Text scale at which phone header secondary actions stack below the title.
const double kHeaderStackTextScale = 1.35;

/// "One bold mark" (`docs/DESIGN.md` §1.1): the single start-edge accent bar used ONLY
/// for the selected sidebar chat, the active settings category, the empty-chat intro, and user
/// prompts in `Document` layout. Direction-aware (start edge in LTR and RTL).
/// Square-cornered on purpose: Flutter cannot paint a one-sided border with rounded corners.
BoxDecoration rubricMark(BistreThemeData theme, {Color? fill}) => BoxDecoration(
  color: fill,
  border: BorderDirectional(
    start: BorderSide(color: theme.accentWax, width: kRubricMarkWidth),
  ),
);

/// Shared internal design primitive for the four legal `rubricMark` surfaces
/// (`docs/DESIGN.md` §1.1): empty-chat intro, document-mode user prompts, selected sidebar chat,
/// and active settings category.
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
    final theme = BistreTheme.of(context);
    return child == null
        ? BistreSpacing.only(e: BistreSpacing.s8).pad(
            SizedBox(
              width: kRubricMarkWidth,
              height: height,
              child: bistrePanel(theme.accentWax, radius: BistreRadius.tiny),
            ),
          )
        : DecoratedBox(
            decoration: rubricMark(theme, fill: fill),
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
  theme.accentWax.withValues(alpha: theme.isDark ? 0.12 : 0.08),
  radius: BistreRadius.card,
  border: theme.accentWax.withValues(alpha: 0.35),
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
