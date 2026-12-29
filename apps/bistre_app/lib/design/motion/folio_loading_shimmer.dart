import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Structural rhythm preset for [FolioLoadingShimmer].
enum FolioSkeletonVariant {
  /// Prose/document rhythm anchored by a quiet start-edge rubric hairline.
  prose,

  /// Hairline-separated list rows with leading glyph stub, title bar, and quiet metadata bar.
  listRows,

  /// Search-hit skeleton rhythm with eyebrow, two snippet bars, and hairline row dividers.
  searchHits,

  /// Compact inline workbench section skeleton (2 tight rows with start rubric hairline).
  compactSection,
}

/// Calm GPU-composited loading skeleton (zero `saveLayer`, `size.isFinite` guarded).
///
/// Suppresses skeleton rendering until [revealDelay] (`1.0 s` default) elapses so fast loads
/// never flash a skeleton. Drives a warm-ink directional VSYNC sweep across skeleton bars and
/// cleanly freezes to static warm tonal bars under `reducedEffects` or `MediaQuery.disableAnimations`.
class FolioLoadingShimmer extends StatefulWidget {
  const FolioLoadingShimmer({
    super.key,
    this.lines = 3,
    this.variant = FolioSkeletonVariant.prose,
    this.reduceMotionOverride = false,
    this.revealDelay = BistreMotion.loadingRevealDelay,
  });

  final int lines;
  final FolioSkeletonVariant variant;
  final bool reduceMotionOverride;
  final Duration revealDelay;

  @override
  State<FolioLoadingShimmer> createState() => _FolioLoadingShimmerState();
}

class _FolioLoadingShimmerState extends State<FolioLoadingShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.progressIndeterminate,
  );
  Timer? _revealTimer;
  bool _revealed = false;

  @override
  void initState() {
    super.initState();
    _scheduleReveal();
  }

  void _scheduleReveal() {
    _revealTimer?.cancel();
    _revealTimer = null;
    if (widget.revealDelay <= Duration.zero) {
      _revealed = true;
      return;
    }
    _revealed = false;
    _revealTimer = Timer(widget.revealDelay, () {
      _revealTimer = null;
      if (!mounted) return;
      setState(() => _revealed = true);
      _syncMotion();
    });
  }

  void _syncMotion() {
    if (!_revealed) {
      if (_controller.isAnimating) _controller.stop();
      return;
    }
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _controller
        ..stop()
        ..value = 1.0;
    } else if (!_controller.isAnimating) {
      _controller.repeat().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant FolioLoadingShimmer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revealDelay != widget.revealDelay) {
      _scheduleReveal();
    }
    _syncMotion();
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    _revealTimer = null;
    _controller.dispose();
    super.dispose();
  }

  double _totalHeight(int count) => switch (widget.variant) {
    FolioSkeletonVariant.prose => count * 10.0 + (count - 1) * 10.0 + 4.0,
    FolioSkeletonVariant.listRows => count * 38.0 + (count - 1) * 9.0,
    FolioSkeletonVariant.searchHits => count * 52.0 + (count - 1) * 11.0,
    FolioSkeletonVariant.compactSection => count * 22.0 + (count - 1) * 8.0,
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final count = widget.lines.clamp(1, 5);
    if (!_revealed) {
      return ExcludeSemantics(
        child: RepaintBoundary(
          child: SizedBox(width: double.infinity, height: _totalHeight(count)),
        ),
      );
    }
    final baseColor = theme.reducedEffects
        ? theme.borderControl.withValues(alpha: theme.isDark ? 0.34 : 0.24)
        : theme.inkMuted.withValues(alpha: theme.isDark ? 0.14 : 0.105);
    final secondaryColor = theme.reducedEffects
        ? theme.borderControl.withValues(alpha: theme.isDark ? 0.22 : 0.16)
        : theme.inkMuted.withValues(alpha: theme.isDark ? 0.085 : 0.065);
    final sweepColor = theme.accentBrass.withValues(
      alpha: theme.isDark ? 0.16 : 0.12,
    );
    final hairlineColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return ExcludeSemantics(
      child: RepaintBoundary(
        child: SizedBox(
          width: double.infinity,
          height: _totalHeight(count),
          child: CustomPaint(
            painter: _FolioSkeletonPainter(
              animation: _controller,
              variant: widget.variant,
              count: count,
              baseColor: baseColor,
              secondaryColor: secondaryColor,
              sweepColor: sweepColor,
              hairlineColor: hairlineColor,
              reduced: reduced,
              isRtl: isRtl,
            ),
          ),
        ),
      ),
    );
  }
}

class _FolioSkeletonPainter extends CustomPainter {
  _FolioSkeletonPainter({
    required this.animation,
    required this.variant,
    required this.count,
    required this.baseColor,
    required this.secondaryColor,
    required this.sweepColor,
    required this.hairlineColor,
    required this.reduced,
    required this.isRtl,
  }) : super(repaint: animation);

  static const List<double> _primaryWidths = <double>[
    0.72,
    0.92,
    0.60,
    0.84,
    0.50,
  ];
  static const List<double> _secondaryWidths = <double>[
    0.44,
    0.58,
    0.38,
    0.52,
    0.42,
  ];

  static final Paint _basePaint = Paint();
  static final Paint _subPaint = Paint();
  static final Paint _linePaint = Paint();
  static final Paint _sweepPaintObj = Paint();

