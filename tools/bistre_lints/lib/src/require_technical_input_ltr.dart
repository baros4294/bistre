import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces that technical Settings inputs (URL, endpoint, API key, JSON,
/// command, cron, share code, sync coordinates) set `technical: true` or an
/// explicit `textDirection` so RTL locales do not reverse technical text.
class RequireTechnicalInputLtrRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_require_technical_input_ltr',
    'Technical Settings input must set `technical: true` or explicit `textDirection` for RTL safety.',
    correctionMessage: 'Pass `technical: true` (recommended) or an explicit `textDirection: TextDirection.ltr`.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> targetWidgets = <String>{
    'SettingsInputActionBar',
    'SettingsLabeledInput',
    'SettingsInputRow',
  };

  static const Set<String> inspectedArgs = <String>{
    'label',
    'placeholder',
    'semanticsLabel',
  };

  static final RegExp technicalL10nKeyPattern = RegExp(
    r'(?:^|[a-z])(?:Url|Endpoint|ApiKey|Headers|ExtraBody|Json|Cmd|Command|'
    r'Cron|Schedule|ShareCode|OwnerRepo|LinkPlaceholder|Searxng|FieldModel|'
    r'SyncBucket|SyncRegion|SyncPrefix|SyncAccessKey|SyncSecretKey|SyncPassphrase)'
    r'|^(?:url|endpoint|apiKey|headers|extraBody|json|cmd|command|cron|schedule|'
    r'shareCode|providerImport|ownerRepo)',
  );

  RequireTechnicalInputLtrRule()
    : super(
        name: 'bistre_require_technical_input_ltr',
        description: 'Requires technical Settings inputs in apps/bistre_app/lib to set `technical: true` or `textDirection`.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _TechnicalInputLtrVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper shared by the live analyzer plugin and unit tests.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null ||
        target.ctorName != null ||
        !targetWidgets.contains(target.typeName)) {
      return false;
    }

    var hasTechnicalTrue = false;
    var hasTextDirection = false;
    var hasTechnicalL10nKey = false;

    for (final arg in args.arguments) {
      if (arg is! NamedArgument) continue;
      final name = arg.name.lexeme;
      final expr = arg.argumentExpression;
      if (name == 'technical') {
        if (expr is BooleanLiteral && expr.value) hasTechnicalTrue = true;
      } else if (name == 'textDirection') {
        if (expr is! NullLiteral) hasTextDirection = true;
      } else if (inspectedArgs.contains(name)) {
        if (_containsTechnicalL10nKey(expr, prefixes)) {
          hasTechnicalL10nKey = true;
        }
      }
    }

    return hasTechnicalL10nKey && !hasTechnicalTrue && !hasTextDirection;
  }

  static bool _containsTechnicalL10nKey(
    Expression expr,
    Set<String> importPrefixes,
  ) {
    final finder = _TechnicalL10nKeyFinder(importPrefixes);
    expr.accept(finder);
    return finder.found;
  }
}

class _TechnicalL10nKeyFinder extends RecursiveAstVisitor<void> {
  _TechnicalL10nKeyFinder(this.importPrefixes);

  final Set<String> importPrefixes;
  bool found = false;

  void _check(AstNode node) {
    if (found) return;
    final member = extractMemberAccess(node, importPrefixes);
    if (member != null &&
        member.typeName == 'L10nKey' &&
        RequireTechnicalInputLtrRule.technicalL10nKeyPattern.hasMatch(
          member.memberName,
        )) {
      found = true;
    }
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    _check(node);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    _check(node);
    super.visitPropertyAccess(node);
  }
}

class _TechnicalInputLtrVisitor extends SimpleAstVisitor<void> {
  _TechnicalInputLtrVisitor(this.rule);

  final AnalysisRule rule;

  void _check(AstNode node, ArgumentList args) {
    if (RequireTechnicalInputLtrRule.isViolation(node, args)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _check(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      _check(node, node.argumentList);
}
