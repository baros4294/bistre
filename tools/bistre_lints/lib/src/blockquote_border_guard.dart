import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';

/// Enforces the standalone colorized blockquote/callout border rule:
/// - Rejects standalone `Border(left: ...)` or `BorderDirectional(start: ...)`
///   with `width > 1.5` or a left-only/start-only colorized accent/status
///   `BorderSide` when NOT paired with a rounded-rectangle container.
/// - Allows colorized left-border accents when paired with non-zero rounded
///   corners on the same `BoxDecoration`, or wrapped in a `ClipRRect`,
///   rounded `DecoratedBox`/`Container`/`AnimatedContainer`, `PhysicalModel`,
///   or `FolioSurface` with non-zero `BorderRadius`.
class BlockquoteBorderGuard {
  static const double _maxStartBorderWidth = 1.5;
  static const int _maxAncestorWidgetHops = 6;

  static const Set<String> _colorizedBorderTokens = <String>{
    'accentBrass',
    'accentWax',
    'statusOk',
    'statusWarn',
    'statusErr',
  };

  /// Returns true when [borderNode] (`Border` or `BorderDirectional`) violates
  /// the standalone colorized blockquote/callout border rule.
  static bool isStandaloneViolation(
    AstNode borderNode,
    ArgumentList args,
    String sideName,
    String oppositeSideName,
    Set<String> prefixes,
  ) {
    final sideExpr = findNamedArg(args, sideName);
    if (sideExpr == null) return false;
    final hasOpposite = hasNonNullNamedArg(args, oppositeSideName);
    if (!_sideExprViolatesBlockquoteBan(
      sideExpr,
      prefixes,
      leftOnly: !hasOpposite,
    )) {
      return false;
    }
    return !isInsideRoundedRectangleContainer(borderNode, prefixes);
  }

  /// Returns true when [borderNode] is paired with non-zero rounded-rectangle
  /// corners on the same `BoxDecoration` or an enclosing single-child rounded
  /// container (`ClipRRect`, `DecoratedBox`, `Container`, `AnimatedContainer`,
  /// `PhysicalModel`, or `FolioSurface`).
  static bool isInsideRoundedRectangleContainer(
    AstNode borderNode,
    Set<String> prefixes,
  ) {
    AstNode? current = borderNode;
    var widgetHops = 0;

    while (current != null && widgetHops <= _maxAncestorWidgetHops) {
      final parent = current.parent;
      if (parent is ParenthesizedExpression ||
          parent is ConditionalExpression) {
        current = parent;
        continue;
      }
      if (parent is! NamedArgument) break;

      final argName = parent.name.lexeme;
      final argList = parent.parent;
      if (argList is! ArgumentList) break;
      final call = argList.parent;
      if (call == null) break;
      final target = extractCallTarget(call, prefixes);

      if (argName == 'border' && target?.typeName == 'BoxDecoration') {
        if (_hasNonZeroBorderRadius(argList, 'borderRadius', prefixes)) {
          return true;
        }
        current = call;
        continue;
      }

      if (argName == 'decoration' &&
          (target?.typeName == 'DecoratedBox' ||
              target?.typeName == 'Container' ||
              target?.typeName == 'AnimatedContainer')) {
        current = call;
        continue;
      }

      if (argName == 'child') {
        widgetHops++;
        if (target != null &&
            _enclosingWidgetHasRoundedCorners(
              target.typeName,
              argList,
              prefixes,
            )) {
          return true;
        }
        current = call;
        continue;
      }

      break;
    }

    return false;
  }

  static bool _enclosingWidgetHasRoundedCorners(
    String typeName,
    ArgumentList args,
    Set<String> prefixes,
  ) {
    if (typeName == 'ClipRRect' || typeName == 'PhysicalModel') {
      return _hasNonZeroBorderRadius(args, 'borderRadius', prefixes);
    }
    if (typeName == 'DecoratedBox' ||
        typeName == 'Container' ||
        typeName == 'AnimatedContainer') {
      final dec = findNamedArg(args, 'decoration');
      return dec != null && _decorationHasRoundedCorners(dec, prefixes);
    }
    if (typeName == 'FolioSurface') {
      return _folioSurfaceHasRoundedCorners(args, prefixes);
    }
    return false;
  }

  static bool _decorationHasRoundedCorners(
    Expression expr,
    Set<String> prefixes,
  ) {
    if (expr is ParenthesizedExpression) {
      return _decorationHasRoundedCorners(expr.expression, prefixes);
    }
    if (expr is ConditionalExpression) {
      return _decorationHasRoundedCorners(expr.thenExpression, prefixes) &&
          _decorationHasRoundedCorners(expr.elseExpression, prefixes);
    }
    final args = _callArgumentsOf(expr);
    if (args == null) return false;
    final target = extractCallTarget(expr, prefixes);
    if (target == null) return false;

    if (target.typeName == 'BoxDecoration') {
      return _hasNonZeroBorderRadius(args, 'borderRadius', prefixes);
    }
    if (target.typeName == 'bistreBox' || target.typeName == 'bistreCard') {
      final radius = findNamedArg(args, 'radius');
      if (radius == null) return true;
      return !_isZeroNumericOrRadius(radius, prefixes);
    }
    if (target.typeName == 'ShapeDecoration') {
      final shape = findNamedArg(args, 'shape');
      return shape != null && _isRoundedRectangleShape(shape, prefixes);
    }
    return false;
  }

