import 'package:flutter/widgets.dart';

import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'math_fraction_layout.dart';

/// Maximum recursion depth for spoken math serialization, matching the AST parser cap.
const int kMaxMathSpokenDepth = 16;

/// Maximum characters emitted for a truncated plain-text fallback tail.
const int _kMaxFallbackTailChars = 96;

/// Maps Unicode glyphs produced by `kMathSymbols` and basic math operators to
/// unambiguous spoken forms so screen readers never drop or mispronounce them.
const Map<String, String> kSpokenMathSymbols = <String, String>{
  'α': 'alpha',
  'β': 'beta',
  'γ': 'gamma',
  'δ': 'delta',
  'ε': 'epsilon',
  'ζ': 'zeta',
  'η': 'eta',
  'θ': 'theta',
  'λ': 'lambda',
  'μ': 'mu',
  'ν': 'nu',
  'ξ': 'xi',
  'π': 'pi',
  'ρ': 'rho',
  'σ': 'sigma',
  'τ': 'tau',
  'φ': 'phi',
  'χ': 'chi',
  'ψ': 'psi',
  'ω': 'omega',
  'Γ': 'capital gamma',
  'Δ': 'capital delta',
  'Θ': 'capital theta',
  'Λ': 'capital lambda',
  'Π': 'capital pi',
  'Σ': 'capital sigma',
  'Φ': 'capital phi',
  'Ψ': 'capital psi',
  'Ω': 'capital omega',
  '∑': 'sum',
  '∏': 'product',
  '∫': 'integral',
  '∮': 'contour integral',
  '∂': 'partial derivative',
  '∇': 'nabla',
  '∞': 'infinity',
  '±': 'plus or minus',
  '∓': 'minus or plus',
  '×': 'times',
  '·': 'dot',
  '÷': 'divided by',
  '≤': 'less than or equal to',
  '≥': 'greater than or equal to',
  '≠': 'not equal to',
  '≈': 'approximately equal to',
  '≡': 'equivalent to',
  '∼': 'similar to',
  '∝': 'proportional to',
  '→': 'right arrow',
  '←': 'left arrow',
  '⇒': 'implies',
  '⇐': 'implied by',
  '⇔': 'if and only if',
  '∈': 'element of',
  '∉': 'not an element of',
  '⊂': 'subset of',
  '⊆': 'subset or equal to',
  '∪': 'union',
  '∩': 'intersection',
  '∀': 'for all',
  '∃': 'there exists',
  'ℝ': 'real numbers',
  'ℕ': 'natural numbers',
  'ℤ': 'integers',
  'ℂ': 'complex numbers',
  '+': 'plus',
  '-': 'minus',
  '=': 'equals',
  '<': 'less than',
  '>': 'greater than',
};

final RegExp _kMultiSpacePattern = RegExp(r'\s+');
final RegExp _kSpaceBeforePunctPattern = RegExp(r'\s+([,;:،])');

final class _SpokenBudget {
  int remainingNodes = kMaxMathAstNodes;
  int remainingMatrixCells = kMaxMathMatrixCells;

  bool takeNode() {
    if (remainingNodes <= 0) return false;
    remainingNodes--;
    return true;
  }

  bool takeMatrixCell() {
    if (remainingMatrixCells <= 0) return false;
    remainingMatrixCells--;
    return true;
  }
}

/// Serializes a parsed `MathNode` AST into a localized spoken phrase suitable
/// for `Semantics.label` and `TextSpan.semanticsLabel`.
String serializeMathAstToSpoken(
  List<MathNode> nodes,
  BistreLocalizationController l10n,
) {
  final budget = _SpokenBudget();
  final raw = _serializeList(nodes, l10n, budget, 0);
  final normalized = _normalizeSpoken(raw);
  if (normalized.isEmpty) {
    return l10n.t(L10nKey.chatMathSpokenFormulaFallback);
  }
  return normalized;
}

