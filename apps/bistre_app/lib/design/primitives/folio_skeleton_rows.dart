import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Visual cadence for [FolioSkeletonRows] so placeholder geometry matches settled rows.
enum FolioSkeletonStyle {
  /// Borderless setting rows separated by hairline dividers (e.g. Spend breakdown).
  listRows,

  /// Elevated parchment cards separated by vertical spacing (e.g. Studio files, search hits).
  cards,
}

/// Calm parchment skeleton placeholder rows that pulse gently during initial async loads
/// and stop shimmer motion immediately when Reduce motion is active.
///
/// Paints directly onto a [RepaintBoundary]-isolated leaf [CustomPaint] canvas without
/// rebuilding the widget tree on vsync frames, scaling bar heights with [MediaQuery.textScalerOf].
class FolioSkeletonRows extends StatefulWidget {
  const FolioSkeletonRows({
    super.key,
    this.rowCount = 3,
    this.style = FolioSkeletonStyle.listRows,
    this.reduceMotionOverride = false,
  });

  final int rowCount;
  final FolioSkeletonStyle style;
  final bool reduceMotionOverride;

  @override
  State<FolioSkeletonRows> createState() => _FolioSkeletonRowsState();
}

class _FolioSkeletonRowsState extends State<FolioSkeletonRows>
    with SingleTickerProviderStateMixin {
  static const Duration _kPulseDuration = Duration(milliseconds: 900);

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _kPulseDuration,
    value: 0,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant FolioSkeletonRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  void _syncMotion() {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (_reduceMotion) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0;
    } else if (!_controller.isAnimating) {
      unawaited(_controller.repeat(reverse: true));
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
    final scaler = MediaQuery.textScalerOf(context);
    final count = widget.rowCount.clamp(1, 8);
    final primaryHeight = scaler.scale(14.0);
    final secondaryHeight = scaler.scale(10.0);
    final isCards = widget.style == FolioSkeletonStyle.cards;
    final padV = isCards ? BistreSpacing.s12 : 14.0;
    final gap = isCards ? BistreSpacing.s8 : 1.0;
    final rowHeight =
        primaryHeight + BistreSpacing.s8 + secondaryHeight + padV * 2;
    final totalHeight = count * rowHeight + (count - 1) * gap;
    final primaryColor = BistreHsv.lerpColor(
      theme.bgSurface,
      theme.borderControl,
      0.42,
    );

    return ExcludeSemantics(
      child: RepaintBoundary(
        child: SizedBox(
          width: double.infinity,
          height: totalHeight,
          child: CustomPaint(
            painter: _FolioSkeletonPainter(
              animation: _controller,
              reduceMotion: _reduceMotion,
              rowCount: count,
              style: widget.style,
              isRtl: Directionality.of(context) == TextDirection.rtl,
              primaryHeight: primaryHeight,
              secondaryHeight: secondaryHeight,
              primaryColor: primaryColor,
              secondaryColor: theme.bgSurface,
              cardFillColor: theme.bgElevated,
              borderColor: theme.borderHairline,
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
    required this.reduceMotion,
    required this.rowCount,
    required this.style,
    required this.isRtl,
    required this.primaryHeight,
    required this.secondaryHeight,
    required this.primaryColor,
    required this.secondaryColor,
    required this.cardFillColor,
    required this.borderColor,
  }) : super(repaint: animation);

  static const List<({double primary, double secondary, double trailing})>
  _kRowSpecs = <({double primary, double secondary, double trailing})>[
    (primary: 0.44, secondary: 0.28, trailing: 56),
    (primary: 0.36, secondary: 0.24, trailing: 48),
    (primary: 0.48, secondary: 0.32, trailing: 56),
  ];

  final Animation<double> animation;
  final bool reduceMotion, isRtl;
  final int rowCount;
  final FolioSkeletonStyle style;
  final double primaryHeight, secondaryHeight;
  final Color primaryColor, secondaryColor, cardFillColor, borderColor;

  void _drawBar(
    Canvas canvas,
    double left,
    double top,
    double width,
    double height,
    Paint paint,
  ) {
    if (width <= 0 || height <= 0) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left, top, width, height),
        const Radius.circular(6),
      ),
      paint,
    );
  }

  void _paintRow(
    Canvas canvas,
    Size size, {
    required int index,
    required double y,
    required double rowHeight,
    required bool isCards,
    required Paint primaryPaint,
    required Paint secondaryPaint,
    required Paint borderPaint,
    required Paint cardFillPaint,
    required Paint cardStrokePaint,
  }) {
    if (index > 0 && !isCards) {
      canvas.drawRect(Rect.fromLTWH(0, y - 1.0, size.width, 1.0), borderPaint);
    }
    if (isCards) {
      final rrect = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          0.5,
          y + 0.5,
          (size.width - 1.0).clamp(0.0, double.infinity),
          rowHeight - 1.0,
        ),
        const Radius.circular(8),
      );
      canvas.drawRRect(rrect, cardFillPaint);
      canvas.drawRRect(rrect, cardStrokePaint);
    }
    final padH = isCards ? BistreSpacing.s12 : BistreSpacing.s16;
    final padV = isCards ? BistreSpacing.s12 : 14.0;
    final contentHeight = primaryHeight + BistreSpacing.s8 + secondaryHeight;
    final spec = _kRowSpecs[index % _kRowSpecs.length];
    final innerWidth = (size.width - padH * 2).clamp(0.0, double.infinity);
    final leadingSpan = isCards
        ? innerWidth
        : (innerWidth - spec.trailing - BistreSpacing.s16).clamp(
            0.0,
            double.infinity,
          );
    final pW = leadingSpan * spec.primary;
    final sW = leadingSpan * spec.secondary;
    final pTop = y + padV;
    final sTop = pTop + primaryHeight + BistreSpacing.s8;
    _drawBar(
      canvas,
      isRtl ? size.width - padH - pW : padH,
      pTop,
      pW,
      primaryHeight,
      primaryPaint,
    );
    _drawBar(
      canvas,
      isRtl ? size.width - padH - sW : padH,
      sTop,
      sW,
      secondaryHeight,
      secondaryPaint,
    );
    if (!isCards) {
      final tW = spec.trailing.clamp(0.0, innerWidth);
      final tTop = y + padV + (contentHeight - primaryHeight) * 0.5;
      _drawBar(
        canvas,
        isRtl ? padH : size.width - padH - tW,
        tTop,
        tW,
        primaryHeight,
        primaryPaint,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final opacity = reduceMotion
        ? 1.0
        : 1.0 - (0.45 * Curves.easeInOut.transform(animation.value));
    final primaryPaint = Paint()
      ..color = primaryColor.withValues(alpha: primaryColor.a * opacity);
    final secondaryPaint = Paint()
      ..color = secondaryColor.withValues(alpha: secondaryColor.a * opacity);
    final isCards = style == FolioSkeletonStyle.cards;
    final padV = isCards ? BistreSpacing.s12 : 14.0;
    final rowHeight =
        primaryHeight + BistreSpacing.s8 + secondaryHeight + padV * 2;
    final step = rowHeight + (isCards ? BistreSpacing.s8 : 1.0);
    final borderPaint = Paint()..color = borderColor;
    final cardFillPaint = Paint()..color = cardFillColor;
    final cardStrokePaint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    for (var i = 0; i < rowCount; i++) {
      _paintRow(
        canvas,
        size,
        index: i,
        y: i * step,
        rowHeight: rowHeight,
        isCards: isCards,
        primaryPaint: primaryPaint,
        secondaryPaint: secondaryPaint,
        borderPaint: borderPaint,
        cardFillPaint: cardFillPaint,
        cardStrokePaint: cardStrokePaint,
      );
    }
  }

  @override
  bool shouldRepaint(_FolioSkeletonPainter oldDelegate) =>
      oldDelegate.animation != animation ||
      oldDelegate.reduceMotion != reduceMotion ||
      oldDelegate.rowCount != rowCount ||
      oldDelegate.style != style ||
      oldDelegate.isRtl != isRtl ||
      oldDelegate.primaryHeight != primaryHeight ||
      oldDelegate.secondaryHeight != secondaryHeight ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.secondaryColor != secondaryColor ||
      oldDelegate.cardFillColor != cardFillColor ||
      oldDelegate.borderColor != borderColor;
}
