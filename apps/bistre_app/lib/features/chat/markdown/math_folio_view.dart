import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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

  /// Converts TeX commands, fractions, roots, superscripts, and subscripts into clean
  /// copyable Unicode glyphs rendered in `NotoSansMath`.
  static String renderInlineUnicode(String tex) => _renderInlineMath(tex);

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

    final rendered = Directionality(
      textDirection: TextDirection.ltr,
      child: _MathExprWidget(
        nodes: _parseMathNodes(widget.latex.trim()),
        style: mathStyle,
        hairlineColor: theme.inkSecondary,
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
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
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

sealed class _MathNode {
  const _MathNode();
}

final class _MathText extends _MathNode {
  const _MathText(this.text);
  final String text;
}

final class _MathFrac extends _MathNode {
  const _MathFrac(this.num, this.den);
  final List<_MathNode> num;
  final List<_MathNode> den;
}

final class _MathSqrt extends _MathNode {
  const _MathSqrt(this.body);
  final List<_MathNode> body;
}

final class _MathScript extends _MathNode {
  const _MathScript({required this.base, this.sup, this.sub});
  final _MathNode base;
  final List<_MathNode>? sup;
  final List<_MathNode>? sub;
}

final class _MathMatrix extends _MathNode {
  const _MathMatrix(this.rows);
  final List<List<List<_MathNode>>> rows;
}

class _MathExprWidget extends StatelessWidget {
  const _MathExprWidget({
    required this.nodes,
    required this.style,
    required this.hairlineColor,
  });

  final List<_MathNode> nodes;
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

  Widget _buildNode(_MathNode node) {
    final fontSize = style.fontSize ?? 16.0;
    return switch (node) {
      _MathText(:final text) => Text.rich(TextSpan(text: text, style: style)),
      _MathFrac(:final num, :final den) => Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _MathExprWidget(
                nodes: num,
                style: style.copyWith(fontSize: fontSize * 0.84),
                hairlineColor: hairlineColor,
              ),
              Container(
                margin: const EdgeInsetsDirectional.symmetric(vertical: 2),
                height: 1.2,
                color: hairlineColor,
              ),
              _MathExprWidget(
                nodes: den,
                style: style.copyWith(fontSize: fontSize * 0.84),
                hairlineColor: hairlineColor,
              ),
            ],
          ),
        ),
      ),
      _MathSqrt(:final body) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              text: _radicalGlyph,
              style: style.copyWith(fontSize: fontSize * 1.08),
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
                style: style.copyWith(fontSize: fontSize * 0.94),
                hairlineColor: hairlineColor,
              ),
            ),
          ),
        ],
      ),
      _MathScript(:final base, :final sup, :final sub) => Row(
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
                    style: style.copyWith(fontSize: fontSize * 0.68),
                    hairlineColor: hairlineColor,
                  ),
                ),
              if (sub != null)
                Transform.translate(
                  offset: Offset(0, fontSize * 0.14),
                  child: _MathExprWidget(
                    nodes: sub,
                    style: style.copyWith(fontSize: fontSize * 0.68),
                    hairlineColor: hairlineColor,
                  ),
                ),
            ],
          ),
        ],
      ),
      _MathMatrix(:final rows) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              text: _openBracketGlyph,
              style: style.copyWith(fontSize: fontSize * 1.45),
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
                            style: style.copyWith(fontSize: fontSize * 0.92),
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
              style: style.copyWith(fontSize: fontSize * 1.45),
            ),
          ),
        ],
      ),
    };
  }
}

const int _kMaxMathDepth = 16;

