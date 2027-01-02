import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import 'context_breakdown_popover.dart' show ContextGaugeSegment;

/// Semantic fill threshold tier shared between `ContextGaugeRing` and `ContextBreakdownPanel`.
enum ContextFillLevel { calm, caution, critical }

/// Computes normalized context fill fraction (`0.0..1.0`).
double contextGaugeFraction(int used, int? limit, {bool overLimit = false}) {
  if (overLimit) return 1.0;
  if (limit == null || limit <= 0) return 0.0;
  return (used / limit).clamp(0.0, 1.0);
}

/// Resolves the threshold tier for a normalized [fraction] (`0.0..1.0`) and [overLimit] flag.
ContextFillLevel contextFillLevelFor(
  double fraction, {
  bool overLimit = false,
}) {
  if (overLimit || fraction >= 0.90) return ContextFillLevel.critical;
  if (fraction >= 0.75) return ContextFillLevel.caution;
  return ContextFillLevel.calm;
}

/// Maps [ContextFillLevel] to WCAG AA semantic ink on elevated and composer surfaces.
Color contextThresholdInk(
  BistreThemeData theme,
  ContextFillLevel level, {
  required bool emphasized,
}) => switch (level) {
  ContextFillLevel.critical => theme.statusErr,
  ContextFillLevel.caution => theme.statusWarn,
  ContextFillLevel.calm => emphasized ? theme.inkSecondary : theme.inkMuted,
};

/// Pure geometry metrics for a single radial context gauge ring frame.
typedef ContextGaugeGeometry = ({
  Offset center,
  double radius,
  double trackStroke,
  double arcStroke,
  Rect arcRect,
});

/// Computes optical stroke weights and circle bounds for [size] and [activeProgress].
ContextGaugeGeometry? computeContextGaugeGeometry(
  Size size,
  double activeProgress,
) {
  if (!size.isFinite || size.isEmpty) return null;
  final side = size.shortestSide;
  final active = activeProgress.clamp(0.0, 1.0);
  final baseStroke = (side * 0.14).clamp(2.0, 2.75);
  const activeStrokeDelta = 0.35;
  final radius = (side - (baseStroke + activeStrokeDelta)) / 2;
  if (radius <= 0) return null;
  final center = size.center(Offset.zero);
  return (
    center: center,
    radius: radius,
    trackStroke: (baseStroke * 0.78).clamp(1.6, baseStroke),
    arcStroke: baseStroke + activeStrokeDelta * active,
    arcRect: Rect.fromCircle(center: center, radius: radius),
  );
}

/// Paints the segmented context gauge ring using a recessed track, pixel-locked
/// optical stroke weights, radial micro-gaps between multi-category arcs, and a
/// center aperture morph for active/open and critical states.
class ContextGaugePainter extends CustomPainter {
  const ContextGaugePainter({
    required this.fraction,
    required this.track,
    required this.fallbackFill,
    required this.overLimit,
    required this.segments,
    this.activeProgress = 0.0,
    this.level = ContextFillLevel.calm,
    this.activeAccent,
    this.monochromeArc = true,
  });

  final double fraction, activeProgress;
  final Color track, fallbackFill;
  final Color? activeAccent;
  final bool overLimit, monochromeArc;
  final ContextFillLevel level;
  final List<ContextGaugeSegment> segments;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final geo = computeContextGaugeGeometry(size, activeProgress);
    if (geo == null) return;
    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = geo.trackStroke
      ..isAntiAlias = true
      ..color = track;
    canvas.drawCircle(geo.center, geo.radius, trackPaint);

    // Subtle horological cardinal micro-ticks when hovered, open, or filled.
    if (geo.radius >= 6.5 && (activeProgress > 0.05 || fraction > 0.02)) {
      final tickPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85
        ..strokeCap = StrokeCap.round
        ..color = track.withValues(alpha: (track.a * 0.72).clamp(0.0, 1.0));
      final innerR = geo.radius - geo.trackStroke * 0.85;
      final outerR = innerR - 1.5;
      for (var k = 0; k < 4; k++) {
        final a = -math.pi / 2 + k * (math.pi / 2);
        canvas.drawLine(
          geo.center + Offset(math.cos(a) * innerR, math.sin(a) * innerR),
          geo.center + Offset(math.cos(a) * outerR, math.sin(a) * outerR),
          tickPaint,
        );
      }
    }

    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = geo.arcStroke
      ..isAntiAlias = true;
    _paintArcs(canvas, geo, arcPaint);
    _paintApertureMark(canvas, geo, activeProgress.clamp(0.0, 1.0));
  }

  void _paintArcs(Canvas canvas, ContextGaugeGeometry geo, Paint paint) {
    // Use drawCircle for full 360-degree rings to avoid Impeller/Skia drawArc seam artifacts.
    if (overLimit) {
      canvas.drawCircle(geo.center, geo.radius, paint..color = fallbackFill);
      return;
    }
    if (fraction <= 0) return;
    final vis = math.max(fraction, 0.04).clamp(0.0, 1.0);
    final active = monochromeArc || segments.isEmpty
        ? [(kind: '', tokens: 1, count: null, color: fallbackFill)]
        : segments;
    final total = active.fold<int>(0, (sum, s) => sum + s.tokens);
    if (total <= 0) return;
    if (active.length == 1 && vis >= 0.999) {
      canvas.drawCircle(
        geo.center,
        geo.radius,
        paint..color = active.first.color,
      );
      return;
    }
    paint.strokeCap = active.length == 1 ? StrokeCap.round : StrokeCap.butt;
    final gapRad = (1.15 / geo.radius).clamp(0.08, 0.18);
    var start = -math.pi / 2;
    for (var i = 0; i < active.length; i++) {
      final s = active[i];
      final rawSweep = math.pi * 2 * vis * (s.tokens / total);
      if (rawSweep <= 0) continue;
      final needsGap =
          active.length > 1 && (vis >= 0.98 || i < active.length - 1);
      final drawSweep = (needsGap && rawSweep > gapRad * 2.0)
          ? rawSweep - gapRad
          : rawSweep;
      canvas.drawArc(
        geo.arcRect,
        start,
        drawSweep,
        false,
        paint..color = s.color,
      );
      start += rawSweep;
    }
  }

  void _paintApertureMark(
    Canvas canvas,
    ContextGaugeGeometry geo,
    double active,
  ) {
    final isCritical = overLimit || level == ContextFillLevel.critical;
    final pipStrength = isCritical ? math.max(active, 0.85) : active;
    if (pipStrength <= 0.01) return;
    final pipRadius = geo.radius * 0.27 * pipStrength;
    final baseColor = isCritical
        ? fallbackFill
        : (activeAccent ?? fallbackFill);
    final alpha = isCritical
        ? baseColor.a
        : (baseColor.a * (0.35 + 0.65 * pipStrength)).clamp(0.0, 1.0);
    final dotPaint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true
      ..color = baseColor.withValues(alpha: alpha);
    canvas.drawCircle(geo.center, pipRadius, dotPaint);
  }

  @override
  bool shouldRepaint(ContextGaugePainter old) =>
      old.fraction != fraction ||
      old.activeProgress != activeProgress ||
      old.track != track ||
      old.fallbackFill != fallbackFill ||
      old.activeAccent != activeAccent ||
      old.overLimit != overLimit ||
      old.monochromeArc != monochromeArc ||
      old.level != level ||
      !listEquals(old.segments, segments);
}
