import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Mechanically enforces `docs/UI_DESIGN.md` and `AGENTS.md`:
/// All directional geometry must use RTL-safe `EdgeInsetsDirectional`, `AlignmentDirectional`,
/// `PositionedDirectional`, `BorderDirectional`, `BorderRadiusDirectional`, and `TextAlign.start`/`end`.
abstract final class ForbidNonDirectionalGeometryRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_non_directional_geometry',
    'Non-directional physical geometry: physical left/right EdgeInsets, Alignment, Positioned, Border, BorderRadius, or TextAlign breaks RTL locales.',
    correctionMessage: 'Use directional variants (EdgeInsetsDirectional, AlignmentDirectional, PositionedDirectional, BorderDirectional, BorderRadiusDirectional, TextAlign.start/end) (see docs/UI_DESIGN.md).',
  );

  static const Set<String> forbiddenAlignmentConstants = <String>{
    'topLeft',
    'topRight',
    'centerLeft',
    'centerRight',
    'bottomLeft',
    'bottomRight',
  };

  /// Pure helper for checking physical geometry calls in both CLI scans and unit tests.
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
    if (typeName == 'BorderRadius' && constructorName == 'horizontal') {
      return hasNamed(const <String>{'left', 'right'});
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
