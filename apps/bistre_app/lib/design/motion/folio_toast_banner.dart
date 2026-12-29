import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart' show CriticallyDampedMotionDriver;

part 'folio_toast_stack.dart';

/// Hairline-framed toast bar with undo countdown, swipe-to-dismiss, and VSYNC motion.
class FolioToastBanner extends StatefulWidget {
  const FolioToastBanner({
    super.key,
    required this.message,
    this.visible = true,
    this.onExitComplete,
    this.reduceMotionOverride = false,
    this.clearHeader = true,
    this.standalone = true,
    this.surfaceKey = const Key('folio_toast_surface'),
    this.dotColor,
    this.assertive = false,
    this.actionLabel,
    this.onAction,
    this.extendLabel,
    this.extendSemanticsLabel,
    this.onExtend,
    this.dismissLabel,
    this.onDismiss,
    this.onPauseChanged,
    this.pauseForAccessibleNavigation = false,
    this.expiryWarning = false,
    this.expiryWarningLabel,
    this.countdownDuration,
    this.countdownPaused = false,
    this.countdownVersion = 0,
  });

  final String message;
  final bool visible,
      reduceMotionOverride,
      clearHeader,
      standalone,
      assertive,
      pauseForAccessibleNavigation,
      expiryWarning,
      countdownPaused;
  final Key? surfaceKey;
  final Color? dotColor;
  final String? actionLabel,
      extendLabel,
      extendSemanticsLabel,
      dismissLabel,
      expiryWarningLabel;
  final VoidCallback? onAction, onExtend, onDismiss, onExitComplete;
  final ValueChanged<bool>? onPauseChanged;
  final Duration? countdownDuration;
  final int countdownVersion;

  @override
  State<FolioToastBanner> createState() => _FolioToastBannerState();
}