  static bool _folioSurfaceHasRoundedCorners(
    ArgumentList args,
    Set<String> prefixes,
  ) {
    final custom = findNamedArg(args, 'customBorderRadius');
    if (custom != null && custom is! NullLiteral) {
      return !_isZeroNumericOrRadius(custom, prefixes);
    }
    final radius = findNamedArg(args, 'borderRadius');
    if (radius != null) {
      return !_isZeroNumericOrRadius(radius, prefixes);
    }
    return true;
  }

  static bool _isRoundedRectangleShape(Expression expr, Set<String> prefixes) {
    final args = _callArgumentsOf(expr);
    if (args == null) return false;
    final target = extractCallTarget(expr, prefixes);
    if (target == null) return false;
    if (target.typeName != 'RoundedRectangleBorder' &&
        target.typeName != 'ContinuousRectangleBorder') {
      return false;
    }
    return _hasNonZeroBorderRadius(args, 'borderRadius', prefixes);
  }

  static bool _hasNonZeroBorderRadius(
    ArgumentList args,
    String argName,
    Set<String> prefixes,
  ) {
    final expr = findNamedArg(args, argName);
    if (expr == null) return false;
    return !_isZeroNumericOrRadius(expr, prefixes);
  }

  static bool _isZeroNumericOrRadius(Expression expr, Set<String> prefixes) {
    if (expr is ParenthesizedExpression) {
      return _isZeroNumericOrRadius(expr.expression, prefixes);
    }
    if (expr is NullLiteral) return true;
    final n = extractNumericLiteral(expr);
    if (n != null) return n <= 0;
    if (expr is PrefixedIdentifier && expr.identifier.name == 'zero') {
      return true;
    }
    if (expr is PropertyAccess && expr.propertyName.name == 'zero') {
      return true;
    }
    final args = _callArgumentsOf(expr);
    if (args == null) return false;
    final target = extractCallTarget(expr, prefixes);
    if (target == null) return false;
    final first = args.arguments.length == 1 ? args.arguments.first : null;
    if (first is! Expression) return false;
    if (target.typeName == 'BorderRadius' ||
        target.typeName == 'BorderRadiusDirectional') {
      if (target.ctorName == 'circular') {
        final v = extractNumericLiteral(first);
        return v != null && v <= 0;
      }
      if (target.ctorName == 'all') {
        return _isZeroNumericOrRadius(first, prefixes);
      }
    }
    if (target.typeName == 'Radius' && target.ctorName == 'circular') {
      final v = extractNumericLiteral(first);
      return v != null && v <= 0;
    }
    return false;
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
    final sideArgs = _callArgumentsOf(sideExpr);
    if (sideArgs == null) return false;
    final target = extractCallTarget(sideExpr, prefixes);
    if (target == null || target.typeName != 'BorderSide') return false;

    final widthExpr = findNamedArg(sideArgs, 'width');
    if (widthExpr != null && _exceedsStartBorderWidth(widthExpr)) {
      return true;
    }
    if (leftOnly) {
      final colorExpr = findNamedArg(sideArgs, 'color');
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
    final width = extractNumericLiteral(expr);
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
    if (isRawColorExpression(expr, prefixes)) return true;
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

  static ArgumentList? _callArgumentsOf(Expression expr) {
    if (expr is InstanceCreationExpression) return expr.argumentList;
    if (expr is MethodInvocation) return expr.argumentList;
    return null;
  }

  static Expression? findNamedArg(ArgumentList args, String name) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == name) {
        return arg.argumentExpression;
      }
    }
    return null;
  }

  static bool hasNonNullNamedArg(ArgumentList args, String name) {
    final expr = findNamedArg(args, name);
    return expr != null && expr is! NullLiteral;
  }

  static double? extractNumericLiteral(Expression expr) {
    if (expr is DoubleLiteral) return expr.value;
    if (expr is IntegerLiteral) return expr.value?.toDouble();
    if (expr is PrefixExpression && expr.operator.lexeme == '-') {
      final inner = extractNumericLiteral(expr.operand);
      return inner == null ? null : -inner;
    }
    return null;
  }

  static bool isRawColorExpression(Expression expr, Set<String> prefixes) {
    if (expr is InstanceCreationExpression || expr is MethodInvocation) {
      final t = extractCallTarget(expr, prefixes);
      if (t != null && t.typeName == 'Color') return true;
      if (expr is MethodInvocation && expr.target != null) {
        return isRawColorExpression(expr.target!, prefixes);
      }
    }
    return false;
  }
}
