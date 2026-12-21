import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// A quiet hint bubble that names a control after the pointer rests on it on desktop
/// (500 ms hover), after keyboard focus (500 ms), or after a touch long-press on mobile
/// (shown above the finger without firing the control's tap handler, staying visible until
/// dismissed by an outside tap, Escape, or another overlay).
class HoverHint extends StatefulWidget {
  const HoverHint({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  static int _activeOverlayCount = 0;
  static bool _suppressedUntilMove = false;
  static Offset? _suppressedAtPosition;
  static final Set<_HoverHintState> _mountedHints = <_HoverHintState>{};

  /// Scopes descendant [HoverHint]s to overlay [depth] so hints inside the
  /// topmost active overlay stay enabled while lower layers stay suppressed.
  static Widget overlayScope({required int depth, required Widget child}) =>
      _HoverHintOverlayScope(depth: depth, child: child);

  static int _overlayDepthOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_HoverHintOverlayScope>()?.depth ??
      0;

  /// Suppresses hover hints beneath the newly opened overlay and returns its depth.
  static int beginOverlay() {
    _activeOverlayCount++;
    _suppressedUntilMove = false;
    _suppressedAtPosition = null;
    for (final hint in _mountedHints.toList(growable: false)) {
      hint._leave();
    }
    return _activeOverlayCount;
  }

  /// Ends overlay suppression; hints remain quiet until the pointer moves >= 4 px
  /// so dismissing a popover never pops a tooltip onto the trigger underneath.
  static void endOverlay() {
    if (_activeOverlayCount > 0) _activeOverlayCount--;
    _suppressedUntilMove = true;
    _suppressedAtPosition = null;
    for (final hint in _mountedHints.toList(growable: false)) {
      hint._leave();
    }
  }

  /// Dismisses any currently visible hover hint and returns `true` if one was open.
  static bool dismissActive() {
    var dismissed = false;
    for (final hint in _mountedHints.toList(growable: false)) {
      if (hint._portal.isShowing) {
        hint._hide();
        dismissed = true;
      }
    }
    return dismissed;
  }

  /// Resets global overlay suppression state (used between widget tests).
  static void resetOverlaySuppression() {
    _activeOverlayCount = 0;
    _suppressedUntilMove = false;
    _suppressedAtPosition = null;
  }

  @override
  State<HoverHint> createState() => _HoverHintState();
}

class _HoverHintOverlayScope extends InheritedWidget {
  const _HoverHintOverlayScope({required this.depth, required super.child});

  final int depth;

  @override
  bool updateShouldNotify(_HoverHintOverlayScope oldWidget) =>
      depth != oldWidget.depth;
}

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
    if (active) {
      HardwareKeyboard.instance.addHandler(_handle);
    } else {
      HardwareKeyboard.instance.removeHandler(_handle);
    }
  }

  bool _handle(KeyEvent event) => isEscapeDown(event) && _onEscape(event);
}

class _HoverHintState extends State<HoverHint> {
  static const Duration _delay = Duration(milliseconds: 500);
  static const Duration _exitGrace = Duration(milliseconds: 150);
  static const double _moveUnsuppressPx = 4.0;
  static const Set<PointerDeviceKind> _touchDevices = <PointerDeviceKind>{
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
  };

  final OverlayPortalController _portal = OverlayPortalController();
  final LayerLink _link = LayerLink();
  final GlobalKey _surfaceKey = GlobalKey();
  late final EscapeKeyGuard _escapeGuard = EscapeKeyGuard(_onEscape);
  Timer? _timer;
  Timer? _exitTimer;
  Alignment _target = Alignment.bottomCenter;
  Alignment _follower = Alignment.topCenter;
  Offset _gap = const Offset(0, 6);
  bool _triggerHovered = false;
  bool _surfaceHovered = false;
  bool _focused = false;
  bool _touchOpened = false;
  bool _suppressFocusFromPointer = false;
  bool _pointerRouteRegistered = false;
  KeyEvent? _consumedEscapeEvent;

