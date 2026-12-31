import 'package:bistre_lints/src/lint_rule.dart';

/// Enforces `SOUL.md` and `docs/UI_DESIGN.md` KISS anti-hardcode discipline:
/// only the 4 built-in providers (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`)
/// are allowed as built-in presets. Forbids extra hardcoded provider preset
/// endpoints and canned prompt template catalogs in `apps/bistre_app/lib/**`.
abstract final class ForbidHardcodedPresetsAndTemplatesRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_hardcoded_presets_and_templates',
    'Hardcoded extra provider preset or canned prompt template violates KISS anti-hardcode rules (SOUL.md, docs/UI_DESIGN.md).',
    correctionMessage: 'Keep only the 4 built-in providers (OpenRouter, OpenAI, Anthropic, Google) and remove hardcoded provider preset URLs or canned prompt templates.',
  );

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

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isForbiddenLiteral(String value) {
    final lower = value.toLowerCase();
    for (final host in _forbiddenExtraPresetHosts) {
      if (lower.contains(host)) return true;
    }
    return false;
  }

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isForbiddenIdentifier(String name) {
    return _forbiddenTemplateIdentifiers.contains(name);
  }
}
