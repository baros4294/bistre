import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../../platform/target_platform.dart' show kExcludeDesktopHost;
import 'bistre_theme.dart';

/// Material Design 3 window width classes (`docs/UI_DESIGN.md` §3).
enum BistreWindowClass { compact, medium, expanded, large }

/// Single-source responsive layout contract across all OS targets.
abstract final class BistreBreakpoints {
  /// MD3 Compact ceiling (`< 600 dp`: modal drawer max `304 dp`, `44-48 dp` touch targets).
  static const double compact = 600.0;

  /// Compact tablet / MD3 Medium floor (`600-839 dp`: overlay drawer `260 dp`).
  static const double tablet = 600.0;

  /// Below 720 dp: phone / narrow split-screen (bottom-sheet pickers, 2-step Settings, 12 dp gutters).
  static const double phone = 720.0;

  /// MD3 Expanded floor (`840-1199 dp`: persistent unified sidebar `248 dp`, resizable `220-320 dp`).
  static const double expanded = 840.0;

  /// Upper bound of the tablet touch-ergonomics band (`600-900 dp`).
  static const double tabletMax = 900.0;

  /// MD3 Large/XL floor (`>= 1200 dp`: persistent unified sidebar `260 dp`, centered `720 dp` prose rail).
  static const double large = 1200.0;

  /// Resolves the MD3 [BistreWindowClass] for [width].
  static BistreWindowClass windowClassFor(double width) {
    if (width < compact) return BistreWindowClass.compact;
    if (width < expanded) return BistreWindowClass.medium;
    if (width < large) return BistreWindowClass.expanded;
    return BistreWindowClass.large;
  }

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
  windowClass,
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
    this.windowClass = BistreWindowClass.large,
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
  final BistreWindowClass windowClass;

  Object valueFor(ViewportLayoutAspect aspect) => switch (aspect) {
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
    ViewportLayoutAspect.windowClass => windowClass,
  };

  bool flagFor(ViewportLayoutAspect aspect) => valueFor(aspect) as bool;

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
          other.isCompactCodeWrap == isCompactCodeWrap &&
          other.windowClass == windowClass);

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
    windowClass,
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
  ) => dependencies.any((a) => data.valueFor(a) != oldWidget.data.valueFor(a));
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

  static bool _flag(
    BuildContext context,
    ViewportLayoutAspect aspect,
    bool Function() fallback,
  ) => maybeOf(context, aspect: aspect)?.flagFor(aspect) ?? fallback();

  static BistreWindowClass windowClassOf(BuildContext context) =>
      maybeOf(context, aspect: ViewportLayoutAspect.windowClass)?.windowClass ??
      BistreBreakpoints.windowClassFor(MediaQuery.sizeOf(context).width);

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
        windowClass: BistreBreakpoints.windowClassFor(size.width),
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

/// Whether this is a touch-first platform (phone or tablet), where keyboard hints are noise.
bool get isTouchPlatform =>
    kExcludeDesktopHost ||
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// Smallest tap area for a control: 48 dp on touch screens, 40 px with a pointer.
double get minTapTarget => isTouchPlatform ? 48 : 40;

/// Whether [context] uses touch ergonomics (phone/tablet `< 900 dp`, or touch
/// platforms below the wide desktop class `>= 1200 dp`).
bool isTouchErgonomicsFor(BuildContext context) =>
    ViewportLayoutScope.isTouchViewportOf(context) ||
    (isTouchPlatform &&
        ViewportLayoutScope.windowClassOf(context) != BistreWindowClass.large);

/// Ergonomic hit target size for [context]: `48 dp` (`44 dp` compact) on touch
/// viewports and tablets, and `40 px` (`32 px` compact) on desktop pointers.
double minTapTargetFor(BuildContext context, {bool compact = false}) =>
    isTouchErgonomicsFor(context)
    ? (compact ? 44.0 : 48.0)
    : (compact ? 32.0 : 40.0);

/// Enforces a real layout hit box matching [minTapTargetFor] (or an explicit
/// [minSize]) so ancestor containers never clip pointer targets.
class AdaptiveTapTarget extends StatelessWidget {
  const AdaptiveTapTarget({
    super.key,
    required this.child,
    this.compact = false,
    this.minSize,
  });

  final Widget child;
  final bool compact;
  final double? minSize;

  @override
  Widget build(BuildContext context) {
    final target = minSize ?? minTapTargetFor(context, compact: compact);
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: target, minHeight: target),
      child: child,
    );
  }
}
