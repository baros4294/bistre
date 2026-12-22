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
    _syncMotion();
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
    final scaler = MediaQuery.textScalerOf(context);
    final count = widget.rowCount.clamp(1, 8);
    final primaryH = scaler.scale(14.0);
    final secondaryH = scaler.scale(10.0);
    final isCards = widget.style == FolioSkeletonStyle.cards;
    final rowH =
        primaryH +
        BistreSpacing.s8 +
        secondaryH +
        (isCards ? BistreSpacing.s12 : 14.0) * 2;
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: SizedBox(
          width: double.infinity,
          height: count * rowH + (count - 1) * (isCards ? BistreSpacing.s8 : 1),
          child: CustomPaint(
            painter: _FolioSkeletonPainter(_controller, (
              theme: BistreTheme.of(context),
              reduce: _reduceMotion,
              count: count,
              cards: isCards,
              rtl: Directionality.of(context) == TextDirection.rtl,
              primaryH: primaryH,
              secondaryH: secondaryH,
            )),
          ),
        ),
      ),
    );
  }
}

typedef _SkeletonCfg = ({
  BistreThemeData theme,
  bool reduce,
  int count,
  bool cards,
  bool rtl,
  double primaryH,
  double secondaryH,
});

class _FolioSkeletonPainter extends CustomPainter {
  _FolioSkeletonPainter(this.animation, this.cfg) : super(repaint: animation);

  static const _kSpecs = <(double, double, double)>[
    (0.44, 0.28, 56),
    (0.36, 0.24, 48),
    (0.48, 0.32, 56),
  ];

  final Animation<double> animation;
  final _SkeletonCfg cfg;

  static void _drawBar(Canvas c, Rect r, Paint p) {
    if (r.width <= 0 || r.height <= 0) return;
    c.drawRRect(RRect.fromRectAndRadius(r, const Radius.circular(6)), p);
  }

  void _paintChrome(Canvas c, double w, double y, double rowH, int i) {
    final theme = cfg.theme;
    if (!cfg.cards) {
      if (i > 0)
        c.drawRect(
          Rect.fromLTWH(0, y - 1, w, 1),
          Paint()..color = theme.borderHairline,
        );
      return;
    }
    final r = RRect.fromRectAndRadius(
      Rect.fromLTWH(0.5, y + 0.5, (w - 1).clamp(0, double.infinity), rowH - 1),
      const Radius.circular(8),
    );
    c
      ..drawRRect(r, Paint()..color = theme.bgElevated)
      ..drawRRect(
        r,
        Paint()
          ..color = theme.borderHairline
          ..style = PaintingStyle.stroke,
      );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final (:theme, :reduce, :count, :cards, :rtl, :primaryH, :secondaryH) = cfg;
    final alpha = reduce
        ? 1.0
        : 1.0 - 0.45 * Curves.easeInOut.transform(animation.value);
    final pBase = BistreHsv.lerpColor(
      theme.bgSurface,
      theme.borderControl,
      0.42,
    );
    final pPaint = Paint()..color = pBase.withValues(alpha: pBase.a * alpha);
    final sPaint = Paint()
      ..color = theme.bgSurface.withValues(alpha: theme.bgSurface.a * alpha);
    final padH = cards ? BistreSpacing.s12 : BistreSpacing.s16;
    final padV = cards ? BistreSpacing.s12 : 14.0;
    final contentH = primaryH + BistreSpacing.s8 + secondaryH;
    final rowH = contentH + padV * 2;
    final step = rowH + (cards ? BistreSpacing.s8 : 1.0);
    final innerW = (size.width - padH * 2).clamp(0.0, double.infinity);

    for (var i = 0; i < count; i++) {
      final y = i * step;
      _paintChrome(canvas, size.width, y, rowH, i);
      final (pFrac, sFrac, trail) = _kSpecs[i % _kSpecs.length];
      final span = cards
          ? innerW
          : (innerW - trail - BistreSpacing.s16).clamp(0.0, double.infinity);
      final pW = span * pFrac, sW = span * sFrac, pTop = y + padV;
      _drawBar(
        canvas,
        Rect.fromLTWH(rtl ? size.width - padH - pW : padH, pTop, pW, primaryH),
        pPaint,
      );
      _drawBar(
        canvas,
        Rect.fromLTWH(
          rtl ? size.width - padH - sW : padH,
          pTop + primaryH + BistreSpacing.s8,
          sW,
          secondaryH,
        ),
        sPaint,
      );
      if (!cards) {
        final tW = trail.clamp(0.0, innerW);
        _drawBar(
          canvas,
          Rect.fromLTWH(
            rtl ? padH : size.width - padH - tW,
            pTop + (contentH - primaryH) * 0.5,
            tW,
            primaryH,
          ),
          pPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_FolioSkeletonPainter old) =>
      old.animation != animation || old.cfg != cfg;
}
