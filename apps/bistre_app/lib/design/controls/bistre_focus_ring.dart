import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';

/// Tracks pointer vs keyboard interaction modality so mouse clicks do not leave
/// stale focus rings while keyboard navigation (`Tab`, `Shift+Tab`, arrows, `Esc`)
/// immediately reveals crisp WCAG 2.2 AA focus indicators.
abstract final class BistreFocusModality {
  static final ValueNotifier<bool> pointerSuppressed = ValueNotifier<bool>(
    false,
  );

  /// True when pointer input should suppress focus rings (ignored when
  /// [FocusHighlightStrategy.alwaysTraditional] is explicitly forced).
  static bool get isSuppressed =>
      pointerSuppressed.value &&
      FocusManager.instance.highlightStrategy !=
          FocusHighlightStrategy.alwaysTraditional;

  static void ensureInitialized() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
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
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    reverseDuration: BistreMotion.leaving,
    value: widget.focused ? 1.0 : 0.0,
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
    reverseCurve: Curves.easeIn,
  );
  late final Animation<double> _scale = Tween<double>(
    begin: 0.975,
    end: 1.0,
  ).animate(_opacity);

  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _visible = widget.focused;
    _controller.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.focused && mounted) {
      setState(() => _visible = false);
    }
  }

  void _sync() {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      _controller
        ..stop()
        ..value = widget.focused ? 1.0 : 0.0;
      if (_visible != widget.focused) _visible = widget.focused;
      return;
    }
    if (widget.focused) {
      if (!_visible) _visible = true;
      _controller.forward().ignore();
    } else if (_visible) {
      _controller.reverse().ignore();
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
      ..removeStatusListener(_onStatus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible && !widget.focused) return widget.child;
    final theme = BistreTheme.of(context);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final ringDecoration = widget.inset
        ? BoxDecoration(
            borderRadius: widget.borderRadius,
            border: Border.all(
              color: focusRingColor(theme),
              width: kDualFocusOuterWidth,
            ),
          )
        : BoxDecoration(
            borderRadius: widget.borderRadius,
            boxShadow: dualFocusRingShadows(theme),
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
    final Widget overlay = reduce
        ? ringBox
        : RepaintBoundary(
            child: FadeTransition(
              opacity: _opacity,
              child: widget.inset
                  ? ringBox
                  : ScaleTransition(scale: _scale, child: ringBox),
            ),
          );
    return Stack(
      clipBehavior: Clip.none,
      children: widget.inset
          ? [
              widget.child,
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
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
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
