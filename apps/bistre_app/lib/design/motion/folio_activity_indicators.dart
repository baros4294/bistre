import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

export 'folio_loading_shimmer.dart'
    show FolioLoadingShimmer, FolioSkeletonVariant;

/// Calm pulsing activity dot (750 ms loop).
/// Static under Reduce motion; paints direct alpha and radius in a leaf painter (zero `saveLayer`).
class StreamingPulseDot extends StatefulWidget {
  const StreamingPulseDot({
    super.key,
    this.color,
    this.size = 7,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final Color? color;
  final double size;
  final bool reduceMotionOverride;
  final String? semanticsLabel;

  @override
  State<StreamingPulseDot> createState() => _StreamingPulseDotState();
}

mixin _RepeatingMotionMixin<T extends StatefulWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  bool get repeatReduceMotionOverride;
  Duration get repeatPeriod;
  double get repeatLowerBound => 0.0;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: repeatPeriod,
    lowerBound: repeatLowerBound,
  );

  void _syncRepeatMotion() {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: repeatReduceMotionOverride,
    )) {
      _controller
        ..stop()
        ..value = 1.0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true).ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncRepeatMotion();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRepeatMotion();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

class _StreamingPulseDotState extends State<StreamingPulseDot>
    with SingleTickerProviderStateMixin, _RepeatingMotionMixin {
  static final Paint _pulseFillPaint = Paint();
  static final Paint _pulseStrokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0;

  late final Animation<double> _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeInOutSine,
  );

  @override
  bool get repeatReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Duration get repeatPeriod => BistreMotion.pulsePeriod;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final color = widget.color ?? theme.accentBrass;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final dot = RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _AnimatedColorPainter(
          animation: _curved,
          color: color,
          repaintKey: reduced,
          paintFrame: (canvas, size, t, c) {
            final center = size.center(Offset.zero);
            final maxR = size.shortestSide * 0.5;
            if (!reduced) {
              // Dual staggered concentric wax-seal ripples around the bronze core.
              final t2 = (t + 0.45) % 1.0;
              _pulseStrokePaint.color = c.withValues(
                alpha: c.a * (0.38 * (1.0 - t)),
              );
              canvas.drawCircle(
                center,
                maxR * (0.94 + 0.52 * t),
                _pulseStrokePaint,
              );
              _pulseStrokePaint.color = c.withValues(
                alpha: c.a * (0.24 * (1.0 - t2)),
              );
              canvas.drawCircle(
                center,
                maxR * (0.94 + 0.52 * t2),
                _pulseStrokePaint,
              );
            }
            final radius = maxR * (reduced ? 0.92 : 0.78 + 0.22 * t);
            _pulseFillPaint.color = c.withValues(
              alpha: c.a * (reduced ? 1.0 : 0.56 + 0.44 * t),
            );
            canvas.drawCircle(center, radius, _pulseFillPaint);
          },
        ),
      ),
    );
    final label = widget.semanticsLabel;
    if (label != null && label.isNotEmpty) {
      return Semantics(label: label, child: dot);
    }
    return ExcludeSemantics(child: dot);
  }
}

