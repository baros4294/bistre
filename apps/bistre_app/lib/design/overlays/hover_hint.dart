import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'hover_hint_surface.dart';

/// A quiet editorial hint bubble that names a control after the pointer rests on it on desktop
/// (500 ms hover), after keyboard focus (500 ms), or after a touch long-press on mobile
/// (shown above the finger without firing the control's tap handler, staying visible until
/// dismissed by an outside tap, Escape, or another overlay).
///
/// Renders as a shadow-free `bgElevated` editorial surface with a 1 px `borderHairline`
/// (`borderControl` in High Contrast), crisp Inter typography, optional tabular `kbd`
/// [shortcut] badge, GPU-composited VSYNC fade + 2 px directional slide-in/out (0 ms snap
/// under reduced motion), and smart viewport edge clamping in LTR and Arabic RTL.
class HoverHint extends StatefulWidget {
  const HoverHint({
    super.key,
    required this.message,
    this.shortcut,
    required this.child,
  });

  final String message;
  final String? shortcut;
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
    for (final h in _mountedHints.toList(growable: false)) h._leave();
  }

  static void _resetSuppression({required bool untilMove, bool leave = true}) {
    _suppressedUntilMove = untilMove;
    _suppressedAtPosition = null;
    if (leave) _leaveAll();
  }

  /// Suppresses hover hints beneath the newly opened overlay and returns its depth.
  static int beginOverlay() {
    _activeOverlayCount++;
    _resetSuppression(untilMove: false);
    return _activeOverlayCount;
  }

  /// Ends overlay suppression; hints remain quiet until the pointer moves >= 4 px
  /// so dismissing a popover never pops a tooltip onto the trigger underneath.
  static void endOverlay() {
    if (_activeOverlayCount > 0) _activeOverlayCount--;
    _resetSuppression(untilMove: true);
  }

  /// Dismisses any currently visible hover hint and returns `true` if one was open.
  static bool dismissActive() {
    final active = [
      for (final h in _mountedHints)
        if (h._isShowing) h,
    ];
    for (final h in active) h._hide();
    return active.isNotEmpty;
  }

  /// Resets global overlay suppression state (used between widget tests).
  static void resetOverlaySuppression() {
    _activeOverlayCount = 0;
    _resetSuppression(untilMove: false, leave: false);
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

class _HoverHintState extends State<HoverHint>
    with SingleTickerProviderStateMixin {
  static const _delay = Duration(milliseconds: 500),
      _exitGrace = Duration(milliseconds: 80);
  static const _moveUnsuppressPx = 4.0, _edgeMargin = 8.0;
  static const _touchDevices = {
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
  };

  OverlayEntry? _entry;
  GlobalKey? _surfaceKey;
  EscapeKeyGuard? _escapeGuard;
  Timer? _timer, _exitTimer, _exitFallbackTimer;
  AnimationController? _animCtrl;
  CurvedAnimation? _animCurve;
  Rect _targetRect = Rect.zero;
  bool _preferAbove = false, _placedBelow = true, _exiting = false;
  double _clearance = 6.0;
  bool _triggerHovered = false, _surfaceHovered = false, _focused = false;
  bool _touchOpened = false, _suppressFocusFromPointer = false;
  bool _pointerRouteRegistered = false, _hasOverlay = false;
  KeyEvent? _consumedEscapeEvent;

  bool get _isShowing => _entry != null && !_exiting;

  AnimationController _ensureAnim() {
    var c = _animCtrl;
    if (c == null) {
      c = _animCtrl = AnimationController(
        vsync: this,
        duration: BistreMotion.micro,
        reverseDuration: BistreMotion.leaving,
      )..addStatusListener(_onAnimStatus);
      _animCurve = CurvedAnimation(
        parent: c,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
    }
    return c;
  }

  void _onAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && _exiting && mounted) {
      _removeEntry();
    }
  }

  @override
  void initState() {
    super.initState();
    HoverHint._mountedHints.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hasOverlay = Overlay.maybeOf(context) != null;
    if (!BistreMotion.shouldReduceMotion(context)) return;
    if (_exiting) {
      _animCtrl?.stop();
      _removeEntry();
      return;
    }
    if (_animCtrl?.isAnimating ?? false) {
      _animCtrl!
        ..stop()
        ..value = 1.0;
      _entry?.markNeedsBuild();
    }
  }

  @override
  void didUpdateWidget(HoverHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_entry == null) return;
    if (widget.message.isEmpty) {
      _hide();
    } else if (widget.message != oldWidget.message ||
        widget.shortcut != oldWidget.shortcut) {
      _entry?.markNeedsBuild();
    }
  }

  @override
  void dispose() {
    HoverHint._mountedHints.remove(this);
    _stop();
    _setGlobalListeners(key: false, pointer: false);
    _removeEntry();
    _animCtrl?.removeStatusListener(_onAnimStatus);
    _animCurve?.dispose();
    _animCtrl?.dispose();
    super.dispose();
  }

  void _removeEntry() {
    _exiting = false;
    _exitFallbackTimer?.cancel();
    _exitFallbackTimer = null;
    _entry
      ?..remove()
      ..dispose();
    _entry = null;
    _surfaceKey = null;
  }

  void _setGlobalListeners({bool? key, bool? pointer}) {
    if (key != null) {
      (key ? (_escapeGuard ??= EscapeKeyGuard(_onEscape)) : _escapeGuard)
          ?.setActive(key);
    }
    if (pointer != null && pointer != _pointerRouteRegistered) {
      _pointerRouteRegistered = pointer;
      final r = GestureBinding.instance.pointerRouter;
      (pointer ? r.addGlobalRoute : r.removeGlobalRoute)(_handleGlobalPointer);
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
    final b = _sizedBox(_surfaceKey?.currentContext);
    if (b != null &&
        b.attached &&
        b.paintBounds.contains(b.globalToLocal(event.position))) {
      return;
    }
    _hide();
  }

  bool get _isSuppressedByOverlay =>
      mounted &&
      HoverHint._overlayDepthOf(context) < HoverHint._activeOverlayCount;

  void _stop({bool show = true, bool exit = true}) {
    if (show) {
      _timer?.cancel();
      _timer = null;
    }
    if (exit) {
      _exitTimer?.cancel();
      _exitTimer = null;
      _exitFallbackTimer?.cancel();
      _exitFallbackTimer = null;
    }
  }

  void _armShow() {
    _stop(exit: false);
    _timer = Timer(_delay, () => _show(preferAbove: false));
  }

  void _enter(Offset? position) {
    _triggerHovered = true;
    _stop(show: false);
    if (_exiting && _entry != null) {
      _exiting = false;
      _animCtrl?.forward().ignore();
      return;
    }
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
    if (inside) {
      _stop(show: false);
      if (_exiting && _entry != null) {
        _exiting = false;
        _animCtrl?.forward().ignore();
      }
    } else if (_isShowing && !_triggerHovered && !_touchOpened && !_focused) {
      _hide(immediate: false);
    }
  }

  void _onTriggerExit([PointerExitEvent? _]) {
    _triggerHovered = false;
    _stop(exit: false);
    _scheduleExitIfUnpinned();
  }

  void _scheduleExitIfUnpinned() {
    if (!_isShowing || _touchOpened || _focused) return;
    _stop(show: false);
    _exitTimer = Timer(_exitGrace, () {
      _exitTimer = null;
      if (mounted &&
          !(_triggerHovered || _surfaceHovered || _touchOpened || _focused)) {
        _hide(immediate: false);
      }
    });
  }

  void _onFocusChange(bool hasFocus) {
    _focused = hasFocus;
    if (hasFocus) {
      if (_suppressFocusFromPointer) {
        _suppressFocusFromPointer = false;
        return;
      }
      if (BistreFocusModality.isSuppressed ||
          FocusManager.instance.highlightMode !=
              FocusHighlightMode.traditional) {
        return;
      }
      _stop(show: false);
      if (!_isShowing && !_isSuppressedByOverlay) _armShow();
      return;
    }
    _suppressFocusFromPointer = false;
    _stop(exit: false);
    if (!(_triggerHovered || _surfaceHovered || _touchOpened)) _hide();
  }

  void _onPointerDown(PointerDownEvent event) {
    _suppressFocusFromPointer = true;
    if (!_touchDevices.contains(event.kind)) _leave();
  }

  void _clearPointerFocusSuppression([PointerEvent? _]) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _suppressFocusFromPointer = false;
      });

  void _hide({bool immediate = true}) {
    _stop();
    _touchOpened = _surfaceHovered = false;
    _setGlobalListeners(key: false, pointer: false);
    if (_entry == null) return;
    if (immediate || !mounted || BistreMotion.shouldReduceMotion(context)) {
      _animCtrl?.stop();
      _removeEntry();
      return;
    }
    _exiting = true;
    final ctrl = _ensureAnim();
    if (ctrl.value <= 0.0) {
      _removeEntry();
    } else {
      ctrl.reverse().ignore();
      _exitFallbackTimer = Timer(
        BistreMotion.leaving + const Duration(milliseconds: 16),
        () {
          _exitFallbackTimer = null;
          if (mounted && _exiting) _removeEntry();
        },
      );
    }
  }

  void _leave() {
    _triggerHovered = false;
    _hide();
  }

  void _onTouchLongPress() {
    if (_isSuppressedByOverlay) return;
    _stop();
    _touchOpened = true;
    unawaited(HapticFeedback.selectionClick());
    _show(preferAbove: true);
  }

  void _show({required bool preferAbove}) {
    _timer = null;
    if (_isSuppressedByOverlay || widget.message.isEmpty || !mounted) return;
    final overlay = Overlay.maybeOf(context),
        box = _sizedBox(context),
        overlayBox = _sizedBox(overlay?.context);
    if (overlay == null || box == null || overlayBox == null) return;
    final origin = box.localToGlobal(Offset.zero, ancestor: overlayBox);
    _targetRect = origin & box.size;
    _preferAbove = preferAbove;
    _clearance = preferAbove ? 14.0 : 6.0;
    _placedBelow = preferAbove
        ? _targetRect.top < 96
        : _targetRect.bottom < overlayBox.size.height - 64;
    _exiting = false;
    final reduced = BistreMotion.shouldReduceMotion(context);
    if (reduced) {
      _animCtrl
        ?..stop()
        ..value = 1.0;
    } else {
      _ensureAnim().forward(from: _entry == null ? 0.0 : null).ignore();
    }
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
    final explicitShortcut = widget.shortcut?.trim() ?? '';
    final resolved = explicitShortcut.isNotEmpty
        ? (label: widget.message, shortcut: explicitShortcut)
        : splitShortcutHint(widget.message);
    final showShortcut =
        resolved.shortcut.isNotEmpty && !_touchOpened && !isPhoneWidth(context);
    final labelWidget = InkText.caption(
      resolved.label,
      color: theme.inkPrimary,
    );
    final content = showShortcut
        ? Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              Flexible(child: labelWidget),
              BistreKeycapGroup(combo: resolved.shortcut),
            ],
          )
        : labelWidget;
    return CustomSingleChildLayout(
      delegate: HoverHintPositionDelegate(
        targetRect: _targetRect,
        preferAbove: _preferAbove,
        clearance: _clearance,
        edgeMargin: _edgeMargin,
      ),
      child: ExcludeSemantics(
        child: MouseRegion(
          opaque: false,
          onEnter: (_) => _setSurfaceHover(true),
          onExit: (_) => _setSurfaceHover(false),
          child: HoverHintMotionSurface(
            progress: _animCurve ?? kAlwaysCompleteAnimation,
            slideDy: _placedBelow ? -2.0 : 2.0,
            reducedMotion: BistreMotion.shouldReduceMotion(context),
            child: FolioSurface(
              key: _surfaceKey,
              tone: FolioTone.elevated,
              padding: BistreSpacing.xy(8, 4),
              borderRadius: BistreRadius.r6,
              child: content,
            ),
          ),
        ),
      ),
    );
  }
}