List<_MathNode> _parseMathNodes(String input, {int depth = 0}) {
  if (depth >= _kMaxMathDepth) {
    return <_MathNode>[_MathText(_substituteSymbols(input))];
  }
  final nodes = <_MathNode>[];
  var i = 0;
  final buf = StringBuffer();

  void flushText() {
    if (buf.isNotEmpty) {
      nodes.add(_MathText(_substituteSymbols(buf.toString())));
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
        final end = _readCommandEnd(input, pos);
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

  while (i < input.length) {
    if (input.startsWith(r'\begin{pmatrix}', i) ||
        input.startsWith(r'\begin{bmatrix}', i) ||
        input.startsWith(r'\begin{matrix}', i)) {
      flushText();
      final envEnd = input.indexOf('}', i);
      final envName = input.substring(i + 7, envEnd);
      final closeTag = '\\end{$envName}';
      final closeIdx = input.indexOf(closeTag, envEnd + 1);
      if (closeIdx > envEnd) {
        final body = input.substring(envEnd + 1, closeIdx);
        final rows = body
            .split(r'\\')
            .where((r) => r.trim().isNotEmpty)
            .map(
              (row) => row
                  .split('&')
                  .map((cell) => _parseMathNodes(cell.trim(), depth: depth + 1))
                  .toList(growable: false),
            )
            .toList(growable: false);
        nodes.add(_MathMatrix(rows));
        i = closeIdx + closeTag.length;
        continue;
      }
    }

    if (input.startsWith(r'\frac', i)) {
      flushText();
      final (numStr, p1) = readGroup(i + 5);
      final (denStr, p2) = readGroup(p1);
      nodes.add(
        _MathFrac(
          _parseMathNodes(numStr, depth: depth + 1),
          _parseMathNodes(denStr, depth: depth + 1),
        ),
      );
      i = p2;
      continue;
    }

    if (input.startsWith(r'\sqrt', i)) {
      flushText();
      final (radStr, p1) = readGroup(i + 5);
      nodes.add(_MathSqrt(_parseMathNodes(radStr, depth: depth + 1)));
      i = p1;
      continue;
    }

    if (input[i] == '^' || input[i] == '_') {
      _MathNode base;
      if (buf.isNotEmpty) {
        final raw = buf.toString();
        buf.clear();
        if (raw.length > 1) {
          nodes.add(
            _MathText(_substituteSymbols(raw.substring(0, raw.length - 1))),
          );
          base = _MathText(_substituteSymbols(raw[raw.length - 1]));
        } else {
          base = _MathText(_substituteSymbols(raw));
        }
      } else if (nodes.isNotEmpty) {
        base = nodes.removeLast();
      } else {
        base = const _MathText('');
      }

      List<_MathNode>? sup;
      List<_MathNode>? sub;
      while (i < input.length && (input[i] == '^' || input[i] == '_')) {
        final isSup = input[i] == '^';
        final (grp, nextPos) = readGroup(i + 1);
        if (isSup) {
          sup = _parseMathNodes(grp, depth: depth + 1);
        } else {
          sub = _parseMathNodes(grp, depth: depth + 1);
        }
        i = nextPos;
      }
      nodes.add(_MathScript(base: base, sup: sup, sub: sub));
      continue;
    }

    if (input[i] == r'\') {
      final cmdEnd = _readCommandEnd(input, i);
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
      buf.write(_mathSymbols[cmd] ?? cmd.substring(1));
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

int _readCommandEnd(String s, int start) {
  var pos = start + 1;
  while (pos < s.length) {
    final cu = s.codeUnitAt(pos);
    if (!((cu >= 65 && cu <= 90) || (cu >= 97 && cu <= 122))) break;
    pos++;
  }
  return pos == start + 1 && pos < s.length ? pos + 1 : pos;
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
    final mapped = _toUnicodeScript(body, _kSuperscripts);
    return mapped ?? '^${m.group(1) != null ? '{$body}' : body}';
  });
  out = out.replaceAllMapped(_kTexSubPattern, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, _kSubscripts);
    return mapped ?? '_${m.group(1) != null ? '{$body}' : body}';
  });
  return out
      .replaceAll('{', '')
      .replaceAll('}', '')
      .replaceAll(_kCollapseWsPattern, ' ')
      .trim();
}

String? _toUnicodeScript(String raw, Map<String, String> table) {
  final buf = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch == ' ') continue;
    final mapped = table[ch];
    if (mapped == null) return null;
    buf.write(mapped);
  }
  return buf.isEmpty ? null : buf.toString();
}

const Map<String, String> _kSuperscripts = <String, String>{
  '0': '⁰',
  '1': '¹',
  '2': '²',
  '3': '³',
  '4': '⁴',
  '5': '⁵',
  '6': '⁶',
  '7': '⁷',
  '8': '⁸',
  '9': '⁹',
  '+': '⁺',
  '-': '⁻',
  '=': '⁼',
  '(': '⁽',
  ')': '⁾',
  'n': 'ⁿ',
  'i': 'ⁱ',
  'a': 'ᵃ',
  'b': 'ᵇ',
  'c': 'ᶜ',
  'd': 'ᵈ',
  'e': 'ᵉ',
  'f': 'ᶠ',
  'g': 'ᵍ',
  'h': 'ʰ',
  'j': 'ʲ',
  'k': 'ᵏ',
  'l': 'ˡ',
  'm': 'ᵐ',
  'o': 'ᵒ',
  'p': 'ᵖ',
  'r': 'ʳ',
  's': 'ˢ',
  't': 'ᵗ',
  'u': 'ᵘ',
  'v': 'ᵛ',
  'w': 'ʷ',
  'x': 'ˣ',
  'y': 'ʸ',
  'z': 'ᶻ',
};