class _AnimatedColorPainter extends CustomPainter {
  _AnimatedColorPainter({
    required this.animation,
    required this.color,
    required this.paintFrame,
    this.repaintKey,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color color;
  final void Function(Canvas, Size, double, Color) paintFrame;
  final Object? repaintKey;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    paintFrame(canvas, size, animation.value, color);
  }

  @override
  bool shouldRepaint(_AnimatedColorPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.animation != animation ||
      oldDelegate.repaintKey != repaintKey;
}

/// Calm breathing ink-nib cursor painted with direct color alpha (zero `saveLayer`) while streaming.
class FolioStreamingCursor extends StatefulWidget {
  const FolioStreamingCursor({super.key, this.reduceMotionOverride = false});

  final bool reduceMotionOverride;

  @override
  State<FolioStreamingCursor> createState() => _FolioStreamingCursorState();
}

class _FolioStreamingCursorState extends State<FolioStreamingCursor>
    with SingleTickerProviderStateMixin, _RepeatingMotionMixin {
  static final Paint _cursorPaint = Paint();

  late final Animation<double> _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeInOutSine,
  );

  @override
  bool get repeatReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Duration get repeatPeriod => BistreMotion.cursorPeriod;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    return RepaintBoundary(
      child: CustomPaint(
        size: const Size(3.0, 15),
        painter: _AnimatedColorPainter(
          animation: _curved,
          color: theme.accentWax,
          repaintKey: reduced,
          paintFrame: (canvas, size, t, c) {
            final breath = reduced ? 1.0 : t.clamp(0.0, 1.0);
            final h = size.height * (reduced ? 1.0 : 0.88 + 0.12 * breath);
            final top = (size.height - h) * 0.5;
            final cx = size.width * 0.5;
            // Sculpted tapered calligraphy ink-nib with warm breathing aura.
            final nibPath = Path()
              ..moveTo(cx, top)
              ..lineTo(size.width * 0.92, top + h * 0.28)
              ..lineTo(size.width * 0.84, top + h * 0.86)
              ..lineTo(cx, top + h)
              ..lineTo(size.width * 0.16, top + h * 0.86)
              ..lineTo(size.width * 0.08, top + h * 0.28)
              ..close();
            if (!reduced) {
              canvas.drawPath(
                nibPath,
                Paint()
                  ..color = c.withValues(alpha: c.a * (0.28 * breath))
                  ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
              );
            }
            _cursorPaint.color = c.withValues(
              alpha: c.a * (reduced ? 1.0 : 0.44 + 0.56 * breath),
            );
            canvas.drawPath(nibPath, _cursorPaint);
          },
        ),
      ),
    );
  }
}

/// Vsync-driven determinate or indeterminate hairline progress bar.
/// Pass [progress] in `0.0..1.0` for determinate progress, or `null` / `< 0` for indeterminate.
/// Suppresses indeterminate progress bars until [revealDelay] (`1.0 s` default) elapses so
/// fast operations never flash a loading bar. Snaps cleanly under Reduce motion.
class FolioProgressBar extends StatefulWidget {
  const FolioProgressBar({
    super.key,
    required this.progress,
    this.color,
    this.height = 2.5,
    this.borderless = false,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
    this.revealDelay = BistreMotion.loadingRevealDelay,
  });

  final double? progress;
  final Color? color;
  final double height;
  final bool borderless;
  final bool reduceMotionOverride;
  final String? semanticsLabel;
  final Duration revealDelay;

  @override
  State<FolioProgressBar> createState() => _FolioProgressBarState();
}

