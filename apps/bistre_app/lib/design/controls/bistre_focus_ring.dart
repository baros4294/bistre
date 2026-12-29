import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';

final Map<(int, int, int, int, int, bool), Color> _focusRingCache =
    <(int, int, int, int, int, bool), Color>{};
final Map<(int, int), List<BoxShadow>> _calibratedFocusShadowCache =
    <(int, int), List<BoxShadow>>{};

/// Resolves an OKLCH-calibrated keyboard focus ring color guaranteed to meet
/// `WCAG >= 3.0:1` and `APCA |Lc| >= 60` against all primary theme surfaces.
Color calibratedFocusRingColor(BistreThemeData theme) {
  final base = focusRingColor(theme);
  final key = (
    base.toARGB32(),
    theme.bgCanvas.toARGB32(),
    theme.bgSurface.toARGB32(),
    theme.bgElevated.toARGB32(),
    theme.inkPrimary.toARGB32(),
    theme.reducedEffects,
  );
  if (_focusRingCache[key] case final cached?) return cached;
  if (_focusRingCache.length >= 24) _focusRingCache.clear();
  final resolved = Color(
    BistreContrast.ensureContrast(
      key.$1,
      <int>[key.$2, key.$3, key.$4],
      towardArgb: key.$5,
      minRatio: theme.reducedEffects ? 4.5 : 3.0,
      minApcaLc: 60.0,
    ),
  );
  return _focusRingCache[key] = resolved;
}

/// Pure-Widgets dual-color focus ring shadows using [calibratedFocusRingColor]
/// (`APCA |Lc| >= 60` outer ring + high-contrast inner halo, zero `saveLayer`).
List<BoxShadow> calibratedFocusRingShadows(
  BistreThemeData theme, {
  List<BoxShadow> baseShadows = const <BoxShadow>[],
}) {
  final ring = calibratedFocusRingColor(theme);
  final halo = dualFocusHaloColor(theme);
  if (baseShadows.isEmpty) {
    final key = (ring.toARGB32(), halo.toARGB32());
    if (_calibratedFocusShadowCache[key] case final cached?) return cached;
    if (_calibratedFocusShadowCache.length >= 16) {
      _calibratedFocusShadowCache.clear();
    }
    return _calibratedFocusShadowCache[key] = List<BoxShadow>.unmodifiable(
      <BoxShadow>[
        BoxShadow(
          color: ring,
          spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
        ),
        BoxShadow(color: halo, spreadRadius: kDualFocusInnerWidth),
      ],
    );
  }
  return <BoxShadow>[
    ...baseShadows,
    BoxShadow(
      color: ring,
      spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
    ),
    BoxShadow(color: halo, spreadRadius: kDualFocusInnerWidth),
  ];
}

/// Tracks pointer vs keyboard interaction modality so mouse clicks do not leave
/// stale focus rings while keyboard navigation (`Tab`, `Shift+Tab`, arrows, `Esc`)
/// immediately reveals crisp WCAG 2.2 AA focus indicators.
abstract final class BistreFocusModality {
  static final ValueNotifier<bool> pointerSuppressed = ValueNotifier<bool>(
    false,
  );
  static bool _highlightModeBound = false;

  /// True when pointer or touch input should suppress focus rings (ignored when
  /// [FocusHighlightStrategy.alwaysTraditional] is explicitly forced).
  static bool get isSuppressed {
    if (FocusManager.instance.highlightStrategy ==
        FocusHighlightStrategy.alwaysTraditional) {
      return false;
    }
    return pointerSuppressed.value;
  }

  static void ensureInitialized() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    if (!_highlightModeBound) {
      _highlightModeBound = true;
      pointerSuppressed.value =
          FocusManager.instance.highlightMode != FocusHighlightMode.traditional;
      FocusManager.instance.addHighlightModeListener(_onHighlightModeChanged);
    }
  }

  static void _onHighlightModeChanged(FocusHighlightMode mode) {
    final suppressed = mode != FocusHighlightMode.traditional;
    if (pointerSuppressed.value != suppressed) {
      pointerSuppressed.value = suppressed;
    }
  }

  static bool _onHardwareKey(KeyEvent event) {
    if (event is KeyDownEvent && pointerSuppressed.value) {
      pointerSuppressed.value = false;
    }
    return false;
  }

  /// Called on pointer down so mouse/touch clicks do not leave stale focus rings.
  static void markPointer() {
    ensureInitialized();
    if (!pointerSuppressed.value) {
      pointerSuppressed.value = true;
    }
  }

  /// Called when keyboard traversal occurs to immediately reveal focus rings.
  static void markKeyboard() {
    ensureInitialized();
    if (pointerSuppressed.value) {
      pointerSuppressed.value = false;
    }
  }

  @visibleForTesting
  static void reset() {
    pointerSuppressed.value = false;
  }
}

/// GPU-composited WCAG 2.2 AA Focus Appearance ring (`accentWax` / High Contrast
/// `borderControl` with clean offset contrast halo via [dualFocusRingShadows]).
///
/// Renders via `FadeTransition` + `ScaleTransition` inside a `RepaintBoundary`
/// only when focused or animating out, strictly honoring `reducedEffects` and
/// `MediaQuery.disableAnimations`.
class BistreFocusRing extends StatefulWidget {
  const BistreFocusRing({
    super.key,
    required this.focused,
    required this.borderRadius,
    required this.child,
    this.inset = false,
    this.reduceMotionOverride = false,
  });

