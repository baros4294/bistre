import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Static AST rule for `apps/bistre_app/lib/**`:
/// Forbids raw `Text(...)` widgets displaying numeric telemetry (token counts,
/// latencies, percentages, byte sizes, or currency costs) without
/// `FontFeature.tabularFigures()`. Prefer `InkText(..., tabularFigures: true)`.
abstract final class RequireTabularTelemetryRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_require_tabular_telemetry',
    'Numeric telemetry Text must enable FontFeature.tabularFigures() to prevent horizontal jitter.',
    correctionMessage: 'Use InkText(..., tabularFigures: true) or pass fontFeatures: [FontFeature.tabularFigures()] in TextStyle.',
  );

  static final RegExp _telemetryInterpolationRe = RegExp(
    r'\$\{?[^}]*(token|count|latency|duration|elapsed|percent|pct|cost|bytes|size|fps|ms\b)',
    caseSensitive: false,
  );

  static final RegExp _telemetryUnitSuffixRe = RegExp(
    r'\$\{?[a-zA-Z0-9_.\(\)]+\}?\s?(%|ms\b|s\b|tok\b|tokens\b|KB\b|MB\b|GB\b|KiB\b|MiB\b|GiB\b)',
  );

  /// Pure helper for unit tests and CLI visitor.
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

    final styleExpr = findNamedArg(args, 'style');
    return styleExpr == null ||
        !styleExpr.toSource().contains('tabularFigures');
  }

  static bool _looksLikeNumericTelemetry(Expression expr) {
    if (expr is! StringInterpolation) return false;
    final source = expr.toSource();
    return _telemetryInterpolationRe.hasMatch(source) ||
        _telemetryUnitSuffixRe.hasMatch(source);
  }
}
