import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import 'mermaid_diagram_model.dart';

/// Vector `CustomPainter` for parsed Mermaid flowcharts, sequence, state, and
/// ER diagrams rendered in Bistre's active theme palette.
class MermaidDiagramPainter extends CustomPainter {
  const MermaidDiagramPainter({
    required this.source,
    required this.diagram,
    required this.theme,
    required this.layout,
    required this.canvasBg,
  });

  final String source;
  final ParsedMermaidDiagram diagram;
  final BistreThemeData theme;
  final MermaidLayoutMetrics layout;
  final Color canvasBg;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    if (diagram.kind == 'sequence') {
      _paintSequence(canvas, size);
    } else {
      _paintGraph(canvas, size);
    }
    canvas.restore();
  }

  static Paint _stroke(Color color, double width) => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeWidth = width;

  Color _readableInk(Color fg) => theme.reducedEffects
      ? theme.inkPrimary
      : BistreAccentOption.readableInk(fg, <Color>[canvasBg], theme.inkPrimary);

  (Paint, Paint) _boxPaints() {
    final fillColor = theme.bgElevated;
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.44 : 0.36),
            theme.borderControl,
          );
    return (
      Paint()..color = fillColor,
      _stroke(borderColor, theme.reducedEffects ? 1.5 : 1.15),
    );
  }

  void _drawNodeCard(Canvas canvas, RRect rect, Paint fill, Paint stroke) {
    if (!theme.reducedEffects) {
      final contact = Paint()
        ..color = (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
          alpha: theme.isDark ? 0.44 : 0.09,
        )
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.0);
      final ambient = Paint()
        ..color = (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
          alpha: theme.isDark ? 0.46 : 0.10,
        )
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6.5);
      canvas
        ..drawRRect(rect.shift(const Offset(0, 1.2)), contact)
        ..drawRRect(rect.shift(const Offset(0, 3.5)), ambient);
    }
    canvas
      ..drawRRect(rect, fill)
      ..drawRRect(rect, stroke);
    if (!theme.reducedEffects) {
      final rim = Paint()
        ..color = (theme.isDark ? theme.accentBrass : const Color(0xFFFFFFFF))
            .withValues(alpha: theme.isDark ? 0.28 : 0.78)
        ..strokeWidth = 1.0
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(rect.left + 8, rect.top + 1.1),
        Offset(rect.right - 8, rect.top + 1.1),
        rim,
      );
    }
  }

  void _paintSequence(Canvas canvas, Size size) {
    final (boxFill, boxStroke) = _boxPaints();
    final linePaint = _stroke(
      theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      theme.reducedEffects ? 1.25 : 1.0,
    );
    final arrowPaint = _stroke(
      _readableInk(theme.accentWax),
      theme.reducedEffects ? 1.6 : 1.45,
    );
    final edgeInk = BistreAccentOption.readableInk(theme.inkSecondary, <Color>[
      canvasBg,
    ], theme.inkPrimary);
    final boxH = layout.seqBoxHeight;
    final boxCy = 8.0 + boxH / 2;
    final lifelineTop = 8.0 + boxH;
    final centersX = <String, double>{};
    for (var i = 0; i < diagram.nodes.length; i++) {
      final node = diagram.nodes[i];
      final cx = 74.0 + i * 148.0;
      if (cx - 61.0 > size.width) break;
      centersX[node.id] = cx;
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, boxCy), width: 122, height: boxH),
        const Radius.circular(8),
      );
      canvas.drawLine(
        Offset(cx, lifelineTop),
        Offset(cx, size.height - 16),
        linePaint,
      );
      _drawNodeCard(canvas, rect, boxFill, boxStroke);
      _text(canvas, node.label, Offset(cx, boxCy), 112, theme.inkPrimary);
    }

    final firstEdgeY =
        lifelineTop + math.max(34.0, layout.edgeLabelHeight + 16.0);
    final edgeStep = math.max(50.0, layout.edgeLabelHeight + 28.0);
    for (var i = 0; i < diagram.edges.length; i++) {
      final y = firstEdgeY + i * edgeStep;
      if (y > size.height) break;
      final edge = diagram.edges[i];
      final x1 = centersX[edge.from], x2 = centersX[edge.to];
      if (x1 == null || x2 == null) continue;
      _drawEdgeArrow(
        canvas,
        Offset(x1, y),
        Offset(x2, y),
        arrowPaint,
        dashed: edge.dashed,
      );
      if (edge.label.isNotEmpty) {
        _text(
          canvas,
          edge.label,
          Offset((x1 + x2) / 2, y - layout.edgeLabelHeight / 2 - 4),
          (x2 - x1).abs().clamp(90.0, 220.0),
          edgeInk,
        );
      }
    }
  }

  void _paintGraph(Canvas canvas, Size size) {
    final (boxFill, boxStroke) = _boxPaints();
    final edgePaint = _stroke(
      _readableInk(theme.accentBrass),
      theme.reducedEffects ? 1.5 : 1.4,
    );
    final edgeLabelColor = _readableInk(theme.accentBrass);
    final nodeH = layout.graphNodeHeight;
    final rowStep = nodeH + math.max(44.0, layout.edgeLabelHeight + 24.0);
    final rects = <String, Rect>{};
    for (var i = 0; i < diagram.nodes.length; i++) {
      final node = diagram.nodes[i];
      final Rect rect;
      if (diagram.horizontal) {
        final cx = 74.0 + i * 160.0;
        if (cx - 66.0 > size.width) break;
        rect = Rect.fromCenter(
          center: Offset(cx, size.height / 2),
          width: 132,
          height: nodeH,
        );
      } else {
        final cx = (i % 2) == 0 ? 115.0 : 305.0;
        final cy = 16.0 + nodeH / 2 + (i ~/ 2) * rowStep;
        if (cy - nodeH / 2 > size.height) break;
        rect = Rect.fromCenter(
          center: Offset(cx, cy),
          width: 152,
          height: nodeH,
        );
      }
      rects[node.id] = rect;
    }

    for (final edge in diagram.edges) {
      final fromR = rects[edge.from], toR = rects[edge.to];
      if (fromR == null || toR == null) continue;
      final start = _clipToRectEdge(fromR, toR.center);
      final end = _clipToRectEdge(toR, fromR.center);
      _drawEdgeArrow(canvas, start, end, edgePaint, dashed: edge.dashed);
      if (edge.label.isNotEmpty) {
        _text(
          canvas,
          edge.label,
          Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2 - 10),
          120,
          edgeLabelColor,
        );
      }
    }

    for (final node in diagram.nodes) {
      final rect = rects[node.id];
      if (rect == null) continue;
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(8));
      _drawNodeCard(canvas, rrect, boxFill, boxStroke);
      _text(canvas, node.label, rect.center, rect.width - 14, theme.inkPrimary);
    }
  }

  Offset _clipToRectEdge(Rect rect, Offset target) {
    final dx = target.dx - rect.center.dx;
    final dy = target.dy - rect.center.dy;
    if (dx == 0 && dy == 0) return rect.center;
    final scaleX = dx != 0 ? (rect.width / 2) / dx.abs() : double.infinity;
    final scaleY = dy != 0 ? (rect.height / 2) / dy.abs() : double.infinity;
    final s = math.min(scaleX, scaleY);
    return Offset(rect.center.dx + dx * s, rect.center.dy + dy * s);
  }

  void _drawEdgeArrow(
    Canvas canvas,
    Offset from,
    Offset to,
    Paint strokePaint, {
    bool dashed = false,
  }) {
    final dx = to.dx - from.dx;
    final dy = to.dy - from.dy;
    final dist = math.sqrt(dx * dx + dy * dy);
    if (dist < 1.0) return;
    final ux = dx / dist;
    final uy = dy / dist;
    const headLen = 7.5;
    const headHalfW = 3.6;
    final tip = Offset(to.dx - ux * 1.5, to.dy - uy * 1.5);
    final shaftEnd = dist > headLen + 2.0
        ? Offset(tip.dx - ux * (headLen - 1.0), tip.dy - uy * (headLen - 1.0))
        : from;
    if (dashed && dist > headLen + 6.0) {
      final shaftLen = (shaftEnd - from).distance;
      const dash = 4.5, gap = 3.5;
      for (var pos = 0.0; pos < shaftLen; pos += dash + gap) {
        final segEnd = math.min(pos + dash, shaftLen);
        canvas.drawLine(
          Offset(from.dx + ux * pos, from.dy + uy * pos),
          Offset(from.dx + ux * segEnd, from.dy + uy * segEnd),
          strokePaint,
        );
      }
    } else {
      canvas.drawLine(from, shaftEnd, strokePaint);
    }
    final base = Offset(tip.dx - ux * headLen, tip.dy - uy * headLen);
    final px = -uy * headHalfW, py = ux * headHalfW;
    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(base.dx + px, base.dy + py)
      ..lineTo(base.dx - px, base.dy - py)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = strokePaint.color
        ..style = PaintingStyle.fill,
    );
  }

  void _text(
    Canvas canvas,
    String text,
    Offset center,
    double maxWidth,
    Color color,
  ) {
    final safeWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : 120.0;
    final tp = buildMermaidTextPainter(
      text,
      BistreTypography.captionMeta(color, config: theme.typography),
      textScaler: TextScaler.linear(layout.textScale),
    );
    debugMermaidTextPainters++;
    try {
      tp.layout(maxWidth: safeWidth);
      tp.paint(
        canvas,
        Offset(center.dx - tp.width / 2, center.dy - tp.height / 2),
      );
    } finally {
      tp.dispose();
      debugMermaidTextPainters--;
    }
  }

  @override
  bool shouldRepaint(covariant MermaidDiagramPainter oldDelegate) =>
      oldDelegate.source != source ||
      oldDelegate.diagram != diagram ||
      oldDelegate.theme != theme ||
      oldDelegate.layout != layout ||
      oldDelegate.canvasBg != canvasBg;
}
