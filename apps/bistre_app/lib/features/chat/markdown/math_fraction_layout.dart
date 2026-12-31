import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';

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
  }) : super(children: [numerator, denominator]);

  final Color barColor;
  final double barHeight, gap;

  @override
  RenderMathFractionBox createRenderObject(BuildContext context) =>
      RenderMathFractionBox(barColor: barColor, barHeight: barHeight, gap: gap);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderMathFractionBox renderObject,
  ) => renderObject.update(barColor: barColor, barHeight: barHeight, gap: gap);
}

/// Single-pass `RenderBox` for stacked math fractions with finite, non-NaN geometry bounds.
class RenderMathFractionBox extends BistreMultiChildRenderBox {
  RenderMathFractionBox({
    required Color barColor,
    required double barHeight,
    required double gap,
  }) : _barColor = barColor,
       _barHeight = barHeight,
       _gap = gap;

  Color _barColor;
  double _barHeight, _gap, _barY = 0;

  void update({
    required Color barColor,
    required double barHeight,
    required double gap,
  }) {
    final layoutChanged = _barHeight != barHeight || _gap != gap;
    final paintChanged = _barColor != barColor;
    _barColor = barColor;
    _barHeight = barHeight;
    _gap = gap;
    if (layoutChanged) {
      markNeedsLayout();
    } else if (paintChanged) {
      markNeedsPaint();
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
    size = constraints.constrain(
      Size(math.max(numW, denW), numH + g + bh + g + denH),
    );
    final finalW = _finite(size.width);
    (numChild.parentData! as MultiChildBoxParentData).offset = Offset(
      math.max(0.0, (finalW - numW) / 2.0),
      0.0,
    );
    _barY = numH + g;
    (denChild.parentData! as MultiChildBoxParentData).offset = Offset(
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
    final numOffset = (numChild.parentData! as MultiChildBoxParentData).offset;
    final denOffset = (denChild.parentData! as MultiChildBoxParentData).offset;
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

  (double, double) _childMetrics(double Function(RenderBox) measure) {
    final a = firstChild;
    final b = a == null ? null : childAfter(a);
    return (
      _finite(a == null ? 0.0 : measure(a)),
      _finite(b == null ? 0.0 : measure(b)),
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final (a, b) = _childMetrics((c) => c.getMinIntrinsicWidth(height));
    return math.max(a, b);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final (a, b) = _childMetrics((c) => c.getMaxIntrinsicWidth(height));
    return math.max(a, b);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final (a, b) = _childMetrics((c) => c.getMinIntrinsicHeight(width));
    return a + b + _finite(_barHeight) + 2 * _finite(_gap);
  }

  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeMinIntrinsicHeight(width);
}

/// Single continuous radical hook + vinculum overbar painted directly around
/// [child] so there is zero detached gap at any font size or 200% text scale.
class MathRadicalBox extends StatelessWidget {
  const MathRadicalBox({
    super.key,
    required this.color,
    required this.fontSize,
    required this.textScale,
    required this.child,
  });

  final Color color;
  final double fontSize, textScale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final effectiveSize = (fontSize * textScale).clamp(10.0, 96.0);
    final strokeW = (effectiveSize * 0.068).clamp(1.05, 2.2);
    final hookW = (effectiveSize * 0.62).clamp(9.0, 32.0);
    return CustomPaint(
      painter: _MathRadicalPainter(
        color: color,
        strokeWidth: strokeW,
        hookWidth: hookW,
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          hookW + 2.5,
          strokeW + 3.0,
          3.5,
          0.0,
        ),
        child: child,
      ),
    );
  }
}

class _MathRadicalPainter extends CustomPainter {
  const _MathRadicalPainter({
    required this.color,
    required this.strokeWidth,
    required this.hookWidth,
  });

  final Color color;
  final double strokeWidth, hookWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final topY = strokeWidth * 0.5 + 0.5;
    final bottomY = math.max(topY + 2.0, size.height - strokeWidth * 0.5);
    final h = size.height;
    final hw = math.min(hookWidth, size.width * 0.5);
    final path = Path()
      ..moveTo(hw * 0.04, h * 0.58)
      ..lineTo(hw * 0.24, h * 0.50)
      ..lineTo(hw * 0.50, bottomY)
      ..lineTo(hw * 0.94, topY)
      ..lineTo(size.width, topY);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.miter
        ..strokeMiterLimit = 4.0,
    );
  }

  @override
  bool shouldRepaint(_MathRadicalPainter old) =>
      old.color != color ||
      old.strokeWidth != strokeWidth ||
      old.hookWidth != hookWidth;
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
  final List<MathNode> num, den;
}

final class MathSqrtNode extends MathNode {
  const MathSqrtNode(this.body);
  final List<MathNode> body;
}

final class MathScriptNode extends MathNode {
  const MathScriptNode({required this.base, this.sup, this.sub});
  final MathNode base;
  final List<MathNode>? sup, sub;
}

final class MathMatrixNode extends MathNode {
  const MathMatrixNode(this.rows);
  final List<List<List<MathNode>>> rows;
}

final class MathParseBudget {
  int remainingNodes = kMaxMathAstNodes;
  int remainingMatrixCells = kMaxMathMatrixCells;
  final Set<String> unclosedEnvs = {};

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

int _countMathNode(MathNode n, {required bool cellsOnly}) => switch (n) {
  MathTextNode() => 0,
  MathFracNode(:final num, :final den) =>
    _countMathNodes(num, cellsOnly: cellsOnly) +
        _countMathNodes(den, cellsOnly: cellsOnly),
  MathSqrtNode(:final body) => _countMathNodes(body, cellsOnly: cellsOnly),
  MathScriptNode(:final base, :final sup, :final sub) =>
    _countMathNodes(<MathNode>[base], cellsOnly: cellsOnly) +
        (sup == null ? 0 : _countMathNodes(sup, cellsOnly: cellsOnly)) +
        (sub == null ? 0 : _countMathNodes(sub, cellsOnly: cellsOnly)),
  MathMatrixNode(:final rows) => rows.fold<int>(
    0,
    (acc, row) =>
        acc +
        (cellsOnly ? row.length : 0) +
        row.fold<int>(
          0,
          (c, cell) => c + _countMathNodes(cell, cellsOnly: cellsOnly),
        ),
  ),
};

int _countMathNodes(List<MathNode> nodes, {required bool cellsOnly}) {
  var total = cellsOnly ? 0 : nodes.length;
  for (final n in nodes) {
    total += _countMathNode(n, cellsOnly: cellsOnly);
  }
  return total;
}

int countMathAstNodes(List<MathNode> nodes) =>
    _countMathNodes(nodes, cellsOnly: false);

int countMathMatrixCells(List<MathNode> nodes) =>
    _countMathNodes(nodes, cellsOnly: true);

/// Shared TeX command to Unicode symbol table rendered in `NotoSansMath`.
const Map<String, String> kMathSymbols = {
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
