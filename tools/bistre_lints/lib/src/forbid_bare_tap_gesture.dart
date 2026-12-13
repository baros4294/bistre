import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces keyboard focusability on interactive taps (`docs/design/design.md` §7):
/// feature widgets must use `PressableArea`, `EngravedButton`, `BistreIconButton`,
/// or wrap `GestureDetector` taps inside `FocusableActionDetector`.
class ForbidBareTapGestureRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_bare_tap_gesture',
    'Bare GestureDetector tap lacks keyboard focus semantics.',
    correctionMessage: 'Use PressableArea, EngravedButton, BistreIconButton, or wrap inside FocusableActionDetector.',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidBareTapGestureRule()
    : super(
        name: 'bistre_forbid_bare_tap_gesture',
        description: 'Forbids bare GestureDetector tap handlers outside FocusableActionDetector or overlay backdrops.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context) || isBistreDesignLib(context)) return;
    final visitor = _BareTapVisitor(this);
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

  /// True when an enclosing widget in the same method already supplies keyboard focus
  /// (`FocusableActionDetector`, `Focus`, `Shortcuts`) or this is a modal/popover backdrop
  /// (`Positioned.fill`).
  static bool isEnclosedByFocusOrBackdrop(AstNode node) {
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is FunctionBody) return false;
      String? ctorName;
      String? namedCtor;
      if (cur is InstanceCreationExpression) {
        ctorName = cur.constructorName.type.name.lexeme;
        namedCtor = cur.constructorName.name?.name;
      } else if (cur is MethodInvocation) {
        final target = cur.target;
        if (target == null) {
          ctorName = cur.methodName.name;
        } else if (target is SimpleIdentifier) {
          ctorName = target.name;
          namedCtor = cur.methodName.name;
        }
      }
      if (ctorName == 'FocusableActionDetector' ||
          ctorName == 'Focus' ||
          ctorName == 'Shortcuts' ||
          ctorName == 'FolioModalBackdrop' ||
          ctorName == 'AnchoredPopoverOverlay' ||
          (ctorName == 'Positioned' && namedCtor == 'fill')) {
        return true;
      }
      cur = cur.parent;
    }
    return false;
  }

  static bool isViolation(String typeName, ArgumentList args, AstNode node) {
    if (typeName != 'GestureDetector') return false;
    if (!hasTapCallback(args)) return false;
    return !isEnclosedByFocusOrBackdrop(node);
  }
}

class _BareTapVisitor extends SimpleAstVisitor<void> {
  _BareTapVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final name = node.constructorName.type.name.lexeme;
    if (ForbidBareTapGestureRule.isViolation(name, node.argumentList, node)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.target != null) return;
    if (ForbidBareTapGestureRule.isViolation(
      node.methodName.name,
      node.argumentList,
      node,
    )) {
      rule.reportAtNode(node);
    }
  }
}
