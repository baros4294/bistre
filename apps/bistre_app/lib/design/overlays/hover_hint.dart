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
  static final Set<_HoverHintState> _mountedHints = {};

  /// Scopes descendant [HoverHint]s to overlay [depth] so hints inside the
  /// topmost active overlay stay enabled while lower layers stay suppressed.
  static Widget overlayScope({required int depth, required Widget child}) =>
      _HoverHintOverlayScope(depth: depth, child: child);

  static int _overlayDepthOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_HoverHintOverlayScope>()?.depth ??
      0;

  static void _leaveAll() {
    for (final hint in _mountedHints.toList(growable: false)) {
      hint._leave();
    }
  }

  /// Suppresses hover hints beneath the newly opened overlay and returns its depth.
  static int beginOverlay() {
    _activeOverlayCount++;
    _suppressedUntilMove = false;
    _suppressedAtPosition = null;
    _leaveAll();
    return _activeOverlayCount;
  }

  /// Ends overlay suppression; hints remain quiet until the pointer moves >= 4 px
  /// so dismissing a popover never pops a tooltip onto the trigger underneath.
  static void endOverlay() {
    if (_activeOverlayCount > 0) _activeOverlayCount--;
    _suppressedUntilMove = true;
    _suppressedAtPosition = null;
    _leaveAll();
  }

  /// Dismisses any currently visible hover hint and returns `true` if one was open.
  static bool dismissActive() {
    var dismissed = false;
    for (final hint in _mountedHints.toList(growable: false)) {
      if (hint._isShowing) {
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
    final kb = HardwareKeyboard.instance;
    active ? kb.addHandler(_handle) : kb.removeHandler(_handle);
  }

  bool _handle(KeyEvent event) => isEscapeDown(event) && _onEscape(event);
}

class _HoverHintState extends State<HoverHint> {
  static const _delay = Duration(milliseconds: 500),
      _exitGrace = Duration(milliseconds: 150);
  static const _moveUnsuppressPx = 4.0;
  static const _touchDevices = {
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
  };

  OverlayEntry? _entry;
  GlobalKey? _surfaceKey;
  EscapeKeyGuard? _escapeGuard;
  Timer? _timer, _exitTimer;
  Offset _anchor = Offset.zero, _translation = Offset.zero;
  bool _triggerHovered = false, _surfaceHovered = false, _focused = false;
  bool _touchOpened = false, _suppressFocusFromPointer = false;
  bool _pointerRouteRegistered = false, _hasOverlay = false;
  KeyEvent? _consumedEscapeEvent;

  bool get _isShowing => _entry != null;

  @override
  void initState() {
    super.initState();
    HoverHint._mountedHints.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hasOverlay = Overlay.maybeOf(context) != null;
  }

  @override
  void didUpdateWidget(HoverHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.message.isEmpty && _isShowing) {
      _hide();
    } else if (_isShowing && widget.message != oldWidget.message) {
      _entry?.markNeedsBuild();
    }
  }

  @override
  void dispose() {
    HoverHint._mountedHints.remove(this);
    _cancelTimers();
    _setGlobalListeners(key: false, pointer: false);
    _removeEntry();
    super.dispose();
  }

  void _removeEntry() {
    _entry
      ?..remove()
      ..dispose();
    _entry = null;
    _surfaceKey = null;
  }

  void _setGlobalListeners({bool? key, bool? pointer}) {
    if (key != null) {
      key
          ? (_escapeGuard ??= EscapeKeyGuard(_onEscape)).setActive(true)
          : _escapeGuard?.setActive(false);
    }
    if (pointer != null && pointer != _pointerRouteRegistered) {
      _pointerRouteRegistered = pointer;
      final r = GestureBinding.instance.pointerRouter;
      pointer
          ? r.addGlobalRoute(_handleGlobalPointer)
          : r.removeGlobalRoute(_handleGlobalPointer);
    }
  }

  bool _onEscape(KeyEvent event) {
    if (!_isShowing) return false;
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

  RenderBox? _sizedBox(BuildContext? ctx) {
    final ro = ctx?.findRenderObject();
    return ro is RenderBox && ro.hasSize ? ro : null;
  }

  void _handleGlobalPointer(PointerEvent event) {
    if (!_touchOpened || !_isShowing || event is! PointerDownEvent) return;
    final box = _sizedBox(_surfaceKey?.currentContext);
    if (box != null &&
        box.attached &&
        box.paintBounds.contains(box.globalToLocal(event.position))) {
      return;
    }
    _hide();
  }

  bool get _isSuppressedByOverlay =>
      mounted &&
      HoverHint._overlayDepthOf(context) < HoverHint._activeOverlayCount;

  void _cancelExit() {
    _exitTimer?.cancel();
    _exitTimer = null;
  }

  void _cancelTimers() {
    _timer?.cancel();
    _timer = null;
    _cancelExit();
  }

  void _armShow() {
    _timer?.cancel();
    _timer = Timer(_delay, () => _show(preferAbove: false));
  }

  void _enter(Offset? position) {
    _triggerHovered = true;
    _cancelExit();
    if (_isShowing || _isSuppressedByOverlay) return;
    if (HoverHint._suppressedUntilMove) {
      HoverHint._suppressedAtPosition ??= position;
      return;
    }
    _armShow();
  }

  void _onHoverMove(PointerHoverEvent event) {
    if (_isSuppressedByOverlay || !HoverHint._suppressedUntilMove) return;
    final anchor = HoverHint._suppressedAtPosition ??= event.position;
    if ((event.position - anchor).distance < _moveUnsuppressPx) return;
    HoverHint._suppressedUntilMove = false;
    HoverHint._suppressedAtPosition = null;
    _enter(event.position);
  }

  void _setSurfaceHover(bool inside) {
    _surfaceHovered = inside;
    inside ? _cancelExit() : _scheduleExitIfUnpinned();
  }

  void _onTriggerExit([PointerExitEvent? _]) {
    _triggerHovered = false;
    _timer?.cancel();
    _timer = null;
    _scheduleExitIfUnpinned();
  }

  void _scheduleExitIfUnpinned() {
    if (!_isShowing || _touchOpened || _focused) return;
    _exitTimer?.cancel();
    _exitTimer = Timer(_exitGrace, () {
      _exitTimer = null;
      if (mounted &&
          !_triggerHovered &&
          !_surfaceHovered &&
          !_touchOpened &&
          !_focused)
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
      if (FocusManager.instance.highlightMode != FocusHighlightMode.traditional)
        return;
      _cancelExit();
      if (!_isShowing && !_isSuppressedByOverlay) _armShow();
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

  void _clearPointerFocusSuppression([PointerEvent? _]) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _suppressFocusFromPointer = false;
      });

  void _hide() {
    _cancelTimers();
    _touchOpened = _surfaceHovered = false;
    _setGlobalListeners(key: false, pointer: false);
    if (_isShowing) _removeEntry();
  }

  void _leave() {
    _triggerHovered = false;
    _hide();
  }

  void _onTouchLongPress() {
    if (_isSuppressedByOverlay) return;
    _cancelTimers();
    _touchOpened = true;
    unawaited(HapticFeedback.selectionClick());
    _show(preferAbove: true);
  }

  void _show({required bool preferAbove}) {
    _timer = null;
    if (_isSuppressedByOverlay || widget.message.isEmpty || !mounted) return;
    final overlay = Overlay.maybeOf(context),
        view = MediaQuery.maybeSizeOf(context);
    final box = _sizedBox(context), overlayBox = _sizedBox(overlay?.context);
    if (overlay == null || view == null || box == null || overlayBox == null) {
      return;
    }
    final center = box.localToGlobal(box.size.center(Offset.zero));
    // On touch, place above the control so the finger never obscures the label (unless at top).
    final below = preferAbove ? center.dy < 96 : center.dy < view.height - 64;
    final x = center.dx < 120
        ? -1.0
        : (center.dx > view.width - 120 ? 1.0 : 0.0);
    final clearance = preferAbove ? 14.0 : 6.0;
    final target = box.localToGlobal(
      Alignment(x, below ? 1 : -1).alongSize(box.size),
      ancestor: overlayBox,
    );
    _anchor = target + Offset(0, below ? clearance : -clearance);
    _translation = Offset(-(x + 1) / 2, below ? 0.0 : -1.0);
    _setGlobalListeners(key: true, pointer: _touchOpened ? true : null);
    _surfaceKey ??= GlobalKey();
    _entry == null
        ? overlay.insert(_entry = OverlayEntry(builder: _buildHint))
        : _entry!.markNeedsBuild();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isEmpty || !_hasOverlay) return widget.child;
    return MouseRegion(
      opaque: false,
      onEnter: (e) => _enter(e.position),
      onHover: _onHoverMove,
      onExit: _onTriggerExit,
      child: Listener(
        onPointerDown: _onPointerDown,
        onPointerUp: _clearPointerFocusSuppression,
        onPointerCancel: _clearPointerFocusSuppression,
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
    );
  }

  Widget _buildHint(BuildContext _) {
    final theme = BistreTheme.of(context);
    return Positioned.directional(
      textDirection: TextDirection.ltr,
      start: _anchor.dx,
      top: _anchor.dy,
      child: FractionalTranslation(
        translation: _translation,
        child: ExcludeSemantics(
          child: MouseRegion(
            opaque: false,
            onEnter: (_) => _setSurfaceHover(true),
            onExit: (_) => _setSurfaceHover(false),
            child: FolioFadeSlide(
              beginOffset: Offset.zero,
              beginScale: 0.96,
              child: FolioSurface(
                key: _surfaceKey,
                tone: FolioTone.elevated,
                padding: BistreSpacing.xy(8, 4),
                borderRadius: BistreRadius.r6,
                boxShadow: theme.cardShadow,
                child: InkText.caption(widget.message, color: theme.inkPrimary),
              ).constrain(maxWidth: 260),
            ),
          ),
        ),
      ),
    );
  }
}
