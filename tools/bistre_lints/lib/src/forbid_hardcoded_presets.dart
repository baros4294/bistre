import 'package:bistre_lints/src/lint_rule.dart';

/// Enforces `docs/ARCHITECTURE.md` and `docs/UI_DESIGN.md` KISS anti-hardcode
/// discipline: Rust (`crates/bistre-protocol/src/presets.rs`) owns all provider
/// base URLs. Forbids hardcoded external provider base URLs in
/// `apps/bistre_app/lib/**`.
abstract final class ForbidHardcodedPresetsAndTemplatesRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_hardcoded_presets_and_templates',
    'Hardcoded provider base URL in Flutter UI: provider preset endpoints belong exclusively in Rust bistre-protocol, never in apps/bistre_app/lib/**.',
    correctionMessage: 'Read provider presets and base URLs from BistreEngineGateway.providerPresets() instead of hardcoding provider URLs in Dart (see docs/UI_DESIGN.md and docs/ARCHITECTURE.md).',
  );

  static const List<String> _forbiddenProviderHosts = <String>[
    'api.openai.com',
    'api.anthropic.com',
    'generativelanguage.googleapis.com',
    'openrouter.ai/api',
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

  /// Pure helper exposed for unit tests and CLI visitor.
  static bool isForbiddenLiteral(String value) {
    final lower = value.toLowerCase();
    for (final host in _forbiddenProviderHosts) {
      if (lower.contains(host)) return true;
    }
    return false;
  }
}
