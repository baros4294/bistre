import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Single-pass O(N) fraction layout (numerator over horizontal bar over denominator),
/// replacing nested `IntrinsicWidth` (`O(2^d)`) and clamping every geometry output finite.
class MathFractionBox extends MultiChildRenderObjectWidget {
  MathFractionBox({
    super.key,
    required Widget numerator,
    required Widget denominator,
    required this.barColor,
    this.barHeight = 1.2,
    this.gap = 2.0,
  }) : super(children: <Widget>[numerator, denominator]);

  final Color barColor;
  final double barHeight;
  final double gap;

  @override
  RenderMathFractionBox createRenderObject(BuildContext context) =>
      RenderMathFractionBox(barColor: barColor, barHeight: barHeight, gap: gap);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderMathFractionBox renderObject,
  ) {
    renderObject
      ..barColor = barColor
      ..barHeight = barHeight
      ..gap = gap;
  }
}

class _MathFractionParentData extends ContainerBoxParentData<RenderBox> {}

/// Single-pass `RenderBox` for stacked math fractions with finite, non-NaN geometry bounds.
class RenderMathFractionBox extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _MathFractionParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _MathFractionParentData> {
  RenderMathFractionBox({
    required Color barColor,
    required double barHeight,
    required double gap,
  }) : _barColor = barColor,
       _barHeight = barHeight,
       _gap = gap;

  Color _barColor;
  double _barHeight;
  double _gap;
  double _barY = 0;

  set barColor(Color value) {
    if (_barColor == value) return;
    _barColor = value;
    markNeedsPaint();
  }

