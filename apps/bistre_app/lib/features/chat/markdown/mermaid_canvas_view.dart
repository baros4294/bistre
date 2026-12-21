import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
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
    String? fontFamily,
  }) => _measureLayout(
    parseMermaidDiagram(source),
    textScale: textScale,
    fontFamily: fontFamily,
  );

  static MermaidLayoutMetrics _measureLayout(
    ParsedMermaidDiagram diagram, {
    required double textScale,
    String? fontFamily,
  }) {
    final scale = textScale.isFinite ? textScale.clamp(1.0, 2.0) : 1.0;
    final maxW = diagram.kind == 'sequence'
        ? 112.0
        : (diagram.horizontal ? 118.0 : 138.0);
    var maxNodeH = 0.0;
    for (final node in diagram.nodes.take(64)) {
      maxNodeH = math.max(
        maxNodeH,
        measureMermaidTextHeight(node.label, maxW, 12.5 * scale, fontFamily) +
            16.0,
      );
    }
    var maxEdgeH = 0.0;
    for (final edge in diagram.edges.take(64)) {
      if (edge.label.isNotEmpty) {
        maxEdgeH = math.max(
          maxEdgeH,
          measureMermaidTextHeight(edge.label, 140.0, 11.5 * scale, fontFamily),
        );
      }
    }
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
  bool _copied = false;
  bool _showSource = false;
  Timer? _copiedTimer;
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

  void _copy() {
    widget.onCopySource(widget.source);
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  static String _formatDiagramHeader(
    BistreLocalizationController l10n,
    ParsedMermaidDiagram diagram,
  ) => l10n.joinMeta(<String>[
    l10n.t(L10nKey.chatMermaidDiagramTitle),
    l10n.t(diagram.kindLabelKey),
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diagram = _diagram;
    final scale = (MediaQuery.maybeTextScalerOf(context)?.scale(1.0) ?? 1.0)
        .clamp(1.0, 2.0);
    final lKey = (widget.source, theme.typography.proseFontFamily, scale);
    if (_layout == null || _layoutKey != lKey) {
      _layoutKey = lKey;
      _layout = MermaidCanvasView._measureLayout(
        diagram,
        textScale: scale,
        fontFamily: theme.typography.proseFontFamily,
      );
    }
    final layout = _layout!;
    final canvasSize = layout.canvasSize;
    final headerText = _formatDiagramHeader(l10n, diagram);

    return ClipRRect(
      borderRadius: BistreRadius.card,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.isDark ? theme.bgCanvas : theme.bgElevated,
          borderRadius: BistreRadius.card,
          border: Border.all(color: theme.borderHairline),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ColoredBox(
              color: theme.bgSurface,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 8, 6),
                child: Row(
                  children: [
                    BistreIcon(
                      BistreUiIcon.diagram,
                      size: 13,
                      color: theme.accentBrass,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: InkText(
                        headerText,
                        role: InkTextRole.captionMeta,
                        color: theme.inkSecondary,
                      ),
                    ),
                    BistreIconButton(
                      icon: BistreUiIcon.code,
                      size: 13,
                      dimension: 26,
                      active: _showSource,
                      semanticsLabel: l10n.t(L10nKey.modeCode),
                      onPressed: () =>
                          setState(() => _showSource = !_showSource),
                    ),
                    const SizedBox(width: 2),
                    BistreIconButton(
                      icon: _copied ? BistreUiIcon.check : BistreUiIcon.copy,
                      size: 13,
                      dimension: 26,
                      color: _copied ? theme.statusOk : theme.inkMuted,
                      semanticsLabel: l10n.t(L10nKey.chatMermaidCopySource),
                      onPressed: _copy,
                    ),
                  ],
                ),
              ),
            ),
            const FolioDivider(),
            Directionality(
              textDirection: TextDirection.ltr,
              child: _showSource || diagram.nodes.isEmpty
                  ? Padding(
                      padding: const EdgeInsetsDirectional.all(12),
                      child: InkText(
                        widget.source.trim(),
                        role: InkTextRole.codeBlock,
                        color: theme.inkSecondary,
                      ),
                    )
                  : FocusableHorizontalScroller(
                      padding: const EdgeInsetsDirectional.all(14),
                      child: Semantics(
                        image: true,
                        label: l10n.t(
                          L10nKey.chatMermaidA11ySummary,
                          <String, Object?>{
                            'kind': l10n.t(diagram.kindLabelKey),
                            'nodes': diagram.nodes.length,
                            'edges': diagram.edges.length,
                          },
                        ),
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
        ),
      ),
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

  (Paint, Paint) _boxPaints() => (
    Paint()..color = theme.bgSurface,
    Paint()
      ..color = theme.accentBrass
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4,
  );

  void _paintSequence(Canvas canvas, Size size) {
    final (boxFill, boxStroke) = _boxPaints();
    final linePaint = Paint()
      ..color = theme.borderHairline
      ..strokeWidth = 1.2;
    final arrowPaint = Paint()
      ..color = theme.accentWax
      ..strokeWidth = 1.6;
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
      canvas
        ..drawRRect(rect, boxFill)
        ..drawRRect(rect, boxStroke)
        ..drawLine(
          Offset(cx, lifelineTop),
          Offset(cx, size.height - 16),
          linePaint,
        );
      _drawCenteredText(
        canvas,
        node.label,
        Offset(cx, boxCy),
        112,
        theme.inkPrimary,
        fontSize: 12.5 * layout.textScale,
      );
    }

    final firstEdgeY =
        lifelineTop + math.max(34.0, layout.edgeLabelHeight + 16.0);
    final edgeStep = math.max(50.0, layout.edgeLabelHeight + 28.0);
    for (var i = 0; i < diagram.edges.length; i++) {
      final y = firstEdgeY + i * edgeStep;
      if (y > size.height) break;
      final edge = diagram.edges[i];
      final x1 = centersX[edge.from];
      final x2 = centersX[edge.to];
      if (x1 == null || x2 == null) continue;
      canvas.drawLine(Offset(x1, y), Offset(x2, y), arrowPaint);
      _drawArrowhead(canvas, Offset(x1, y), Offset(x2, y), arrowPaint);
      if (edge.label.isNotEmpty) {
        _drawCenteredText(
          canvas,
          edge.label,
          Offset((x1 + x2) / 2, y - layout.edgeLabelHeight / 2 - 4),
          (x2 - x1).abs().clamp(90.0, 220.0),
          theme.inkSecondary,
          fontSize: 11.5 * layout.textScale,
        );
      }
    }
  }

  void _paintGraph(Canvas canvas, Size size) {
    final (boxFill, boxStroke) = _boxPaints();
    final edgePaint = Paint()
      ..color = theme.inkMuted
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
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
      final fromR = rects[edge.from];
      final toR = rects[edge.to];
      if (fromR == null || toR == null) continue;
      final clippedStart = _clipToRectEdge(fromR, toR.center);
      final clippedEnd = _clipToRectEdge(toR, fromR.center);
      canvas.drawLine(clippedStart, clippedEnd, edgePaint);
      _drawArrowhead(canvas, clippedStart, clippedEnd, edgePaint);
      if (edge.label.isNotEmpty) {
        _drawCenteredText(
          canvas,
          edge.label,
          Offset(
            (clippedStart.dx + clippedEnd.dx) / 2,
            (clippedStart.dy + clippedEnd.dy) / 2 - 10,
          ),
          120,
          theme.accentBrass,
          fontSize: 11.5 * layout.textScale,
        );
      }
    }

    for (final node in diagram.nodes) {
      final rect = rects[node.id];
      if (rect == null) continue;
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(9));
      canvas
        ..drawRRect(rrect, boxFill)
        ..drawRRect(rrect, boxStroke);
      _drawCenteredText(
        canvas,
        node.label,
        rect.center,
        rect.width - 14,
        theme.inkPrimary,
        fontSize: 12.5 * layout.textScale,
      );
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
    const len = 8.0;
    const spread = 0.45;
    final p1 = Offset(
      to.dx - len * math.cos(angle - spread),
      to.dy - len * math.sin(angle - spread),
    );
    final p2 = Offset(
      to.dx - len * math.cos(angle + spread),
      to.dy - len * math.sin(angle + spread),
    );
    canvas.drawLine(to, p1, paint);
    canvas.drawLine(to, p2, paint);
  }

  void _drawCenteredText(
    Canvas canvas,
    String text,
    Offset center,
    double maxWidth,
    Color color, {
    double fontSize = 12.5,
  }) {
    final safeWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : 120.0;
    final tp = buildMermaidTextPainter(
      text,
      fontSize,
      theme.typography.proseFontFamily,
      color,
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
