import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces `SOUL.md` and `docs/UI_DESIGN.md` KISS anti-hardcode discipline:
/// only the 4 built-in providers (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`)
/// are allowed as built-in presets. Forbids extra hardcoded provider preset
/// endpoints and canned prompt template catalogs in `apps/bistre_app/lib/**`.
class ForbidHardcodedPresetsAndTemplatesRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_hardcoded_presets_and_templates',
    'Hardcoded extra provider preset or canned prompt template violates KISS anti-hardcode rules (SOUL.md, docs/UI_DESIGN.md).',
    correctionMessage: 'Keep only the 4 built-in providers (OpenRouter, OpenAI, Anthropic, Google) and remove hardcoded provider preset URLs or canned prompt templates.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Narrow pre-migration baseline allowlist.
  /// Phase 2 removes this allowlist once legacy starter prompt template options
  /// are removed from the assistant workbench.
  static const Set<String> baselineAllowlist = <String>{
    'apps/bistre_app/lib/features/assistants/system_prompt_workbench.dart',
  };

  static const List<String> _forbiddenExtraPresetHosts = <String>[
    'api.deepseek.com',
    'api.groq.com',
    'api.x.ai',
    'api.mistral.ai',
    'api.perplexity.ai',
    'api.together.xyz',
    'api.fireworks.ai',
    'api.cohere.com',
    '127.0.0.1:11434',
    '127.0.0.1:1234',
    '127.0.0.1:8000',
  ];

  static const Set<String> _forbiddenTemplateIdentifiers = <String>{
    '_templateOptions',
    'templateOptions',
    'starterTemplates',
    'promptTemplates',
    'cannedPrompts',
    'cannedPromptTemplates',
    'systemPromptTemplates',
    'extraProviderPresets',
  };

  ForbidHardcodedPresetsAndTemplatesRule()
    : super(
        name: 'bistre_forbid_hardcoded_presets_and_templates',
        description: 'Forbids hardcoded extra provider preset URLs and canned prompt template catalogs in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final rel = repoRelativePath(normalizedRulePath(context));
    if (baselineAllowlist.contains(rel)) return;
    final visitor = _HardcodedPresetTemplateVisitor(this);
    registry.addSimpleStringLiteral(this, visitor);
    registry.addFunctionDeclaration(this, visitor);
    registry.addMethodDeclaration(this, visitor);
    registry.addVariableDeclaration(this, visitor);
  }

  /// Pure helper exposed for unit tests and plugin visitor.
  static bool isForbiddenLiteral(String value, {String? filePath}) {
    if (_isExemptPath(filePath)) return false;
    final lower = value.toLowerCase();
    for (final host in _forbiddenExtraPresetHosts) {
      if (lower.contains(host)) return true;
    }
    return false;
  }

  /// Pure helper exposed for unit tests and plugin visitor.
  static bool isForbiddenIdentifier(String name, {String? filePath}) {
    if (_isExemptPath(filePath)) return false;
    return _forbiddenTemplateIdentifiers.contains(name);
  }

  static bool _isExemptPath(String? filePath) {
    if (filePath == null) return false;
    return baselineAllowlist.contains(
      repoRelativePath(filePath.replaceAll('\\', '/')),
    );
  }
}

class _HardcodedPresetTemplateVisitor extends SimpleAstVisitor<void> {
  _HardcodedPresetTemplateVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenLiteral(node.value)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
    )) {
      rule.reportAtNode(node);
    }
  }
}
