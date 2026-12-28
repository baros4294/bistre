import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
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
/// 5. Forbids colorized left-border blockquote or callout styles:
///    - Any `Border(left: BorderSide(width: > 1.5))` or
///      `BorderDirectional(start: BorderSide(width: > 1.5))` (including ternary
///      widths), and
///    - Any left-only `Border(left: ...)` or start-only
///      `BorderDirectional(start: ...)` using colorized accent/status tokens
///      (`accentBrass`, `accentWax`, `statusOk`, `statusWarn`, `statusErr`) or
///      raw `Color`/`Colors.*` values.
///    Use clean rounded-rectangle containers (`FolioSurface.callout`,
///    `BistreRadius.card`/`chip`) with uniform `1 px` hairline borders instead.
class ForbidAiSlopChromeRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_ai_slop_chrome',
    'AI-slop UI chrome detected (gratuitous gradient, heavy/raw BoxShadow glow, nested bordered box-in-box, decorative emoji in UI copy, or colorized left-border blockquote/callout bar).',
    correctionMessage: 'Use stepped Sepia Book tonal surfaces, rounded-rectangle FolioSurface.callout containers with uniform 1px borderHairline borders, pre-compiled .vec icons, and approved theme shadow tokens (see docs/UI_DESIGN.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const double _maxInlineShadowBlur = 16.0;
  static const double _maxInlineShadowSpread = 4.0;
  static const double _maxStartBorderWidth = 1.5;

  static const Set<String> _colorizedBorderTokens = <String>{
    'accentBrass',
    'accentWax',
    'statusOk',
    'statusWarn',
    'statusErr',
  };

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

  ForbidAiSlopChromeRule()
    : super(
        name: 'bistre_forbid_ai_slop_chrome',
        description: 'Forbids gratuitous gradients, heavy/raw BoxShadow glows, direct nested bordered boxes, and decorative emoji in apps/bistre_app/lib/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final relPath = repoRelativePath(normalizedRulePath(context));
    final visitor = _AiSlopChromeVisitor(this, relPath);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addSimpleStringLiteral(this, visitor);
    registry.addInterpolationString(this, visitor);
  }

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

  /// Pure helper for unit tests and plugin visitor.
  static bool isCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;
    final relPath = filePath == null ? null : repoRelativePath(filePath);

    if (target.typeName == 'BoxDecoration' &&
        _hasNonNullNamedArg(args, 'gradient') &&
        !_allowedGradientFiles.contains(relPath)) {
      return true;
    }

    if (_gradientTypes.contains(target.typeName) &&
        !_allowedGradientFiles.contains(relPath)) {
      return true;
    }

    if (target.typeName == 'BoxShadow' &&
        !_allowedShadowTokenFiles.contains(relPath) &&
        _isHeavyOrRawShadow(args, prefixes)) {
      return true;
    }

    if (_isBorderedBoxNode(node, args, prefixes) &&
        _hasDirectBorderedChild(args, prefixes)) {
      return true;
    }

    if ((target.typeName == 'Border' &&
            _isColorizedBlockquoteBorder(args, 'left', 'right', prefixes)) ||
        (target.typeName == 'BorderDirectional' &&
            _isColorizedBlockquoteBorder(args, 'start', 'end', prefixes))) {
      return true;
    }

    return false;
  }

  static bool _isColorizedBlockquoteBorder(
    ArgumentList args,
    String sideName,
    String oppositeSideName,
    Set<String> prefixes,
  ) {
    final sideExpr = _findNamedArg(args, sideName);
    if (sideExpr == null) return false;
    final hasOpposite = _hasNonNullNamedArg(args, oppositeSideName);
    return _sideExprViolatesBlockquoteBan(
      sideExpr,
      prefixes,
      leftOnly: !hasOpposite,
    );
  }

  static bool _sideExprViolatesBlockquoteBan(
    Expression sideExpr,
    Set<String> prefixes, {
    required bool leftOnly,
  }) {
    if (sideExpr is ConditionalExpression) {
      return _sideExprViolatesBlockquoteBan(
            sideExpr.thenExpression,
            prefixes,
            leftOnly: leftOnly,
          ) ||
          _sideExprViolatesBlockquoteBan(
            sideExpr.elseExpression,
            prefixes,
            leftOnly: leftOnly,
          );
    }
    ArgumentList? sideArgs;
    if (sideExpr is InstanceCreationExpression) {
      final t = extractCallTarget(sideExpr, prefixes);
      if (t != null && t.typeName == 'BorderSide') {
        sideArgs = sideExpr.argumentList;
      }
    } else if (sideExpr is MethodInvocation) {
      final t = extractCallTarget(sideExpr, prefixes);
      if (t != null && t.typeName == 'BorderSide') {
        sideArgs = sideExpr.argumentList;
      }
    }
    if (sideArgs == null) return false;
    final widthExpr = _findNamedArg(sideArgs, 'width');
    if (widthExpr != null && _exceedsStartBorderWidth(widthExpr)) {
      return true;
    }
    if (leftOnly) {
      final colorExpr = _findNamedArg(sideArgs, 'color');
      if (colorExpr != null &&
          _isColorizedAccentExpression(colorExpr, prefixes)) {
        return true;
      }
    }
    return false;
  }

  static bool _exceedsStartBorderWidth(Expression expr) {
    if (expr is ConditionalExpression) {
      return _exceedsStartBorderWidth(expr.thenExpression) ||
          _exceedsStartBorderWidth(expr.elseExpression);
    }
    final width = _extractNumericLiteral(expr);
    return width != null && width > _maxStartBorderWidth;
  }

  static bool _isColorizedAccentExpression(
    Expression expr,
    Set<String> prefixes,
  ) {
    if (expr is ConditionalExpression) {
      return _isColorizedAccentExpression(expr.thenExpression, prefixes) ||
          _isColorizedAccentExpression(expr.elseExpression, prefixes);
    }
    if (_isRawColorExpression(expr, prefixes)) return true;
    if (expr is PrefixedIdentifier) {
      if (expr.prefix.name == 'Colors') return true;
      return _colorizedBorderTokens.contains(expr.identifier.name);
    }
    if (expr is PropertyAccess) {
      if (_colorizedBorderTokens.contains(expr.propertyName.name)) return true;
      if (expr.target != null) {
        return _isColorizedAccentExpression(expr.target!, prefixes);
      }
    }
    if (expr is SimpleIdentifier) {
      return _colorizedBorderTokens.contains(expr.name);
    }
    if (expr is MethodInvocation && expr.target != null) {
      return _isColorizedAccentExpression(expr.target!, prefixes);
    }
    return false;
  }

  static bool _isHeavyOrRawShadow(ArgumentList args, Set<String> prefixes) {
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      final expr = arg.argumentExpression;
      if (name == 'blurRadius') {
        final v = _extractNumericLiteral(expr);
        if (v != null && v > _maxInlineShadowBlur) return true;
      } else if (name == 'spreadRadius') {
        final v = _extractNumericLiteral(expr);
        if (v != null && v > _maxInlineShadowSpread) return true;
      } else if (name == 'color' && _isRawColorExpression(expr, prefixes)) {
        return true;
      }
    }
    return false;
  }

  static double? _extractNumericLiteral(Expression expr) {
    if (expr is DoubleLiteral) return expr.value;
    if (expr is IntegerLiteral) return expr.value?.toDouble();
    if (expr is PrefixExpression && expr.operator.lexeme == '-') {
      final inner = _extractNumericLiteral(expr.operand);
      return inner == null ? null : -inner;
    }
    return null;
  }

  static bool _isRawColorExpression(Expression expr, Set<String> prefixes) {
    if (expr is InstanceCreationExpression || expr is MethodInvocation) {
      final t = extractCallTarget(expr, prefixes);
      if (t != null && t.typeName == 'Color') return true;
      if (expr is MethodInvocation && expr.target != null) {
        return _isRawColorExpression(expr.target!, prefixes);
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
      final borderedArg = _findNamedArg(args, 'bordered');
      if (borderedArg is BooleanLiteral) return borderedArg.value;
      return true;
    }
    if (t.typeName == 'DecoratedBox' || t.typeName == 'Container') {
      final dec = _findNamedArg(args, 'decoration');
      if (dec != null) {
        return _decorationHasBorder(dec, prefixes);
      }
    }
    return false;
  }

  static bool _decorationHasBorder(Expression expr, Set<String> prefixes) {
    if (expr is InstanceCreationExpression) {
      final t = extractCallTarget(expr, prefixes);
      if (t != null && t.typeName == 'BoxDecoration') {
        return _hasNonNullNamedArg(expr.argumentList, 'border');
      }
    } else if (expr is MethodInvocation) {
      final t = extractCallTarget(expr, prefixes);
      if (t != null && t.typeName == 'BoxDecoration') {
        return _hasNonNullNamedArg(expr.argumentList, 'border');
      }
      if (t != null && t.typeName == 'bistreBox') {
        return _hasNonNullNamedArg(expr.argumentList, 'borderColor');
      }
    }
    return false;
  }

  static bool _hasDirectBorderedChild(ArgumentList args, Set<String> prefixes) {
    final child = _findNamedArg(args, 'child');
    if (child == null) return false;
    return _isBorderedThroughPassthrough(child, prefixes, 0);
  }

  static bool _isBorderedThroughPassthrough(
    Expression expr,
    Set<String> prefixes,
    int depth,
  ) {
    if (depth > 4) return false;
    if (expr is InstanceCreationExpression) {
      if (_isBorderedBoxNode(expr, expr.argumentList, prefixes)) return true;
      final t = extractCallTarget(expr, prefixes);
      if (t != null && _passthroughWrappers.contains(t.typeName)) {
        final next = _findNamedArg(expr.argumentList, 'child');
        if (next != null) {
          return _isBorderedThroughPassthrough(next, prefixes, depth + 1);
        }
      }
    } else if (expr is MethodInvocation) {
      if (_isBorderedBoxNode(expr, expr.argumentList, prefixes)) return true;
      final t = extractCallTarget(expr, prefixes);
      if (t != null && _passthroughWrappers.contains(t.typeName)) {
        final next = _findNamedArg(expr.argumentList, 'child');
        if (next != null) {
          return _isBorderedThroughPassthrough(next, prefixes, depth + 1);
        }
      }
      if (expr.methodName.name == 'pad' &&
          expr.argumentList.arguments.length == 1) {
        final inner = expr.argumentList.arguments.first;
        if (inner is Expression) {
          return _isBorderedThroughPassthrough(inner, prefixes, depth + 1);
        }
      }
    }
    return false;
  }

  static Expression? _findNamedArg(ArgumentList args, String name) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == name) {
        return arg.argumentExpression;
      }
    }
    return null;
  }

  static bool _hasNonNullNamedArg(ArgumentList args, String name) {
    final expr = _findNamedArg(args, name);
    return expr != null && expr is! NullLiteral;
  }
}

class _AiSlopChromeVisitor extends SimpleAstVisitor<void> {
  _AiSlopChromeVisitor(this.rule, this.filePath);

  final AnalysisRule rule;
  final String filePath;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidAiSlopChromeRule.isCallViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidAiSlopChromeRule.isCallViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitInterpolationString(InterpolationString node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value)) {
      rule.reportAtNode(node);
    }
  }
}
