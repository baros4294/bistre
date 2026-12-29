import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
import '../motion/bistre_motion_widgets.dart' show CriticallyDampedMotionDriver;
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'hover_hint_coordinator.dart';
import 'hover_hint_surface.dart';

export 'hover_hint_coordinator.dart' show EscapeKeyGuard;

/// Quiet hint bubble naming a control after desktop hover (500 ms), keyboard focus
/// (500 ms), or touch long-press on mobile. Uses critically damped VSYNC motion
/// (`0 ms` under reduced motion) and pure-core viewport edge clamping.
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

  /// Scopes descendant [HoverHint]s to overlay [depth].
  static Widget overlayScope({required int depth, required Widget child}) =>
      HoverHintOverlayScope(depth: depth, child: child);

  /// Suppresses hover hints beneath the newly opened overlay and returns its depth.
  static int beginOverlay() => HoverHintOverlayRegistry.beginOverlay();

  /// Ends overlay suppression; hints stay quiet until the pointer moves >= 4 px.
  static void endOverlay() => HoverHintOverlayRegistry.endOverlay();

  /// Dismisses any currently visible hover hint and returns `true` if one was open.
  static bool dismissActive() => HoverHintOverlayRegistry.dismissActive();

  /// Resets global overlay suppression state (used between widget tests).
  static void resetOverlaySuppression() =>
      HoverHintOverlayRegistry.resetOverlaySuppression();

  @override
  State<HoverHint> createState() => _HoverHintState();
}

class _HoverHintState extends State<HoverHint>
    with SingleTickerProviderStateMixin
    implements HoverHintEntryHandle {
  static const _delay = Duration(milliseconds: 500),
      _exitGrace = Duration(milliseconds: 80);
  static const _edgeMargin = 8.0;
  static const _touchDevices = {
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
  };

  OverlayEntry? _entry;
  GlobalKey? _surfaceKey;
  EscapeKeyGuard? _escapeGuard;
  Timer? _timer, _exitTimer, _exitFallbackTimer;
  CriticallyDampedMotionDriver? _motion;
  Rect _targetRect = Rect.zero;
  bool _preferAbove = false, _placedBelow = true, _exiting = false;
  double _clearance = 6.0;
  bool _triggerHovered = false, _surfaceHovered = false, _focused = false;
  bool _touchOpened = false, _suppressFocusFromPointer = false;
  bool _pointerRouteRegistered = false, _hasOverlay = false;
  KeyEvent? _consumedEscapeEvent;

  @override
  bool get isShowing => _entry != null && !_exiting;

  @override
  void hideHint() => _hide();

  @override
  void leaveHint() => _leave();

  CriticallyDampedMotionDriver _ensureMotion() =>
      _motion ??= CriticallyDampedMotionDriver(
        vsync: this,
        openSpring: BistreMotion.hoverLiftSpring,
        onSettled: (target) {
          if (target <= 0.0 && _exiting && mounted) _removeEntry();
        },
      );

  @override
  void initState() {
    super.initState();
    HoverHintOverlayRegistry.register(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hasOverlay = Overlay.maybeOf(context) != null;
    if (!BistreMotion.shouldReduceMotion(context)) return;
    if (_exiting) {
      _motion?.snapTo(0.0);
      _removeEntry();
      return;
    }
    if (_motion?.isAnimating ?? false) {
      _motion!.snapTo(1.0);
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
    HoverHintOverlayRegistry.unregister(this);
    _stop();
    _setGlobalListeners(key: false, pointer: false);
    _removeEntry();
    _motion?.dispose();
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
    if (!isShowing) return false;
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
    if (!_touchOpened || !isShowing || event is! PointerDownEvent) return;
    final b = _sizedBox(_surfaceKey?.currentContext);
    if (b != null &&
        b.attached &&
        b.paintBounds.contains(b.globalToLocal(event.position))) {
      return;
    }
    _hide();
  }

  bool get _isSuppressedByOverlay =>
      mounted && HoverHintOverlayRegistry.isSuppressedByOverlay(context);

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
      _motion?.animateTo(
        1.0,
        reduced: BistreMotion.shouldReduceMotion(context),
      );
      return;
    }
    if (isShowing || _isSuppressedByOverlay) return;
    if (HoverHintOverlayRegistry.shouldHoldUntilPointerMove(position)) return;
    _armShow();
  }

  void _onHoverMove(PointerHoverEvent event) {
    if (_isSuppressedByOverlay) return;
    if (HoverHintOverlayRegistry.tryUnsuppressOnMove(event.position)) {
      _enter(event.position);
    }
  }

  void _setSurfaceHover(bool inside) {
    _surfaceHovered = inside;
    if (inside) {
      _stop(show: false);
      if (_exiting && _entry != null) {
        _exiting = false;
        _motion?.animateTo(
          1.0,
          reduced: BistreMotion.shouldReduceMotion(context),
        );
      }
    } else if (isShowing && !_triggerHovered && !_touchOpened && !_focused) {
      _hide(immediate: false);
    }
  }

  void _onTriggerExit([PointerExitEvent? _]) {
    _triggerHovered = false;
    _stop(exit: false);
    if (!isShowing || _touchOpened || _focused) return;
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
      if (!isShowing && !_isSuppressedByOverlay) _armShow();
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
      _motion?.snapTo(0.0);
      _removeEntry();
      return;
    }
    _exiting = true;
    final drv = _ensureMotion();
    if (drv.value <= 0.0) {
      _removeEntry();
      return;
    }
    drv.animateTo(0.0, reduced: false);
    _exitFallbackTimer = Timer(
      BistreMotion.leaving + const Duration(milliseconds: 16),
      () {
        _exitFallbackTimer = null;
        if (mounted && _exiting) {
          _motion?.snapTo(0.0);
          _removeEntry();
        }
      },
    );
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
    HoverHintOverlayRegistry.dismissOthers(this);
    _targetRect =
        box.localToGlobal(Offset.zero, ancestor: overlayBox) & box.size;
    _preferAbove = preferAbove;
    _clearance = preferAbove ? 14.0 : 6.0;
    _placedBelow = preferAbove
        ? _targetRect.top < 96
        : _targetRect.bottom < overlayBox.size.height - 64;
    _exiting = false;
    final reduced = BistreMotion.shouldReduceMotion(context);
    if (reduced) {
      _motion?.snapTo(1.0);
    } else {
      _ensureMotion().animateTo(
        1.0,
        reduced: false,
        from: _entry == null ? 0.0 : null,
      );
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
    final content = buildHoverHintContent(
      context,
      message: widget.message,
      explicitShortcut: widget.shortcut,
      touchOpened: _touchOpened,
    );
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
            progress: _motion?.animation ?? kAlwaysCompleteAnimation,
            slideDy: _placedBelow ? -2.0 : 2.0,
            reducedMotion: BistreMotion.shouldReduceMotion(context),
            child: FolioSurface(
              key: _surfaceKey,
              tone: FolioTone.elevated,
              borderColor: BistreTheme.of(context).borderControl,
              padding: BistreSpacing.xy(10, 5),
              borderRadius: BistreRadius.r6,
              child: content,
            ),
          ),
        ),
      ),
    );
  }
}
