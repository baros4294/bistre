import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_code_card.dart' show buildMarkdownCardFrame;
import 'mermaid_diagram_model.dart';

export 'mermaid_diagram_model.dart' show MermaidLayoutMetrics;

/// Pure-Dart Mermaid vector diagram parser & `CustomPainter` renderer (zero WebView/JS).
/// Supports `flowchart`/`graph` (TD/LR), `sequenceDiagram`, `stateDiagram`, and `erDiagram`
/// rendered directly in Bistre's Sepia Day / Night theme palette.
class MermaidCanvasView extends StatefulWidget {
  const MermaidCanvasView({
    super.key,
    required this.source,
    required this.onCopySource,
  });

  static const double maxCanvasExtent = kMaxMermaidCanvasExtent;

  @visibleForTesting
  static int get debugActiveTextPainters => debugMermaidTextPainters;

  @visibleForTesting
  static Size debugComputeCanvasSize(String source) =>
      parseMermaidDiagram(source).computeCanvasSize();

  @visibleForTesting
  static ParsedMermaidDiagram debugParse(String source) =>
      parseMermaidDiagram(source);

  @visibleForTesting
  static MermaidLayoutMetrics debugMeasureLayout(
    String source, {
    double textScale = 1.0,
    BistreTypographyConfig typography = BistreTypographyConfig.defaults,
  }) => _measureLayout(
    parseMermaidDiagram(source),
    textScale: textScale,
    typography: typography,
  );

  static MermaidLayoutMetrics _measureLayout(
    ParsedMermaidDiagram diagram, {
    required double textScale,
    required BistreTypographyConfig typography,
  }) {
    final scale = textScale.isFinite ? textScale.clamp(1.0, 2.0) : 1.0;
    final scaler = TextScaler.linear(scale);
    final labelStyle = BistreTypography.captionMeta(
      BistreThemeData.warmSepia.inkPrimary,
      config: typography,
    );
    double measureH(String t, double w) =>
        measureMermaidTextHeight(t, w, labelStyle, textScaler: scaler);
    final maxW = diagram.kind == 'sequence'
        ? 112.0
        : (diagram.horizontal ? 118.0 : 138.0);
    final maxNodeH = diagram.nodes
        .take(64)
        .fold(0.0, (m, n) => math.max(m, measureH(n.label, maxW) + 16.0));
    final maxEdgeH = diagram.edges
        .take(64)
        .where((e) => e.label.isNotEmpty)
        .fold(0.0, (m, e) => math.max(m, measureH(e.label, 140.0)));
    final seqH = math.max(38.0, maxNodeH.ceilToDouble());
    final graphH = math.max(48.0, maxNodeH.ceilToDouble());
    final edgeH = math.max(20.0, maxEdgeH.ceilToDouble());
    return (
      seqBoxHeight: seqH,
      graphNodeHeight: graphH,
      edgeLabelHeight: edgeH,
      textScale: scale,
      canvasSize: diagram.computeCanvasSize(
        seqBoxHeight: seqH,
        graphNodeHeight: graphH,
        edgeLabelHeight: edgeH,
      ),
    );
  }

  final String source;
  final ValueChanged<String> onCopySource;

  @override
  State<MermaidCanvasView> createState() => _MermaidCanvasViewState();
}

class _MermaidCanvasViewState extends State<MermaidCanvasView> {
  bool _showSource = false;
  late ParsedMermaidDiagram _diagram;
  MermaidLayoutMetrics? _layout;
  Object? _layoutKey;

  @override
  void initState() {
    super.initState();
    _diagram = parseMermaidDiagram(widget.source);
  }

