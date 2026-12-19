import 'dart:math' as math;
import 'dart:ui';

import '../../../l10n/l10n_keys.g.dart';

/// Maximum Mermaid canvas width or height in logical pixels (`3D D2-02` part 3).
const double kMaxMermaidCanvasExtent = 8192.0;

class MermaidDiagramNode {
  const MermaidDiagramNode({required this.id, required this.label});

  final String id;
  final String label;
}

class MermaidDiagramEdge {
  const MermaidDiagramEdge({
    required this.from,
    required this.to,
    this.label = '',
    this.dashed = false,
  });

  final String from;
  final String to;
  final String label;
  final bool dashed;
}

/// Parsed pure-Dart Mermaid graph/sequence model with bounded canvas sizing.
class ParsedMermaidDiagram {
  const ParsedMermaidDiagram({
    required this.kind,
    required this.horizontal,
    required this.nodes,
    required this.edges,
  });

  final String kind;
  final bool horizontal;
  final List<MermaidDiagramNode> nodes;
  final List<MermaidDiagramEdge> edges;

  L10nKey get kindLabelKey => switch (kind) {
    'sequence' => L10nKey.chatMermaidKindSequence,
    'state' => L10nKey.chatMermaidKindState,
    'er' => L10nKey.chatMermaidKindEr,
    _ =>
      horizontal
          ? L10nKey.chatMermaidKindFlowchartLr
          : L10nKey.chatMermaidKindFlowchartTd,
  };

  static double _boundExtent(double value, double minVal) =>
      value.isFinite ? value.clamp(minVal, kMaxMermaidCanvasExtent) : minVal;

  Size computeCanvasSize() {
    if (nodes.isEmpty) return const Size(320, 120);
    if (kind == 'sequence') {
      return Size(
        _boundExtent(nodes.length * 148.0 + 40.0, 360.0),
        _boundExtent(edges.length * 54.0 + 96.0, 180.0),
      );
    }
    if (horizontal) {
      final cols = math.max(1, nodes.length);
      return Size(_boundExtent(cols * 164.0 + 36.0, 360.0), 170.0);
    }
    final rows = math.max(1, (nodes.length + 1) ~/ 2);
    return Size(420.0, _boundExtent(rows * 96.0 + 40.0, 180.0));
  }
}
