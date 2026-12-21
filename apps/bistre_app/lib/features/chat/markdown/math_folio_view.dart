import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'math_fraction_layout.dart';
import 'math_spoken_semantics.dart';

/// Pure-Dart TeX math formula renderer backed by Bistre's bundled offline `NotoSansMath` font.
/// Zero WebView, zero third-party packages, zero Material/Cupertino dependencies.
/// Supports display `$$...$$` and inline `$...$`: fractions (`\frac`), superscripts (`^`),
/// subscripts (`_`), square roots (`\sqrt`), Greek symbols, operators, and matrices.
class MathFolioView extends StatefulWidget {
  const MathFolioView({
    super.key,
    required this.latex,
    required this.onCopyLatex,
    this.displayMode = true,
  });

  final String latex;
  final ValueChanged<String> onCopyLatex;
  final bool displayMode;

  /// Hard caps guarding against exponential/pathological TeX AST blowups (`3D D2-04`).
  static const int maxAstNodes = kMaxMathAstNodes,
      maxMatrixCells = kMaxMathMatrixCells;

  /// Converts TeX commands, fractions, roots, superscripts, and subscripts into clean
  /// copyable Unicode glyphs rendered in `NotoSansMath`.
  static String renderInlineUnicode(String tex) => _renderInlineMath(tex);

  /// Serializes inline TeX into a localized spoken phrase for screen readers.
  static String renderInlineSpoken(
    String tex,
    BistreLocalizationController l10n,
  ) => serializeMathAstToSpoken(_parseMathNodes(tex.trim()), l10n);

  /// Builds an inline math `TextSpan` with Unicode glyphs and localized spoken semantics.
  static TextSpan buildInlineSpan({
    required String latex,
    required TextStyle baseStyle,
    required Color color,
    required bool isRtl,
    BistreLocalizationController? l10n,
  }) {
    final rendered = _renderInlineMath(latex);
    return TextSpan(
      text: isRtl ? '\u2066$rendered\u2069' : rendered,
      semanticsLabel: l10n == null ? null : renderInlineSpoken(latex, l10n),
      style: baseStyle.copyWith(fontFamily: MathFontGate.family, color: color),
    );
  }

  @visibleForTesting
  static int debugCountAstNodes(String latex) =>
      countMathAstNodes(_parseMathNodes(latex.trim()));

  @visibleForTesting
  static int debugCountMatrixCells(String latex) =>
      countMathMatrixCells(_parseMathNodes(latex.trim()));

  @override
  State<MathFolioView> createState() => _MathFolioViewState();
}

class _MathFolioViewState extends State<MathFolioView> {
  bool _copied = false;
  Timer? _copiedTimer;

  void _copy() {
    widget.onCopyLatex(widget.latex);
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(MathFontGate.ensureLoaded());
    MathFontGate.ready.addListener(_onFontReady);
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    MathFontGate.ready.removeListener(_onFontReady);
    super.dispose();
  }

  void _onFontReady() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final baseSize = theme.typography.baseFontSizePx;
    final mathStyle = TextStyle(
      fontFamily: MathFontGate.family,
      fontSize: widget.displayMode ? baseSize * 1.18 : baseSize * 1.02,
      height: 1.35,
      color: theme.inkPrimary,
    );

    final nodes = _parseMathNodes(widget.latex.trim());
    final spokenText = serializeMathAstToSpoken(nodes, l10n);
    final rendered = Semantics(
      container: true,
      label: spokenText,
      excludeSemantics: true,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: _MathExprWidget(
          nodes: nodes,
          style: mathStyle,
          hairlineColor: theme.inkSecondary,
        ),
      ),
    );

    if (!widget.displayMode) {
      return rendered;
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.isDark
            ? theme.bgCanvas
            : theme.bgSurface.withValues(alpha: 0.55),
        borderRadius: BistreRadius.card,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 10, 12),
        child: Row(
          children: [
            Expanded(
              child: FocusableHorizontalScroller(
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
                  child: rendered,
                ),
              ),
            ),
            const SizedBox(width: 8),
            BistreIconButton(
              icon: _copied ? BistreUiIcon.check : BistreUiIcon.copy,
              size: 13,
              dimension: 28,
              color: _copied ? theme.statusOk : theme.inkMuted,
              semanticsLabel: l10n.t(L10nKey.chatMathCopyLatex),
              onPressed: _copy,
            ),
          ],
        ),
      ),
    );
  }
}

