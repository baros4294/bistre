import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Ensures every Dart `test(...)` and `testWidgets(...)` case makes at least one
/// real verification call (not an empty smoke test or solely `expect(tester.takeException(), isNull)`).
abstract final class RequireTestAssertionsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_require_test_assertions',
    'Low-signal test: test body has no meaningful assertion (missing expect/expectLater/verify or only takeException() == null).',
    correctionMessage: 'Assert concrete observable behavior with expect/expectLater, or tag capture harnesses with @Tags([\'gallery\']) / @Tags([\'demo\']) (see AGENTS.md).',
  );

  static const Set<String> _testEntryNames = <String>{'test', 'testWidgets'};

  static const Set<String> _skippedTags = <String>{'gallery', 'demo'};

  /// True when the compilation unit is a capture harness tagged `gallery` or `demo`.
  static bool isExemptCaptureUnit(CompilationUnit unit) {
    for (final directive in unit.directives) {
      if (_hasExemptTag(directive.metadata)) return true;
    }
    for (final decl in unit.declarations) {
      if (_hasExemptTag(decl.metadata)) return true;
    }
    return false;
  }

  static bool _hasExemptTag(NodeList<Annotation> annotations) {
    for (final ann in annotations) {
      if (ann.name.name != 'Tags') continue;
      final args = ann.arguments?.arguments;
      if (args == null) continue;
      for (final arg in args) {
        final src = arg.toSource();
        for (final tag in _skippedTags) {
          if (src.contains("'$tag'") || src.contains('"$tag"')) {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// True when [node] is a `test(...)` / `testWidgets(...)` call whose callback
  /// lacks any meaningful assertion.
  static bool isViolation(MethodInvocation node) {
    if (node.target != null) return false;
    if (!_testEntryNames.contains(node.methodName.name)) return false;
    final args = node.argumentList.arguments;
    if (args.length < 2) return false;
    // Respect per-test `tags: 'gallery'` / `tags: 'demo'` if present.
    final tagsExpr = findNamedArg(node.argumentList, 'tags');
    if (tagsExpr != null) {
      final src = tagsExpr.toSource();
      for (final tag in _skippedTags) {
        if (src.contains("'$tag'") || src.contains('"$tag"')) return false;
      }
    }
    final callback = args[1];
    if (callback is! FunctionExpression) return false;
    final finder = _AssertionFinder();
    callback.body.accept(finder);
    return !finder.hasMeaningfulAssertion;
  }
}

class _AssertionFinder extends RecursiveAstVisitor<void> {
  bool hasMeaningfulAssertion = false;

  static bool _isAssertionCallName(String raw) {
    final name = raw.startsWith('_') ? raw.substring(1) : raw;
    return name == 'expect' ||
        name == 'expectLater' ||
        name == 'expectAsync0' ||
        name == 'expectAsync1' ||
        name == 'expectAsync2' ||
        name == 'fail' ||
        name.startsWith('expect') ||
        name.startsWith('assert') ||
        name.startsWith('verify') ||
        name.startsWith('check') ||
        name.startsWith('audit');
  }

  static bool _isTrivialTakeExceptionExpect(MethodInvocation node) {
    if (node.methodName.name != 'expect') return false;
    final args = node.argumentList.arguments;
    if (args.length < 2) return false;
    final actual = args[0].toSource().replaceAll(RegExp(r'\s+'), '');
    final matcher = args[1].toSource().replaceAll(RegExp(r'\s+'), '');
    return actual.endsWith('.takeException()') &&
        (matcher == 'isNull' || matcher == 'null');
  }

  @override
  void visitAssertStatement(AssertStatement node) {
    hasMeaningfulAssertion = true;
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (hasMeaningfulAssertion) return;
    final name = node.methodName.name;
    if (_isAssertionCallName(name) && !_isTrivialTakeExceptionExpect(node)) {
      hasMeaningfulAssertion = true;
      return;
    }
    super.visitMethodInvocation(node);
  }
}
