import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces DESIGN.md Section 6: animate GPU transforms locked to display
/// vsync (`AnimationController`/`Ticker`/`SchedulerBinding`), never implicit layout animations,
/// offscreen `saveLayer` widgets (`Opacity`, `AnimatedOpacity`, `BackdropFilter`,
/// `ColorFiltered`, `ShaderMask`, `Clip.antiAliasWithSaveLayer`), or fixed-interval
/// `Timer.periodic` in design primitives.
class ForbidLayoutAnimationsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_layout_animations',
    'Implicit layout-mutating animation, expensive saveLayer widget/clip, or non-vsync design timer is forbidden in Bistre.',
    correctionMessage: 'Use vsync GPU transforms, direct color alpha tinting, DisclosureReveal, or Clip.hardEdge/antiAlias.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> forbiddenWidgets = <String>{
    'AnimatedContainer',
    'AnimatedPadding',
    'AnimatedSize',
    'AnimatedPositioned',
    'AnimatedPositionedDirectional',
    'AnimatedAlign',
    'AnimatedPhysicalModel',
    'SizeTransition',
    'AnimatedCrossFade',
    'AnimatedDefaultTextStyle',
    'AnimatedFractionallySizedBox',
    'Opacity',
    'AnimatedOpacity',
    'BackdropFilter',
    'ColorFiltered',
    'ShaderMask',
  };

  ForbidLayoutAnimationsRule()
    : super(
        name: 'bistre_forbid_layout_animations',
        description: 'Forbids layout-mutating implicit animation widgets, saveLayer wrappers/clips in apps/bistre_app/lib, and Timer.periodic in lib/design.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final inDesignLib = isBistreDesignLib(context);
    final visitor = _LayoutAnimationVisitor(
      this,
      forbidPeriodicTimer: inDesignLib,
      forbidRawOverlayEntry: !inDesignLib,
    );
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addPrefixedIdentifier(this, visitor);
    registry.addPropertyAccess(this, visitor);
  }

  /// Pure helper exposed for unit tests.
  static bool isForbiddenWidget(String name) => forbiddenWidgets.contains(name);

  /// Pure helper exposed for unit tests: `Clip.antiAliasWithSaveLayer` allocates an offscreen layer.
  static bool isForbiddenClipMember(String targetName, String memberName) =>
      targetName == 'Clip' && memberName == 'antiAliasWithSaveLayer';

  /// Pure helper exposed for unit tests: `Timer.periodic` is banned in design animations.
  static bool isForbiddenDesignTimer(String typeName, String? ctorName) =>
      typeName == 'Timer' && ctorName == 'periodic';

  /// Pure helper exposed for unit tests: raw `OverlayEntry` is forbidden outside `lib/design/`.
  static bool isForbiddenRawOverlayEntry(String typeName) =>
      typeName == 'OverlayEntry';

  /// Pure helper exposed for unit tests: static `FadeTransition(opacity: AlwaysStoppedAnimation(...))`
  /// allocates a permanent offscreen `OpacityLayer`.
  static bool isStaticFadeTransition(
    String typeName,
    ArgumentList args,
    Set<String> importPrefixes,
  ) {
    if (typeName != 'FadeTransition') return false;
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'opacity') {
        Expression expr = arg.argumentExpression;
        while (expr is ParenthesizedExpression) {
          expr = expr.expression;
        }
        final opacityTarget = extractCallTarget(expr, importPrefixes);
        return opacityTarget?.typeName == 'AlwaysStoppedAnimation';
      }
    }
    return false;
  }
}

class _LayoutAnimationVisitor extends SimpleAstVisitor<void> {
  _LayoutAnimationVisitor(
    this.rule, {
    required this.forbidPeriodicTimer,
    required this.forbidRawOverlayEntry,
  });

  final AnalysisRule rule;
  final bool forbidPeriodicTimer;
  final bool forbidRawOverlayEntry;

  void _checkCall(AstNode node, ArgumentList args) {
    final prefixes = collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return;
    if (ForbidLayoutAnimationsRule.isForbiddenWidget(target.typeName) ||
        (forbidPeriodicTimer &&
            ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
              target.typeName,
              target.ctorName,
            )) ||
        (forbidRawOverlayEntry &&
            ForbidLayoutAnimationsRule.isForbiddenRawOverlayEntry(
              target.typeName,
            )) ||
        ForbidLayoutAnimationsRule.isStaticFadeTransition(
          target.typeName,
          args,
          prefixes,
        )) {
      rule.reportAtNode(node);
    }
  }

  void _checkMember(AstNode node) {
    final member = extractMemberAccess(node, collectImportPrefixes(node));
    if (member != null &&
        ForbidLayoutAnimationsRule.isForbiddenClipMember(
          member.typeName,
          member.memberName,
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

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) => _checkMember(node);

  @override
  void visitPropertyAccess(PropertyAccess node) => _checkMember(node);
}
