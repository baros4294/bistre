import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/blockquote_border_guard.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Static anti-AI-slop UI chrome AST rule for `apps/bistre_app/lib/**`:
/// 1. Forbids `BoxDecoration(gradient: ...)` everywhere and forbids
///    `LinearGradient`, `RadialGradient`, and `SweepGradient` outside the
///    narrow 3-file shader/fade allowlist (`scroll_edge_fade.dart`,
///    `bistre_color_picker_painters.dart`, `disclosure_activity_rows.dart`).
/// 2. Forbids heavy neon/glow `BoxShadow` blurs (`blurRadius > 16`,
///    `spreadRadius > 4`, or raw `Color(...)` literals) outside approved theme
///    shadow token files (`bistre_decorations.dart`, `bistre_theme.dart`).
/// 3. Forbids direct nested bordered box-in-box soup where a bordered
///    `DecoratedBox`, `Container`, or `FolioSurface` directly wraps another
///    bordered `DecoratedBox`, `Container`, or `FolioSurface`.
/// 4. Forbids decorative emoji characters in UI string literals.
/// 5. Forbids standalone colorized left-border blockquote or callout bars
///    without a rounded-rectangle container:
///    - Any standalone `Border(left: BorderSide(width: > 1.5))` or
///      `BorderDirectional(start: BorderSide(width: > 1.5))` (including ternary
///      widths), and
///    - Any standalone left-only `Border(left: ...)` or start-only
///      `BorderDirectional(start: ...)` using colorized accent/status tokens
///      (`accentBrass`, `accentWax`, `statusOk`, `statusWarn`, `statusErr`) or
///      raw `Color`/`Colors.*` values.
///    Pairing a colorized left-border accent with a rounded-rectangle container
///    (`BorderRadius` on the same `BoxDecoration` or a wrapping `ClipRRect` /
///    rounded-rectangle container) or using clean rounded-rectangle containers
///    (`FolioSurface.callout`, `BistreRadius.card`/`chip`) with uniform `1 px`
///    hairline borders is allowed.
abstract final class ForbidAiSlopChromeRule {
  static const String ruleName = 'bistre_forbid_ai_slop_chrome';

  static const BistreLintCode code = BistreLintCode(
    ruleName,
    'Forbidden UI chrome: gratuitous gradients, heavy/raw BoxShadow glows, nested bordered boxes, decorative emoji, and standalone colorized left-border bars violate Bistre surface grammar.',
    correctionMessage: 'Use stepped tonal surfaces, rounded-rectangle containers with 1px borderHairline borders, pre-compiled .vec icons, and approved theme shadow tokens (see docs/UI_DESIGN.md).',
  );

  static const BistreLintCode gradientCode = BistreLintCode(
    ruleName,
    'Gratuitous UI gradient: gradients outside the audited fade/HSV shader allowlist break flat stepped tonal surfaces.',
    correctionMessage: 'Use stepped BistreThemeData tonal fills instead of BoxDecoration gradients or Linear/Radial/SweepGradient (see docs/UI_DESIGN.md).',
  );

  static const BistreLintCode shadowCode = BistreLintCode(
    ruleName,
    'Heavy or raw BoxShadow glow: inline shadows with blurRadius > 16, spreadRadius > 4, or raw Color(...) literals introduce neon chrome.',
    correctionMessage: 'Reuse approved elevation shadows from bistre_decorations.dart or theme tokens within blur <= 16 and spread <= 4 (see docs/UI_DESIGN.md).',
  );

  static const BistreLintCode nestedBorderCode = BistreLintCode(
    ruleName,
    'Nested bordered box-in-box: wrapping a bordered DecoratedBox, Container, or FolioSurface directly inside another bordered box creates visual clutter.',
    correctionMessage: 'Remove the inner border (e.g. FolioSurface(bordered: false)) or separate sections with FolioDivider hairlines (see docs/UI_DESIGN.md).',
  );

  static const BistreLintCode emojiCode = BistreLintCode(
    ruleName,
    'Decorative emoji in UI copy: emoji codepoints in Flutter UI strings break consistent vector iconography.',
    correctionMessage: 'Remove the decorative emoji and render a pre-compiled .vec icon via BistreUiIcon (see docs/UI_DESIGN.md).',
  );

  static const BistreLintCode blockquoteBorderCode = BistreLintCode(
    ruleName,
    'Standalone colorized left-border bar: left/start borders wider than 1.5 dp or colorized accent bars without rounded-rectangle corners violate surface grammar.',
    correctionMessage: 'Pair colorized left-border accents with rounded-rectangle corners or use FolioSurface.callout with a 1px borderHairline border (see docs/UI_DESIGN.md).',
  );

  static const double _maxInlineShadowBlur = 16.0;
  static const double _maxInlineShadowSpread = 4.0;

  static const Set<String> _gradientTypes = <String>{
    'LinearGradient',
    'RadialGradient',
    'SweepGradient',
  };

  /// Narrow allowlist for legitimate non-chrome fade/HSV shaders.
  static const Set<String> _allowedGradientFiles = <String>{
    'apps/bistre_app/lib/design/motion/scroll_edge_fade.dart',
    'apps/bistre_app/lib/design/controls/bistre_color_picker_painters.dart',
    'apps/bistre_app/lib/features/chat/timeline/disclosure_activity_rows.dart',
  };