class _FolioToastBannerState extends State<FolioToastBanner>
    with TickerProviderStateMixin {
  static const double _kSwipeDismissDistance = 72.0;
  static const double _kSwipeDismissVelocity = 420.0;

  late final CriticallyDampedMotionDriver _motion =
      CriticallyDampedMotionDriver(
        vsync: this,
        openSpring: BistreMotion.toastPopSpring,
        onSettled: (target) {
          if (target <= 0.0 && !widget.visible && mounted) {
            widget.onExitComplete?.call();
          }
        },
      );
  late final _slide = Tween<Offset>(
    begin: const Offset(0, 0.24),
    end: Offset.zero,
  ).animate(_motion.animation);
  late final _scale = Tween<double>(
    begin: 0.97,
    end: 1.0,
  ).animate(_motion.animation);

  AnimationController? _countdown;
  CriticallyDampedMotionDriver? _dragSpring;
  final ValueNotifier<double> _dragOffset = ValueNotifier<double>(0.0);
  double _swipeDismissDir = 0.0;
  bool _hovered = false,
      _focused = false,
      _accessibleNav = false,
      _lastPaused = false,
      _exitScheduled = false,
      _announced = false;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  bool get _effectivePaused =>
      widget.countdownPaused ||
      _hovered ||
      _focused ||
      (widget.pauseForAccessibleNavigation && _accessibleNav);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _accessibleNav = MediaQuery.accessibleNavigationOf(context);
    _syncPaused();
    _syncMotion();
    _syncCountdown(reset: _countdown == null);
    if (!_announced && widget.visible) {
      _announced = true;
      _announce(widget.message);
    }
  }

  @override
  void didUpdateWidget(covariant FolioToastBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pauseForAccessibleNavigation !=
        widget.pauseForAccessibleNavigation) {
      _syncPaused();
    }
    if (oldWidget.visible != widget.visible ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
    final resetCd =
        oldWidget.countdownDuration != widget.countdownDuration ||
        oldWidget.countdownVersion != widget.countdownVersion;
    if (resetCd ||
        oldWidget.countdownPaused != widget.countdownPaused ||
        oldWidget.visible != widget.visible) {
      _syncCountdown(reset: resetCd);
    }
    if (!oldWidget.expiryWarning &&
        widget.expiryWarning &&
        widget.expiryWarningLabel != null) {
      _announce('${widget.message}. ${widget.expiryWarningLabel!}');
    }
  }

  @override
  void dispose() {
    _countdown?.dispose();
    _dragSpring?.dispose();
    _dragOffset.dispose();
    _motion.dispose();
    super.dispose();
  }

  void _announce(String text) {
    if (text.isEmpty ||
        !(MediaQuery.maybeSupportsAnnounceOf(context) ?? false)) {
      return;
    }
    final view = View.maybeOf(context);
    if (view == null) return;
    unawaited(
      SemanticsService.sendAnnouncement(
        view,
        text,
        Directionality.maybeOf(context) ?? TextDirection.ltr,
        assertiveness: widget.assertive
            ? Assertiveness.assertive
            : Assertiveness.polite,
      ),
    );
  }

  void _syncCountdown({required bool reset}) {
    final dur = widget.countdownDuration;
    if (dur == null || dur <= Duration.zero) {
      _countdown?.stop();
      return;
    }
    final ctrl = _countdown ??= AnimationController(
      vsync: this,
      value: 1.0,
      duration: dur,
    );
    if (reset) {
      ctrl
        ..stop()
        ..duration = dur
        ..value = 1.0;
    }
    if (_reduced || !widget.visible || _effectivePaused) {
      if (ctrl.isAnimating) ctrl.stop();
    } else if (ctrl.value > 0.0 && !ctrl.isAnimating) {
      ctrl.reverse().ignore();
    }
  }

  void _syncMotion() {
    if (widget.visible) {
      _exitScheduled = false;
      _swipeDismissDir = 0.0;
      if (_dragOffset.value != 0.0) _dragOffset.value = 0.0;
      if (_reduced || _motion.target != 1.0 || _motion.value < 1.0) {
        _motion.animateTo(1.0, reduced: _reduced);
      }
      return;
    }
    if (_reduced) {
      _motion.snapTo(0.0);
      if (!_exitScheduled && widget.onExitComplete != null) {
        _exitScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !widget.visible) widget.onExitComplete?.call();
        });
      }
    } else if (_motion.target != 0.0 || _motion.value > 0.0) {
      _motion.animateTo(0.0, reduced: false);
    }
  }

  void _setPointer({bool? hovered, bool? focused}) {
    if (hovered != null) _hovered = hovered;
    if (focused != null) _focused = focused;
    _syncPaused();
  }

  void _syncPaused() {
    final next =
        _hovered ||
        _focused ||
        (widget.pauseForAccessibleNavigation && _accessibleNav);
    if (next == _lastPaused) return;
    _lastPaused = next;
    widget.onPauseChanged?.call(next);
    _syncCountdown(reset: false);
  }

  void _onDragUpdate(DragUpdateDetails d) {
    if (widget.onDismiss == null || !widget.visible) return;
    _dragSpring?.snapTo(_dragOffset.value);
    _dragOffset.value = (_dragOffset.value + d.delta.dx).clamp(-220.0, 220.0);
  }

  void _onDragEnd(DragEndDetails d) {
    if (widget.onDismiss == null || !widget.visible) return;
    final v = d.velocity.pixelsPerSecond.dx;
    if (_dragOffset.value.abs() >= _kSwipeDismissDistance ||
        v.abs() >= _kSwipeDismissVelocity) {
      _swipeDismissDir =
          (_dragOffset.value != 0.0 ? _dragOffset.value : v).sign;
      widget.onDismiss?.call();
      return;
    }
    _snapDragBack(velocity: v);
  }

  void _snapDragBack({double velocity = 0.0}) {
    if (_dragOffset.value == 0.0) return;
    if (_reduced) {
      _dragOffset.value = 0.0;
      return;
    }
    final spring = _dragSpring ??=
        CriticallyDampedMotionDriver(
            vsync: this,
            openSpring: BistreMotion.toastPopSpring,
            closeSpring: BistreMotion.toastPopSpring,
            tolerance: const Tolerance(distance: 0.25, velocity: 1.0),
          )
          ..animation.addListener(() {
            if (mounted) _dragOffset.value = _dragSpring!.rawValue;
          });
    spring.animateTo(
      0.0,
      reduced: false,
      from: _dragOffset.value,
      velocity: velocity,
      unbounded: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final reduced = _reduced;
    if (reduced && !widget.visible) return const SizedBox.shrink();
    final warningLabel =
        widget.expiryWarning && widget.expiryWarningLabel != null
        ? '${widget.message}. ${widget.expiryWarningLabel!}'
        : null;
    final hasCountdown =
        widget.countdownDuration != null &&
        widget.countdownDuration! > Duration.zero &&
        _countdown != null;
    final surface = Semantics(
      liveRegion: widget.visible,
      label: warningLabel,
      child: MouseRegion(
        onEnter: (_) => _setPointer(hovered: true),
        onExit: (_) => _setPointer(hovered: false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (f) => _setPointer(focused: f),
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragUpdate: widget.onDismiss == null
                ? null
                : _onDragUpdate,
            onHorizontalDragEnd: widget.onDismiss == null ? null : _onDragEnd,
            onHorizontalDragCancel: _snapDragBack,
            child: AnimatedBuilder(
              animation: _dragOffset,
              child: FolioToastSurface(
                banner: widget,
                reduced: reduced,
                countdown: hasCountdown ? _countdown : null,
              ),
              builder: (_, child) => _dragOffset.value == 0.0
                  ? child!
                  : Transform.translate(
                      offset: Offset(_dragOffset.value, 0),
                      child: child,
                    ),
            ),
          ),
        ),
      ),
    );
    final slideAnim = _swipeDismissDir != 0.0 && !widget.visible
        ? Tween<Offset>(
            begin: Offset(_swipeDismissDir * 0.35, 0),
            end: Offset.zero,
          ).animate(_motion.animation)
        : _slide;
    final content = reduced
        ? surface
        : RepaintBoundary(
            child: FadeTransition(
              opacity: _motion.animation,
              alwaysIncludeSemantics: true,
              child: SlideTransition(
                position: slideAnim,
                child: ScaleTransition(scale: _scale, child: surface),
              ),
            ),
          );
    final interactive = IgnorePointer(
      ignoring: !widget.visible,
      child: content,
    );
    if (!widget.standalone) return interactive;
    return padToastViewport(
      context,
      clearHeader: widget.clearHeader,
      child: interactive,
    );
  }
}
