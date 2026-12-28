import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Static AST rule for `apps/bistre_app/lib/**`:
/// Forbids raw `Text(...)` widgets displaying numeric telemetry (token counts,
/// latencies, percentages, byte sizes, or currency costs) without
/// `FontFeature.tabularFigures()`. Prefer `InkText(..., tabularFigures: true)`.
class RequireTabularTelemetryRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_require_tabular_telemetry',
    'Numeric telemetry Text must enable FontFeature.tabularFigures() to prevent horizontal jitter.',
    correctionMessage: 'Use InkText(..., tabularFigures: true) or pass fontFeatures: [FontFeature.tabularFigures()] in TextStyle.',
    severity: DiagnosticSeverity.ERROR,
  );

  static final RegExp _telemetryInterpolationRe = RegExp(
    r'\$\{?[^}]*(token|count|latency|duration|elapsed|percent|pct|cost|bytes|size|fps|ms\b)',
    caseSensitive: false,
  );

  static final RegExp _telemetryUnitSuffixRe = RegExp(
    r'\$\{?[a-zA-Z0-9_.\(\)]+\}?\s?(%|ms\b|s\b|tok\b|tokens\b|KB\b|MB\b|GB\b|KiB\b|MiB\b|GiB\b)',
  );

  RequireTabularTelemetryRule()
    : super(
        name: 'bistre_require_tabular_telemetry',
        description: 'Requires FontFeature.tabularFigures() on numeric telemetry Text widgets in apps/bistre_app/lib/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _TabularTelemetryVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null ||
        target.typeName != 'Text' ||
        target.ctorName != null) {
      return false;
    }
    if (args.arguments.isEmpty) return false;
    final first = args.arguments.first;
    if (first is! Expression) return false;
    if (!_looksLikeNumericTelemetry(first)) return false;

    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'style') {
        final styleSrc = arg.argumentExpression.toSource();
        if (styleSrc.contains('tabularFigures')) return false;
      }
    }
    return true;
  }

  static bool _looksLikeNumericTelemetry(Expression expr) {
    if (expr is! StringInterpolation) return false;
    final source = expr.toSource();
    return _telemetryInterpolationRe.hasMatch(source) ||
        _telemetryUnitSuffixRe.hasMatch(source);
  }
}

class _TabularTelemetryVisitor extends SimpleAstVisitor<void> {
  _TabularTelemetryVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (RequireTabularTelemetryRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (RequireTabularTelemetryRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }
}
