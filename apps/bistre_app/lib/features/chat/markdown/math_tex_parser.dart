import 'math_fraction_layout.dart';

const int _kMaxMathDepth = 16;

(String, int) _readGroup(String input, int start) {
  var pos = start;
  while (pos < input.length && input[pos] == ' ') pos++;
  if (pos >= input.length) return ('', pos);
  if (input[pos] != '{') {
    if (input[pos] == r'\') {
      final end = readMathCommandEnd(input, pos);
      return (input.substring(pos, end), end);
    }
    return (input[pos], pos + 1);
  }
  var braceDepth = 0;
  final bodyStart = pos + 1;
  while (pos < input.length) {
    if (input[pos] == '{') braceDepth++;
    if (input[pos] == '}') {
      braceDepth--;
      if (braceDepth == 0) return (input.substring(bodyStart, pos), pos + 1);
    }
    pos++;
  }
  return (input.substring(bodyStart), input.length);
}

int? _tryParseMatrix(
  String input,
  int i,
  int depth,
  MathParseBudget cap,
  List<MathNode> nodes,
) {
  if (!input.startsWith(r'\begin{pmatrix}', i) &&
      !input.startsWith(r'\begin{bmatrix}', i) &&
      !input.startsWith(r'\begin{matrix}', i)) {
    return null;
  }
  final envEnd = input.indexOf('}', i);
  final envName = input.substring(i + 7, envEnd);
  final closeTag = '\\end{$envName}';
  final closeIdx = cap.unclosedEnvs.contains(envName)
      ? -1
      : input.indexOf(closeTag, envEnd + 1);
  if (closeIdx < 0) {
    cap.unclosedEnvs.add(envName);
    return null;
  }
  if (closeIdx <= envEnd || !cap.takeNode()) return null;
  final body = input.substring(envEnd + 1, closeIdx);
  final rows = <List<List<MathNode>>>[];
  for (final rawRow in body.split(r'\\')) {
    if (rawRow.trim().isEmpty) continue;
    if (cap.remainingMatrixCells <= 0 || cap.remainingNodes <= 0) break;
    final cells = <List<MathNode>>[];
    for (final rawCell in rawRow.split('&')) {
      if (!cap.takeMatrixCell() || cap.remainingNodes <= 0) break;
      cells.add(parseMathNodes(rawCell.trim(), depth: depth + 1, budget: cap));
    }
    if (cells.isNotEmpty) rows.add(cells);
  }
  nodes.add(MathMatrixNode(rows));
  return closeIdx + closeTag.length;
}

int? _parseScript(
  String input,
  int i,
  int depth,
  MathParseBudget cap,
  StringBuffer buf,
  List<MathNode> nodes,
) {
  final MathNode base;
  if (buf.isNotEmpty) {
    final raw = buf.toString();
    buf.clear();
    if (raw.length > 1) {
      if (cap.takeNode()) {
        nodes.add(
          MathTextNode(substituteMathSymbols(raw.substring(0, raw.length - 1))),
        );
      }
      if (!cap.takeNode()) return null;
      base = MathTextNode(substituteMathSymbols(raw[raw.length - 1]));
    } else {
      if (!cap.takeNode()) return null;
      base = MathTextNode(substituteMathSymbols(raw));
    }
  } else if (nodes.isNotEmpty) {
    base = nodes.removeLast();
  } else {
    if (!cap.takeNode()) return null;
    base = const MathTextNode('');
  }
  if (!cap.takeNode()) {
    nodes.add(base);
    return null;
  }
  List<MathNode>? sup, sub;
  var pos = i;
  while (pos < input.length && (input[pos] == '^' || input[pos] == '_')) {
    final isSup = input[pos] == '^';
    final (grp, nextPos) = _readGroup(input, pos + 1);
    final parsed = parseMathNodes(grp, depth: depth + 1, budget: cap);
    if (isSup) {
      sup = parsed;
    } else {
      sub = parsed;
    }
    pos = nextPos;
  }
  nodes.add(MathScriptNode(base: base, sup: sup, sub: sub));
  return pos;
}