class _MathExprWidget extends StatelessWidget {
  const _MathExprWidget({
    required this.nodes,
    required this.style,
    required this.hairlineColor,
  });

  final List<MathNode> nodes;
  final TextStyle style;
  final Color hairlineColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [for (final n in nodes) _buildNode(n)],
    );
  }

  static const String _radicalGlyph = '√';
  static const String _openBracketGlyph = '[';
  static const String _closeBracketGlyph = ']';

  Widget _buildNode(MathNode node) {
    final rawFontSize = style.fontSize ?? 16.0;
    final fontSize = rawFontSize.isFinite ? rawFontSize.clamp(6.0, 72.0) : 16.0;
    double scaled(double factor) => (fontSize * factor).clamp(6.0, 72.0);
    return switch (node) {
      MathTextNode(:final text) => Text.rich(
        TextSpan(text: text, style: style),
      ),
      MathFracNode(:final num, :final den) => Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
        child: MathFractionBox(
          barColor: hairlineColor,
          numerator: _MathExprWidget(
            nodes: num,
            style: style.copyWith(fontSize: scaled(0.84)),
            hairlineColor: hairlineColor,
          ),
          denominator: _MathExprWidget(
            nodes: den,
            style: style.copyWith(fontSize: scaled(0.84)),
            hairlineColor: hairlineColor,
          ),
        ),
      ),
      MathSqrtNode(:final body) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              text: _radicalGlyph,
              style: style.copyWith(fontSize: scaled(1.08)),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: hairlineColor, width: 1.1)),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(2, 1, 3, 0),
              child: _MathExprWidget(
                nodes: body,
                style: style.copyWith(fontSize: scaled(0.94)),
                hairlineColor: hairlineColor,
              ),
            ),
          ),
        ],
      ),
      MathScriptNode(:final base, :final sup, :final sub) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildNode(base),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (sup != null)
                Transform.translate(
                  offset: Offset(0, -fontSize * 0.18),
                  child: _MathExprWidget(
                    nodes: sup,
                    style: style.copyWith(fontSize: scaled(0.68)),
                    hairlineColor: hairlineColor,
                  ),
                ),
              if (sub != null)
                Transform.translate(
                  offset: Offset(0, fontSize * 0.14),
                  child: _MathExprWidget(
                    nodes: sub,
                    style: style.copyWith(fontSize: scaled(0.68)),
                    hairlineColor: hairlineColor,
                  ),
                ),
            ],
          ),
        ],
      ),
      MathMatrixNode(:final rows) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              text: _openBracketGlyph,
              style: style.copyWith(fontSize: scaled(1.45)),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final row in rows)
                  Padding(
                    padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var c = 0; c < row.length; c++) ...[
                          if (c > 0) const SizedBox(width: 12),
                          _MathExprWidget(
                            nodes: row[c],
                            style: style.copyWith(fontSize: scaled(0.92)),
                            hairlineColor: hairlineColor,
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Text.rich(
            TextSpan(
              text: _closeBracketGlyph,
              style: style.copyWith(fontSize: scaled(1.45)),
            ),
          ),
        ],
      ),
    };
  }
}

const int _kMaxMathDepth = 16;

