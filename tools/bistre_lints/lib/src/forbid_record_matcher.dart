import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Flags `package:matcher` / `flutter_test` Matcher values placed inside Dart Record literals
/// passed to `expect((a, b), ...)`. Dart's `package:matcher` evaluates Records with `==` rather
/// than recursively invoking nested `Matcher` objects, silently breaking assertions.
class ForbidRecordMatcherRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_record_matcher',
    'Matcher value embedded inside a Dart Record literal in expect(...).',
    correctionMessage: 'Assert each Record field with its own expect(field, matcher) or compare plain values; Dart package:matcher compares Records with == and never invokes nested Matchers.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _matcherIdentifiers = <String>{
    'isTrue',
    'isFalse',
    'isNull',
    'isNotNull',
    'isEmpty',
    'isNotEmpty',
    'isZero',
    'isNonZero',
    'isPositive',
    'isNegative',
    'isNaN',
    'isNotNaN',
    'isList',
    'isMap',
    'findsOneWidget',
    'findsNothing',
    'findsWidgets',
  };

  static const Set<String> _matcherFunctions = <String>{
    'isA',
    'contains',
    'hasLength',
    'greaterThan',
    'greaterThanOrEqualTo',
    'lessThan',
    'lessThanOrEqualTo',
    'closeTo',
    'startsWith',
    'endsWith',
    'equals',
    'anyOf',
    'allOf',
    'isNot',
    'matches',
    'inInclusiveRange',
    'inExclusiveRange',
    'same',
    'throwsA',
    'predicate',
    'everyElement',
    'anyElement',
    'unorderedEquals',
    'findsNWidgets',
    'findsAtLeast',
  };

  ForbidRecordMatcherRule()
    : super(
        name: 'bistre_forbid_record_matcher',
        description: 'Forbids embedding Matcher instances inside Dart Record literals in expect(...) calls.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreTestFile(context)) return;
    registry.addMethodInvocation(this, _RecordMatcherVisitor(this));
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(MethodInvocation node) {
    if (node.methodName.name != 'expect') return false;
    final positional = <Expression>[
      for (final arg in node.argumentList.arguments)
        if (arg is Expression) arg,
    ];
    if (positional.length < 2) return false;
    var expected = positional[1];
    if (expected is MethodInvocation &&
        expected.methodName.name == 'equals' &&
        expected.argumentList.arguments.length == 1 &&
        expected.argumentList.arguments.first is Expression) {
      expected = expected.argumentList.arguments.first as Expression;
    }
    if (expected is! RecordLiteral) return false;
    final finder = _MatcherFinder();
    expected.accept(finder);
    return finder.found;
  }
}

class _MatcherFinder extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (ForbidRecordMatcherRule._matcherIdentifiers.contains(node.name)) {
      found = true;
    }
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidRecordMatcherRule._matcherFunctions.contains(
      node.methodName.name,
    )) {
      found = true;
    }
    super.visitMethodInvocation(node);
  }
}

class _RecordMatcherVisitor extends SimpleAstVisitor<void> {
  _RecordMatcherVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidRecordMatcherRule.isViolation(node)) {
      rule.reportAtNode(node);
    }
  }
}