String _serializeList(
  List<MathNode> nodes,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  if (nodes.isEmpty) return '';
  if (depth >= kMaxMathSpokenDepth || budget.remainingNodes <= 0) {
    return _fallbackPlainNodes(nodes);
  }
  final parts = <String>[];
  for (var i = 0; i < nodes.length; i++) {
    if (!budget.takeNode()) {
      final tail = _fallbackPlainNodes(nodes.sublist(i));
      if (tail.isNotEmpty) parts.add(tail);
      break;
    }
    final spoken = _serializeNode(nodes[i], l10n, budget, depth);
    if (spoken.isNotEmpty) parts.add(spoken);
  }
  return parts.join(' ');
}

String _serializeNode(
  MathNode node,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  return switch (node) {
    MathTextNode(:final text) => _speakText(text),
    MathFracNode(:final num, :final den) => _speakFraction(
      num,
      den,
      l10n,
      budget,
      depth,
    ),
    MathSqrtNode(:final body) => _speakSqrt(body, l10n, budget, depth),
    MathScriptNode(:final base, :final sup, :final sub) => _speakScript(
      base,
      sup,
      sub,
      l10n,
      budget,
      depth,
    ),
    MathMatrixNode(:final rows) => _speakMatrix(rows, l10n, budget, depth),
  };
}

String _speakFraction(
  List<MathNode> num,
  List<MathNode> den,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  final numText = _normalizeSpoken(
    _serializeList(num, l10n, budget, depth + 1),
  );
  final denText = _normalizeSpoken(
    _serializeList(den, l10n, budget, depth + 1),
  );
  if (numText.isEmpty && denText.isEmpty) return '';
  final isNested =
      depth >= 2 ||
      _containsStructuredNode(num) ||
      _containsStructuredNode(den);
  return l10n.t(
    isNested
        ? L10nKey.chatMathSpokenFractionNested
        : L10nKey.chatMathSpokenFraction,
    <String, Object?>{'numerator': numText, 'denominator': denText},
  );
}

String _speakSqrt(
  List<MathNode> body,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  final radicand = _normalizeSpoken(
    _serializeList(body, l10n, budget, depth + 1),
  );
  if (radicand.isEmpty) return '';
  final isSimple = depth == 0 && _isSimpleRadicand(body);
  return l10n.t(
    isSimple ? L10nKey.chatMathSpokenSqrt : L10nKey.chatMathSpokenSqrtNested,
    <String, Object?>{'radicand': radicand},
  );
}

String _speakScript(
  MathNode base,
  List<MathNode>? sup,
  List<MathNode>? sub,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  final baseText = _normalizeSpoken(
    _serializeNode(base, l10n, budget, depth + 1),
  );
  final supText = sup == null
      ? ''
      : _normalizeSpoken(_serializeList(sup, l10n, budget, depth + 1));
  final subText = sub == null
      ? ''
      : _normalizeSpoken(_serializeList(sub, l10n, budget, depth + 1));
  if (subText.isNotEmpty && supText.isNotEmpty) {
    return l10n.t(L10nKey.chatMathSpokenScriptBoth, <String, Object?>{
      'base': baseText,
      'index': subText,
      'exponent': supText,
    });
  }
  if (supText.isNotEmpty) {
    if (supText == '2') {
      return l10n.t(L10nKey.chatMathSpokenSquared, <String, Object?>{
        'base': baseText,
      });
    }
    if (supText == '3') {
      return l10n.t(L10nKey.chatMathSpokenCubed, <String, Object?>{
        'base': baseText,
      });
    }
    return l10n.t(L10nKey.chatMathSpokenSuperscript, <String, Object?>{
      'base': baseText,
      'exponent': supText,
    });
  }
  if (subText.isNotEmpty) {
    return l10n.t(L10nKey.chatMathSpokenSubscript, <String, Object?>{
      'base': baseText,
      'index': subText,
    });
  }
  return baseText;
}

