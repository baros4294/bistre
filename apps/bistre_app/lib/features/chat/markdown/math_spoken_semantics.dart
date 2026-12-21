import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'math_fraction_layout.dart';

/// Maximum recursion depth for spoken math serialization, matching the AST parser cap.
const int kMaxMathSpokenDepth = 16;

const int _kMaxFallbackTailChars = 96;

/// Non-Greek symbol overrides; Greek letters and direct TeX names are derived from `kMathSymbols`.
const Map<String, String> _kSpokenOverrides = <String, String>{
  '∏': 'product',
  '∫': 'integral',
  '∮': 'contour integral',
  '∂': 'partial derivative',
  '∞': 'infinity',
  '±': 'plus or minus',
  '∓': 'minus or plus',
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

final Map<String, String> _kSpokenSymbols = () {
  final map = <String, String>{..._kSpokenOverrides};
  for (final e in kMathSymbols.entries) {
    final sym = e.value;
    if (sym.trim().isEmpty || map.containsKey(sym) || e.key.contains('{')) {
      continue;
    }
    final name = e.key.substring(1);
    final isUpper = name.codeUnitAt(0) >= 65 && name.codeUnitAt(0) <= 90;
    map[sym] = isUpper ? 'capital ${name.toLowerCase()}' : name;
  }
  return map;
}();

final RegExp _kMultiSpacePattern = RegExp(r'\s+');
final RegExp _kSpaceBeforePunctPattern = RegExp(r'\s+([,;:،])');

/// Serializes a parsed `MathNode` AST into a localized spoken phrase suitable
/// for `Semantics.label` and `TextSpan.semanticsLabel`.
String serializeMathAstToSpoken(
  List<MathNode> nodes,
  BistreLocalizationController l10n,
) {
  final normalized = _normalizeSpoken(
    _MathSpokenWriter(l10n).writeList(nodes, 0),
  );
  return normalized.isEmpty
      ? l10n.t(L10nKey.chatMathSpokenFormulaFallback)
      : normalized;
}

final class _MathSpokenWriter {
  _MathSpokenWriter(this.l10n);

  final BistreLocalizationController l10n;
  int _nodes = kMaxMathAstNodes;
  int _cells = kMaxMathMatrixCells;

  String writeList(List<MathNode> nodes, int depth) {
    if (nodes.isEmpty) return '';
    if (depth >= kMaxMathSpokenDepth || _nodes <= 0) {
      return _fallbackPlainNodes(nodes);
    }
    final parts = <String>[];
    for (var i = 0; i < nodes.length; i++) {
      if (_nodes <= 0) {
        final tail = _fallbackPlainNodes(nodes.sublist(i));
        if (tail.isNotEmpty) parts.add(tail);
        break;
      }
      _nodes--;
      final spoken = _writeNode(nodes[i], depth);
      if (spoken.isNotEmpty) parts.add(spoken);
    }
    return parts.join(' ');
  }

  String _writeNorm(List<MathNode> nodes, int depth) =>
      _normalizeSpoken(writeList(nodes, depth));

  String _writeNode(MathNode node, int depth) => switch (node) {
    MathTextNode(:final text) => _speakText(text),
    MathFracNode() => _speakFraction(node, depth),
    MathSqrtNode(:final body) => _speakSqrt(body, depth),
    MathScriptNode() => _speakScript(node, depth),
    MathMatrixNode(:final rows) => _speakMatrix(rows, depth),
  };

  String _speakFraction(MathFracNode node, int depth) {
    final numText = _writeNorm(node.num, depth + 1);
    final denText = _writeNorm(node.den, depth + 1);
    if (numText.isEmpty && denText.isEmpty) return '';
    final nested =
        depth >= 2 || _hasCompound(node.num) || _hasCompound(node.den);
    return l10n.t(
      nested
          ? L10nKey.chatMathSpokenFractionNested
          : L10nKey.chatMathSpokenFraction,
      <String, Object?>{'numerator': numText, 'denominator': denText},
    );
  }

  String _speakSqrt(List<MathNode> body, int depth) {
    final radicand = _writeNorm(body, depth + 1);
    if (radicand.isEmpty) return '';
    final simple = depth == 0 && _isSimpleRadicand(body);
    return l10n.t(
      simple ? L10nKey.chatMathSpokenSqrt : L10nKey.chatMathSpokenSqrtNested,
      <String, Object?>{'radicand': radicand},
    );
  }

  String _speakScript(MathScriptNode node, int depth) {
    final baseText = _normalizeSpoken(_writeNode(node.base, depth + 1));
    final supText = node.sup == null ? '' : _writeNorm(node.sup!, depth + 1);
    final subText = node.sub == null ? '' : _writeNorm(node.sub!, depth + 1);
    if (subText.isNotEmpty && supText.isNotEmpty) {
      return l10n.t(L10nKey.chatMathSpokenScriptBoth, <String, Object?>{
        'base': baseText,
        'index': subText,
        'exponent': supText,
      });
    }
    if (supText.isNotEmpty) {
      final key = switch (supText) {
        '2' => L10nKey.chatMathSpokenSquared,
        '3' => L10nKey.chatMathSpokenCubed,
        _ => L10nKey.chatMathSpokenSuperscript,
      };
      return l10n.t(key, <String, Object?>{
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

  String _speakMatrix(List<List<List<MathNode>>> rows, int depth) {
    final spokenRows = <String>[];
    var maxCols = 0;
    for (final row in rows) {
      if (_cells <= 0) break;
      final cellTexts = <String>[];
      for (final cell in row) {
        if (_cells <= 0) break;
        _cells--;
        cellTexts.add(_writeNorm(cell, depth + 1));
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
}

bool _hasCompound(List<MathNode> nodes) => nodes.any(
  (n) => n is MathFracNode || n is MathSqrtNode || n is MathMatrixNode,
);

bool _isSimpleRadicand(List<MathNode> body) {
  if (body.length != 1) return false;
  return switch (body.first) {
    MathTextNode(:final text) =>
      !text.contains('+') && !text.contains('-') && !text.contains('='),
    MathFracNode(:final num, :final den) =>
      !_hasCompound(num) && !_hasCompound(den),
    _ => false,
  };
}

String _speakText(String raw) {
  if (raw.isEmpty) return '';
  final out = StringBuffer();
  for (final rune in raw.runes) {
    final ch = String.fromCharCode(rune);
    final mapped = _kSpokenSymbols[ch];
    out.write(mapped != null ? ' $mapped ' : ch);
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
      if (spoken.isNotEmpty) out.write(out.isEmpty ? spoken : ' $spoken');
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
        }
      }
  }
}

String _normalizeSpoken(String input) => input
    .replaceAll(_kMultiSpacePattern, ' ')
    .replaceAllMapped(_kSpaceBeforePunctPattern, (m) => m.group(1)!)
    .trim();
