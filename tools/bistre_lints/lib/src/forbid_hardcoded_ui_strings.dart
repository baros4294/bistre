import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Rejects multi-word hardcoded string literals passed to `showBistreConfirmDialog`
/// `message` or any widget/helper `semanticsLabel` under `apps/bistre_app/lib/`.
class ForbidHardcodedUiStringsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_hardcoded_ui_strings',
    'Hardcoded multi-word UI string literal must be localized via L10nKey.',
    correctionMessage: 'Add a key to l10n/catalog/*.bistre-l10n.json, run `just i18n-gen`, and use `l10n.t(L10nKey....)`.',
    severity: DiagnosticSeverity.ERROR,
  );

  static final RegExp _alphaWord = RegExp(r'[A-Za-z]{2,}');

  ForbidHardcodedUiStringsRule()
    : super(
        name: 'bistre_forbid_hardcoded_ui_strings',
        description: 'Forbids hardcoded multi-word string literals in `showBistreConfirmDialog` `message` and `semanticsLabel` parameters.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _HardcodedUiStringsVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper shared by the live analyzer plugin and unit tests.
  /// Returns every violating argument expression in [args].
  static List<AstNode> findViolations(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    final isConfirmDialog =
        target != null &&
        target.ctorName == null &&
        target.typeName == 'showBistreConfirmDialog';

    final violations = <AstNode>[];
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      final inspect =
          name == 'semanticsLabel' || (isConfirmDialog && name == 'message');
      if (inspect && hasMultiWordStringLiteral(arg.argumentExpression)) {
        violations.add(arg.argumentExpression);
      }
    }
    return violations;
  }

  /// True when [expr] contains a static string literal (or interpolation/concatenation
  /// static text) with at least two alphabetic words.
  static bool hasMultiWordStringLiteral(Expression expr) {
    if (expr is ParenthesizedExpression) {
      return hasMultiWordStringLiteral(expr.expression);
    }
    if (expr is ConditionalExpression) {
      return hasMultiWordStringLiteral(expr.thenExpression) ||
          hasMultiWordStringLiteral(expr.elseExpression);
    }
    if (expr is BinaryExpression && expr.operator.lexeme == '??') {
      if (hasMultiWordStringLiteral(expr.leftOperand)) return true;
      if (_referencesL10n(expr.leftOperand)) return false;
      return hasMultiWordStringLiteral(expr.rightOperand);
    }
    final buf = StringBuffer();
    _collectStaticText(expr, buf);
    return _alphaWord.allMatches(buf.toString()).length >= 2;
  }

  static bool _referencesL10n(Expression expr) {
    final src = expr.toSource();
    return src.contains('L10nKey.') || src.contains('BistreLocalizations.');
  }

  static void _collectStaticText(Expression expr, StringBuffer out) {
    if (expr is ParenthesizedExpression) {
      _collectStaticText(expr.expression, out);
      return;
    }
    if (expr is SimpleStringLiteral) {
      out.write(expr.value);
      return;
    }
    if (expr is AdjacentStrings) {
      for (final part in expr.strings) {
        _collectStaticText(part, out);
      }
      return;
    }
    if (expr is StringInterpolation) {
      for (final element in expr.elements) {
        if (element is InterpolationString) {
          out
            ..write(element.value)
            ..write(' ');
        }
      }
      return;
    }
    if (expr is BinaryExpression && expr.operator.lexeme == '+') {
      _collectStaticText(expr.leftOperand, out);
      out.write(' ');
      _collectStaticText(expr.rightOperand, out);
    }
  }
}

class _HardcodedUiStringsVisitor extends SimpleAstVisitor<void> {
  _HardcodedUiStringsVisitor(this.rule);

  final AnalysisRule rule;

  void _check(AstNode node, ArgumentList args) {
    for (final violation in ForbidHardcodedUiStringsRule.findViolations(
      node,
      args,
    )) {
      rule.reportAtNode(violation);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _check(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      _check(node, node.argumentList);
}
