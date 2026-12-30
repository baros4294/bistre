import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import '../theme/bistre_theme.dart';
import 'bistre_smooth_wheel_scroll.dart';

/// Hairline scrollbar meeting WCAG 2.2 AA non-text UI contrast (`>= 3.0:1`
/// across all four Sepia Book presets and `>= 3.5:1` in High Contrast).
///
/// Fades in smoothly at 60/120 Hz on scroll and pointer hover (`BistreMotion.arriving`),
/// snaps instantaneously under reduced motion (`Duration.zero`), hugs the viewport edge
/// (`crossAxisMargin: 2`) so right/start-edge action buttons are never obscured in LTR or
/// Arabic RTL, and disables nested ancestor scrollbars to prevent double thumbs.
class BistreScrollbar extends StatelessWidget {
  const BistreScrollbar({
    super.key,
    required this.child,
    this.controller,
    this.thumbVisibility,
    this.scrollbarOrientation,
    this.interactive = true,
    this.hovered = false,
  });

  final Widget child;
  final ScrollController? controller;
  final bool? thumbVisibility;
  final ScrollbarOrientation? scrollbarOrientation;
  final bool interactive;
  final bool hovered;

  static final BoundedByteLruCache<int, Color> _thumbCache =
      BoundedByteLruCache<int, Color>(
        name: 'scrollbar_thumb',
        maxEntries: 32,
        maxBytes: 4 * 1024,
      );

  /// Resolves the scrollbar thumb color meeting WCAG 2.2 AA non-text contrast
  /// against both `bgCanvas` and `bgSurface`.
  static Color resolveThumbColor(
    BistreThemeData theme, {
    bool hovered = false,
  }) {
    final base = hovered ? theme.accentBrass : theme.borderControl;
    final key = Object.hash(
      theme.bgCanvas.toARGB32(),
      theme.bgSurface.toARGB32(),
      theme.inkPrimary.toARGB32(),
      base.toARGB32(),
      theme.reducedEffects,
    );
    if (_thumbCache.get(key) case final cached?) return cached;
    final resolved = BistreAccentOption.readableInk(
      base,
      <Color>[theme.bgCanvas, theme.bgSurface],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 3.5 : 3.0,
    );
    _thumbCache.put(key, resolved, bytes: 64);
    return resolved;
  }

  /// Resolves the VSYNC fade duration (`Duration.zero` under reduced motion).
  static Duration resolveFadeDuration(BuildContext context) =>
      BistreMotion.shouldReduceMotion(context)
      ? Duration.zero
      : BistreMotion.arriving;

  static const ScrollBehavior _noScrollbarBehavior = _NoScrollbarBehavior();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(context);
    final thumbColor = resolveThumbColor(theme, hovered: hovered);
    return RawScrollbar(
      controller: controller,
      thumbVisibility: thumbVisibility,
      scrollbarOrientation: scrollbarOrientation,
      interactive: interactive,
      thumbColor: thumbColor,
      radius: const Radius.circular(999),
      thickness: theme.reducedEffects ? 5.0 : 4.0,
      crossAxisMargin: 2.0,
      mainAxisMargin: 4.0,
      minThumbLength: 32.0,
      fadeDuration: reduced ? Duration.zero : BistreMotion.arriving,
      timeToFade: const Duration(milliseconds: 800),
      child: ScrollConfiguration(behavior: _noScrollbarBehavior, child: child),
    );
  }
}

final class _NoScrollbarBehavior extends BistreScrollBehavior {
  const _NoScrollbarBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

/// Smooth, zero-bounce [ScrollPhysics] shared across desktop and mobile scroll views
/// (`docs/UI_DESIGN.md` Section 6). Uses clamping boundary conditions (zero overshoot)
/// with calibrated low-friction ballistic deceleration.
class BistreSmoothScrollPhysics extends ClampingScrollPhysics {
  const BistreSmoothScrollPhysics({super.parent});

  static const double _smoothFriction = 0.012;

  @override
  BistreSmoothScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      BistreSmoothScrollPhysics(parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    final tolerance = toleranceFor(position);
    if (position.outOfRange || velocity.abs() < tolerance.velocity) {
      return super.createBallisticSimulation(position, velocity);
    }
    return ClampingScrollSimulation(
      position: position.pixels,
      velocity: velocity,
      friction: _smoothFriction,
      tolerance: tolerance,
    );
  }
}

/// Application-wide [ScrollBehavior] applying smooth zero-bounce [BistreSmoothScrollPhysics],
/// critically damped desktop wheel smoothing, and [BistreScrollbar] on desktop viewports.
class BistreScrollBehavior extends ScrollBehavior {
  const BistreScrollBehavior();

  static bool _isDesktop(TargetPlatform platform) => switch (platform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    TargetPlatform.android ||
    TargetPlatform.fuchsia ||
    TargetPlatform.iOS => false,
  };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const BistreSmoothScrollPhysics();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final controller = details.controller;
    if (controller == null) {
      return child;
    }
    return BistreSmoothWheelScroll(
      controller: controller,
      direction: details.direction,
      child: child,
    );
  }

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (axisDirectionToAxis(details.direction) == Axis.horizontal ||
        !_isDesktop(defaultTargetPlatform) ||
        BistreTheme.maybeOf(context) == null) {
      return child;
    }
    return BistreScrollbar(controller: details.controller, child: child);
  }
}
