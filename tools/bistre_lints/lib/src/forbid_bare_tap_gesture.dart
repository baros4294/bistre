import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces keyboard focusability on interactive taps (`docs/design/design.md` §7):
/// - Feature widgets must use `PressableArea`, `EngravedButton`, `BistreIconButton`,
///   or wrap `GestureDetector` taps inside a `FocusableActionDetector` with real actions/shortcuts.
/// - Zero-action `FocusableActionDetector` widgets (missing non-empty `actions:` and `shortcuts:`)
///   are forbidden because they cannot be activated from a keyboard.
class ForbidBareTapGestureRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_bare_tap_gesture',
    'Bare GestureDetector tap or zero-action FocusableActionDetector lacks keyboard activation.',
    correctionMessage: 'Use PressableArea, EngravedButton, BistreIconButton, or provide non-empty actions/shortcuts on FocusableActionDetector.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Temporary shrinking pre-2B baseline for legacy zero-action FocusableActionDetector.
  static const Set<String> _pre2bZeroActionAllowlist = <String>{
    'apps/bistre_app/lib/features/chat/folio_passage_item.dart',
  };

  ForbidBareTapGestureRule()
    : super(
        name: 'bistre_forbid_bare_tap_gesture',
        description: 'Forbids bare GestureDetector tap handlers and zero-action FocusableActionDetector widgets.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context) || isBistreDesignLib(context)) return;
    final visitor = _BareTapVisitor(this, context);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  static const Set<String> _tapCallbacks = <String>{
    'onTap',
    'onTapUp',
    'onDoubleTap',
    'onSecondaryTap',
    'onSecondaryTapUp',
  };

  /// Returns true when [args] attaches a tap handler (excluding drag-only or backdrop gestures).
  static bool hasTapCallback(ArgumentList args) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          _tapCallbacks.contains(arg.name.lexeme) &&
          arg.argumentExpression is! NullLiteral) {
        return true;
      }
    }
    return false;
  }

  /// Returns true when a `FocusableActionDetector` supplies non-empty `actions:` or `shortcuts:`.
  static bool hasFocusActionsOrShortcuts(ArgumentList args) {
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      if (name != 'actions' && name != 'shortcuts') continue;
      final expr = arg.argumentExpression;
      if (expr is NullLiteral) continue;
      if (expr is SetOrMapLiteral && expr.elements.isEmpty) continue;
      return true;
    }
    return false;
  }

  /// Returns true when `FocusableActionDetector` has neither non-empty `actions:` nor `shortcuts:`.
  static bool isZeroActionFocusDetector(
    String typeName,
    ArgumentList args, {
    String? repoRelPath,
  }) {
    if (typeName != 'FocusableActionDetector') return false;
    if (repoRelPath != null &&
        _pre2bZeroActionAllowlist.contains(repoRelPath)) {
      return false;
    }
    return !hasFocusActionsOrShortcuts(args);
  }

  /// True when an enclosing widget in the same method already supplies keyboard focus
  /// (a `FocusableActionDetector` with real actions/shortcuts, `Focus`, `Shortcuts`)
  /// or this is a modal/popover backdrop (`Positioned.fill`).
  static bool isEnclosedByFocusOrBackdrop(
    AstNode node, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is FunctionBody) return false;
      final target = extractCallTarget(cur, prefixes);
      if (target != null) {
        final ctorName = target.typeName;
        final namedCtor = target.ctorName;
        if (ctorName == 'FocusableActionDetector') {
          final args = cur is InstanceCreationExpression
              ? cur.argumentList
              : (cur as MethodInvocation).argumentList;
          if (hasFocusActionsOrShortcuts(args)) {
            return true;
          }
        } else if (ctorName == 'Focus' ||
            ctorName == 'Shortcuts' ||
            ctorName == 'FolioModalBackdrop' ||
            ctorName == 'AnchoredPopoverOverlay' ||
            (ctorName == 'Positioned' && namedCtor == 'fill')) {
          return true;
        }
      }
      cur = cur.parent;
    }
    return false;
  }

  static bool isViolation(
    String typeName,
    ArgumentList args,
    AstNode node, {
    Set<String>? importPrefixes,
    String? repoRelPath,
  }) {
    if (isZeroActionFocusDetector(typeName, args, repoRelPath: repoRelPath)) {
      return true;
    }
    if (typeName != 'GestureDetector') return false;
    if (!hasTapCallback(args)) return false;
    if (repoRelPath != null &&
        _pre2bZeroActionAllowlist.contains(repoRelPath)) {
      return false;
    }
    return !isEnclosedByFocusOrBackdrop(node, importPrefixes: importPrefixes);
  }
}

class _BareTapVisitor extends SimpleAstVisitor<void> {
  _BareTapVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  void _checkCall(AstNode node, ArgumentList args) {
    final prefixes = collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null || target.ctorName != null) return;
    final repoRelPath = repoRelativePath(normalizedRulePath(context));
    if (ForbidBareTapGestureRule.isViolation(
      target.typeName,
      args,
      node,
      importPrefixes: prefixes,
      repoRelPath: repoRelPath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _checkCall(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      _checkCall(node, node.argumentList);
}