const Map<String, String> _kSubscripts = <String, String>{
  '0': '₀',
  '1': '₁',
  '2': '₂',
  '3': '₃',
  '4': '₄',
  '5': '₅',
  '6': '₆',
  '7': '₇',
  '8': '₈',
  '9': '₉',
  '+': '₊',
  '-': '₋',
  '=': '₌',
  '(': '₍',
  ')': '₎',
  'a': 'ₐ',
  'e': 'ₑ',
  'h': 'ₕ',
  'i': 'ᵢ',
  'j': 'ⱼ',
  'k': 'ₖ',
  'l': 'ₗ',
  'm': 'ₘ',
  'n': 'ₙ',
  'o': 'ₒ',
  'p': 'ₚ',
  'r': 'ᵣ',
  's': 'ₛ',
  't': 'ₜ',
  'u': 'ᵤ',
  'v': 'ᵥ',
  'x': 'ₓ',
};

String _substituteSymbols(String input) {
  var out = input.replaceAllMapped(
    RegExp(r'\\(?:text|mathrm|mathbf)\{([^}]*)\}'),
    (m) => ' ${m.group(1) ?? ''}',
  );
  // Match whole TeX command names so shorter prefixes (`\le`, `\subset`) never
  // corrupt longer commands (`\leftarrow`, `\subseteq`, `\left`).
  out = out.replaceAllMapped(_kTexCommandPattern, (m) {
    final cmd = m.group(0)!;
    if (cmd == r'\left' || cmd == r'\right') return '';
    return _mathSymbols[cmd] ?? cmd;
  });
  return out.replaceAll(RegExp(r'\s+'), ' ').trim();
}

const Map<String, String> _mathSymbols = <String, String>{
  r'\alpha': 'α',
  r'\beta': 'β',
  r'\gamma': 'γ',
  r'\delta': 'δ',
  r'\epsilon': 'ε',
  r'\varepsilon': 'ε',
  r'\zeta': 'ζ',
  r'\eta': 'η',
  r'\theta': 'θ',
  r'\lambda': 'λ',
  r'\mu': 'μ',
  r'\nu': 'ν',
  r'\xi': 'ξ',
  r'\pi': 'π',
  r'\rho': 'ρ',
  r'\sigma': 'σ',
  r'\tau': 'τ',
  r'\phi': 'φ',
  r'\varphi': 'φ',
  r'\chi': 'χ',
  r'\psi': 'ψ',
  r'\omega': 'ω',
  r'\Gamma': 'Γ',
  r'\Delta': 'Δ',
  r'\Theta': 'Θ',
  r'\Lambda': 'Λ',
  r'\Pi': 'Π',
  r'\Sigma': 'Σ',
  r'\Phi': 'Φ',
  r'\Psi': 'Ψ',
  r'\Omega': 'Ω',
  r'\sum': '∑',
  r'\prod': '∏',
  r'\int': '∫',
  r'\oint': '∮',
  r'\partial': '∂',
  r'\nabla': '∇',
  r'\infty': '∞',
  r'\pm': '±',
  r'\mp': '∓',
  r'\times': '×',
  r'\cdot': '·',
  r'\div': '÷',
  r'\leq': '≤',
  r'\le': '≤',
  r'\geq': '≥',
  r'\ge': '≥',
  r'\neq': '≠',
  r'\ne': '≠',
  r'\approx': '≈',
  r'\equiv': '≡',
  r'\sim': '∼',
  r'\propto': '∝',
  r'\to': '→',
  r'\rightarrow': '→',
  r'\leftarrow': '←',
  r'\Rightarrow': '⇒',
  r'\Leftarrow': '⇐',
  r'\iff': '⇔',
  r'\in': '∈',
  r'\notin': '∉',
  r'\subset': '⊂',
  r'\subseteq': '⊆',
  r'\cup': '∪',
  r'\cap': '∩',
  r'\forall': '∀',
  r'\exists': '∃',
  r'\mathbb{R}': 'ℝ',
  r'\mathbb{N}': 'ℕ',
  r'\mathbb{Z}': 'ℤ',
  r'\mathbb{C}': 'ℂ',
  r'\quad': '  ',
  r'\,': ' ',
};
