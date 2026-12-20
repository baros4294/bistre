import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Width of the single bold start-edge accent bar.
const double kRubricMarkWidth = 3;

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