  set barHeight(double value) {
    if (_barHeight == value) return;
    _barHeight = value;
    markNeedsLayout();
  }

  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MathFractionParentData) {
      child.parentData = _MathFractionParentData();
    }
  }

  static double _finite(double v) => (v.isFinite && v > 0.0) ? v : 0.0;

  @override
  void performLayout() {
    final numChild = firstChild;
    final denChild = numChild == null ? null : childAfter(numChild);
    if (numChild == null || denChild == null) {
      size = constraints.constrain(Size.zero);
      _barY = 0;
      return;
    }
    final loose = BoxConstraints(
      maxWidth: constraints.maxWidth.isFinite
          ? constraints.maxWidth
          : double.infinity,
    );
    numChild.layout(loose, parentUsesSize: true);
    denChild.layout(loose, parentUsesSize: true);
    final numW = _finite(numChild.size.width);
    final numH = _finite(numChild.size.height);
    final denW = _finite(denChild.size.width);
    final denH = _finite(denChild.size.height);
    final g = _finite(_gap);
    final bh = _finite(_barHeight);
    final w = math.max(numW, denW);
    final h = numH + g + bh + g + denH;
    size = constraints.constrain(Size(w, h));
    final finalW = _finite(size.width);
    (numChild.parentData! as _MathFractionParentData).offset = Offset(
      math.max(0.0, (finalW - numW) / 2.0),
      0.0,
    );
    _barY = numH + g;
    (denChild.parentData! as _MathFractionParentData).offset = Offset(
      math.max(0.0, (finalW - denW) / 2.0),
      _barY + bh + g,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!size.isFinite || size.isEmpty) return;
    final numChild = firstChild;
    final denChild = numChild == null ? null : childAfter(numChild);
    if (numChild == null || denChild == null) return;
    final numOffset = (numChild.parentData! as _MathFractionParentData).offset;
    final denOffset = (denChild.parentData! as _MathFractionParentData).offset;
    context.paintChild(numChild, offset + numOffset);
    final bh = _finite(_barHeight);
    if (bh > 0 && size.width > 0) {
      context.canvas.drawRect(
        Rect.fromLTWH(offset.dx, offset.dy + _barY, size.width, bh),
        Paint()..color = _barColor,
      );
    }
    context.paintChild(denChild, offset + denOffset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  double computeMinIntrinsicWidth(double height) {
    final a = firstChild?.getMinIntrinsicWidth(height) ?? 0.0;
    final b = firstChild == null
        ? 0.0
        : (childAfter(firstChild!)?.getMinIntrinsicWidth(height) ?? 0.0);
    return math.max(_finite(a), _finite(b));
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final a = firstChild?.getMaxIntrinsicWidth(height) ?? 0.0;
    final b = firstChild == null
        ? 0.0
        : (childAfter(firstChild!)?.getMaxIntrinsicWidth(height) ?? 0.0);
    return math.max(_finite(a), _finite(b));
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final a = firstChild?.getMinIntrinsicHeight(width) ?? 0.0;
    final b = firstChild == null
        ? 0.0
        : (childAfter(firstChild!)?.getMinIntrinsicHeight(width) ?? 0.0);
    return _finite(a) + _finite(b) + _finite(_barHeight) + 2 * _finite(_gap);
  }

  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeMinIntrinsicHeight(width);
}

/// Hard caps guarding against exponential/pathological TeX AST blowups (`3D D2-04`).
const int kMaxMathAstNodes = 400;
const int kMaxMathMatrixCells = 100;

sealed class MathNode {
  const MathNode();
}

final class MathTextNode extends MathNode {
  const MathTextNode(this.text);
  final String text;
}

final class MathFracNode extends MathNode {
  const MathFracNode(this.num, this.den);
  final List<MathNode> num;
  final List<MathNode> den;
}

final class MathSqrtNode extends MathNode {
  const MathSqrtNode(this.body);
  final List<MathNode> body;
}

final class MathScriptNode extends MathNode {
  const MathScriptNode({required this.base, this.sup, this.sub});
  final MathNode base;
  final List<MathNode>? sup;
  final List<MathNode>? sub;
}

final class MathMatrixNode extends MathNode {
  const MathMatrixNode(this.rows);
  final List<List<List<MathNode>>> rows;
}

final class MathParseBudget {
  int remainingNodes = kMaxMathAstNodes;
  int remainingMatrixCells = kMaxMathMatrixCells;
  final Set<String> unclosedEnvs = <String>{};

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

/// Scans the end offset of a TeX command starting at `\` (`start`).
int readMathCommandEnd(String s, int start) {
  var pos = start + 1;
  while (pos < s.length) {
    final cu = s.codeUnitAt(pos);
    if (!((cu >= 65 && cu <= 90) || (cu >= 97 && cu <= 122))) break;
    pos++;
  }
  return pos == start + 1 && pos < s.length ? pos + 1 : pos;
}

int countMathAstNodes(List<MathNode> nodes) {
  var total = 0;
  for (final n in nodes) {
    total++;
    switch (n) {
      case MathTextNode():
        break;
      case MathFracNode(:final num, :final den):
        total += countMathAstNodes(num) + countMathAstNodes(den);
      case MathSqrtNode(:final body):
        total += countMathAstNodes(body);
      case MathScriptNode(:final base, :final sup, :final sub):
        total += countMathAstNodes(<MathNode>[base]);
        if (sup != null) total += countMathAstNodes(sup);
        if (sub != null) total += countMathAstNodes(sub);
      case MathMatrixNode(:final rows):
        for (final row in rows) {
          for (final cell in row) {
            total += countMathAstNodes(cell);
          }
        }
    }
  }
  return total;
}

int countMathMatrixCells(List<MathNode> nodes) {
  var total = 0;
  for (final n in nodes) {
    switch (n) {
      case MathTextNode():
        break;
      case MathFracNode(:final num, :final den):
        total += countMathMatrixCells(num) + countMathMatrixCells(den);
      case MathSqrtNode(:final body):
        total += countMathMatrixCells(body);
      case MathScriptNode(:final base, :final sup, :final sub):
        total += countMathMatrixCells(<MathNode>[base]);
        if (sup != null) total += countMathMatrixCells(sup);
        if (sub != null) total += countMathMatrixCells(sub);
      case MathMatrixNode(:final rows):
        for (final row in rows) {
          total += row.length;
          for (final cell in row) {
            total += countMathMatrixCells(cell);
          }
        }
    }
  }
  return total;
}

/// Shared TeX command to Unicode symbol table rendered in `NotoSansMath`.
const Map<String, String> kMathSymbols = <String, String>{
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

final RegExp _kTexCommandPattern = RegExp(
  r'\\(?:mathbb\{[RNZC]\}|[A-Za-z]+|[,;])',
);
final RegExp _kTextMacroPattern = RegExp(
  r'\\(?:text|mathrm|mathbf)\{([^}]*)\}',
);
final RegExp _kWhitespaceRunPattern = RegExp(r'\s+');

/// Substitutes TeX text macros and symbol commands using `kMathSymbols`.
String substituteMathSymbols(String input) {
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
