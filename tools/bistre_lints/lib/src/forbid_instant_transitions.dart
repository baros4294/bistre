import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces `docs/UI_DESIGN.md` Section 6: require smooth, critically damped
/// vsync transitions across all popovers, menus, dialogs, subpages, panels, and
/// disclosures (`0 ms` only under reduced motion). Forbids un-animated
/// `showDialog`/`showGeneralDialog`/`RawDialogRoute`, `PageRouteBuilder` with
/// `Duration.zero`/`BistreMotion.instant` or missing `transitionsBuilder`, and
/// unconditional `Duration.zero` on `AnimatedSwitcher`/`FolioSwitchTransition`.
class ForbidInstantTransitionsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_instant_transitions',
    'Un-animated dialog/route or unconditional Duration.zero transition violates smooth critically damped motion (docs/UI_DESIGN.md Section 6).',
    correctionMessage: 'Use BistreModalRoute, FolioOverlay, FolioSwitchTransition, or DisclosureReveal with critically damped vsync motion and 0 ms only when BistreMotion.shouldReduceMotion(context) is true.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Narrow pre-migration baseline allowlist.
  /// Phase 2 removes this allowlist once all route transitions migrate to smooth
  /// critically damped vsync transitions.
  static const Set<String> baselineAllowlist = <String>{
    'apps/bistre_app/lib/app/bistre_root_app_shell.dart',
  };

  static const Set<String> _forbiddenRawDialogCalls = <String>{
    'showDialog',
    'showGeneralDialog',
    'RawDialogRoute',
  };

  static const Set<String> _switchTransitionWidgets = <String>{
    'AnimatedSwitcher',
    'FolioSwitchTransition',
  };

  ForbidInstantTransitionsRule()
    : super(
        name: 'bistre_forbid_instant_transitions',
        description: 'Forbids un-animated dialog/route transitions and unconditional Duration.zero transitions in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final rel = repoRelativePath(normalizedRulePath(context));
    if (baselineAllowlist.contains(rel)) return;
    final visitor = _InstantTransitionVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper exposed for unit tests and plugin visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    if (filePath != null &&
        baselineAllowlist.contains(
          repoRelativePath(filePath.replaceAll('\\', '/')),
        )) {
      return false;
    }
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;

    if (target.ctorName == null &&
        _forbiddenRawDialogCalls.contains(target.typeName)) {
      return true;
    }

    if (target.typeName == 'PageRouteBuilder' && target.ctorName == null) {
      return _isInstantPageRoute(args, prefixes);
    }

    if (_switchTransitionWidgets.contains(target.typeName) &&
        target.ctorName == null) {
      return _hasUnconditionalZeroDurationArg(args, const <String>{
        'duration',
        'reverseDuration',
      }, prefixes);
    }

    return false;
  }

  static bool _isInstantPageRoute(ArgumentList args, Set<String> prefixes) {
    var hasTransitionsBuilder = false;
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      if (name == 'transitionsBuilder') {
        hasTransitionsBuilder = true;
      }
      if ((name == 'transitionDuration' ||
              name == 'reverseTransitionDuration') &&
          _isInstantDurationExpr(arg.argumentExpression, prefixes)) {
        return true;
      }
    }
    return !hasTransitionsBuilder;
  }

  static bool _hasUnconditionalZeroDurationArg(
    ArgumentList args,
    Set<String> argNames,
    Set<String> prefixes,
  ) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          argNames.contains(arg.name.lexeme) &&
          _isInstantDurationExpr(arg.argumentExpression, prefixes)) {
        return true;
      }
    }
    return false;
  }

  static bool _isInstantDurationExpr(Expression expr, Set<String> prefixes) {
    var current = expr;
    while (current is ParenthesizedExpression) {
      current = current.expression;
    }
    final member = extractMemberAccess(current, prefixes);
    if (member == null) return false;
    return (member.typeName == 'Duration' && member.memberName == 'zero') ||
        (member.typeName == 'BistreMotion' &&
            (member.memberName == 'instant' || member.memberName == 'press'));
  }
}

class _InstantTransitionVisitor extends SimpleAstVisitor<void> {
  _InstantTransitionVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidInstantTransitionsRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidInstantTransitionsRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }
}
