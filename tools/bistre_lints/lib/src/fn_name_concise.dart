import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Enforces concise function and method names (`<= 32` chars) without standalone
/// `and` / `And` bundling across Dart production and test files (exempting `@override`).
abstract final class FnNameConciseRule {
  static const int maxFnNameChars = 32;

  static const BistreLintCode code = BistreLintCode(
    'bistre_fn_name_concise',
    'Overly long identifier: Dart function or method name exceeds 32 characters.',
    correctionMessage: 'Shorten to a concise, immediately recognizable domain name without redundant clauses (see AGENTS.md and SOUL.md).',
  );

  static const BistreLintCode noBundlingCode = BistreLintCode(
    'bistre_fn_name_no_bundling',
    'Bundled function name: Dart function or method name uses standalone "and" to combine concerns.',
    correctionMessage: 'Split unrelated duties or rename to one concise domain verb without "and" (see AGENTS.md and SOUL.md).',
  );

  static bool _isOverride(NodeList<Annotation> metadata) {
    for (final meta in metadata) {
      if (meta.name.name == 'override') return true;
    }
    return false;
  }

  static bool isFunctionLengthViolation(FunctionDeclaration node) =>
      node.name.lexeme.length > maxFnNameChars;

  static bool isMethodLengthViolation(MethodDeclaration node) =>
      !_isOverride(node.metadata) && node.name.lexeme.length > maxFnNameChars;

  static bool isFunctionBundlingViolation(FunctionDeclaration node) =>
      hasBundledConjunction(node.name.lexeme);

  static bool isMethodBundlingViolation(MethodDeclaration node) =>
      !_isOverride(node.metadata) && hasBundledConjunction(node.name.lexeme);

  /// Detects standalone `and` or camelCase/PascalCase `And` tokens without matching
  /// `android`, `handler`, `sandbox`, `handoff`, `command`, `expanded`, `brand`, or `standard`.
  static bool hasBundledConjunction(String name) {
    for (final part in name.split('_')) {
      if (part.isEmpty) continue;
      if (part.toLowerCase() == 'and') return true;
      if (_hasCamelConjunction(part)) return true;
    }
    return false;
  }

  static bool _hasCamelConjunction(String word) {
    var start = 0;
    final len = word.length;
    while (start < len) {
      var end = start + 1;
      while (end < len && !_isUpper(word.codeUnitAt(end))) {
        end++;
      }
      final seg = word.substring(start, end);
      if ((seg == 'And' && (start > 0 || end < len)) ||
          (start == 0 && seg == 'and' && end < len)) {
        return true;
      }
      start = end;
    }
    return false;
  }

  static bool _isUpper(int unit) => unit >= 0x41 && unit <= 0x5A;
}
