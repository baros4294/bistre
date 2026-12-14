import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Requires every `CustomPainter.paint(Canvas canvas, Size size)` implementation to check
/// `.isFinite` before drawing so NaN/Infinite layout metrics never crash Skia/Impeller.
class RequireFiniteCustomPainterRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_require_finite_custom_painter',
    'CustomPainter.paint must verify `.isFinite` on size/coordinates before drawing.',
    correctionMessage: 'Guard the start of paint() with `if (!size.width.isFinite || !size.height.isFinite) return;` (or `size.isFinite`).',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Temporary shrinking pre-2B baseline for legacy CustomPainter subclasses.
  static const Set<String> _pre2bPainterAllowlist = <String>{
    '_SvGradientPainter',
    '_SvThumbPainter',
    '_HueSpectrumPainter',
    '_HueThumbPainter',
    'BistreSliderPainter',
    '_PulseDotPainter',
    '_StreamingCursorPainter',
    '_SealGlyphPainter',
    '_VectorPicturePainter',
    '_GaugePainter',
    '_MermaidPainter',
    'SafeSvgPreviewPainter',
    '_TopPeekFadePainter',
  };

  RequireFiniteCustomPainterRule()
    : super(
        name: 'bistre_require_finite_custom_painter',
        description: 'Requires .isFinite guard in CustomPainter.paint methods in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    registry.addClassDeclaration(
      this,
      _CustomPainterVisitor(this, allowLegacyBaseline: true),
    );
  }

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

class _CustomPainterVisitor extends SimpleAstVisitor<void> {
  _CustomPainterVisitor(this.rule, {required this.allowLegacyBaseline});

  final AnalysisRule rule;
  final bool allowLegacyBaseline;

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final badPaint = RequireFiniteCustomPainterRule.findViolation(
      node,
      allowLegacyBaseline: allowLegacyBaseline,
    );
    if (badPaint != null) {
      rule.reportAtNode(badPaint);
    }
  }
}
