import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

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

  /// Below 520 dp: compact single-column form rows and auto-soft-wrap for code blocks.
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
    required this.canShowNavRail,
    required this.isCompactCodeWrap,
  });

  final bool isWide,
      canDockInspector,
      isPhone,
      isTightPhone,
      isTablet,
      isTouchViewport,
      isCompactHeight,
      isCompactViewport,
      keyboardOpen,
      canShowNavRail,
      isCompactCodeWrap;

  bool flagFor(ViewportLayoutAspect aspect) => switch (aspect) {
    ViewportLayoutAspect.isWide => isWide,
    ViewportLayoutAspect.canDockInspector => canDockInspector,
    ViewportLayoutAspect.isPhone => isPhone,
    ViewportLayoutAspect.isTightPhone => isTightPhone,
    ViewportLayoutAspect.isTablet => isTablet,
    ViewportLayoutAspect.isTouchViewport => isTouchViewport,
    ViewportLayoutAspect.isCompactHeight => isCompactHeight,
    ViewportLayoutAspect.isCompactViewport => isCompactViewport,
    ViewportLayoutAspect.keyboardOpen => keyboardOpen,
    ViewportLayoutAspect.canShowNavRail => canShowNavRail,
    ViewportLayoutAspect.isCompactCodeWrap => isCompactCodeWrap,
  };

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
  ) => dependencies.any((a) => data.flagFor(a) != oldWidget.data.flagFor(a));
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

  static bool _flag(
    BuildContext context,
    ViewportLayoutAspect aspect,
    bool Function() fallback,
  ) => maybeOf(context, aspect: aspect)?.flagFor(aspect) ?? fallback();

  static bool isWideOf(BuildContext context) =>
      _flag(context, ViewportLayoutAspect.isWide, () {
        final size = MediaQuery.sizeOf(context);
        return size.width >= BistreBreakpoints.phone &&
            size.height >= BistreBreakpoints.shortViewportHeight;
      });

  static bool canDockInspectorOf(BuildContext context) => _flag(
    context,
    ViewportLayoutAspect.canDockInspector,
    () => MediaQuery.sizeOf(context).width >= BistreBreakpoints.inspectorDock,
  );

  static bool isPhoneOf(BuildContext context) => _flag(
    context,
    ViewportLayoutAspect.isPhone,
    () => MediaQuery.sizeOf(context).width < BistreBreakpoints.phone,
  );

  static bool isTightPhoneOf(BuildContext context) => _flag(
    context,
    ViewportLayoutAspect.isTightPhone,
    () => MediaQuery.sizeOf(context).width <= 360.0,
  );

  static bool isTabletOf(BuildContext context) =>
      _flag(context, ViewportLayoutAspect.isTablet, () {
        final width = MediaQuery.maybeSizeOf(context)?.width;
        return width != null &&
            width >= BistreBreakpoints.tablet &&
            width < BistreBreakpoints.tabletMax;
      });

  static bool isTouchViewportOf(BuildContext context) =>
      _flag(context, ViewportLayoutAspect.isTouchViewport, () {
        final width = MediaQuery.maybeSizeOf(context)?.width;
        return width != null && width < BistreBreakpoints.tabletMax;
      });

  static bool keyboardOpenOf(BuildContext context) => _flag(
    context,
    ViewportLayoutAspect.keyboardOpen,
    () => MediaQuery.viewInsetsOf(context).bottom > 0,
  );

  static bool canShowNavRailOf(BuildContext context) => _flag(
    context,
    ViewportLayoutAspect.canShowNavRail,
    () {
      final width = MediaQuery.sizeOf(context).width;
      final readingWidth = BistreTheme.of(context).typography.readingWidthPx
          .clamp(BistreSpacing.readingWidthMin, BistreSpacing.readingWidthMax);
      return width >= BistreBreakpoints.phone && width >= readingWidth + 88;
    },
  );

  static bool isCompactCodeWrapOf(BuildContext context) =>
      _flag(context, ViewportLayoutAspect.isCompactCodeWrap, () {
        final width = MediaQuery.sizeOf(context).width;
        final scale = textScaleOf(context).clamp(0.1, 10.0);
        return width / scale < BistreBreakpoints.compactPane;
      });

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
    final compactHeight =
        size.height - insetBottom < BistreBreakpoints.compactHeight;
    const halfBand = BistreBreakpoints.dockHysteresis / 2;
    final canDockInspector = _wasInspectorDocked
        ? size.width >= BistreBreakpoints.inspectorDock - halfBand
        : size.width >= BistreBreakpoints.inspectorDock + halfBand;
    _wasInspectorDocked = canDockInspector;
    return _ViewportLayoutModel(
      data: ViewportLayoutData(
        isWide:
            !isPhone && size.height >= BistreBreakpoints.shortViewportHeight,
        canDockInspector: canDockInspector,
        isPhone: isPhone,
        isTightPhone: size.width <= 360.0,
        isTablet:
            size.width >= BistreBreakpoints.tablet &&
            size.width < BistreBreakpoints.tabletMax,
        isTouchViewport: size.width < BistreBreakpoints.tabletMax,
        isCompactHeight: compactHeight,
        isCompactViewport:
            isPhone ||
            size.height < BistreBreakpoints.shortViewportHeight ||
            compactHeight,
        keyboardOpen: insetBottom > 0,
        canShowNavRail: !isPhone && size.width >= readingWidthPx + 88,
        isCompactCodeWrap:
            size.width / textScale < BistreBreakpoints.compactPane,
      ),
      child: widget.child,
    );
  }
}

bool isPhoneWidth(BuildContext context) =>
    ViewportLayoutScope.isPhoneOf(context);

bool isTabletWidth(BuildContext context) =>
    ViewportLayoutScope.isTabletOf(context);

bool isTouchViewport(BuildContext context) =>
    ViewportLayoutScope.isTouchViewportOf(context);

bool isCompactHeight(BuildContext context) => ViewportLayoutScope._flag(
  context,
  ViewportLayoutAspect.isCompactHeight,
  () =>
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom <
      BistreBreakpoints.compactHeight,
);

bool isCompactViewport(BuildContext context) => ViewportLayoutScope._flag(
  context,
  ViewportLayoutAspect.isCompactViewport,
  () =>
      MediaQuery.sizeOf(context).width < BistreBreakpoints.phone ||
      MediaQuery.sizeOf(context).height <
          BistreBreakpoints.shortViewportHeight ||
      isCompactHeight(context),
);

/// Maximum growth of fixed-width columns at large text scales (`docs/DESIGN.md` §7).
const double kMaxTextScaledWidthFactor = 1.6;

/// Text scale at which phone header secondary actions stack below the title.
const double kHeaderStackTextScale = 1.35;

/// Current text scale factor (1.0 = 100%).
double textScaleOf(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(100) / 100;

/// Largest growth of icons with the user's text size (`1.5x` at `200%` text).
const double kMaxIconScale = 1.5;

/// Icon size factor for the user's text size (1.0 at `100%`, at most [kMaxIconScale]).
double iconScaleOf(BuildContext context) =>
    textScaleOf(context).clamp(1.0, kMaxIconScale);

/// Scales a fixed column width with the user's text size, capped at `1.6x`.
double textScaledWidth(BuildContext context, double base) =>
    base * textScaleOf(context).clamp(1.0, kMaxTextScaledWidthFactor);