  @override
  void didUpdateWidget(covariant MermaidCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _diagram = parseMermaidDiagram(widget.source);
      _layout = null;
      _layoutKey = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diagram = _diagram;
    final scale = textScaleOf(context).clamp(1.0, 2.0);
    final lKey = (widget.source, theme.typography, scale);
    if (_layout == null || _layoutKey != lKey) {
      _layoutKey = lKey;
      _layout = MermaidCanvasView._measureLayout(
        diagram,
        textScale: scale,
        typography: theme.typography,
      );
    }
    final layout = _layout!;
    final canvasSize = layout.canvasSize;
    final headerText = l10n.joinMeta([
      l10n.t(L10nKey.chatMermaidDiagramTitle),
      l10n.t(diagram.kindLabelKey),
    ]);

    return buildMarkdownCardFrame(
      theme,
      children: [
        ColoredBox(
          color: theme.bgSurface,
          child: BistreSpacing.steb(12, 6, 8, 6).pad(
            bistreRow([
              const BistreIcon.accent(BistreUiIcon.diagram, size: 13),
              const SizedBox(width: 7),
              InkText.caption(headerText, color: theme.inkSecondary).exp,
              BistreIconButton(
                icon: BistreUiIcon.code,
                size: 13,
                dimension: 26,
                active: _showSource,
                semanticsLabel: l10n.t(L10nKey.modeCode),
                onPressed: () => setState(() => _showSource = !_showSource),
              ),
              const SizedBox(width: 2),
              BistreCopyIconButton(
                dimension: 26,
                color: theme.inkMuted,
                copiedColor: theme.statusOk,
                semanticsLabel: l10n.t(L10nKey.chatMermaidCopySource),
                onCopy: () => widget.onCopySource(widget.source),
              ),
            ], max: true),
          ),
        ),
        const FolioDivider(),
        Directionality(
          textDirection: TextDirection.ltr,
          child: _showSource || diagram.nodes.isEmpty
              ? const EdgeInsetsDirectional.all(12).pad(
                  InkText(
                    widget.source.trim(),
                    role: InkTextRole.codeBlock,
                    color: theme.inkSecondary,
                  ),
                )
              : FocusableHorizontalScroller(
                  padding: const EdgeInsetsDirectional.all(14),
                  child: Semantics(
                    image: true,
                    label: l10n.t(L10nKey.chatMermaidA11ySummary, {
                      'kind': l10n.t(diagram.kindLabelKey),
                      'nodes': diagram.nodes.length,
                      'edges': diagram.edges.length,
                    }),
                    child: SizedBox(
                      width: canvasSize.width,
                      height: canvasSize.height,
                      child: CustomPaint(
                        painter: _MermaidPainter(
                          source: widget.source,
                          diagram: diagram,
                          theme: theme,
                          layout: layout,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _MermaidPainter extends CustomPainter {
  const _MermaidPainter({
    required this.source,
    required this.diagram,
    required this.theme,
    required this.layout,
  });

  final String source;
  final ParsedMermaidDiagram diagram;
  final BistreThemeData theme;
  final MermaidLayoutMetrics layout;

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
    ..strokeWidth = width;

  (Paint, Paint, Paint?) _boxPaints() {
    final fillColor = BistreHsv.blendOver(
      theme.accentBrass.withValues(alpha: theme.isDark ? 0.10 : 0.05),
      theme.isDark ? theme.bgSurface : theme.bgElevated,
    );
    final borderColor = theme.reducedEffects
        ? theme.accentBrass
        : theme.accentBrass.withValues(alpha: theme.isDark ? 0.52 : 0.42);
    final shadowPaint = theme.reducedEffects
        ? null
        : (Paint()
            ..color = (theme.isDark ? theme.scrim : theme.inkPrimary)
                .withValues(alpha: theme.isDark ? 0.28 : 0.08)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    return (
      Paint()..color = fillColor,
      _stroke(borderColor, 1.15),
      shadowPaint,
    );
  }

  void _drawNodeCard(
    Canvas canvas,
    RRect rect,
    Paint fill,
    Paint stroke,
    Paint? shadow,
  ) {
    if (shadow != null) {
      canvas.drawRRect(rect.shift(const Offset(0, 2)), shadow);
    }
    canvas
      ..drawRRect(rect, fill)
      ..drawRRect(rect, stroke);
  }

  void _paintSequence(Canvas canvas, Size size) {
    final (boxFill, boxStroke, boxShadow) = _boxPaints();
    final linePaint = _stroke(theme.borderControl, 1.2);
    final arrowPaint = _stroke(theme.accentWax, 1.6);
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
      _drawNodeCard(canvas, rect, boxFill, boxStroke, boxShadow);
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
      final p1 = Offset(x1, y), p2 = Offset(x2, y);
      canvas.drawLine(p1, p2, arrowPaint);
      _drawArrowhead(canvas, p1, p2, arrowPaint);
      if (edge.label.isNotEmpty) {
        _text(
          canvas,
          edge.label,
          Offset((x1 + x2) / 2, y - layout.edgeLabelHeight / 2 - 4),
          (x2 - x1).abs().clamp(90.0, 220.0),
          theme.inkSecondary,
        );
      }
    }
  }

  void _paintGraph(Canvas canvas, Size size) {
    final (boxFill, boxStroke, boxShadow) = _boxPaints();
    final edgePaint = _stroke(theme.inkMuted, 1.4);
    final nodeH = layout.graphNodeHeight;
    final rowStep = nodeH + math.max(48.0, layout.edgeLabelHeight + 28.0);
    final rects = <String, Rect>{};
    for (var i = 0; i < diagram.nodes.length; i++) {
      final node = diagram.nodes[i];
      final Rect rect;
      if (diagram.horizontal) {
        final cx = 82.0 + i * 164.0;
        if (cx - 66.0 > size.width) break;
        rect = Rect.fromCenter(
          center: Offset(cx, size.height / 2),
          width: 132,
          height: nodeH,
        );
      } else {
        final cx = (i % 2) == 0 ? 115.0 : 305.0;
        final cy = 20.0 + nodeH / 2 + (i ~/ 2) * rowStep;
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
      canvas.drawLine(start, end, edgePaint);
      _drawArrowhead(canvas, start, end, edgePaint);
      if (edge.label.isNotEmpty) {
        _text(
          canvas,
          edge.label,
          Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2 - 10),
          120,
          theme.accentBrass,
        );
      }
    }

    for (final node in diagram.nodes) {
      final rect = rects[node.id];
      if (rect == null) continue;
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(10));
      _drawNodeCard(canvas, rrect, boxFill, boxStroke, boxShadow);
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

  void _drawArrowhead(Canvas canvas, Offset from, Offset to, Paint paint) {
    final angle = math.atan2(to.dy - from.dy, to.dx - from.dx);
    for (final sign in const [-1, 1]) {
      canvas.drawLine(
        to,
        Offset(
          to.dx - 8.0 * math.cos(angle + sign * 0.45),
          to.dy - 8.0 * math.sin(angle + sign * 0.45),
        ),
        paint,
      );
    }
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
  bool shouldRepaint(covariant _MermaidPainter oldDelegate) =>
      oldDelegate.source != source ||
      oldDelegate.diagram != diagram ||
      oldDelegate.theme != theme ||
      oldDelegate.layout != layout;
}