  final bool focused;
  final BorderRadius borderRadius;
  final Widget child;
  final bool inset;
  final bool reduceMotionOverride;

  @override
  State<BistreFocusRing> createState() => _BistreFocusRingState();
}

class _BistreFocusRingState extends State<BistreFocusRing>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _opacity;
  Animation<double>? _scale;
  bool _visible = false;

  AnimationController _ensureController() {
    if (_controller case final existing?) return existing;
    final ctrl = AnimationController(
      vsync: this,
      duration: BistreMotion.hover,
      reverseDuration: BistreMotion.hover,
      value: widget.focused ? 1.0 : 0.0,
    )..addStatusListener(_onStatus);
    final opacity = CurvedAnimation(
      parent: ctrl,
      curve: BistreMotion.easeOut,
      reverseCurve: BistreMotion.easeIn,
    );
    _controller = ctrl;
    _opacity = opacity;
    _scale = Tween<double>(begin: 0.975, end: 1.0).animate(opacity);
    return ctrl;
  }

  @override
  void initState() {
    super.initState();
    _visible = widget.focused;
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.focused && mounted) {
      setState(() => _visible = false);
    }
  }

  void _sync() {
    if (!widget.focused && !_visible && _controller == null) return;
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      if (_controller case final ctrl?) {
        ctrl
          ..stop()
          ..value = widget.focused ? 1.0 : 0.0;
      }
      if (_visible != widget.focused) _visible = widget.focused;
      return;
    }
    if (widget.focused) {
      if (!_visible) _visible = true;
      _ensureController().forward().ignore();
    } else if (_visible) {
      final ctrl = _controller;
      if (ctrl == null) {
        _visible = false;
      } else {
        ctrl.reverse().ignore();
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant BistreFocusRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focused != widget.focused ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _sync();
    }
  }

  @override
  void dispose() {
    _controller
      ?..removeStatusListener(_onStatus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showOverlay = _visible || widget.focused;
    Widget? overlay;
    if (showOverlay) {
      final theme = BistreTheme.of(context);
      final reduce = BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
      final ringDecoration = widget.inset
          ? BoxDecoration(
              borderRadius: widget.borderRadius,
              border: Border.all(
                color: calibratedFocusRingColor(theme),
                width: kDualFocusOuterWidth,
              ),
            )
          : BoxDecoration(
              borderRadius: widget.borderRadius,
              boxShadow: calibratedFocusRingShadows(theme),
            );
      final innerRadius = _deflateBorderRadius(
        widget.borderRadius,
        kDualFocusOuterWidth,
      );
      final Widget ringBox = widget.inset
          ? DecoratedBox(
              decoration: ringDecoration,
              child: Padding(
                padding: const EdgeInsetsDirectional.all(kDualFocusOuterWidth),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: innerRadius,
                    border: Border.all(color: dualFocusHaloColor(theme)),
                  ),
                ),
              ),
            )
          : DecoratedBox(decoration: ringDecoration);
      if (reduce) {
        overlay = ringBox;
      } else {
        _ensureController();
        overlay = RepaintBoundary(
          child: FadeTransition(
            opacity: _opacity!,
            child: widget.inset
                ? ringBox
                : ScaleTransition(scale: _scale!, child: ringBox),
          ),
        );
      }
    }
    if (!widget.inset && overlay == null) return widget.child;
    return Stack(
      fit: StackFit.passthrough,
      clipBehavior: Clip.none,
      children: widget.inset
          ? [
              widget.child,
              if (overlay != null)
                Positioned.fill(child: IgnorePointer(child: overlay)),
            ]
          : [
              Positioned.fill(child: IgnorePointer(child: overlay)),
              widget.child,
            ],
    );
  }
}

BorderRadius _deflateBorderRadius(BorderRadius radius, double inset) =>
    BorderRadius.all(
      Radius.elliptical(
        math.max(0.0, radius.topLeft.x - inset),
        math.max(0.0, radius.topLeft.y - inset),
      ),
    );

/// Renders an inset keyboard-only [BistreFocusRing] whenever a subtree has
/// focus within and pointer modality is not suppressing focus indicators.
class BistreFocusWithinRing extends StatelessWidget {
  const BistreFocusWithinRing({
    super.key,
    required this.hasFocusWithin,
    required this.borderRadius,
    required this.child,
    this.inset = true,
    this.reduceMotionOverride = false,
  });

  final bool hasFocusWithin;
  final BorderRadius borderRadius;
  final Widget child;
  final bool inset;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    BistreFocusModality.ensureInitialized();
    return ValueListenableBuilder<bool>(
      valueListenable: BistreFocusModality.pointerSuppressed,
      builder: (context, _, child) => BistreFocusRing(
        focused: hasFocusWithin && !BistreFocusModality.isSuppressed,
        borderRadius: borderRadius,
        inset: inset,
        reduceMotionOverride: reduceMotionOverride,
        child: child!,
      ),
      child: child,
    );
  }
}
