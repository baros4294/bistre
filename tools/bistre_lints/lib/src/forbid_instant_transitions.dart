import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Enforces `docs/UI_DESIGN.md` Section 6: require smooth, critically damped
/// vsync transitions across all popovers, menus, dialogs, subpages, panels, and
/// disclosures (`0 ms` only under reduced motion). Forbids un-animated
/// `showDialog`/`showGeneralDialog`/`RawDialogRoute`, `PageRouteBuilder` with
/// `Duration.zero`/`BistreMotion.instant` or missing `transitionsBuilder`, and
/// unconditional `Duration.zero` on `AnimatedSwitcher`/`FolioSwitchTransition`.
abstract final class ForbidInstantTransitionsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_instant_transitions',
    'Un-animated dialog or instant transition: raw dialogs, un-animated PageRouteBuilder, and unconditional zero-duration switchers break critically damped motion.',
    correctionMessage: 'Use BistreModalRoute, FolioOverlay, FolioSwitchTransition, or DisclosureReveal with 0 ms only when BistreMotion.shouldReduceMotion(context) is true (see docs/UI_DESIGN.md).',
  );

  static const Set<String> _forbiddenRawDialogCalls = <String>{
    'showDialog',
    'showGeneralDialog',
    'RawDialogRoute',
  };

  static const Set<String> _switchTransitionWidgets = <String>{
    'AnimatedSwitcher',
    'FolioSwitchTransition',
  };

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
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
    if (member != null) {
      return (member.typeName == 'Duration' && member.memberName == 'zero') ||
          (member.typeName == 'BistreMotion' &&
              (member.memberName == 'instant' || member.memberName == 'press'));
    }
    final callArgs = callArgumentsOf(current);
    if (callArgs == null) return false;
    final target = extractCallTarget(current, prefixes);
    if (target == null ||
        target.typeName != 'Duration' ||
        target.ctorName != null) {
      return false;
    }
    if (callArgs.arguments.isEmpty) return true;
    for (final arg in callArgs.arguments) {
      if (arg is! NamedArgument) return false;
      final value = extractNumericLiteral(arg.argumentExpression);
      if (value == null || value != 0) return false;
    }
    return true;
  }
}
