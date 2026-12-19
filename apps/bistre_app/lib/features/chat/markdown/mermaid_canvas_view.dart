import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'mermaid_diagram_model.dart';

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
  static int debugActiveTextPainters = 0;

  @visibleForTesting
  static Size debugComputeCanvasSize(String source) =>
      _parseMermaid(source).computeCanvasSize();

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
  late Size _canvasSize;

  @override
  void initState() {
    super.initState();
    _syncDiagram();
  }

  @override
  void didUpdateWidget(covariant MermaidCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) _syncDiagram();
  }

  void _syncDiagram() {
    _diagram = _parseMermaid(widget.source);
    _canvasSize = _diagram.computeCanvasSize();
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
    final canvasSize = _canvasSize;
    final headerText = _formatDiagramHeader(l10n, diagram);

    return Directionality(
      textDirection: TextDirection.ltr,
      child: ClipRRect(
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
              if (_showSource || diagram.nodes.isEmpty)
                Padding(
                  padding: const EdgeInsetsDirectional.all(12),
                  child: InkText(
                    widget.source.trim(),
                    role: InkTextRole.codeBlock,
                    color: theme.inkSecondary,
                  ),
                )
              else
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsetsDirectional.all(14),
                  child: SizedBox(
                    width: canvasSize.width,
                    height: canvasSize.height,
                    child: CustomPaint(
                      painter: _MermaidPainter(
                        source: widget.source,
                        diagram: diagram,
                        theme: theme,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

final RegExp _reNodeToken = RegExp(
  r'^([A-Za-z0-9_.-]+)\s*(?:\[\"?([^\]]+)\"?\]|\(\"?([^\)]+)\"?\)|\{\"?([^\}]+)\"?\})?',
);
final RegExp _reSeqParticipant = RegExp(
  r'^(?:participant|actor)\s+([A-Za-z0-9_.-]+)(?:\s+as\s+(.+))?$',
);
final RegExp _reSeqMsg = RegExp(
  r'^([A-Za-z0-9_.-]+)\s*(->>|-->>|->|-->)\s*([A-Za-z0-9_.-]+)\s*:\s*(.*)$',
);
final RegExp _reGraphEdge = RegExp(
  r'^(.+?)\s*(-->|\-\.\->|===|-->\|([^|]+)\||--\s*([^-]+)\s*-->|\|\|--o\{|\|\|--\|\|)\s*(.+)$',
);

ParsedMermaidDiagram _parseMermaid(String raw) {
  final lines = raw
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('%%'))
      .toList(growable: false);
  if (lines.isEmpty) {
    return const ParsedMermaidDiagram(
      kind: 'flowchart',
      horizontal: false,
      nodes: <MermaidDiagramNode>[],
      edges: <MermaidDiagramEdge>[],
    );
  }
  final header = lines.first.toLowerCase();
  final isSeq = header.startsWith('sequencediagram');
  final isState = header.startsWith('statediagram');
  final isEr = header.startsWith('erdiagram');
  final horizontal = header.contains(' lr') || header.contains(' rl') || isEr;
  final kind = isSeq
      ? 'sequence'
      : (isState ? 'state' : (isEr ? 'er' : 'flowchart'));
  final nodeMap = <String, MermaidDiagramNode>{};
  final edges = <MermaidDiagramEdge>[];

  String registerNode(String rawToken) {
    final cleaned = rawToken.trim();
    final bracket = _reNodeToken.firstMatch(cleaned);
    if (bracket != null) {
      final id = bracket.group(1)!;
      final lbl =
          (bracket.group(2) ?? bracket.group(3) ?? bracket.group(4) ?? id)
              .replaceAll('"', '')
              .trim();
      nodeMap.putIfAbsent(id, () => MermaidDiagramNode(id: id, label: lbl));
      return id;
    }
    nodeMap.putIfAbsent(
      cleaned,
      () => MermaidDiagramNode(id: cleaned, label: cleaned),
    );
    return cleaned;
  }

  for (var idx = 1; idx < lines.length; idx++) {
    final line = lines[idx];
    if (isSeq) {
      final pMatch = _reSeqParticipant.firstMatch(line);
      if (pMatch != null) {
        final id = pMatch.group(1)!;
        nodeMap[id] = MermaidDiagramNode(
          id: id,
          label: (pMatch.group(2) ?? id).trim(),
        );
        continue;
      }
      final msgMatch = _reSeqMsg.firstMatch(line);
      if (msgMatch != null) {
        edges.add(
          MermaidDiagramEdge(
            from: registerNode(msgMatch.group(1)!),
            to: registerNode(msgMatch.group(3)!),
            label: msgMatch.group(4)!.trim(),
            dashed: msgMatch.group(2)!.startsWith('--'),
          ),
        );
      }
      continue;
    }
    final edgeMatch = _reGraphEdge.firstMatch(line);
    if (edgeMatch == null) continue;
    final fromId = registerNode(edgeMatch.group(1)!);
    final arrow = edgeMatch.group(2)!;
    var rhs = edgeMatch.group(5)!.trim();
    var finalLabel = (edgeMatch.group(3) ?? edgeMatch.group(4) ?? '').trim();
    if (rhs.startsWith('|')) {
      final pipeEnd = rhs.indexOf('|', 1);
      if (pipeEnd > 1) {
        finalLabel = rhs.substring(1, pipeEnd).trim();
        rhs = rhs.substring(pipeEnd + 1).trim();
      }
    }
    edges.add(
      MermaidDiagramEdge(
        from: fromId,
        to: registerNode(rhs),
        label: finalLabel,
        dashed: arrow.contains('.'),
      ),
    );
  }
  return ParsedMermaidDiagram(
    kind: kind,
    horizontal: horizontal,
    nodes: nodeMap.values.toList(growable: false),
    edges: edges,
  );
}

class _MermaidPainter extends CustomPainter {
  const _MermaidPainter({
    required this.source,
    required this.diagram,
    required this.theme,
  });

  final String source;
  final ParsedMermaidDiagram diagram;
  final BistreThemeData theme;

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

    final centersX = <String, double>{};
    for (var i = 0; i < diagram.nodes.length; i++) {
      final node = diagram.nodes[i];
      final cx = 74.0 + i * 148.0;
      if (cx - 61.0 > size.width) break;
      centersX[node.id] = cx;
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, 24), width: 122, height: 34),
        const Radius.circular(8),
      );
      canvas.drawRRect(rect, boxFill);
      canvas.drawRRect(rect, boxStroke);
      _drawCenteredText(
        canvas,
        node.label,
        Offset(cx, 24),
        112,
        theme.inkPrimary,
      );
      canvas.drawLine(Offset(cx, 41), Offset(cx, size.height - 16), linePaint);
    }

    for (var i = 0; i < diagram.edges.length; i++) {
      final y = 76.0 + i * 50.0;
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
          Offset((x1 + x2) / 2, y - 13),
          (x2 - x1).abs().clamp(90.0, 220.0),
          theme.inkSecondary,
          fontSize: 11.5,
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
          height: 46,
        );
      } else {
        final cx = (i % 2) == 0 ? 115.0 : 305.0;
        final cy = 44.0 + (i ~/ 2) * 94.0;
        if (cy - 23.0 > size.height) break;
        rect = Rect.fromCenter(center: Offset(cx, cy), width: 152, height: 46);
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
        final mid = Offset(
          (clippedStart.dx + clippedEnd.dx) / 2,
          (clippedStart.dy + clippedEnd.dy) / 2 - 10,
        );
        _drawCenteredText(
          canvas,
          edge.label,
          mid,
          120,
          theme.accentBrass,
          fontSize: 11,
        );
      }
    }

    for (final node in diagram.nodes) {
      final rect = rects[node.id];
      if (rect == null) continue;
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(9));
      canvas.drawRRect(rrect, boxFill);
      canvas.drawRRect(rrect, boxStroke);
      _drawCenteredText(
        canvas,
        node.label,
        rect.center,
        rect.width - 14,
        theme.inkPrimary,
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
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: theme.typography.proseFontFamily,
          fontSize: fontSize,
          fontWeight: FontWeight.w500,
          color: color,
        ),
      ),
      textAlign: TextAlign.center,
      maxLines: 2,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    );
    MermaidCanvasView.debugActiveTextPainters++;
    try {
      tp.layout(maxWidth: safeWidth);
      tp.paint(
        canvas,
        Offset(center.dx - tp.width / 2, center.dy - tp.height / 2),
      );
    } finally {
      tp.dispose();
      MermaidCanvasView.debugActiveTextPainters--;
    }
  }

  @override
  bool shouldRepaint(covariant _MermaidPainter oldDelegate) =>
      oldDelegate.source != source ||
      oldDelegate.diagram != diagram ||
      oldDelegate.theme != theme;
}
