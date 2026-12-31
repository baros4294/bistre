import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:bistre_lints/bistre_lints.dart';

/// Thin test wrapper delegating directly to production [lintCompilationUnit]
/// so unit tests exercise real path scoping, Pass-1 notifier discovery, and
/// formatted diagnostics without duplicating AST dispatch.
final class LintResult {
  const LintResult(this.violations);

  final List<LintViolation> violations;

  List<LintViolation> byRule(String ruleName) => <LintViolation>[
    for (final v in violations)
      if (v.code.name == ruleName) v,
  ];
}

LintResult analyzeLintSource(
  String source, {
  String filePath = '/repo/apps/bistre_app/lib/features/test_case.dart',
}) {
  final parsed = parseString(content: source, throwIfDiagnostics: false);
  final summary = extractNotifierDeclSummary(parsed.unit);
  final table = NotifierDeclTable.fromSummaries(<NotifierDeclSummary>[summary]);
  return LintResult(
    lintCompilationUnit(parsed.unit, filePath: filePath, notifierTable: table),
  );
}
