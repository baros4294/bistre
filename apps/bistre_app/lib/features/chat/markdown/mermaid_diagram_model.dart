import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../l10n/l10n_keys.g.dart';
import '../feed/content_direction.dart';

/// Maximum Mermaid canvas width or height in logical pixels (`3D D2-02` part 3).
const double kMaxMermaidCanvasExtent = 8192.0;

/// Active `TextPainter` count across Mermaid layout and painting (verified 0 in tests).
int debugMermaidTextPainters = 0;

/// Measured text-metric-adaptive dimensions for a Mermaid diagram.
typedef MermaidLayoutMetrics = ({
  double seqBoxHeight,
  double graphNodeHeight,
  double edgeLabelHeight,
  double textScale,
  Size canvasSize,
});

/// Builds a direction-aware `TextPainter` with generous leading for Arabic/Vietnamese glyphs.
TextPainter buildMermaidTextPainter(
  String text,
  double fontSize,
  String? fontFamily, [
  Color? color,
]) => TextPainter(
  text: TextSpan(
    text: text,
    style: TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      height: 1.35,
      fontWeight: FontWeight.w500,
      color: color,
    ),
  ),
  textAlign: TextAlign.center,
  maxLines: 3,
  ellipsis: '…',
  textDirection: contentDirection(text) ?? TextDirection.ltr,
);

/// Measures rendered text height for a Mermaid node or edge label and disposes immediately.
double measureMermaidTextHeight(
  String text,
  double width,
  double fontSize,
  String? fontFamily,
) {
  final tp = buildMermaidTextPainter(text, fontSize, fontFamily);
  debugMermaidTextPainters++;
  try {
    tp.layout(maxWidth: width);
    return tp.height;
  } finally {
    tp.dispose();
    debugMermaidTextPainters--;
  }
}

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
    this.parseSteps = 0,
  });

  final String kind;
  final bool horizontal;
  final List<MermaidDiagramNode> nodes;
  final List<MermaidDiagramEdge> edges;
  final int parseSteps;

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

  Size computeCanvasSize({
    double seqBoxHeight = 38.0,
    double graphNodeHeight = 48.0,
    double edgeLabelHeight = 20.0,
  }) {
    if (nodes.isEmpty) return const Size(320, 120);
    if (kind == 'sequence') {
      final firstEdgeY =
          8.0 + seqBoxHeight + math.max(34.0, edgeLabelHeight + 16.0);
      final edgeStep = math.max(50.0, edgeLabelHeight + 28.0);
      final h = edges.isEmpty
          ? seqBoxHeight + 64.0
          : firstEdgeY + (edges.length - 1) * edgeStep + 32.0;
      return Size(
        _boundExtent(nodes.length * 148.0 + 40.0, 360.0),
        _boundExtent(h, 180.0),
      );
    }
    if (horizontal) {
      final cols = math.max(1, nodes.length);
      return Size(
        _boundExtent(cols * 164.0 + 36.0, 360.0),
        _boundExtent(graphNodeHeight + 84.0, 170.0),
      );
    }
    final rows = math.max(1, (nodes.length + 1) ~/ 2);
    final rowStep = graphNodeHeight + math.max(48.0, edgeLabelHeight + 28.0);
    return Size(420.0, _boundExtent(rows * rowStep + 40.0, 180.0));
  }
}