String _speakMatrix(
  List<List<List<MathNode>>> rows,
  BistreLocalizationController l10n,
  _SpokenBudget budget,
  int depth,
) {
  final spokenRows = <String>[];
  var maxCols = 0;
  for (final row in rows) {
    if (budget.remainingMatrixCells <= 0) break;
    final cellTexts = <String>[];
    for (final cell in row) {
      if (!budget.takeMatrixCell()) break;
      final text = _normalizeSpoken(
        _serializeList(cell, l10n, budget, depth + 1),
      );
      cellTexts.add(text);
    }
    if (cellTexts.isEmpty) continue;
    if (cellTexts.length > maxCols) maxCols = cellTexts.length;
    spokenRows.add(
      l10n.t(L10nKey.chatMathSpokenMatrixRow, <String, Object?>{
        'index': spokenRows.length + 1,
        'cells': cellTexts.join(', '),
      }),
    );
  }
  if (spokenRows.isEmpty) return '';
  return l10n.t(L10nKey.chatMathSpokenMatrix, <String, Object?>{
    'rows': spokenRows.length,
    'columns': maxCols,
    'content': spokenRows.join('; '),
  });
}

bool _containsStructuredNode(List<MathNode> nodes) {
  for (final n in nodes) {
    if (n is MathFracNode || n is MathSqrtNode || n is MathMatrixNode) {
      return true;
    }
  }
  return false;
}

bool _isSimpleRadicand(List<MathNode> body) {
  if (body.length != 1) return false;
  final single = body.first;
  if (single is MathTextNode) {
    final t = single.text.trim();
    return !t.contains('+') && !t.contains('-') && !t.contains('=');
  }
  if (single is MathFracNode) {
    return !_containsStructuredNode(single.num) &&
        !_containsStructuredNode(single.den);
  }
  return false;
}

String _speakText(String raw) {
  if (raw.isEmpty) return '';
  final out = StringBuffer();
  for (final rune in raw.runes) {
    final ch = String.fromCharCode(rune);
    final mapped = kSpokenMathSymbols[ch];
    if (mapped != null) {
      out
        ..write(' ')
        ..write(mapped)
        ..write(' ');
    } else {
      out.write(ch);
    }
  }
  return _normalizeSpoken(out.toString());
}

String _fallbackPlainNodes(List<MathNode> nodes) {
  final out = StringBuffer();
  _collectFallbackList(nodes, out, 0);
  final s = _normalizeSpoken(out.toString());
  return s.length <= _kMaxFallbackTailChars
      ? s
      : s.substring(0, _kMaxFallbackTailChars).trimRight();
}

void _collectFallbackList(List<MathNode> list, StringBuffer out, int level) {
  if (out.length >= _kMaxFallbackTailChars || level > 4) return;
  for (final node in list) {
    if (out.length >= _kMaxFallbackTailChars) return;
    _collectFallbackNode(node, out, level);
  }
}

void _collectFallbackNode(MathNode node, StringBuffer out, int level) {
  switch (node) {
    case MathTextNode(:final text):
      final spoken = _speakText(text);
      if (spoken.isNotEmpty) {
        if (out.isNotEmpty) out.write(' ');
        out.write(spoken);
      }
    case MathFracNode(:final num, :final den):
      _collectFallbackList(num, out, level + 1);
      _collectFallbackList(den, out, level + 1);
    case MathSqrtNode(:final body):
      _collectFallbackList(body, out, level + 1);
    case MathScriptNode(:final base, :final sup, :final sub):
      _collectFallbackNode(base, out, level + 1);
      if (sub != null) _collectFallbackList(sub, out, level + 1);
      if (sup != null) _collectFallbackList(sup, out, level + 1);
    case MathMatrixNode(:final rows):
      for (final row in rows) {
        for (final cell in row) {
          _collectFallbackList(cell, out, level + 1);
          if (out.length >= _kMaxFallbackTailChars) return;
        }
      }
  }
}

String _normalizeSpoken(String input) => input
    .replaceAll(_kMultiSpacePattern, ' ')
    .replaceAllMapped(_kSpaceBeforePunctPattern, (m) => m.group(1)!)
    .trim();

/// Builds an inline math `TextSpan` with Unicode glyphs and localized spoken semantics.
TextSpan buildInlineMathSpan({
  required String rendered,
  required String? spoken,
  required TextStyle baseStyle,
  required Color color,
  required bool isRtl,
}) => TextSpan(
  text: isRtl ? '\u2066$rendered\u2069' : rendered,
  semanticsLabel: spoken,
  style: baseStyle.copyWith(fontFamily: MathFontGate.family, color: color),
);
