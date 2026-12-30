import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'popover_geometry.dart';

/// Shared `HardwareKeyboard` Escape-key listener guard used by `HoverHint` and
/// non-focus-stealing `BistreAnchoredPopover` previews.
class EscapeKeyGuard {
  EscapeKeyGuard(this._onEscape);

  final bool Function(KeyEvent event) _onEscape;
  bool _registered = false;

  /// Returns `true` when [event] is an Escape key-down outside an active IME composition.
  static bool isEscapeDown(KeyEvent event) =>
      event is KeyDownEvent &&
      event.logicalKey == LogicalKeyboardKey.escape &&
      !isPrimaryFocusImeComposing();

  /// Attaches or detaches the global Escape listener idempotently.
  void setActive(bool active) {
    if (active == _registered) return;
    _registered = active;
    final kb = HardwareKeyboard.instance;
    active ? kb.addHandler(_handle) : kb.removeHandler(_handle);
  }

  bool _handle(KeyEvent event) => isEscapeDown(event) && _onEscape(event);
}

/// Inherited overlay depth scope for descendant [HoverHint] widgets.
class HoverHintOverlayScope extends InheritedWidget {
  const HoverHintOverlayScope({
    super.key,
    required this.depth,
    required super.child,
  });

  final int depth;

  @override
  bool updateShouldNotify(HoverHintOverlayScope oldWidget) =>
      depth != oldWidget.depth;
}

/// Callback contract implemented by mounted hover hint states for overlay suppression.
abstract interface class HoverHintEntryHandle {
  bool get isShowing;
  void hideHint();
  void leaveHint();
}

/// Coordinates overlay suppression depth, pointer-move unsuppression, and
/// active hint dismissal across mounted [HoverHint] instances.
class HoverHintOverlayRegistry {
  HoverHintOverlayRegistry._();

  static const double moveUnsuppressPx = 4.0;

  static int _activeOverlayCount = 0;
  static bool _suppressedUntilMove = false;
  static Offset? _suppressedAtPosition;
  static final Set<HoverHintEntryHandle> _mounted = <HoverHintEntryHandle>{};

  static void register(HoverHintEntryHandle handle) => _mounted.add(handle);

  static void unregister(HoverHintEntryHandle handle) =>
      _mounted.remove(handle);

  static bool isSuppressedByOverlay(BuildContext context) {
    final depth =
        context.getInheritedWidgetOfExactType<HoverHintOverlayScope>()?.depth ??
        0;
    return depth < _activeOverlayCount;
  }

  /// Records pointer position while hints are quiet after an overlay closes.
  /// Returns `true` when the hover should stay suppressed.
  static bool shouldHoldUntilPointerMove(Offset? position) {
    if (!_suppressedUntilMove) return false;
    _suppressedAtPosition ??= position;
    return true;
  }

  /// Clears pointer-move suppression once the pointer moves at least [moveUnsuppressPx].
  /// Returns `true` when suppression was cleared on this event.
  static bool tryUnsuppressOnMove(Offset position) {
    if (!_suppressedUntilMove) return false;
    final anchor = _suppressedAtPosition ??= position;
    if ((position - anchor).distance < moveUnsuppressPx) return false;
    _suppressedUntilMove = false;
    _suppressedAtPosition = null;
    return true;
  }

  static void _resetSuppression({required bool untilMove, bool leave = true}) {
    _suppressedUntilMove = untilMove;
    _suppressedAtPosition = null;
    if (!leave) return;
    for (final h in _mounted.toList(growable: false)) {
      h.leaveHint();
    }
  }

  static int beginOverlay() {
    _activeOverlayCount++;
    _resetSuppression(untilMove: false);
    return _activeOverlayCount;
  }

  static void endOverlay() {
    if (_activeOverlayCount > 0) _activeOverlayCount--;
    _resetSuppression(untilMove: true);
  }

  static bool dismissActive() {
    final active = [
      for (final h in _mounted)
        if (h.isShowing) h,
    ];
    for (final h in active) {
      h.hideHint();
    }
    return active.isNotEmpty;
  }

  /// Dismisses any other visible hover hint so two tooltips never overlap.
  static void dismissOthers(HoverHintEntryHandle current) {
    for (final h in _mounted.toList(growable: false)) {
      if (!identical(h, current) && h.isShowing) h.hideHint();
    }
  }

  static void resetOverlaySuppression() {
    _activeOverlayCount = 0;
    _resetSuppression(untilMove: false, leave: false);
  }
}

/// Builds the [HoverHint] label + optional desktop keycap row, hiding keycaps
/// on touch, phone width, and >= 1.5x text scale to avoid 260 dp bubble overflow.
Widget buildHoverHintContent(
  BuildContext context, {
  required String message,
  required String? explicitShortcut,
  required bool touchOpened,
}) {
  final trimmed = explicitShortcut?.trim() ?? '';
  final resolved = trimmed.isNotEmpty
      ? (label: message, shortcut: trimmed)
      : splitShortcutHint(message);
  final showShortcut =
      resolved.shortcut.isNotEmpty &&
      !touchOpened &&
      !isPhoneWidth(context) &&
      MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
  final labelWidget = InkText.caption(
    resolved.label,
    color: BistreTheme.of(context).inkPrimary,
  );
  if (!showShortcut) return labelWidget;
  return Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 8,
    children: [
      Flexible(child: labelWidget),
      BistreKeycapGroup(
        combo: resolved.shortcut,
        reduceMotionOverride: BistreMotion.shouldReduceMotion(context),
      ),
    ],
  );
}

/// Viewport edge-clamping layout delegate for [HoverHint] tooltips in LTR and Arabic RTL.
class HoverHintPositionDelegate extends SingleChildLayoutDelegate {
  const HoverHintPositionDelegate({
    required this.targetRect,
    required this.preferAbove,
    required this.clearance,
    required this.edgeMargin,
  });

  final Rect targetRect;
  final bool preferAbove;
  final double clearance, edgeMargin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: math.min(
          260.0,
          math.max(0.0, constraints.maxWidth - edgeMargin * 2),
        ),
        maxHeight: math.max(0.0, constraints.maxHeight - edgeMargin * 2),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      PopoverGeometry.hoverHintPosition(
        targetRect: targetRect,
        viewportSize: size,
        hintSize: childSize,
        preferAbove: preferAbove,
        clearance: clearance,
        edgeMargin: edgeMargin,
      );

  @override
  bool shouldRelayout(HoverHintPositionDelegate oldDelegate) =>
      oldDelegate.targetRect != targetRect ||
      oldDelegate.preferAbove != preferAbove ||
      oldDelegate.clearance != clearance ||
      oldDelegate.edgeMargin != edgeMargin;
}

/// GPU-composited VSYNC fade + subtle 2 px directional slide-in/out wrapper for [HoverHint].
/// Snaps instantaneously (`0 ms`) under reduced motion with zero `saveLayer`.
class HoverHintMotionSurface extends StatelessWidget {
  const HoverHintMotionSurface({
    super.key,
    required this.progress,
    required this.slideDy,
    required this.reducedMotion,
    required this.child,
  });

  final Animation<double> progress;
  final double slideDy;
  final bool reducedMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reducedMotion) return child;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: progress,
        child: AnimatedBuilder(
          animation: progress,
          child: child,
          builder: (_, inner) => Transform.translate(
            offset: Offset(0, slideDy * (1.0 - progress.value)),
            child: inner,
          ),
        ),
      ),
    );
  }
}
