import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces centralized typography tokens and user-configured text scaling:
/// 1. Forbids raw numeric `fontSize:` literals outside `lib/design/theme/`.
/// 2. Forbids `BistreTypography.<role>(...)` calls missing `config:`.
/// 3. Forbids raw `Text(...)` widgets in `lib/features/` where `InkText` applies.
class ForbidUnconfiguredTypographyRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_unconfigured_typography',
    'Raw fontSize literal, unconfigured BistreTypography call, or raw Text widget in features/ is forbidden.',
    correctionMessage: 'Use InkText for UI text or pass config: theme.typography to BistreTypography role factories without raw fontSize literals.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _roleMethods = <String>{
    'titleLarge',
    'titleMedium',
    'bodyProse',
    'bodyCompact',
    'labelStrong',
    'captionMeta',
    'codeBlock',
    'kbdKey',
  };

  /// Explicit narrow exemption for `InlineRichText`'s caller-styled plain-text fast path.
  static const Set<String> _rawTextAllowlist = <String>{
    'apps/bistre_app/lib/features/chat/markdown/markdown_cards.dart',
  };

  ForbidUnconfiguredTypographyRule()
    : super(
        name: 'bistre_forbid_unconfigured_typography',
        description: 'Forbids raw fontSize literals, unconfigured BistreTypography calls, and raw Text widgets in feature code.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    if (normalizedRulePath(context)
        .contains('/apps/bistre_app/lib/design/theme/')) {
      return;
    }
    final visitor = _TypographyVisitor(this, context);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  static bool _isNumericLiteral(Expression expr) {
    if (expr is IntegerLiteral || expr is DoubleLiteral) return true;
    if (expr is ParenthesizedExpression) {
      return _isNumericLiteral(expr.expression);
    }
    if (expr is PrefixExpression) return _isNumericLiteral(expr.operand);
    return false;
  }

  static bool _isRawFontSizeExpr(Expression expr) {
    if (_isNumericLiteral(expr)) return true;
    if (expr is ParenthesizedExpression) {
      return _isRawFontSizeExpr(expr.expression);
    }
    if (expr is BinaryExpression) {
      return _isNumericLiteral(expr.leftOperand);
    }
    return false;
  }

  /// True when [args] passes a raw numeric literal (or `literal * ...`) to `fontSize:`.
  static bool isRawFontSizeViolation(ArgumentList args) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          arg.name.lexeme == 'fontSize' &&
          _isRawFontSizeExpr(arg.argumentExpression)) {
        return true;
      }
    }
    return false;
  }

  /// True when [node] invokes a `BistreTypography.<role>(...)` factory without `config:`.
  static bool isUnconfiguredTypographyCall(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null ||
        target.typeName != 'BistreTypography' ||
        !_roleMethods.contains(target.ctorName)) {
      return false;
    }
    final hasConfig = args.arguments.any(
      (a) => a is NamedArgument && a.name.lexeme == 'config',
    );
    return !hasConfig;
  }

  /// True when [node] constructs an unnamed `Text(...)` in `lib/features/` outside allowlisted files.
  static bool isRawFeatureTextCall(
    AstNode node, {
    Set<String>? importPrefixes,
    String? repoRelPath,
    bool inFeatures = true,
  }) {
    if (!inFeatures) return false;
    if (repoRelPath != null && _rawTextAllowlist.contains(repoRelPath)) {
      return false;
    }
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    return target != null &&
        target.typeName == 'Text' &&
        target.ctorName == null;
  }

  /// Unified pure helper for both analyzer execution and unit tests.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? repoRelPath,
    bool inFeatures = true,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    return isRawFontSizeViolation(args) ||
        isUnconfiguredTypographyCall(node, args, importPrefixes: prefixes) ||
        isRawFeatureTextCall(
          node,
          importPrefixes: prefixes,
          repoRelPath: repoRelPath,
          inFeatures: inFeatures,
        );
  }
}

class _TypographyVisitor extends SimpleAstVisitor<void> {
  _TypographyVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  void _check(AstNode node, ArgumentList args) {
    final repoRelPath = repoRelativePath(normalizedRulePath(context));
    if (ForbidUnconfiguredTypographyRule.isViolation(
      node,
      args,
      repoRelPath: repoRelPath,
      inFeatures: isBistreFeaturesLib(context),
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _check(node, node.argumentList);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _check(node, node.argumentList);
  }
}
