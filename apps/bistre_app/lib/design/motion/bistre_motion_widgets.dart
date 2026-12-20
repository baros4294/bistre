import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../layout/label_control_layout.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart';

export '../overlays/bistre_modal_dialog.dart';

/// Smooth GPU-composited entrance animation (transform + optional opacity, zero layout passes).
/// Set [fade] to `false` for large full-pane surfaces to avoid wide `OpacityLayer` allocations.
/// Automatically resolves to instant render when system reduced motion or user override is active.
class FolioFadeSlide extends StatefulWidget {
  const FolioFadeSlide({
    super.key,
    required this.child,
    this.beginOffset = const Offset(0, 0.035),
    this.beginScale = 1.0,
    this.fade = true,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final Offset beginOffset;

  /// Pop-in pills (toasts, Jump to latest) also grow from this scale (DESIGN §6: 0.90).
  final double beginScale;
  final bool fade;
  final bool reduceMotionOverride;

  @override
  State<FolioFadeSlide> createState() => _FolioFadeSlideState();
}

mixin _OverlayMotionMixin<T extends StatefulWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  bool get overlayReduceMotionOverride;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
  );
  bool _started = false;

  void _syncMotion() {
    final dur = BistreMotion.overlayDuration(
      context,
      reduceMotionOverride: overlayReduceMotionOverride,
    );
    if (dur == Duration.zero) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 1.0;
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    _controller.duration = dur;
    _controller.forward().ignore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

class _FolioFadeSlideState extends State<FolioFadeSlide>
    with SingleTickerProviderStateMixin, _OverlayMotionMixin {
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;
  late final Animation<double> _scale;

  @override
  bool get overlayReduceMotionOverride => widget.reduceMotionOverride;

  @override
  void initState() {
    super.initState();
    final curved = CurvedAnimation(
      parent: _controller,
      curve: BistreMotion.easeOut,
    );
    _opacity = curved;
    _slide = Tween<Offset>(
      begin: widget.beginOffset,
      end: Offset.zero,
    ).animate(curved);
    _scale = Tween<double>(begin: widget.beginScale, end: 1).animate(curved);
  }

  @override
  void didUpdateWidget(FolioFadeSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  @override
  Widget build(BuildContext context) {
    final slid = SlideTransition(
      position: _slide,
      // A sideways start offset is measured from the reading start, so RTL mirrors it.
      textDirection: Directionality.maybeOf(context),
      child: widget.beginScale == 1.0
          ? widget.child
          : ScaleTransition(scale: _scale, child: widget.child),
    );
    if (!widget.fade) return slid;
    return FadeTransition(opacity: _opacity, child: slid);
  }
}

/// GPU-composited modal scrim + scale/fade sheet with Escape & backdrop dismissal.
/// Animates the backdrop scrim via direct color alpha (zero full-screen `saveLayer`).
class FolioModalBackdrop extends StatefulWidget {
  const FolioModalBackdrop({
    super.key,
    required this.onDismiss,
    required this.child,
    this.reduceMotionOverride = false,
    this.alignment = AlignmentDirectional.center,
  });

  final VoidCallback onDismiss;
  final Widget child;
  final bool reduceMotionOverride;
  final AlignmentGeometry alignment;

  @override
  State<FolioModalBackdrop> createState() => _FolioModalBackdropState();
}

class _FolioModalBackdropState extends State<FolioModalBackdrop>
    with SingleTickerProviderStateMixin, _OverlayMotionMixin {
  /// Tab cycles inside the modal, and focus goes back where it was when it closes.
  final FocusScopeNode _scope = FocusScopeNode(debugLabel: 'modal');
  final FocusNode? _returnFocus = FocusManager.instance.primaryFocus;
  late final Animation<double> _fade;
  late final Animation<double> _scale;

  @override
  bool get overlayReduceMotionOverride => widget.reduceMotionOverride;

  @override
  void initState() {
    super.initState();
    final curved = CurvedAnimation(
      parent: _controller,
      curve: BistreMotion.easeOut,
    );
    _fade = curved;
    _scale = Tween<double>(begin: 0.96, end: 1.0).animate(curved);
  }

  @override
  void didUpdateWidget(FolioModalBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  @override
  void dispose() {
    restoreFocusNextFrame(_returnFocus);
    _scope.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BlockSemantics(
      child: Semantics(
        scopesRoute: true,
        explicitChildNodes: true,
        child: FocusScope(
          node: _scope,
          autofocus: true,
          child: FocusTraversalGroup(
            policy: OrderedTraversalPolicy(),
            child: Focus(
              autofocus: true,
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape &&
                    !isPrimaryFocusImeComposing()) {
                  widget.onDismiss();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  overlayDismissBackdrop(
                    context,
                    onDismiss: widget.onDismiss,
                    child: AnimatedBuilder(
                      animation: _fade,
                      builder: (context, _) => ColoredBox(
                        color: theme.scrim.withValues(
                          alpha: theme.scrim.a * _fade.value,
                        ),
                      ),
                    ),
                  ),
                  BistreSafeArea(
                    includeKeyboard: true,
                    child: Align(
                      alignment: widget.alignment,
                      child: RepaintBoundary(
                        child: ScaleTransition(
                          scale: _scale,
                          child: widget.child,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Calm pulsing activity dot (750 ms loop).
/// Static under Reduce motion; paints direct alpha and radius in a leaf painter (zero `saveLayer`).
class StreamingPulseDot extends StatefulWidget {
  const StreamingPulseDot({
    super.key,
    this.color,
    this.size = 7,
    this.reduceMotionOverride = false,
  });

  final Color? color;
  final double size;
  final bool reduceMotionOverride;

  @override
  State<StreamingPulseDot> createState() => _StreamingPulseDotState();
}

class _StreamingPulseDotState extends State<StreamingPulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _curved;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: BistreMotion.pulsePeriod,
    );
    _curved = CurvedAnimation(parent: _controller, curve: Curves.easeInOut);
  }

  void _syncMotion() {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      if (_running) {
        _controller.stop();
        _running = false;
      }
      _controller.value = 1.0;
    } else if (!_running) {
      _running = true;
      _controller.repeat(reverse: true).ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(StreamingPulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? BistreTheme.of(context).accentBrass;
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _PulseDotPainter(animation: _curved, color: color),
      ),
    );
  }
}

class _PulseDotPainter extends CustomPainter {
  _PulseDotPainter({required this.animation, required this.color})
    : super(repaint: animation);

  final Animation<double> animation;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final t = animation.value;
    final alpha = 0.35 + 0.65 * t;
    final scale = 0.82 + 0.18 * t;
    final radius = (size.shortestSide * 0.5) * scale;
    canvas.drawCircle(
      size.center(Offset.zero),
      radius,
      Paint()..color = color.withValues(alpha: color.a * alpha),
    );
  }

  @override
  bool shouldRepaint(_PulseDotPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.animation != animation;
}

/// Calm breathing ink-nib cursor painted with direct color alpha (zero `saveLayer`) while streaming.
class FolioStreamingCursor extends StatefulWidget {
  const FolioStreamingCursor({super.key, this.reduceMotionOverride = false});

  final bool reduceMotionOverride;

  @override
  State<FolioStreamingCursor> createState() => _FolioStreamingCursorState();
}

class _FolioStreamingCursorState extends State<FolioStreamingCursor>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: BistreMotion.cursorPeriod,
      lowerBound: 0.25,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _follow();
  }

  @override
  void didUpdateWidget(FolioStreamingCursor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _follow();
  }

  /// Breathes, or holds still while Reduce motion is on, also when it changes mid-reply.
  void _follow() {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _controller
        ..stop()
        ..value = 1.0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true).ignore();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return RepaintBoundary(
      child: CustomPaint(
        size: const Size(8, 16),
        painter: _StreamingCursorPainter(
          animation: _controller,
          color: theme.accentWax,
        ),
      ),
    );
  }
}

class _StreamingCursorPainter extends CustomPainter {
  _StreamingCursorPainter({required this.animation, required this.color})
    : super(repaint: animation);

  final Animation<double> animation;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final alpha = animation.value.clamp(0.0, 1.0);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(2)),
      Paint()..color = color.withValues(alpha: color.a * alpha),
    );
  }

  @override
  bool shouldRepaint(_StreamingCursorPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.animation != animation;
}

/// Centered top floating notification pill (`• <plain sentence> [Action] ×`)
/// with spring pop-in, `liveRegion` semantics, and accessible dismiss control.
class FolioToastBanner extends StatelessWidget {
  const FolioToastBanner({
    super.key,
    required this.message,
    this.reduceMotionOverride = false,
    this.dotColor,
    this.actionLabel,
    this.onAction,
    this.dismissLabel,
    this.onDismiss,
  });

  final String message;
  final bool reduceMotionOverride;
  final Color? dotColor;

  /// Optional trailing action (e.g. `Undo` after deleting a chat).
  final String? actionLabel;
  final VoidCallback? onAction;
  final String? dismissLabel;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasAction = actionLabel != null && onAction != null;
    final hasDismiss = onDismiss != null;
    final safe = bistreDirectionalSafePadding(context, bottom: false);
    final phone = isPhoneWidth(context);
    return Align(
      alignment: AlignmentDirectional.topCenter,
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          top: safe.top + (phone ? 56.0 : BistreSpacing.s12),
          start: safe.start + BistreSpacing.s16,
          end: safe.end + BistreSpacing.s16,
        ),
        child: FolioFadeSlide(
          beginOffset: const Offset(0, -0.45),
          beginScale: 0.9,
          reduceMotionOverride: reduceMotionOverride,
          child: Semantics(
            liveRegion: true,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.fromSTEB(14, 7, 8, 7),
                borderRadius: 999,
                boxShadow: theme.floatingShadow,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 7,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: dotColor ?? theme.accentBrass,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    const SizedBox(width: 9),
                    Flexible(
                      child: InkText(
                        message,
                        role: InkTextRole.bodyCompact,
                        color: theme.inkPrimary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (hasAction) ...[
                      const SizedBox(width: BistreSpacing.s8),
                      EngravedButton(
                        label: actionLabel!,
                        compact: true,
                        onPressed: onAction,
                      ),
                    ],
                    if (hasDismiss) ...[
                      const SizedBox(width: 4),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: dismissLabel ?? message,
                        onPressed: onDismiss,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Vsync-driven determinate or indeterminate hairline progress bar.
/// Pass [progress] in `0.0..1.0` for determinate progress, or `null` / `< 0` for indeterminate.
/// Snaps cleanly without animation when system or user Reduce motion is active.
class FolioProgressBar extends StatefulWidget {
  const FolioProgressBar({
    super.key,
    required this.progress,
    this.color,
    this.height = 2.5,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final double? progress;
  final Color? color;
  final double height;
  final bool reduceMotionOverride;
  final String? semanticsLabel;

  @override
  State<FolioProgressBar> createState() => _FolioProgressBarState();
}

class _FolioProgressBarState extends State<FolioProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _from = 0;
  double _to = 0;
  bool _reduceMotion = false;

  bool get _isIndeterminate => widget.progress == null || widget.progress! < 0;

  @override
  void initState() {
    super.initState();
    final initial = _isIndeterminate ? 0.0 : widget.progress!.clamp(0.0, 1.0);
    _from = initial;
    _to = initial;
    _controller = AnimationController(
      vsync: this,
      duration: BistreMotion.progressIndeterminate,
      value: 1,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion(oldProgress: widget.progress);
  }

  @override
  void didUpdateWidget(covariant FolioProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion(oldProgress: oldWidget.progress);
  }

  double get _currentDeterminate =>
      _from + (_to - _from) * BistreMotion.easeOut.transform(_controller.value);

  void _syncMotion({required double? oldProgress}) {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (_isIndeterminate) {
      if (_reduceMotion) {
        if (_controller.isAnimating) _controller.stop();
      } else {
        _controller.duration = BistreMotion.progressIndeterminate;
        if (!_controller.isAnimating) unawaited(_controller.repeat());
      }
      return;
    }
    final target = widget.progress!.clamp(0.0, 1.0);
    final wasIndeterminate = oldProgress == null || oldProgress < 0;
    if (_reduceMotion || wasIndeterminate) {
      _controller.stop();
      _from = target;
      _to = target;
      _controller.value = 1;
      return;
    }
    if ((target - _to).abs() > 0.0001) {
      _from = _currentDeterminate;
      _to = target;
      _controller.duration = BistreMotion.progressStep;
      unawaited(_controller.forward(from: 0));
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final fill = widget.color ?? theme.accentBrass;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final String? semanticValue = _isIndeterminate
        ? null
        : '${(widget.progress!.clamp(0.0, 1.0) * 100).round()}%';
    return Semantics(
      label: widget.semanticsLabel,
      value: semanticValue,
      child: SizedBox(
        height: widget.height,
        child: DecoratedBox(
          decoration: BoxDecoration(color: theme.borderHairline),
          child: ClipRect(
            child: _isIndeterminate
                ? (_reduceMotion
                      ? Align(
                          alignment: AlignmentDirectional.center,
                          child: FractionallySizedBox(
                            widthFactor: 0.35,
                            heightFactor: 1.0,
                            child: ColoredBox(color: fill),
                          ),
                        )
                      : Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: AnimatedBuilder(
                            animation: _controller,
                            builder: (context, child) {
                              // 30%-wide bar travels across the track purely via GPU transform.
                              final travel = -1.0 + 4.333 * _controller.value;
                              return FractionalTranslation(
                                translation: Offset(
                                  isRtl ? -travel : travel,
                                  0,
                                ),
                                child: child,
                              );
                            },
                            child: FractionallySizedBox(
                              widthFactor: 0.30,
                              heightFactor: 1.0,
                              child: ColoredBox(color: fill),
                            ),
                          ),
                        ))
                : AnimatedBuilder(
                    animation: _controller,
                    builder: (context, child) => Transform.scale(
                      scaleX: _currentDeterminate.clamp(0.0, 1.0),
                      alignment: AlignmentDirectional.centerStart,
                      child: child,
                    ),
                    child: SizedBox.expand(child: ColoredBox(color: fill)),
                  ),
          ),
        ),
      ),
    );
  }
}

/// Slim top notification bar tucked directly under the workspace header
/// (for OTA update notices and non-blocking workspace recovery banners).
class FolioTopBanner extends StatelessWidget {
  const FolioTopBanner({
    super.key,
    required this.visible,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.actionEnabled = true,
    this.actionPrimary = false,
    this.dismissLabel,
    this.onDismiss,
    this.accentColor,
    this.progress,
    this.reduceMotionOverride = false,
  });

  final bool visible;
  final BistreUiIcon icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool actionEnabled;
  final bool actionPrimary;
  final String? dismissLabel;
  final VoidCallback? onDismiss;
  final Color? accentColor;

  /// Optional bottom progress bar: `0.0..1.0` determinate, `< 0` indeterminate, `null` hidden.
  final double? progress;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = accentColor ?? theme.accentBrass;
    return DisclosureReveal(
      open: visible,
      reduceMotionOverride: reduceMotionOverride,
      child: Semantics(
        liveRegion: true,
        child: ColoredBox(
          color: theme.bgSurface,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 6, 12, 6),
                child: Row(
                  children: [
                    BistreIcon(icon, size: 15, color: accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child:
                          (actionLabel != null &&
                              (onAction != null || !actionEnabled))
                          ? LabelControlLayout(
                              gap: 10,
                              stackGap: 6,
                              minLabelWidth: 140,
                              label: InkText(
                                message,
                                role: InkTextRole.bodyCompact,
                                color: theme.inkPrimary,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              control: EngravedButton(
                                label: actionLabel!,
                                primary: actionPrimary,
                                compact: true,
                                onPressed: actionEnabled ? onAction : null,
                              ),
                            )
                          : InkText(
                              message,
                              role: InkTextRole.bodyCompact,
                              color: theme.inkPrimary,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                    ),
                    if (onDismiss != null) ...[
                      const SizedBox(width: 6),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: dismissLabel ?? message,
                        onPressed: onDismiss,
                      ),
                    ],
                  ],
                ),
              ),
              if (progress != null)
                FolioProgressBar(
                  progress: progress,
                  color: accent,
                  reduceMotionOverride: reduceMotionOverride,
                )
              else
                const FolioDivider(),
            ],
          ),
        ),
      ),
    );
  }
}