class _FolioProgressBarState extends State<FolioProgressBar>
    with SingleTickerProviderStateMixin {
  static final Paint _barPaint = Paint();

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.progressIndeterminate,
    value: 1,
  );
  late double _from = _isIndeterminate ? 0.0 : widget.progress!.clamp(0.0, 1.0),
      _to = _from;
  bool _reduceMotion = false;
  Timer? _revealTimer;
  bool _indeterminateRevealed = false;

  bool get _isIndeterminate => widget.progress == null || widget.progress! < 0;

  @override
  void initState() {
    super.initState();
    _syncIndeterminateReveal();
  }

  void _cancelRevealTimer() {
    _revealTimer?.cancel();
    _revealTimer = null;
  }

  void _syncIndeterminateReveal() {
    if (!_isIndeterminate) {
      _cancelRevealTimer();
      _indeterminateRevealed = true;
      return;
    }
    if (widget.revealDelay <= Duration.zero) {
      _cancelRevealTimer();
      _indeterminateRevealed = true;
      return;
    }
    if (_indeterminateRevealed || _revealTimer != null) return;
    _revealTimer = Timer(widget.revealDelay, () {
      _revealTimer = null;
      if (!mounted) return;
      setState(() => _indeterminateRevealed = true);
      _syncMotion(oldProgress: widget.progress);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion(oldProgress: widget.progress);
  }

  @override
  void didUpdateWidget(covariant FolioProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final wasIndeterminate =
        oldWidget.progress == null || oldWidget.progress! < 0;
    if (wasIndeterminate != _isIndeterminate ||
        oldWidget.revealDelay != widget.revealDelay) {
      _cancelRevealTimer();
      _indeterminateRevealed =
          !_isIndeterminate || widget.revealDelay <= Duration.zero;
      _syncIndeterminateReveal();
    }
    _syncMotion(oldProgress: oldWidget.progress);
  }

  void _syncMotion({required double? oldProgress}) {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (_isIndeterminate) {
      if (!_indeterminateRevealed || _reduceMotion) {
        if (_controller.isAnimating) _controller.stop();
      } else {
        _controller.duration = BistreMotion.progressIndeterminate;
        if (!_controller.isAnimating) unawaited(_controller.repeat());
      }
      return;
    }
    final target = widget.progress!.clamp(0.0, 1.0);
    if (_reduceMotion || oldProgress == null || oldProgress < 0) {
      _controller
        ..stop()
        ..value = 1;
      _from = _to = target;
      return;
    }
    if ((target - _to).abs() > 0.0001) {
      _from =
          _from +
          (_to - _from) * BistreMotion.easeOut.transform(_controller.value);
      _to = target;
      _controller.duration = BistreMotion.progressStep;
      unawaited(_controller.forward(from: 0));
    }
  }

  @override
  void dispose() {
    _cancelRevealTimer();
    _controller.dispose();
    super.dispose();
  }

  void _paintBar(Canvas canvas, Size size, double t, Color c, bool isRtl) {
    final double barW, left;
    if (_isIndeterminate) {
      final eased = Curves.easeInOutCubic.transform(t.clamp(0.0, 1.0));
      final breath = 0.24 + 0.14 * (1.0 - (2.0 * eased - 1.0).abs());
      barW = size.width * (_reduceMotion ? 0.34 : breath);
      final x = _reduceMotion
          ? (size.width - barW) * 0.5
          : -barW + (size.width + barW) * eased;
      left = !_reduceMotion && isRtl ? size.width - barW - x : x;
    } else {
      final frac = (_from + (_to - _from) * BistreMotion.easeOut.transform(t))
          .clamp(0.0, 1.0);
      barW = size.width * frac;
      left = isRtl ? size.width - barW : 0.0;
    }
    final radius = Radius.circular(size.height * 0.5);
    _barPaint.color = c;
    canvas
      ..save()
      ..clipRRect(RRect.fromRectAndRadius(Offset.zero & size, radius))
      ..drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, 0, barW, size.height),
          radius,
        ),
        _barPaint,
      )
      ..restore();
  }

  @override
  Widget build(BuildContext context) {
    if (_isIndeterminate && !_indeterminateRevealed) {
      return Semantics(
        label: widget.semanticsLabel,
        child: RepaintBoundary(
          child: SizedBox(width: double.infinity, height: widget.height),
        ),
      );
    }
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final key = (_isIndeterminate, _reduceMotion, isRtl, _from, _to);
    final pct = _isIndeterminate
        ? null
        : '${(widget.progress!.clamp(0.0, 1.0) * 100).round()}%';
    final trackColor = theme.reducedEffects
        ? theme.recessedSurfaceOn(theme.bgSurface)
        : theme.borderHairline;
    final bar = RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _AnimatedColorPainter(
          animation: _controller,
          color: widget.color ?? theme.accentBrass,
          repaintKey: key,
          paintFrame: (canvas, size, t, c) =>
              _paintBar(canvas, size, t, c, isRtl),
        ),
      ),
    );
    return Semantics(
      label: widget.semanticsLabel,
      value: pct,
      child: SizedBox(
        height: widget.height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: trackColor,
            border: !widget.borderless || theme.reducedEffects
                ? Border.all(
                    color: theme.borderControl,
                    width: theme.reducedEffects ? 1.0 : 0.5,
                  )
                : null,
            borderRadius: BorderRadius.circular(widget.height * 0.5),
          ),
          child: bar,
        ),
      ),
    );
  }
}