/// Linear-time Mermaid parser without backtracking regexes or per-line regex compilation.
ParsedMermaidDiagram parseMermaidDiagram(String raw) {
  final work = _MermaidWorkCounter();
  final lines = _scanMermaidLines(raw, work);
  if (lines.isEmpty) {
    return ParsedMermaidDiagram(
      kind: 'flowchart',
      horizontal: false,
      nodes: const <MermaidDiagramNode>[],
      edges: const <MermaidDiagramEdge>[],
      parseSteps: work.steps,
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

  for (var idx = 1; idx < lines.length; idx++) {
    final line = lines[idx];
    if (isSeq) {
      _parseSequenceLine(line, nodeMap, edges, work);
    } else {
      _parseGraphLine(line, nodeMap, edges, work);
    }
  }
  return ParsedMermaidDiagram(
    kind: kind,
    horizontal: horizontal,
    nodes: nodeMap.values.toList(growable: false),
    edges: edges,
    parseSteps: work.steps,
  );
}

final class _MermaidWorkCounter {
  int steps = 0;
}

List<String> _scanMermaidLines(String raw, _MermaidWorkCounter work) {
  final lines = <String>[];
  final len = raw.length;
  var pos = 0;
  while (pos < len) {
    final nl = raw.indexOf('\n', pos);
    final end = nl < 0 ? len : nl;
    work.steps += (end - pos) + 1;
    var start = pos;
    var trimEnd = end;
    while (start < trimEnd && _isAsciiSpace(raw.codeUnitAt(start))) {
      start++;
    }
    while (trimEnd > start && _isAsciiSpace(raw.codeUnitAt(trimEnd - 1))) {
      trimEnd--;
    }
    if (trimEnd > start && !raw.startsWith('%%', start)) {
      lines.add(raw.substring(start, trimEnd));
    }
    pos = nl < 0 ? len : nl + 1;
  }
  return lines;
}

String _registerMermaidNode(
  String rawToken,
  Map<String, MermaidDiagramNode> nodeMap,
  _MermaidWorkCounter work,
) {
  final cleaned = rawToken.trim();
  final len = cleaned.length;
  var idEnd = 0;
  while (idEnd < len && _isMermaidIdChar(cleaned.codeUnitAt(idEnd))) {
    idEnd++;
    work.steps++;
  }
  if (idEnd == 0) {
    nodeMap.putIfAbsent(
      cleaned,
      () => MermaidDiagramNode(id: cleaned, label: cleaned),
    );
    return cleaned;
  }
  final id = cleaned.substring(0, idEnd);
  final label = _extractNodeLabel(cleaned, id, idEnd, work);
  nodeMap.putIfAbsent(id, () => MermaidDiagramNode(id: id, label: label));
  return id;
}

String _extractNodeLabel(
  String cleaned,
  String id,
  int idEnd,
  _MermaidWorkCounter work,
) {
  final pos = _skipMermaidSpaces(cleaned, idEnd, work);
  if (pos >= cleaned.length) return id;
  final open = cleaned.codeUnitAt(pos);
  final closeCu = switch (open) {
    0x5B => 0x5D,
    0x28 => 0x29,
    0x7B => 0x7D,
    _ => 0,
  };
  if (closeCu == 0) return id;
  final closeIdx = cleaned.indexOf(String.fromCharCode(closeCu), pos + 1);
  work.steps += (closeIdx < 0 ? cleaned.length : closeIdx + 1) - (pos + 1);
  if (closeIdx <= pos + 1) return id;
  return cleaned.substring(pos + 1, closeIdx).replaceAll('"', '').trim();
}

void _parseSequenceLine(
  String line,
  Map<String, MermaidDiagramNode> nodeMap,
  List<MermaidDiagramEdge> edges,
  _MermaidWorkCounter work,
) {
  final participant = _tryParseSeqParticipant(line, work);
  if (participant != null) {
    nodeMap[participant.$1] = MermaidDiagramNode(
      id: participant.$1,
      label: participant.$2,
    );
    return;
  }
  final msg = _tryParseSeqMessage(line, work);
  if (msg == null) return;
  edges.add(
    MermaidDiagramEdge(
      from: _registerMermaidNode(msg.$1, nodeMap, work),
      to: _registerMermaidNode(msg.$2, nodeMap, work),
      label: msg.$3,
      dashed: msg.$4,
    ),
  );
}

(String, String)? _tryParseSeqParticipant(
  String line,
  _MermaidWorkCounter work,
) {
  final int kwEnd;
  if (line.startsWith('participant')) {
    kwEnd = 11;
  } else if (line.startsWith('actor')) {
    kwEnd = 5;
  } else {
    return null;
  }
  if (kwEnd >= line.length || !_isAsciiSpace(line.codeUnitAt(kwEnd))) {
    return null;
  }
  final idStart = _skipMermaidSpaces(line, kwEnd, work);
  final idEnd = _scanMermaidIdEnd(line, idStart, work);
  if (idEnd == idStart) return null;
  final id = line.substring(idStart, idEnd);
  final afterId = _skipMermaidSpaces(line, idEnd, work);
  if (afterId >= line.length) return (id, id);
  if (afterId + 2 < line.length &&
      line.startsWith('as', afterId) &&
      _isAsciiSpace(line.codeUnitAt(afterId + 2))) {
    final label = line.substring(afterId + 2).trim();
    if (label.isNotEmpty) return (id, label);
  }
  return null;
}

(String, String, String, bool)? _tryParseSeqMessage(
  String line,
  _MermaidWorkCounter work,
) {
  final fromEnd = _scanSeqIdEnd(line, 0, work);
  if (fromEnd == 0) return null;
  var pos = _skipMermaidSpaces(line, fromEnd, work);
  final arrow = _matchSeqArrow(line, pos);
  if (arrow == null) return null;
  pos = _skipMermaidSpaces(line, pos + arrow.$1, work);
  final toEnd = _scanSeqIdEnd(line, pos, work);
  if (toEnd == pos) return null;
  final colonPos = _skipMermaidSpaces(line, toEnd, work);
  if (colonPos >= line.length || line.codeUnitAt(colonPos) != 0x3A) {
    return null;
  }
  work.steps += line.length - colonPos;
  return (
    line.substring(0, fromEnd),
    line.substring(pos, toEnd),
    line.substring(colonPos + 1).trim(),
    arrow.$2,
  );
}

int _scanSeqIdEnd(String s, int i, _MermaidWorkCounter work) {
  while (i < s.length && _isMermaidIdChar(s.codeUnitAt(i))) {
    if (s.codeUnitAt(i) == 0x2D && _matchSeqArrow(s, i) != null) break;
    i++;
    work.steps++;
  }
  return i;
}

(int, bool)? _matchSeqArrow(String line, int pos) {
  if (line.startsWith('-->>', pos)) return (4, true);
  if (line.startsWith('->>', pos)) return (3, false);
  if (line.startsWith('-->', pos)) return (3, true);
  if (line.startsWith('->', pos)) return (2, false);
  return null;
}

void _parseGraphLine(
  String line,
  Map<String, MermaidDiagramNode> nodeMap,
  List<MermaidDiagramEdge> edges,
  _MermaidWorkCounter work,
) {
  final op = _scanGraphOperator(line, work);
  if (op == null) return;
  final lhs = line.substring(0, op.start).trim();
  var rhs = line.substring(op.end).trim();
  if (lhs.isEmpty || rhs.isEmpty) return;
  var label = op.label;
  if (label.isEmpty && rhs.startsWith('|')) {
    final pipeEnd = rhs.indexOf('|', 1);
    work.steps += (pipeEnd < 0 ? rhs.length : pipeEnd + 1) - 1;
    if (pipeEnd > 1) {
      label = rhs.substring(1, pipeEnd).trim();
      rhs = rhs.substring(pipeEnd + 1).trim();
    }
  }
  if (rhs.isEmpty) return;
  edges.add(
    MermaidDiagramEdge(
      from: _registerMermaidNode(lhs, nodeMap, work),
      to: _registerMermaidNode(rhs, nodeMap, work),
      label: label,
      dashed: op.dashed,
    ),
  );
}

typedef _GraphOp = ({int start, int end, String label, bool dashed});

_GraphOp? _scanGraphOperator(String line, _MermaidWorkCounter work) {
  final len = line.length;
  var i = 1;
  while (i < len) {
    work.steps++;
    final cu = line.codeUnitAt(i);
    if (cu == 0x7C &&
        (line.startsWith('||--o{', i) || line.startsWith('||--||', i))) {
      return (start: i, end: i + 6, label: '', dashed: false);
    }
    if (cu == 0x3D && line.startsWith('===', i)) {
      return (start: i, end: i + 3, label: '', dashed: false);
    }
    if (cu == 0x2D) {
      final (op, nextIdx) = _scanDashOperator(line, i, work);
      if (op != null) return op;
      i = nextIdx;
      continue;
    }
    i++;
  }
  return null;
}

(_GraphOp?, int) _scanDashOperator(
  String line,
  int i,
  _MermaidWorkCounter work,
) {
  if (line.startsWith('-.->', i)) {
    return ((start: i, end: i + 4, label: '', dashed: true), i + 4);
  }
  if (line.startsWith('-->', i)) {
    return ((start: i, end: i + 3, label: '', dashed: false), i + 3);
  }
  final len = line.length;
  if (i + 2 < len &&
      line.codeUnitAt(i + 1) == 0x2D &&
      line.codeUnitAt(i + 2) != 0x2D) {
    var j = i + 2;
    while (j < len && line.codeUnitAt(j) != 0x2D) {
      j++;
      work.steps++;
    }
    if (j > i + 2 && line.startsWith('-->', j)) {
      final label = line.substring(i + 2, j).trim();
      return ((start: i, end: j + 3, label: label, dashed: false), j + 3);
    }
    return (null, j);
  }
  return (null, i + 1);
}

int _skipMermaidSpaces(String s, int i, _MermaidWorkCounter work) {
  while (i < s.length && _isAsciiSpace(s.codeUnitAt(i))) {
    i++;
    work.steps++;
  }
  return i;
}

int _scanMermaidIdEnd(String s, int i, _MermaidWorkCounter work) {
  while (i < s.length && _isMermaidIdChar(s.codeUnitAt(i))) {
    i++;
    work.steps++;
  }
  return i;
}

bool _isAsciiSpace(int cu) => cu == 0x20 || cu == 0x09 || cu == 0x0D;

bool _isMermaidIdChar(int cu) =>
    (cu >= 0x41 && cu <= 0x5A) ||
    (cu >= 0x61 && cu <= 0x7A) ||
    (cu >= 0x30 && cu <= 0x39) ||
    cu == 0x5F ||
    cu == 0x2E ||
    cu == 0x2D;
