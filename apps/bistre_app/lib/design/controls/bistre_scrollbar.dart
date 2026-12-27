import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Editorial hairline scrollbar meeting WCAG 2.2 AA non-text UI contrast (`>= 3.0:1`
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

  static final Map<int, Color> _thumbCache = <int, Color>{};

  /// Resolves the editorial scrollbar thumb color meeting WCAG 2.2 AA non-text contrast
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
    return _thumbCache.putIfAbsent(
      key,
      () => BistreAccentOption.readableInk(
        base,
        <Color>[theme.bgCanvas, theme.bgSurface],
        theme.inkPrimary,
        minRatio: theme.reducedEffects ? 3.5 : 3.0,
      ),
    );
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

final class _NoScrollbarBehavior extends ScrollBehavior {
  const _NoScrollbarBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

/// Application-wide [ScrollBehavior] applying [BistreScrollbar] on desktop viewports.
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