  final Animation<double> animation;
  final FolioSkeletonVariant variant;
  final int count;
  final Color baseColor, secondaryColor, sweepColor, hairlineColor;
  final bool reduced, isRtl;

  Paint _sweepPaint(double width) {
    final t = animation.value.clamp(0.0, 1.0);
    final band = (width * 0.34).clamp(48.0, 180.0);
    final travel = width + band * 2;
    final center = isRtl ? width + band - travel * t : -band + travel * t;
    final clear = sweepColor.withValues(alpha: 0);
    return _sweepPaintObj
      ..shader = ui.Gradient.linear(
        Offset(center - band, 0),
        Offset(center + band, 0),
        <Color>[clear, sweepColor, clear],
        const <double>[0.0, 0.5, 1.0],
      );
  }

  void _drawBar(
    Canvas canvas,
    double width,
    double startX,
    double y,
    double barW,
    double barH,
    Paint fill,
    Paint? sweep,
  ) {
    if (barW <= 0) return;
    final left = isRtl ? width - startX - barW : startX;
    final rrect = RRect.fromRectAndRadius(
      Rect.fromLTWH(left, y, barW, barH),
      Radius.circular(barH * 0.45),
    );
    canvas.drawRRect(rrect, fill);
    if (sweep != null) canvas.drawRRect(rrect, sweep);
  }

  void _drawHairline(Canvas canvas, double width, double y, Paint linePaint) {
    canvas.drawRect(Rect.fromLTWH(0, y, width, 1.0), linePaint);
  }

  void _drawStartRail(Canvas canvas, Size size, Paint linePaint) {
    const railWidth = 2.5;
    final x = isRtl ? size.width - railWidth : 0.0;
    canvas.drawRect(Rect.fromLTWH(x, 0, railWidth, size.height), linePaint);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final basePaint = _basePaint..color = baseColor;
    final subPaint = _subPaint..color = secondaryColor;
    final linePaint = _linePaint..color = hairlineColor;
    final sweep = reduced ? null : _sweepPaint(size.width);

    switch (variant) {
      case FolioSkeletonVariant.prose:
        _drawStartRail(canvas, size, linePaint);
        final avail = (size.width - 12.0).clamp(0.0, size.width);
        for (var i = 0; i < count; i++) {
          final w = avail * _primaryWidths[i % _primaryWidths.length];
          _drawBar(
            canvas,
            size.width,
            12.0,
            2.0 + i * 20.0,
            w,
            10.0,
            i == 0 ? basePaint : subPaint,
            sweep,
          );
        }
      case FolioSkeletonVariant.listRows:
        final avail = (size.width - 22.0).clamp(0.0, size.width);
        for (var i = 0; i < count; i++) {
          final y = i * 47.0;
          if (i > 0) _drawHairline(canvas, size.width, y - 5.0, linePaint);
          _drawBar(canvas, size.width, 0, y + 6.0, 12.0, 12.0, subPaint, sweep);
          _drawBar(
            canvas,
            size.width,
            22.0,
            y + 5.0,
            avail * _primaryWidths[i % _primaryWidths.length],
            10.0,
            basePaint,
            sweep,
          );
          _drawBar(
            canvas,
            size.width,
            22.0,
            y + 22.0,
            avail * _secondaryWidths[i % _secondaryWidths.length],
            8.0,
            subPaint,
            sweep,
          );
        }
      case FolioSkeletonVariant.searchHits:
        for (var i = 0; i < count; i++) {
          final y = i * 63.0;
          if (i > 0) _drawHairline(canvas, size.width, y - 6.0, linePaint);
          _drawBar(
            canvas,
            size.width,
            0,
            y + 4.0,
            size.width * 0.28,
            8.0,
            subPaint,
            sweep,
          );
          _drawBar(
            canvas,
            size.width,
            0,
            y + 20.0,
            size.width * _primaryWidths[i % _primaryWidths.length],
            10.0,
            basePaint,
            sweep,
          );
          _drawBar(
            canvas,
            size.width,
            0,
            y + 38.0,
            size.width * _secondaryWidths[i % _secondaryWidths.length],
            8.0,
            subPaint,
            sweep,
          );
        }
      case FolioSkeletonVariant.compactSection:
        _drawStartRail(canvas, size, linePaint);
        final avail = (size.width - 10.0).clamp(0.0, size.width);
        for (var i = 0; i < count; i++) {
          final y = i * 30.0;
          _drawBar(
            canvas,
            size.width,
            10.0,
            y + 2.0,
            avail * _primaryWidths[i % _primaryWidths.length],
            9.0,
            basePaint,
            sweep,
          );
          _drawBar(
            canvas,
            size.width,
            10.0,
            y + 15.0,
            avail * _secondaryWidths[i % _secondaryWidths.length],
            6.5,
            subPaint,
            sweep,
          );
        }
    }
  }

  @override
  bool shouldRepaint(_FolioSkeletonPainter oldDelegate) =>
      oldDelegate.variant != variant ||
      oldDelegate.count != count ||
      oldDelegate.baseColor != baseColor ||
      oldDelegate.secondaryColor != secondaryColor ||
      oldDelegate.sweepColor != sweepColor ||
      oldDelegate.hairlineColor != hairlineColor ||
      oldDelegate.reduced != reduced ||
      oldDelegate.isRtl != isRtl;
}