List<MathNode> _parseMathNodes(
  String input, {
  int depth = 0,
  MathParseBudget? budget,
}) {
  final cap = budget ?? MathParseBudget();
  if (cap.remainingNodes <= 0) return const <MathNode>[];
  if (depth >= _kMaxMathDepth) {
    if (!cap.takeNode()) return const <MathNode>[];
    return <MathNode>[MathTextNode(_substituteSymbols(input))];
  }
  final nodes = <MathNode>[];
  var i = 0;
  final buf = StringBuffer();

  void flushText() {
    if (buf.isNotEmpty) {
      if (cap.takeNode()) {
        nodes.add(MathTextNode(_substituteSymbols(buf.toString())));
      }
      buf.clear();
    }
  }

  (String, int) readGroup(int start) {
    var pos = start;
    while (pos < input.length && input[pos] == ' ') {
      pos++;
    }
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
        if (braceDepth == 0) {
          return (input.substring(bodyStart, pos), pos + 1);
        }
      }
      pos++;
    }
    return (input.substring(bodyStart), input.length);
  }

  while (i < input.length && cap.remainingNodes > 0) {
    if (input.startsWith(r'\begin{pmatrix}', i) ||
        input.startsWith(r'\begin{bmatrix}', i) ||
        input.startsWith(r'\begin{matrix}', i)) {
      flushText();
      final envEnd = input.indexOf('}', i);
      final envName = input.substring(i + 7, envEnd);
      final closeTag = '\\end{$envName}';
      final closeIdx = cap.unclosedEnvs.contains(envName)
          ? -1
          : input.indexOf(closeTag, envEnd + 1);
      if (closeIdx < 0) cap.unclosedEnvs.add(envName);
      if (closeIdx > envEnd) {
        if (!cap.takeNode()) break;
        final body = input.substring(envEnd + 1, closeIdx);
        final rows = <List<List<MathNode>>>[];
        for (final rawRow in body.split(r'\\')) {
          if (rawRow.trim().isEmpty) continue;
          if (cap.remainingMatrixCells <= 0 || cap.remainingNodes <= 0) break;
          final cells = <List<MathNode>>[];
          for (final rawCell in rawRow.split('&')) {
            if (!cap.takeMatrixCell() || cap.remainingNodes <= 0) break;
            cells.add(
              _parseMathNodes(rawCell.trim(), depth: depth + 1, budget: cap),
            );
          }
          if (cells.isNotEmpty) rows.add(cells);
        }
        nodes.add(MathMatrixNode(rows));
        i = closeIdx + closeTag.length;
        continue;
      }
    }

    if (input.startsWith(r'\frac', i)) {
      flushText();
      final (numStr, p1) = readGroup(i + 5);
      final (denStr, p2) = readGroup(p1);
      if (!cap.takeNode()) break;
      nodes.add(
        MathFracNode(
          _parseMathNodes(numStr, depth: depth + 1, budget: cap),
          _parseMathNodes(denStr, depth: depth + 1, budget: cap),
        ),
      );
      i = p2;
      continue;
    }

    if (input.startsWith(r'\sqrt', i)) {
      flushText();
      final (radStr, p1) = readGroup(i + 5);
      if (!cap.takeNode()) break;
      nodes.add(
        MathSqrtNode(_parseMathNodes(radStr, depth: depth + 1, budget: cap)),
      );
      i = p1;
      continue;
    }

    if (input[i] == '^' || input[i] == '_') {
      MathNode base;
      if (buf.isNotEmpty) {
        final raw = buf.toString();
        buf.clear();
        if (raw.length > 1) {
          if (cap.takeNode()) {
            nodes.add(
              MathTextNode(
                _substituteSymbols(raw.substring(0, raw.length - 1)),
              ),
            );
          }
          if (!cap.takeNode()) break;
          base = MathTextNode(_substituteSymbols(raw[raw.length - 1]));
        } else {
          if (!cap.takeNode()) break;
          base = MathTextNode(_substituteSymbols(raw));
        }
      } else if (nodes.isNotEmpty) {
        base = nodes.removeLast();
      } else {
        if (!cap.takeNode()) break;
        base = const MathTextNode('');
      }
      if (!cap.takeNode()) {
        nodes.add(base);
        break;
      }

      List<MathNode>? sup;
      List<MathNode>? sub;
      while (i < input.length && (input[i] == '^' || input[i] == '_')) {
        final isSup = input[i] == '^';
        final (grp, nextPos) = readGroup(i + 1);
        if (isSup) {
          sup = _parseMathNodes(grp, depth: depth + 1, budget: cap);
        } else {
          sub = _parseMathNodes(grp, depth: depth + 1, budget: cap);
        }
        i = nextPos;
      }
      nodes.add(MathScriptNode(base: base, sup: sup, sub: sub));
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
        final (grp, nextPos) = readGroup(cmdEnd);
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

final RegExp _kTexCommandPattern = RegExp(
  r'\\(?:mathbb\{[RNZC]\}|[A-Za-z]+|[,;])',
);
final RegExp _kTexFracPattern = RegExp(r'\\frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}');
final RegExp _kTexSqrtPattern = RegExp(r'\\sqrt\s*\{([^{}]*)\}');
final RegExp _kTexSupPattern = RegExp(r'\^\{([^{}]+)\}|\^([A-Za-z0-9+\-=()])');
final RegExp _kTexSubPattern = RegExp(r'_\{([^{}]+)\}|_([A-Za-z0-9+\-=()])');
final RegExp _kCollapseWsPattern = RegExp(r'\s+');

String _renderInlineMath(String tex) {
  var out = tex.trim();
  // Convert `\frac{num}{den}` iteratively (innermost first) into readable inline fractions.
  for (var pass = 0; pass < 4 && out.contains(r'\frac'); pass++) {
    out = out.replaceAllMapped(_kTexFracPattern, (m) {
      final num = m.group(1)!.trim();
      final den = m.group(2)!.trim();
      final numSimple = !num.contains(' ') && num.length <= 3;
      final denSimple = !den.contains(' ') && den.length <= 3;
      final left = numSimple ? num : '($num)';
      final right = denSimple ? den : '($den)';
      return '$left/$right';
    });
  }
  out = out.replaceAllMapped(_kTexSqrtPattern, (m) {
    final inner = m.group(1)!.trim();
    return inner.length <= 2 ? '√$inner' : '√($inner)';
  });
  out = _substituteSymbols(out);
  // Convert `^{...}` / `^x` and `_{...}` / `_x` to Unicode superscripts/subscripts when supported.
  out = out.replaceAllMapped(_kTexSupPattern, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, _kSupFrom, _kSupTo);
    return mapped ?? '^${m.group(1) != null ? '{$body}' : body}';
  });
  out = out.replaceAllMapped(_kTexSubPattern, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, _kSubFrom, _kSubTo);
    return mapped ?? '_${m.group(1) != null ? '{$body}' : body}';
  });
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

final RegExp _kTextMacroPattern = RegExp(
  r'\\(?:text|mathrm|mathbf)\{([^}]*)\}',
);
final RegExp _kWhitespaceRunPattern = RegExp(r'\s+');

String _substituteSymbols(String input) {
  var out = input.replaceAllMapped(
    _kTextMacroPattern,
    (m) => ' ${m.group(1) ?? ''}',
  );
  // Match whole TeX command names so shorter prefixes (`\le`, `\subset`) never
  // corrupt longer commands (`\leftarrow`, `\subseteq`, `\left`).
  out = out.replaceAllMapped(_kTexCommandPattern, (m) {
    final cmd = m.group(0)!;
    if (cmd == r'\left' || cmd == r'\right') return '';
    return kMathSymbols[cmd] ?? cmd;
  });
  return out.replaceAll(_kWhitespaceRunPattern, ' ').trim();
}
