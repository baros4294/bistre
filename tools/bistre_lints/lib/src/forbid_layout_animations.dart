import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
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
    registerCallAndMemberVisitor(
      registry,
      this,
      onCall: (node, args) {
        final prefixes = collectImportPrefixes(node);
        final target = extractCallTarget(node, prefixes);
        if (target == null) return;
        if (isForbiddenWidget(target.typeName) ||
            (inDesignLib &&
                isForbiddenDesignTimer(target.typeName, target.ctorName)) ||
            (!inDesignLib && isForbiddenRawOverlayEntry(target.typeName)) ||
            isStaticFadeTransition(target.typeName, args, prefixes)) {
          reportAtNode(node);
        }
      },
      onMember: (node) {
        final member = extractMemberAccess(node, collectImportPrefixes(node));
        if (member != null &&
            isForbiddenClipMember(member.typeName, member.memberName)) {
          reportAtNode(node);
        }
      },
    );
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
    var expr = findNamedArg(args, 'opacity');
    if (expr == null) return false;
    while (expr is ParenthesizedExpression) {
      expr = expr.expression;
    }
    return extractCallTarget(expr!, importPrefixes)?.typeName ==
        'AlwaysStoppedAnimation';
  }
}
