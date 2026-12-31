import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Requires every `CustomPainter.paint(Canvas canvas, Size size)` implementation to check
/// `.isFinite` before drawing so NaN/Infinite layout metrics never crash Skia/Impeller.
abstract final class RequireFiniteCustomPainterRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_require_finite_custom_painter',
    'CustomPainter.paint must verify `.isFinite` on size/coordinates before drawing.',
    correctionMessage: 'Guard the start of paint() with `if (!size.width.isFinite || !size.height.isFinite) return;` (or `size.isFinite`).',
  );

  /// Temporary shrinking pre-2B baseline for legacy CustomPainter subclasses.
  static const Set<String> _pre2bPainterAllowlist = <String>{
    'BistreSliderPainter',
  };

  /// Pure helper returning the offending `paint` method when a `CustomPainter` subclass
  /// omits `.isFinite`, or `null` when valid.
  static MethodDeclaration? findViolation(
    ClassDeclaration node, {
    bool allowLegacyBaseline = false,
  }) {
    final superclass = node.extendsClause?.superclass;
    if (superclass == null) return null;
    if (superclass.name.lexeme != 'CustomPainter') return null;

    final className = node.namePart.typeName.lexeme;
    if (allowLegacyBaseline && _pre2bPainterAllowlist.contains(className)) {
      return null;
    }

    final body = node.body;
    if (body is! BlockClassBody) return null;
    for (final member in body.members) {
      if (member is MethodDeclaration && member.name.lexeme == 'paint') {
        final finder = _IsFiniteFinder();
        member.body.accept(finder);
        if (!finder.found) return member;
      }
    }
    return null;
  }
}

class _IsFiniteFinder extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (node.name == 'isFinite') {
      found = true;
    }
    super.visitSimpleIdentifier(node);
  }
}
