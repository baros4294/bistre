import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Mechanically enforces `docs/UI_DESIGN.md`: avoid Skia raster-thread stalls
/// from `RSuperellipse` widgets/paths, per-frame `MaskFilter.blur`, and dynamic
/// `Path.combine` boolean geometry in `apps/bistre_app/lib/`.
abstract final class ForbidExpensiveSkiaOpsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_expensive_skia_ops',
    'Expensive Skia operation: RSuperellipse geometry, MaskFilter.blur, and Path.combine cause heavy CPU/GPU raster stalls.',
    correctionMessage: 'Use RRect with 2-layer analytic shadows, FragmentProgram shaders, or PathFillType.evenOdd instead (see docs/UI_DESIGN.md).',
  );

  static const Set<String> forbiddenWidgets = <String>{
    'ClipRSuperellipse',
    'RoundedSuperellipseBorder',
  };

  static const Set<String> forbiddenMethods = <String>{
    'drawRSuperellipse',
    'clipRSuperellipse',
    'addRSuperellipse',
  };

  /// Pure helper for unit tests and visitor: catches `ClipRSuperellipse`,
  /// `RoundedSuperellipseBorder`, `MaskFilter.blur`, and `Path.combine`.
  static bool isForbiddenCall(String typeName, String? ctorName) =>
      forbiddenWidgets.contains(typeName) ||
      (typeName == 'MaskFilter' && ctorName == 'blur') ||
      (typeName == 'Path' && ctorName == 'combine');

  /// Pure helper for unit tests and visitor: catches `drawRSuperellipse`,
  /// `clipRSuperellipse`, and `addRSuperellipse`.
  static bool isForbiddenMethodCall(MethodInvocation node) =>
      forbiddenMethods.contains(node.methodName.name);
}