/// Pure-Dart TeX AST parser with hard node/matrix-cell budgets.
List<MathNode> parseMathNodes(
  String input, {
  int depth = 0,
  MathParseBudget? budget,
}) {
  final cap = budget ?? MathParseBudget();
  if (cap.remainingNodes <= 0) return const <MathNode>[];
  if (depth >= _kMaxMathDepth) {
    return cap.takeNode()
        ? <MathNode>[MathTextNode(substituteMathSymbols(input))]
        : const <MathNode>[];
  }
  final nodes = <MathNode>[];
  final buf = StringBuffer();
  void flushText() {
    if (buf.isEmpty) return;
    if (cap.takeNode()) {
      nodes.add(MathTextNode(substituteMathSymbols(buf.toString())));
    }
    buf.clear();
  }

  var i = 0;
  while (i < input.length && cap.remainingNodes > 0) {
    final matrixNext = _tryParseMatrix(input, i, depth, cap, nodes);
    if (matrixNext != null) {
      if (buf.isNotEmpty) {
        final matrix = nodes.removeLast();
        flushText();
        nodes.add(matrix);
      }
      i = matrixNext;
      continue;
    }
    if (input.startsWith(r'\frac', i)) {
      flushText();
      final (numStr, p1) = _readGroup(input, i + 5);
      final (denStr, p2) = _readGroup(input, p1);
      if (!cap.takeNode()) break;
      nodes.add(
        MathFracNode(
          parseMathNodes(numStr, depth: depth + 1, budget: cap),
          parseMathNodes(denStr, depth: depth + 1, budget: cap),
        ),
      );
      i = p2;
      continue;
    }
    if (input.startsWith(r'\sqrt', i)) {
      flushText();
      final (radStr, p1) = _readGroup(input, i + 5);
      if (!cap.takeNode()) break;
      nodes.add(
        MathSqrtNode(parseMathNodes(radStr, depth: depth + 1, budget: cap)),
      );
      i = p1;
      continue;
    }
    if (input[i] == '^' || input[i] == '_') {
      final nextPos = _parseScript(input, i, depth, cap, buf, nodes);
      if (nextPos == null) break;
      i = nextPos;
      continue;
    }
    if (input[i] == r'\') {
      final cmdEnd = readMathCommandEnd(input, i);
      final cmd = input.substring(i, cmdEnd);
      if (cmd == r'\left' || cmd == r'\right') {
        i = cmdEnd;
        continue;
      }
      if (cmd == r'\text' || cmd == r'\mathrm' || cmd == r'\mathbf') {
        final (grp, nextPos) = _readGroup(input, cmdEnd);
        buf.write(grp);
        i = nextPos;
        continue;
      }
      buf.write(kMathSymbols[cmd] ?? cmd.substring(1));
      i = cmdEnd;
      continue;
    }
    if (input[i] == '{' || input[i] == '}') {
      i++;
      continue;
    }
    buf.write(input[i]);
    i++;
  }
  flushText();
  return nodes;
}

final RegExp _kTexFracPattern = RegExp(r'\\frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}');
final RegExp _kTexSqrtPattern = RegExp(r'\\sqrt\s*\{([^{}]*)\}');
final RegExp _kTexSupPattern = RegExp(r'\^\{([^{}]+)\}|\^([A-Za-z0-9+\-=()])');
final RegExp _kTexSubPattern = RegExp(r'_\{([^{}]+)\}|_([A-Za-z0-9+\-=()])');
final RegExp _kCollapseWsPattern = RegExp(r'\s+');

/// Converts TeX commands, fractions, roots, superscripts, and subscripts into
/// copyable Unicode glyphs rendered in `NotoSansMath`.
String renderInlineMathUnicode(String tex) {
  var out = tex.trim();
  for (var pass = 0; pass < 4 && out.contains(r'\frac'); pass++) {
    out = out.replaceAllMapped(_kTexFracPattern, (m) {
      final num = m.group(1)!.trim(), den = m.group(2)!.trim();
      final left = !num.contains(' ') && num.length <= 3 ? num : '($num)';
      final right = !den.contains(' ') && den.length <= 3 ? den : '($den)';
      return '$left/$right';
    });
  }
  out = out.replaceAllMapped(_kTexSqrtPattern, (m) {
    final inner = m.group(1)!.trim();
    return inner.length <= 2 ? '√$inner' : '√($inner)';
  });
  out = substituteMathSymbols(out);
  String applyScript(
    String s,
    RegExp pat,
    String prefix,
    String from,
    String to,
  ) => s.replaceAllMapped(pat, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, from, to);
    return mapped ?? '$prefix${m.group(1) != null ? '{$body}' : body}';
  });
  out = applyScript(out, _kTexSupPattern, '^', _kSupFrom, _kSupTo);
  out = applyScript(out, _kTexSubPattern, '_', _kSubFrom, _kSubTo);
  return out
      .replaceAll('{', '')
      .replaceAll('}', '')
      .replaceAll(_kCollapseWsPattern, ' ')
      .trim();
}

String? _toUnicodeScript(String raw, String from, String to) {
  final buf = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch == ' ') continue;
    final idx = from.indexOf(ch);
    if (idx < 0) return null;
    buf.write(to[idx]);
  }
  return buf.isEmpty ? null : buf.toString();
}

const String _kSupFrom = '0123456789+-=()niabcdefghjklmoprstuvwxyz';
const String _kSupTo = '⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿⁱᵃᵇᶜᵈᵉᶠᵍʰʲᵏˡᵐᵒᵖʳˢᵗᵘᵛʷˣʸᶻ';
const String _kSubFrom = '0123456789+-=()aehijklmnoprstuvx';
const String _kSubTo = '₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ';
