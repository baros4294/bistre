import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces design.md Section 6: animate GPU transforms locked to display
/// vsync (`AnimationController`/`Ticker`/`SchedulerBinding`), never implicit layout animations,
/// offscreen `saveLayer` widgets (`Opacity`, `AnimatedOpacity`, `BackdropFilter`,
/// `ColorFiltered`, `ShaderMask`, `Clip.antiAliasWithSaveLayer`), or fixed-interval
/// `Timer.periodic` in design primitives. Disclosure height goes through `DisclosureReveal` /
/// `SliverDisclosureReveal` (`lib/design/disclosure_reveal.dart`).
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
    // Size and layout tweens in other clothes.
    'SizeTransition',
    'AnimatedCrossFade',
    'AnimatedDefaultTextStyle',
    'AnimatedFractionallySizedBox',
    // Expensive offscreen GPU saveLayer wrappers (use direct color alpha or composited transforms).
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
    final visitor = _LayoutAnimationVisitor(
      this,
      forbidPeriodicTimer: isBistreDesignLib(context),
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
}

class _LayoutAnimationVisitor extends SimpleAstVisitor<void> {
  _LayoutAnimationVisitor(this.rule, {required this.forbidPeriodicTimer});

  final AnalysisRule rule;
  final bool forbidPeriodicTimer;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final name = node.constructorName.type.name.lexeme;
    if (ForbidLayoutAnimationsRule.isForbiddenWidget(name) ||
        (forbidPeriodicTimer &&
            ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
              name,
              node.constructorName.name?.name,
            ))) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    if (target == null) {
      if (ForbidLayoutAnimationsRule.isForbiddenWidget(node.methodName.name)) {
        rule.reportAtNode(node);
      }
      return;
    }
    if (forbidPeriodicTimer &&
        target is SimpleIdentifier &&
        ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
          target.name,
          node.methodName.name,
        )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (ForbidLayoutAnimationsRule.isForbiddenClipMember(
      node.prefix.name,
      node.identifier.name,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    final target = node.target;
    if (target is SimpleIdentifier &&
        ForbidLayoutAnimationsRule.isForbiddenClipMember(
          target.name,
          node.propertyName.name,
        )) {
      rule.reportAtNode(node);
    }
  }
}