  /// Approved theme token files defining canonical elevation shadows.
  static const Set<String> _allowedShadowTokenFiles = <String>{
    'apps/bistre_app/lib/design/theme/bistre_decorations.dart',
    'apps/bistre_app/lib/design/theme/bistre_theme.dart',
  };

  /// Transparent layout wrappers that do not break direct box-in-box nesting.
  static const Set<String> _passthroughWrappers = <String>{
    'Padding',
    'ClipRRect',
    'SizedBox',
    'Center',
    'Align',
    'Expanded',
    'Flexible',
  };

  /// Returns true when [text] contains a decorative emoji codepoint.
  static bool containsDecorativeEmoji(String text) {
    for (final rune in text.runes) {
      if ((rune >= 0x1F300 && rune <= 0x1FAFF) ||
          (rune >= 0x1F000 && rune <= 0x1F2FF) ||
          (rune >= 0x2600 && rune <= 0x26FF) ||
          (rune >= 0x2700 && rune <= 0x27BF) ||
          rune == 0xFE0F) {
        return true;
      }
    }
    return false;
  }

  /// Pure helper returning the specific sub-rule [BistreLintCode] on violation,
  /// or `null` when compliant.
  static BistreLintCode? findCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return null;
    final relPath = filePath == null ? null : repoRelativePath(filePath);

    if (target.typeName == 'BoxDecoration' &&
        hasNonNullNamedArg(args, 'gradient') &&
        !_allowedGradientFiles.contains(relPath)) {
      return gradientCode;
    }

    if (_gradientTypes.contains(target.typeName) &&
        !_allowedGradientFiles.contains(relPath)) {
      return gradientCode;
    }

    if (target.typeName == 'BoxShadow' &&
        !_allowedShadowTokenFiles.contains(relPath) &&
        _isHeavyOrRawShadow(args, prefixes)) {
      return shadowCode;
    }

    if (_isBorderedBoxNode(node, args, prefixes) &&
        _hasDirectBorderedChild(args, prefixes)) {
      return nestedBorderCode;
    }

    if ((target.typeName == 'Border' &&
            BlockquoteBorderGuard.isStandaloneViolation(
              node,
              args,
              'left',
              'right',
              prefixes,
            )) ||
        (target.typeName == 'BorderDirectional' &&
            BlockquoteBorderGuard.isStandaloneViolation(
              node,
              args,
              'start',
              'end',
              prefixes,
            ))) {
      return blockquoteBorderCode;
    }

    return null;
  }

  /// Convenience predicate for unit tests.
  static bool isCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) =>
      findCallViolation(
        node,
        args,
        importPrefixes: importPrefixes,
        filePath: filePath,
      ) !=
      null;

  static bool _isHeavyOrRawShadow(ArgumentList args, Set<String> prefixes) {
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      final expr = arg.argumentExpression;
      if (name == 'blurRadius') {
        final v = extractNumericLiteral(expr);
        if (v != null && v > _maxInlineShadowBlur) return true;
      } else if (name == 'spreadRadius') {
        final v = extractNumericLiteral(expr);
        if (v != null && v > _maxInlineShadowSpread) return true;
      } else if (name == 'color' && isRawColorExpression(expr, prefixes)) {
        return true;
      }
    }
    return false;
  }

  static bool _isBorderedBoxNode(
    AstNode node,
    ArgumentList args,
    Set<String> prefixes,
  ) {
    final t = extractCallTarget(node, prefixes);
    if (t == null) return false;
    if (t.typeName == 'FolioSurface') {
      final borderedArg = findNamedArg(args, 'bordered');
      if (borderedArg is BooleanLiteral) return borderedArg.value;
      return true;
    }
    if (t.typeName == 'DecoratedBox' || t.typeName == 'Container') {
      final dec = findNamedArg(args, 'decoration');
      if (dec != null) {
        return _decorationHasBorder(dec, prefixes);
      }
    }
    return false;
  }

  static bool _decorationHasBorder(Expression expr, Set<String> prefixes) {
    final args = callArgumentsOf(expr);
    if (args == null) return false;
    final t = extractCallTarget(expr, prefixes);
    if (t == null) return false;
    if (t.typeName == 'BoxDecoration') {
      return hasNonNullNamedArg(args, 'border');
    }
    if (t.typeName == 'bistreBox') {
      return hasNonNullNamedArg(args, 'borderColor');
    }
    return false;
  }

  static bool _hasDirectBorderedChild(ArgumentList args, Set<String> prefixes) {
    final child = findNamedArg(args, 'child');
    if (child == null) return false;
    return _isBorderedThroughPassthrough(child, prefixes, 0);
  }

  static bool _isBorderedThroughPassthrough(
    Expression expr,
    Set<String> prefixes,
    int depth,
  ) {
    if (depth > 4) return false;
    final args = callArgumentsOf(expr);
    if (args == null) return false;
    if (_isBorderedBoxNode(expr, args, prefixes)) return true;
    final t = extractCallTarget(expr, prefixes);
    if (t != null && _passthroughWrappers.contains(t.typeName)) {
      final next = findNamedArg(args, 'child');
      if (next != null) {
        return _isBorderedThroughPassthrough(next, prefixes, depth + 1);
      }
    }
    if (expr is MethodInvocation &&
        expr.methodName.name == 'pad' &&
        args.arguments.length == 1) {
      final inner = args.arguments.first;
      if (inner is Expression) {
        return _isBorderedThroughPassthrough(inner, prefixes, depth + 1);
      }
    }
    return false;
  }
}
