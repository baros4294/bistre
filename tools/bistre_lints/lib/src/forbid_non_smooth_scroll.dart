import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces `docs/UI_DESIGN.md` Section 6: require smooth scrolling across
/// desktop and mobile scroll views via `BistreScrollBehavior` with zero bounce
/// or overshoot. Forbids `BouncingScrollPhysics`, direct `ClampingScrollPhysics`
/// overrides on scrollable views, and ad-hoc `ScrollBehavior` subclasses outside
/// `apps/bistre_app/lib/design/controls/bistre_scrollbar.dart`.
abstract final class ForbidNonSmoothScrollRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_non_smooth_scroll',
    'Non-smooth or bouncing scroll override: BouncingScrollPhysics, direct ClampingScrollPhysics, and ad-hoc ScrollBehavior break unified smooth scrolling.',
    correctionMessage: 'Inherit BistreScrollBehavior smooth scroll physics instead of overriding scroll physics or ScrollBehavior (see docs/UI_DESIGN.md).',
  );

  static const String _canonicalScrollBehaviorPath =
      'apps/bistre_app/lib/design/controls/bistre_scrollbar.dart';

  static const Set<String> _forbiddenPhysics = <String>{
    'BouncingScrollPhysics',
    'ClampingScrollPhysics',
  };

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isCallViolation(
    AstNode node, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    if (_isExemptPath(filePath)) return false;
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null || target.ctorName != null) return false;
    return _forbiddenPhysics.contains(target.typeName) ||
        target.typeName == 'ScrollBehavior';
  }

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isClassViolation(ClassDeclaration node, {String? filePath}) {
    if (_isExemptPath(filePath)) return false;
    final superclass = node.extendsClause?.superclass.name.lexeme;
    return superclass == 'ScrollBehavior';
  }

  static bool _isExemptPath(String? filePath) {
    if (filePath == null) return false;
    final rel = repoRelativePath(filePath);
    return rel == _canonicalScrollBehaviorPath;
  }
}
