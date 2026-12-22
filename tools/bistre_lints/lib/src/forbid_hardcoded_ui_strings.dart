import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces Spec 09 / ADR-0007: zero hardcoded UI strings in Bistre widgets.
/// Resolves import prefixes (`import '...' as w;`) and recursively inspects conditional (`?:`)
/// and binary (`+`, `??`) expressions.
class ForbidHardcodedUiStringsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_hardcoded_ui_strings',
    'Hardcoded user-facing string literal detected in UI widget.',
    correctionMessage:
        'Resolve UI strings via BistreLocalizations (l10n.t(L10nKey...)).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> positionalTextTargets = <String>{'Text', 'InkText'};

  static const Map<String, Set<String>> namedStringArgs = <String, Set<String>>{
    'TextSpan': <String>{'text', 'semanticsLabel'},
    'Semantics': <String>{
      'label',
      'hint',
      'value',
      'tooltip',
      'increasedValue',
      'decreasedValue',
    },
    'RawTooltip': <String>{'message'},
    'Tooltip': <String>{'message'},
    'WidgetsApp': <String>{'title'},
    'EngravedButton': <String>{'label', 'semanticsLabel'},
    'WaxSealBadge': <String>{'label'},
    'InkChip': <String>{'label', 'semanticsLabel'},
    'QuillInput': <String>{'placeholder', 'semanticsLabel', 'errorText'},
    'EngravedIcon': <String>{'semanticsLabel'},
    'BistreSlider': <String>{'semanticsLabel'},
    'BistreSwitch': <String>{'semanticsLabel'},
    'BistreSegmentedOption': <String>{'label'},
    'BistreSettingsSection': <String>{'title', 'subtitle'},
    'BistreSettingRow': <String>{'label', 'description'},
    'BistreIcon': <String>{'semanticsLabel'},
    'BistreIconButton': <String>{'semanticsLabel'},
    'FolioToastBanner': <String>{'message', 'actionLabel'},
    'FolioTopBanner': <String>{'message', 'actionLabel'},
    'ContextMenuEntry': <String>{'label'},
    'BistreDropdownOption': <String>{'label'},
    'BistreStatusNote': <String>{'label'},
    'HoverHint': <String>{'message'},
    'PressableArea': <String>{'label'},
  };

  ForbidHardcodedUiStringsRule()
    : super(
        name: 'bistre_forbid_hardcoded_ui_strings',
        description: 'Forbids raw StringLiteral arguments in user-facing UI widget constructors.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _HardcodedStringVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Inspects an AST argument list for forbidden raw string literals.
  static List<AstNode> findViolations(
    String constructorName,
    ArgumentList args,
  ) {
    final violations = <AstNode>[];
    if (positionalTextTargets.contains(constructorName)) {
      if (args.arguments.isNotEmpty) {
        final first = args.arguments.first;
        if (first is Expression) {
          _collectStringViolations(first, violations);
        }
      }
    }

    final forbiddenNamed = namedStringArgs[constructorName];
    if (forbiddenNamed != null) {
      for (final arg in args.arguments) {
        if (arg is NamedArgument && forbiddenNamed.contains(arg.name.lexeme)) {
          _collectStringViolations(arg.argumentExpression, violations);
        }
      }
    }
    return violations;
  }

  static void _collectStringViolations(
    Expression expr,
    List<AstNode> violations,
  ) {
    if (expr is StringInterpolation) {
      final isVersionPrefix =
          expr.elements.length == 3 &&
          expr.elements[0] is InterpolationString &&
          (expr.elements[0] as InterpolationString).value == 'v' &&
          expr.elements[1] is InterpolationExpression &&
          expr.elements[2] is InterpolationString &&
          (expr.elements[2] as InterpolationString).value.isEmpty;
      var hasBadText = false;
      for (final el in expr.elements) {
        if (el is InterpolationExpression) {
          _collectStringViolations(el.expression, violations);
        } else if (el is InterpolationString &&
            !isVersionPrefix &&
            !_isExemptText(el.value)) {
          hasBadText = true;
        }
      }
      if (hasBadText) {
        violations.add(expr);
      }
      return;
    }
    if (expr is StringLiteral) {
      if (!_isExemptLiteral(expr)) {
        violations.add(expr);
      }
      return;
    }
    if (expr is ParenthesizedExpression) {
      _collectStringViolations(expr.expression, violations);
      return;
    }
    if (expr is ConditionalExpression) {
      _collectStringViolations(expr.thenExpression, violations);
      _collectStringViolations(expr.elseExpression, violations);
      return;
    }
    if (expr is BinaryExpression) {
      final op = expr.operator.type;
      if (op == TokenType.PLUS || op == TokenType.QUESTION_QUESTION) {
        _collectStringViolations(expr.leftOperand, violations);
        _collectStringViolations(expr.rightOperand, violations);
      }
    }
  }

  static final RegExp _punctuationOnlyRe = RegExp(
    r'^[\s·•\u2014–\-:/|()\[\],]+$',
  );
  static final RegExp _bidiControlsOnlyRe = RegExp(
    r'^[\u200E\u200F\u202A-\u202E\u2066-\u2069]+$',
  );

  static bool _isExemptText(String value) {
    if (_bidiControlsOnlyRe.hasMatch(value)) return true;
    final trimmed = value.trim();
    return trimmed.isEmpty ||
        _bidiControlsOnlyRe.hasMatch(trimmed) ||
        _punctuationOnlyRe.hasMatch(trimmed);
  }

  static bool _isExemptLiteral(StringLiteral literal) {
    final val = literal.stringValue;
    if (val == null) return false;
    return _isExemptText(val);
  }
}

class _HardcodedStringVisitor extends SimpleAstVisitor<void> {
  _HardcodedStringVisitor(this.rule);

  final AnalysisRule rule;

  void _checkCall(AstNode node, ArgumentList args) {
    final target = extractCallTarget(node, collectImportPrefixes(node));
    if (target == null) return;
    for (final v in ForbidHardcodedUiStringsRule.findViolations(
      target.typeName,
      args,
    )) {
      rule.reportAtNode(v);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _checkCall(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      _checkCall(node, node.argumentList);
}
