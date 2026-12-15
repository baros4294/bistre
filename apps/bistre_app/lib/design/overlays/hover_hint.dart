import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// A quiet hint bubble that names a control after the pointer rests on it on desktop
/// (500 ms hover) or after a touch long-press on mobile (shown above the finger without
/// firing the control's tap handler, then auto-dismissed after release).
class HoverHint extends StatefulWidget {
  const HoverHint({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  static int _activeOverlayCount = 0;
  static bool _suppressedUntilMove = false;
  static Offset? _suppressedAtPosition;
  static final Set<_HoverHintState> _mountedHints = <_HoverHintState>{};

  /// Suppresses all hover hints while an overlay or popover is open.
  static void beginOverlay() {
    _activeOverlayCount++;
    _suppressedUntilMove = true;
    _suppressedAtPosition = null;
    for (final hint in _mountedHints.toList(growable: false)) {
      hint._leave();
    }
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

  /// Resets global overlay suppression state (used between widget tests).
  static void resetOverlaySuppression() {
    _activeOverlayCount = 0;
    _suppressedUntilMove = false;
    _suppressedAtPosition = null;
  }

  @override
  State<HoverHint> createState() => _HoverHintState();
}

class _HoverHintState extends State<HoverHint> {
  static const Duration _delay = Duration(milliseconds: 500);
  static const Duration _touchLinger = Duration(milliseconds: 1800);
  static const double _moveUnsuppressPx = 4.0;
  static const Set<PointerDeviceKind> _touchDevices = <PointerDeviceKind>{
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
  };

  final OverlayPortalController _portal = OverlayPortalController();
  final LayerLink _link = LayerLink();
  Timer? _timer;
  Timer? _dismissTimer;
  Alignment _target = Alignment.bottomCenter;
  Alignment _follower = Alignment.topCenter;
  Offset _gap = const Offset(0, 6);

  @override
  void initState() {
    super.initState();
    HoverHint._mountedHints.add(this);
  }

  @override
  void dispose() {
    HoverHint._mountedHints.remove(this);
    _timer?.cancel();
    _dismissTimer?.cancel();
    super.dispose();
  }

  void _enter(Offset? position) {
    _timer?.cancel();
    _dismissTimer?.cancel();
    if (HoverHint._activeOverlayCount > 0) return;
    if (HoverHint._suppressedUntilMove) {
      HoverHint._suppressedAtPosition ??= position;
      return;
    }
    _timer = Timer(_delay, () => _show(preferAbove: false));
  }

  void _onHoverMove(PointerHoverEvent event) {
    if (HoverHint._activeOverlayCount > 0) return;
    if (!HoverHint._suppressedUntilMove) return;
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

  void _leave() {
    _timer?.cancel();
    _timer = null;
    _dismissTimer?.cancel();
    _dismissTimer = null;
    if (_portal.isShowing) _portal.hide();
  }

  void _onTouchLongPress() {
    if (HoverHint._activeOverlayCount > 0) return;
    _timer?.cancel();
    _dismissTimer?.cancel();
    unawaited(HapticFeedback.selectionClick());
    _show(preferAbove: true);
  }

  void _onTouchLongPressEnd(LongPressEndDetails _) {
    _dismissTimer?.cancel();
    _dismissTimer = Timer(_touchLinger, () {
      if (mounted && _portal.isShowing) _portal.hide();
    });
  }

  void _show({required bool preferAbove}) {
    _timer = null;
    if (HoverHint._activeOverlayCount > 0) return;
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
    _portal.show();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isEmpty) return widget.child;
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: _buildHint,
      child: CompositedTransformTarget(
        link: _link,
        child: MouseRegion(
          opaque: false,
          onEnter: (e) => _enter(e.position),
          onHover: _onHoverMove,
          onExit: (_) => _leave(),
          child: Listener(
            onPointerDown: (e) {
              if (!_touchDevices.contains(e.kind)) _leave();
            },
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              supportedDevices: _touchDevices,
              onLongPress: _onTouchLongPress,
              onLongPressEnd: _onTouchLongPressEnd,
              child: widget.child,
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
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: Align(
            alignment: _follower,
            widthFactor: 1,
            heightFactor: 1,
            child: FolioFadeSlide(
              beginOffset: Offset.zero,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: FolioSurface(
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
