import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces `docs/UI_DESIGN.md` and `AGENTS.md`:
/// All directional geometry must use RTL-safe `EdgeInsetsDirectional`, `AlignmentDirectional`,
/// `PositionedDirectional`, `BorderDirectional`, `BorderRadiusDirectional`, and `TextAlign.start`/`end`.
class ForbidNonDirectionalGeometryRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_non_directional_geometry',
    'Non-directional EdgeInsets/Alignment/Border/BorderRadius breaks RTL locales (Arabic).',
    correctionMessage: 'Use directional variants (start/end) instead of physical left/right geometry.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> forbiddenAlignmentConstants = <String>{
    'topLeft',
    'topRight',
    'centerLeft',
    'centerRight',
    'bottomLeft',
    'bottomRight',
  };

  ForbidNonDirectionalGeometryRule()
    : super(
        name: 'bistre_forbid_non_directional_geometry',
        description:
            'Forbids physical left/right geometry in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    registerCallAndMemberVisitor(
      registry,
      this,
      onCall: (node, args) {
        final target = extractCallTarget(node, collectImportPrefixes(node));
        if (target != null &&
            isForbiddenEdgeInsetsCall(target.typeName, target.ctorName, args)) {
          reportAtNode(node);
        }
      },
      onMember: (node) {
        final member = extractMemberAccess(node, collectImportPrefixes(node));
        if (member != null &&
            isForbiddenAlignmentMember(member.typeName, member.memberName)) {
          reportAtNode(node);
        }
      },
    );
  }

  /// Pure helper for checking physical geometry calls in both plugin and unit tests.
  static bool isForbiddenEdgeInsetsCall(
    String typeName,
    String? constructorName,
    ArgumentList args,
  ) {
    bool hasNamed(Set<String> names) => args.arguments.any(
      (arg) => arg is NamedArgument && names.contains(arg.name.lexeme),
    );
    if ((typeName == 'Positioned' || typeName == 'Border') &&
        constructorName == null) {
      return hasNamed(const <String>{'left', 'right'});
    }
    if (typeName == 'BorderRadius' && constructorName == 'only') {
      return hasNamed(const <String>{
        'topLeft',
        'topRight',
        'bottomLeft',
        'bottomRight',
      });
    }
    if (typeName != 'EdgeInsets') return false;
    return constructorName == 'fromLTRB' ||
        constructorName == 'only' ||
        constructorName == 'all' ||
        constructorName == 'symmetric';
  }

  /// Pure helper for checking `Alignment.<constant>` / `TextAlign.<left|right>`.
  static bool isForbiddenAlignmentMember(String targetName, String memberName) {
    if (targetName == 'TextAlign') {
      return memberName == 'left' || memberName == 'right';
    }
    return targetName == 'Alignment' &&
        forbiddenAlignmentConstants.contains(memberName);
  }
}
