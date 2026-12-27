import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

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
              canvas.drawCircle(
                center,
                maxR * (0.92 + 0.34 * t),
                Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 1.0
                  ..color = c.withValues(alpha: c.a * (0.34 * (1.0 - t))),
              );
            }
            final radius = maxR * (reduced ? 0.92 : 0.80 + 0.20 * t);
            canvas.drawCircle(
              center,
              radius,
              Paint()
                ..color = c.withValues(
                  alpha: c.a * (reduced ? 1.0 : 0.48 + 0.52 * t),
                ),
            );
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
        size: const Size(2.5, 15),
        painter: _AnimatedColorPainter(
          animation: _curved,
          color: theme.accentWax,
          repaintKey: reduced,
          paintFrame: (canvas, size, t, c) {
            final breath = reduced ? 1.0 : t.clamp(0.0, 1.0);
            final h = size.height * (reduced ? 1.0 : 0.88 + 0.12 * breath);
            final top = (size.height - h) * 0.5;
            final nibRect = Rect.fromLTWH(0, top, size.width, h);
            canvas.drawRRect(
              RRect.fromRectAndRadius(nibRect, const Radius.circular(1.25)),
              Paint()
                ..color = c.withValues(
                  alpha: c.a * (reduced ? 1.0 : 0.34 + 0.66 * breath),
                ),
            );
          },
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
    this.borderless = false,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final double? progress;
  final Color? color;
  final double height;
  final bool borderless;
  final bool reduceMotionOverride;
  final String? semanticsLabel;

  @override
  State<FolioProgressBar> createState() => _FolioProgressBarState();
}

class _FolioProgressBarState extends State<FolioProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.progressIndeterminate,
    value: 1,
  );
  late double _from = _isIndeterminate ? 0.0 : widget.progress!.clamp(0.0, 1.0),
      _to = _from;
  bool _reduceMotion = false;

  bool get _isIndeterminate => widget.progress == null || widget.progress! < 0;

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
    _controller.dispose();
    super.dispose();
  }

  void _paintBar(Canvas canvas, Size size, double t, Color c, bool isRtl) {
    final double barW, left;
    if (_isIndeterminate) {
      barW = size.width * (_reduceMotion ? 0.35 : 0.30);
      final x = _reduceMotion
          ? (size.width - barW) * 0.5
          : -barW + (size.width + barW) * t;
      left = !_reduceMotion && isRtl ? size.width - barW - x : x;
    } else {
      final frac = (_from + (_to - _from) * BistreMotion.easeOut.transform(t))
          .clamp(0.0, 1.0);
      barW = size.width * frac;
      left = isRtl ? size.width - barW : 0.0;
    }
    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..drawRect(Rect.fromLTWH(left, 0, barW, size.height), Paint()..color = c)
      ..restore();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final key = (_isIndeterminate, _reduceMotion, isRtl, _from, _to);
    final pct = _isIndeterminate
        ? null
        : '${(widget.progress!.clamp(0.0, 1.0) * 100).round()}%';
    return Semantics(
      label: widget.semanticsLabel,
      value: pct,
      child: SizedBox(
        height: widget.height,
        child: widget.borderless && !theme.reducedEffects
            ? ColoredBox(
                color: theme.borderHairline,
                child: RepaintBoundary(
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
                ),
              )
            : bistrePanel(
                theme.bgSurface,
                border: theme.borderControl,
                radius: BorderRadius.zero,
                child: RepaintBoundary(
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
                ),
              ),
      ),
    );
  }
}

/// Calm GPU-composited loading shimmer bars (zero `saveLayer`, `size.isFinite` guarded).
/// Freezes cleanly to static warm editorial tonal bars under `reducedEffects` or `disableAnimations`.
class FolioLoadingShimmer extends StatefulWidget {
  const FolioLoadingShimmer({
    super.key,
    this.lines = 3,
    this.reduceMotionOverride = false,
  });

  final int lines;
  final bool reduceMotionOverride;

  @override
  State<FolioLoadingShimmer> createState() => _FolioLoadingShimmerState();
}

class _FolioLoadingShimmerState extends State<FolioLoadingShimmer>
    with SingleTickerProviderStateMixin, _RepeatingMotionMixin {
  @override
  bool get repeatReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Duration get repeatPeriod => BistreMotion.progressIndeterminate;

  @override
  double get repeatLowerBound => 0.0;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final lineCount = widget.lines.clamp(1, 5);
    const barH = 10.0;
    const gap = 10.0;
    final totalH = lineCount * barH + (lineCount - 1) * gap;
    final baseColor = theme.inkMuted.withValues(
      alpha: theme.isDark ? 0.14 : 0.10,
    );
    final highlightColor = theme.accentBrass.withValues(
      alpha: theme.isDark ? 0.22 : 0.16,
    );
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: SizedBox(
          width: double.infinity,
          height: totalH,
          child: CustomPaint(
            painter: _ShimmerLinesPainter(
              animation: _controller,
              lineCount: lineCount,
              barHeight: barH,
              gap: gap,
              baseColor: baseColor,
              highlightColor: highlightColor,
              reduced: reduced,
              isRtl: isRtl,
            ),
          ),
        ),
      ),
    );
  }
}

class _ShimmerLinesPainter extends CustomPainter {
  _ShimmerLinesPainter({
    required this.animation,
    required this.lineCount,
    required this.barHeight,
    required this.gap,
    required this.baseColor,
    required this.highlightColor,
    required this.reduced,
    required this.isRtl,
  }) : super(repaint: animation);

  static const List<double> _widthFractions = <double>[
    0.72,
    0.94,
    0.58,
    0.84,
    0.46,
  ];

  final Animation<double> animation;
  final int lineCount;
  final double barHeight, gap;
  final Color baseColor, highlightColor;
  final bool reduced, isRtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final t = reduced ? 0.5 : animation.value.clamp(0.0, 1.0);
    final basePaint = Paint()..color = baseColor;
    final pulse = reduced ? 0.0 : (0.5 - (t - 0.5).abs()) * 2.0;
    final glowPaint = Paint()
      ..color = highlightColor.withValues(alpha: highlightColor.a * pulse);
    for (var i = 0; i < lineCount; i++) {
      final w = size.width * _widthFractions[i % _widthFractions.length];
      final y = i * (barHeight + gap);
      final left = isRtl ? size.width - w : 0.0;
      final rrect = RRect.fromRectAndRadius(
        Rect.fromLTWH(left, y, w, barHeight),
        const Radius.circular(5),
      );
      canvas.drawRRect(rrect, basePaint);
      if (!reduced && pulse > 0.001) {
        canvas.drawRRect(rrect, glowPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_ShimmerLinesPainter oldDelegate) =>
      oldDelegate.lineCount != lineCount ||
      oldDelegate.baseColor != baseColor ||
      oldDelegate.highlightColor != highlightColor ||
      oldDelegate.reduced != reduced ||
      oldDelegate.isRtl != isRtl;
}
