import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Rejects multi-word hardcoded string literals passed to `showBistreConfirmDialog`
/// `message` or any widget/helper `semanticsLabel` under `apps/bistre_app/lib/`.
abstract final class ForbidHardcodedUiStringsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_hardcoded_ui_strings',
    'Unlocalized UI string literal: multi-word English literals in semanticsLabel or confirm dialog messages bypass localization.',
    correctionMessage: 'Add a key to l10n/catalog/*.bistre-l10n.json, run `just i18n-gen`, and read it with `l10n.t(L10nKey....)` (see docs/UI_DESIGN.md).',
  );

  static final RegExp _alphaWord = RegExp(r'[A-Za-z]{2,}');

  /// Pure helper shared by the CLI runner and unit tests.
  /// Returns every violating argument expression in [args].
  static List<AstNode> findViolations(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    final isConfirmDialog =
        target != null &&
        target.ctorName == null &&
        target.typeName == 'showBistreConfirmDialog';

    final violations = <AstNode>[];
    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      final inspect =
          name == 'semanticsLabel' || (isConfirmDialog && name == 'message');
      if (inspect && hasMultiWordStringLiteral(arg.argumentExpression)) {
        violations.add(arg.argumentExpression);
      }
    }
    return violations;
  }

  /// True when [expr] contains a static string literal (or interpolation/concatenation
  /// static text) with at least two alphabetic words.
  static bool hasMultiWordStringLiteral(Expression expr) {
    if (expr is ParenthesizedExpression) {
      return hasMultiWordStringLiteral(expr.expression);
    }
    if (expr is ConditionalExpression) {
      return hasMultiWordStringLiteral(expr.thenExpression) ||
          hasMultiWordStringLiteral(expr.elseExpression);
    }
    if (expr is BinaryExpression && expr.operator.lexeme == '??') {
      if (hasMultiWordStringLiteral(expr.leftOperand)) return true;
      if (_referencesL10n(expr.leftOperand)) return false;
      return hasMultiWordStringLiteral(expr.rightOperand);
    }
    final buf = StringBuffer();
    _collectStaticText(expr, buf);
    return _alphaWord.allMatches(buf.toString()).length >= 2;
  }

  static bool _referencesL10n(Expression expr) {
    final src = expr.toSource();
    return src.contains('L10nKey.') || src.contains('BistreLocalizations.');
  }

  static void _collectStaticText(Expression expr, StringBuffer out) {
    if (expr is ParenthesizedExpression) {
      _collectStaticText(expr.expression, out);
      return;
    }
    if (expr is SimpleStringLiteral) {
      out.write(expr.value);
      return;
    }
    if (expr is AdjacentStrings) {
      for (final part in expr.strings) {
        _collectStaticText(part, out);
      }
      return;
    }
    if (expr is StringInterpolation) {
      for (final element in expr.elements) {
        if (element is InterpolationString) {
          out
            ..write(element.value)
            ..write(' ');
        }
      }
      return;
    }
    if (expr is BinaryExpression && expr.operator.lexeme == '+') {
      _collectStaticText(expr.leftOperand, out);
      out.write(' ');
      _collectStaticText(expr.rightOperand, out);
    }
  }
}