  @override
  void initState() {
    super.initState();
    HoverHint._mountedHints.add(this);
  }

  @override
  void didUpdateWidget(HoverHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.message.isEmpty && _portal.isShowing) _hide();
  }

  @override
  void dispose() {
    HoverHint._mountedHints.remove(this);
    _timer?.cancel();
    _exitTimer?.cancel();
    _setGlobalListeners(key: false, pointer: false);
    super.dispose();
  }

  void _setGlobalListeners({bool? key, bool? pointer}) {
    if (key != null) _escapeGuard.setActive(key);
    if (pointer != null && pointer != _pointerRouteRegistered) {
      _pointerRouteRegistered = pointer;
      final router = GestureBinding.instance.pointerRouter;
      if (pointer) {
        router.addGlobalRoute(_handleGlobalPointer);
      } else {
        router.removeGlobalRoute(_handleGlobalPointer);
      }
    }
  }

  bool _onEscape(KeyEvent event) {
    if (!_portal.isShowing) return false;
    _consumedEscapeEvent = event;
    _hide();
    return true;
  }

  KeyEventResult _onFocusKeyEvent(FocusNode _, KeyEvent event) {
    if (identical(event, _consumedEscapeEvent)) {
      _consumedEscapeEvent = null;
      return KeyEventResult.handled;
    }
    return EscapeKeyGuard.isEscapeDown(event) && _onEscape(event)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  void _handleGlobalPointer(PointerEvent event) {
    if (!_touchOpened || !_portal.isShowing || event is! PointerDownEvent) {
      return;
    }
    final box = _surfaceKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize && box.attached) {
      if (box.paintBounds.contains(box.globalToLocal(event.position))) return;
    }
    _hide();
  }

  bool get _isSuppressedByOverlay =>
      mounted &&
      HoverHint._overlayDepthOf(context) < HoverHint._activeOverlayCount;

  void _enter(Offset? position) {
    _triggerHovered = true;
    _exitTimer?.cancel();
    _exitTimer = null;
    if (_portal.isShowing) return;
    _timer?.cancel();
    if (_isSuppressedByOverlay) return;
    if (HoverHint._suppressedUntilMove) {
      HoverHint._suppressedAtPosition ??= position;
      return;
    }
    _timer = Timer(_delay, () => _show(preferAbove: false));
  }

  void _onHoverMove(PointerHoverEvent event) {
    if (_isSuppressedByOverlay || !HoverHint._suppressedUntilMove) {
      return;
    }
    final anchor = HoverHint._suppressedAtPosition;
    if (anchor == null) {
      HoverHint._suppressedAtPosition = event.position;
      return;
    }
    if ((event.position - anchor).distance >= _moveUnsuppressPx) {
      HoverHint._suppressedUntilMove = false;
      HoverHint._suppressedAtPosition = null;
      _enter(event.position);
    }
  }

  void _setSurfaceHover(bool inside) {
    _surfaceHovered = inside;
    if (inside) {
      _exitTimer?.cancel();
      _exitTimer = null;
    } else {
      _scheduleExitIfUnpinned();
    }
  }

  void _onTriggerExit() {
    _triggerHovered = false;
    _timer?.cancel();
    _timer = null;
    _scheduleExitIfUnpinned();
  }

  void _scheduleExitIfUnpinned() {
    if (!_portal.isShowing || _touchOpened || _focused) return;
    _exitTimer?.cancel();
    _exitTimer = Timer(_exitGrace, () {
      _exitTimer = null;
      if (!mounted ||
          _triggerHovered ||
          _surfaceHovered ||
          _touchOpened ||
          _focused) {
        return;
      }
      _hide();
    });
  }

  void _onFocusChange(bool hasFocus) {
    _focused = hasFocus;
    if (hasFocus) {
      if (_suppressFocusFromPointer) {
        _suppressFocusFromPointer = false;
        return;
      }
      if (FocusManager.instance.highlightMode !=
          FocusHighlightMode.traditional) {
        return;
      }
      _exitTimer?.cancel();
      _exitTimer = null;
      if (_portal.isShowing || _isSuppressedByOverlay) return;
      _timer?.cancel();
      _timer = Timer(_delay, () => _show(preferAbove: false));
      return;
    }
    _suppressFocusFromPointer = false;
    _timer?.cancel();
    _timer = null;
    if (!_triggerHovered && !_surfaceHovered && !_touchOpened) _hide();
  }

  void _onPointerDown(PointerDownEvent event) {
    _suppressFocusFromPointer = true;
    if (!_touchDevices.contains(event.kind)) _leave();
  }

  void _clearPointerFocusSuppression() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _suppressFocusFromPointer = false;
    });
  }

  void _hide() {
    _timer?.cancel();
    _timer = null;
    _exitTimer?.cancel();
    _exitTimer = null;
    _touchOpened = false;
    _surfaceHovered = false;
    _setGlobalListeners(key: false, pointer: false);
    if (_portal.isShowing) _portal.hide();
  }

  void _leave() {
    _triggerHovered = false;
    _hide();
  }

  void _onTouchLongPress() {
    if (_isSuppressedByOverlay) return;
    _timer?.cancel();
    _exitTimer?.cancel();
    _touchOpened = true;
    unawaited(HapticFeedback.selectionClick());
    _show(preferAbove: true);
  }

  void _show({required bool preferAbove}) {
    _timer = null;
    if (_isSuppressedByOverlay) return;
    final box = context.findRenderObject();
    final view = MediaQuery.maybeSizeOf(context);
    if (!mounted || box is! RenderBox || !box.hasSize || view == null) return;
    final center = box.localToGlobal(box.size.center(Offset.zero));
    // On touch, place above the control so the finger never obscures the label (unless at top).
    final below = preferAbove ? center.dy < 96 : center.dy < view.height - 64;
    final x = center.dx < 120
        ? -1.0
        : center.dx > view.width - 120
        ? 1.0
        : 0.0;
    final clearance = preferAbove ? 14.0 : 6.0;
    _target = Alignment(x, below ? 1 : -1);
    _follower = Alignment(x, below ? -1 : 1);
    _gap = Offset(0, below ? clearance : -clearance);
    _setGlobalListeners(key: true, pointer: _touchOpened ? true : null);
    _portal.show();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isEmpty || Overlay.maybeOf(context) == null) {
      return widget.child;
    }
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: _buildHint,
      child: CompositedTransformTarget(
        link: _link,
        child: MouseRegion(
          opaque: false,
          onEnter: (e) => _enter(e.position),
          onHover: _onHoverMove,
          onExit: (_) => _onTriggerExit(),
          child: Listener(
            onPointerDown: _onPointerDown,
            onPointerUp: (_) => _clearPointerFocusSuppression(),
            onPointerCancel: (_) => _clearPointerFocusSuppression(),
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: _onFocusChange,
              onKeyEvent: _onFocusKeyEvent,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                supportedDevices: _touchDevices,
                onLongPress: _onTouchLongPress,
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHint(BuildContext context) {
    final theme = BistreTheme.of(context);
    return CompositedTransformFollower(
      link: _link,
      showWhenUnlinked: false,
      targetAnchor: _target,
      followerAnchor: _follower,
      offset: _gap,
      child: ExcludeSemantics(
        child: Align(
          alignment: _follower,
          widthFactor: 1,
          heightFactor: 1,
          child: MouseRegion(
            opaque: false,
            onEnter: (_) => _setSurfaceHover(true),
            onExit: (_) => _setSurfaceHover(false),
            child: FolioFadeSlide(
              beginOffset: Offset.zero,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: FolioSurface(
                  key: _surfaceKey,
                  tone: FolioTone.elevated,
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  borderRadius: 6,
                  boxShadow: theme.cardShadow,
                  child: InkText(
                    widget.message,
                    role: InkTextRole.captionMeta,
                    color: theme.inkPrimary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
