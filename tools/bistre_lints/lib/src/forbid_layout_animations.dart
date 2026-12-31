import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Mechanically enforces `docs/UI_DESIGN.md`: animate GPU transforms locked to display
/// vsync (`AnimationController`/`Ticker`/`SchedulerBinding`), never implicit layout animations,
/// offscreen `saveLayer` widgets or calls (`Opacity`, `AnimatedOpacity`, `BackdropFilter`,
/// `ColorFiltered`, `ShaderMask`, `Clip.antiAliasWithSaveLayer`, `canvas.saveLayer`), or
/// fixed-interval `Timer.periodic` in design primitives.
abstract final class ForbidLayoutAnimationsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_layout_animations',
    'Forbidden layout animation or offscreen saveLayer: implicit layout animations, saveLayer widgets/clips/calls, raw OverlayEntry outside lib/design/, and non-vsync design timers hurt frame pacing.',
    correctionMessage: 'Use vsync GPU transforms, direct color alpha or path tinting, DisclosureReveal, FolioOverlay, or Clip.hardEdge/antiAlias (see docs/UI_DESIGN.md).',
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

  /// Pure helper exposed for CLI scans and unit tests.
  static bool isForbiddenWidget(String name) => forbiddenWidgets.contains(name);

  /// Pure helper exposed for unit tests: `Clip.antiAliasWithSaveLayer` allocates an offscreen layer.
  static bool isForbiddenClipMember(String targetName, String memberName) =>
      targetName == 'Clip' && memberName == 'antiAliasWithSaveLayer';

  /// Pure helper exposed for unit tests: direct `canvas.saveLayer` / `..saveLayer`
  /// allocates an offscreen GPU render target.
  static bool isForbiddenSaveLayerCall(MethodInvocation node) =>
      node.methodName.name == 'saveLayer';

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
