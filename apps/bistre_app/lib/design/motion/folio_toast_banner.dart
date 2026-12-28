import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';

/// Architectural editorial toast bar with a `2.5 px` directional start-edge semantic rail
/// (`accentBrass`, `statusOk`, `statusWarn`, `statusErr`), `1 px` hairline outline, zero
/// circular medallions, zero drop shadows, optional inline undo countdown hairline,
/// horizontal swipe-to-dismiss, hover/focus pause, and GPU-composited VSYNC choreography.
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

  late final AnimationController _motion =
      AnimationController(
        vsync: this,
        duration: BistreMotion.arriving,
        reverseDuration: BistreMotion.leaving,
      )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && !widget.visible) {
          widget.onExitComplete?.call();
        }
      });
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _motion,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.24),
    end: Offset.zero,
  ).animate(_opacity);
  late final Animation<double> _scale = Tween<double>(
    begin: 0.97,
    end: 1.0,
  ).animate(_opacity);

  AnimationController? _countdown;
  AnimationController? _dragSnap;
  final ValueNotifier<double> _dragOffset = ValueNotifier<double>(0.0);
  double _dragSnapFrom = 0.0;
  double _swipeDismissDir = 0.0;
  bool _hovered = false,
      _focused = false,
      _accessibleNav = false,
      _lastPaused = false,
      _exitScheduled = false,
      _announced = false;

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
    if (oldWidget.countdownDuration != widget.countdownDuration ||
        oldWidget.countdownVersion != widget.countdownVersion ||
        oldWidget.countdownPaused != widget.countdownPaused ||
        oldWidget.visible != widget.visible) {
      _syncCountdown(
        reset:
            oldWidget.countdownDuration != widget.countdownDuration ||
            oldWidget.countdownVersion != widget.countdownVersion,
      );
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
    _dragSnap?.dispose();
    _dragOffset.dispose();
    _motion.dispose();
    super.dispose();
  }

  void _announce(String text) {
    if (text.isEmpty) return;
    if (!(MediaQuery.maybeSupportsAnnounceOf(context) ?? false)) return;
    final view = View.maybeOf(context);
    if (view == null) return;
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;
    unawaited(
      SemanticsService.sendAnnouncement(
        view,
        text,
        dir,
        assertiveness: widget.assertive
            ? Assertiveness.assertive
            : Assertiveness.polite,
      ),
    );
  }

  bool get _effectivePaused =>
      widget.countdownPaused ||
      _hovered ||
      _focused ||
      (widget.pauseForAccessibleNavigation && _accessibleNav);

  void _syncCountdown({required bool reset}) {
    final dur = widget.countdownDuration;
    if (dur == null || dur <= Duration.zero) {
      _countdown?.stop();
      return;
    }
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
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
    if (reduced || !widget.visible || _effectivePaused) {
      if (ctrl.isAnimating) ctrl.stop();
      return;
    }
    if (ctrl.value > 0.0 && !ctrl.isAnimating) {
      ctrl.reverse().ignore();
    }
  }

  void _syncMotion() {
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (widget.visible) {
      _exitScheduled = false;
      if (reduced) {
        if (_motion.isAnimating) _motion.stop();
        _motion.value = 1.0;
      } else if (_motion.status != AnimationStatus.forward &&
          _motion.value < 1.0) {
        _motion.forward().ignore();
      }
      return;
    }
    if (reduced) {
      if (_motion.isAnimating) _motion.stop();
      _motion.value = 0.0;
      if (!_exitScheduled && widget.onExitComplete != null) {
        _exitScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !widget.visible) widget.onExitComplete?.call();
        });
      }
      return;
    }
    if (_motion.status != AnimationStatus.reverse && _motion.value > 0.0) {
      _motion.reverse().ignore();
    }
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

  void _handleDragUpdate(DragUpdateDetails details) {
    if (widget.onDismiss == null || !widget.visible) return;
    _dragSnap?.stop();
    _dragOffset.value = (_dragOffset.value + details.delta.dx).clamp(
      -220.0,
      220.0,
    );
  }

  void _handleDragEnd(DragEndDetails details) {
    if (widget.onDismiss == null || !widget.visible) return;
    final velocity = details.velocity.pixelsPerSecond.dx;
    if (_dragOffset.value.abs() >= _kSwipeDismissDistance ||
        velocity.abs() >= _kSwipeDismissVelocity) {
      _swipeDismissDir =
          (_dragOffset.value != 0.0 ? _dragOffset.value : velocity).sign;
      widget.onDismiss?.call();
      return;
    }
    _snapDragBack();
  }

  void _snapDragBack() {
    if (_dragOffset.value == 0.0) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _dragOffset.value = 0.0;
      return;
    }
    _dragSnapFrom = _dragOffset.value;
    final snap = _dragSnap ??=
        AnimationController(vsync: this, duration: BistreMotion.micro)
          ..addListener(() {
            if (!mounted) return;
            final t = BistreMotion.easeOut.transform(_dragSnap!.value);
            _dragOffset.value = _dragSnapFrom * (1.0 - t);
          });
    snap.forward(from: 0.0).ignore();
  }

  Widget _buildStatusMark(
    BuildContext context,
    BistreThemeData theme,
    Color rawAccent,
    Color ink,
  ) {
    final Widget glyph;
    if (rawAccent == theme.statusOk) {
      glyph = BistreUiIcon.check.glyph(14, ink);
    } else if (rawAccent == theme.statusErr || rawAccent == theme.statusWarn) {
      glyph = BistreUiIcon.info.glyph(14, ink);
    } else {
      glyph = bistreDot(ink, 6);
    }
    final dim = 14.0 * iconScaleOf(context);
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: dim,
        child: Center(child: glyph),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    BistreThemeData theme,
    Color rawAccent,
    Color ink, {
    required bool hasExtend,
  }) {
    final mark = _buildStatusMark(context, theme, rawAccent, ink);
    final text = InkText.compact(
      widget.message,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ).flexible;
    final action = widget.actionLabel != null && widget.onAction != null
        ? EngravedButton(
            label: widget.actionLabel!,
            compact: true,
            quiet: true,
            onPressed: widget.onAction,
          )
        : null;
    final extend = hasExtend
        ? EngravedButton(
            label: widget.extendLabel!,
            semanticsLabel: widget.extendSemanticsLabel,
            compact: true,
            quiet: true,
            onPressed: widget.onExtend,
          )
        : null;
    final dismiss = widget.onDismiss != null
        ? bistreCloseButton(
            widget.dismissLabel ?? widget.message,
            widget.onDismiss,
          )
        : null;
    final wrapActions =
        hasExtend ||
        (action != null &&
            isPhoneWidth(context) &&
            textScaleOf(context) >= 1.5);
    if (!wrapActions) {
      return bistreRow([
        mark,
        const SizedBox(width: 9),
        text,
        if (action != null) ...[
          const SizedBox(width: BistreSpacing.s8),
          action,
        ],
        if (dismiss != null) ...[const SizedBox(width: 4), dismiss],
      ]);
    }
    return bistreWrap(
      [
        bistreRow([mark, text], spacing: 9),
        if (action != null) action,
        if (extend != null) extend,
        if (dismiss != null) dismiss,
      ],
      spacing: BistreSpacing.s4,
      runSpacing: BistreSpacing.s4,
      center: true,
    );
  }

  void _setHover(bool value) {
    _hovered = value;
    _syncPaused();
  }

  Widget _buildToastSurface(
    BuildContext context,
    BistreThemeData theme,
    Color rawAccent, {
    required bool hasExtend,
    required bool reduced,
  }) {
    final accent = BistreAccentOption.readableInk(rawAccent, <Color>[
      theme.bgElevated,
    ], theme.inkPrimary);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final hasCountdown =
        widget.countdownDuration != null &&
        widget.countdownDuration! > Duration.zero &&
        _countdown != null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(BistreRadius.r10),
      child: Stack(
        children: [
          FolioSurface(
            key: widget.surfaceKey,
            tone: FolioTone.elevated,
            backgroundColor: theme.bgElevated,
            borderColor: borderColor,
            padding: BistreSpacing.steb(14, 8, 8, hasCountdown ? 9 : 8),
            child: _buildBody(
              context,
              theme,
              rawAccent,
              accent,
              hasExtend: hasExtend,
            ),
          ),
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: 2.5,
            child: ColoredBox(
              key: const Key('folio_toast_accent_rail'),
              color: accent,
            ),
          ),
          if (hasCountdown)
            PositionedDirectional(
              start: 2.5,
              end: 0,
              bottom: 0,
              height: 1.5,
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: _countdown!,
                  builder: (_, _) => Transform.scale(
                    scaleX: reduced ? 1.0 : _countdown!.value.clamp(0.0, 1.0),
                    alignment: AlignmentDirectional.centerStart,
                    child: ColoredBox(
                      key: const Key('folio_toast_countdown_rail'),
                      color: accent.withValues(
                        alpha: theme.isDark ? 0.65 : 0.50,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ).constrain(maxWidth: 560);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = widget.dotColor ?? theme.accentBrass;
    final hasExtend = widget.extendLabel != null && widget.onExtend != null;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced && !widget.visible) return const SizedBox.shrink();
    final warningLabel =
        widget.expiryWarning && widget.expiryWarningLabel != null
        ? '${widget.message}. ${widget.expiryWarningLabel!}'
        : null;
    final Widget surface = Semantics(
      liveRegion: widget.visible,
      label: warningLabel,
      child: MouseRegion(
        onEnter: (_) => _setHover(true),
        onExit: (_) => _setHover(false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (focused) {
            _focused = focused;
            _syncPaused();
          },
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragUpdate: widget.onDismiss == null
                ? null
                : _handleDragUpdate,
            onHorizontalDragEnd: widget.onDismiss == null
                ? null
                : _handleDragEnd,
            onHorizontalDragCancel: _snapDragBack,
            child: AnimatedBuilder(
              animation: _dragOffset,
              child: _buildToastSurface(
                context,
                theme,
                accent,
                hasExtend: hasExtend,
                reduced: reduced,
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
          ).animate(_opacity)
        : _slide;
    final Widget content = reduced
        ? surface
        : RepaintBoundary(
            child: FadeTransition(
              opacity: _opacity,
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
    return _padToastViewport(
      context,
      clearHeader: widget.clearHeader,
      child: interactive,
    );
  }
}

Widget _padToastViewport(
  BuildContext context, {
  required bool clearHeader,
  double extraBottomInset = 0.0,
  required Widget child,
}) {
  final safe = bistreDirectionalSafePadding(context, top: false);
  final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;
  final bottomClearance = math.max(safe.bottom, keyboardBottom);
  final bottomInset = clearHeader
      ? (isPhoneWidth(context)
            ? (isCompactHeight(context) || keyboardBottom > 0 ? 104.0 : 144.0)
            : 132.0)
      : 20.0;
  return BistreSpacing.only(
    b: bottomClearance + bottomInset + extraBottomInset,
    s: safe.start + BistreSpacing.s16,
    e: safe.end + BistreSpacing.s16,
  ).pad(child).align(AlignmentDirectional.bottomCenter);
}

/// Anchored bottom-center editorial toast stack hosting up to 3 stacked [FolioToastBanner]
/// bars. At rest, older toasts tuck cleanly behind the newest toast as a compact folio
/// deck (`6 px` vertical peek, `0.96`/`0.92` scale) so stacked notifications never obscure
/// workspace or settings controls; hovering or focusing the stack smoothly fans all toasts open.
class FolioToastStack extends StatefulWidget {
  const FolioToastStack({
    super.key,
    required this.children,
    this.clearHeader = true,
    this.extraBottomInset = 0.0,
    this.expandedOverride,
    this.reduceMotionOverride = false,
  });

  final List<Widget> children;
  final bool clearHeader, reduceMotionOverride;
  final double extraBottomInset;
  final bool? expandedOverride;

  @override
  State<FolioToastStack> createState() => _FolioToastStackState();
}

class _FolioToastStackState extends State<FolioToastStack>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  bool _focused = false;
  late final AnimationController _fanCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    reverseDuration: BistreMotion.leaving,
  );
  late final Animation<double> _fanCurve = CurvedAnimation(
    parent: _fanCtrl,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );

  bool get _expanded =>
      widget.expandedOverride ??
      (_hovered || _focused || widget.children.length <= 1);

  void _syncFan({required bool animate}) {
    final target = _expanded ? 1.0 : 0.0;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!animate || reduced) {
      _fanCtrl
        ..stop()
        ..value = target;
      return;
    }
    if (target > 0.5) {
      _fanCtrl.forward().ignore();
    } else {
      _fanCtrl.reverse().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncFan(animate: false);
  }

  @override
  void didUpdateWidget(covariant FolioToastStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFan(animate: true);
  }

  @override
  void dispose() {
    _fanCtrl.dispose();
    super.dispose();
  }

  void _setHovered(bool value) {
    if (_hovered == value) return;
    _hovered = value;
    _syncFan(animate: true);
    setState(() {});
  }

  void _setFocused(bool value) {
    if (_focused == value) return;
    _focused = value;
    _syncFan(animate: true);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final children = widget.children;
    if (children.isEmpty) return const SizedBox.shrink();
    final isSingle = children.length <= 1;

    final Widget stackBody = isSingle
        ? children.first
        : AnimatedBuilder(
            animation: _fanCurve,
            builder: (_, _) {
              final t = _fanCurve.value;
              if (t >= 0.999) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: BistreSpacing.s8,
                  children: children,
                );
              }
              return RepaintBoundary(
                child: Stack(
                  alignment: AlignmentDirectional.bottomCenter,
                  clipBehavior: Clip.none,
                  children: [
                    for (var i = 0; i < children.length; i++)
                      _buildDeckSlot(
                        child: children[i],
                        depth: children.length - 1 - i,
                        fanProgress: t,
                      ),
                  ],
                ),
              );
            },
          );

    return _padToastViewport(
      context,
      clearHeader: widget.clearHeader,
      extraBottomInset: widget.extraBottomInset,
      child: MouseRegion(
        opaque: false,
        onEnter: (_) => _setHovered(true),
        onExit: (_) => _setHovered(false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: _setFocused,
          child: stackBody,
        ),
      ),
    );
  }

  Widget _buildDeckSlot({
    required Widget child,
    required int depth,
    required double fanProgress,
  }) {
    if (depth == 0) return child;
    final restScale = (1.0 - depth * 0.04).clamp(0.88, 1.0);
    final scale = restScale + (1.0 - restScale) * fanProgress;
    final restLift = -depth * 6.0;
    final fannedLift = -depth * 48.0;
    final lift = restLift + (fannedLift - restLift) * fanProgress;
    return IgnorePointer(
      ignoring: fanProgress < 0.5,
      child: Transform.translate(
        offset: Offset(0, lift),
        child: Transform.scale(
          scale: scale,
          alignment: Alignment.topCenter,
          child: child,
        ),
      ),
    );
  }
}
