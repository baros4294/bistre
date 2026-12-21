import 'package:bistre_app/bridge/bistre_engine.dart';

/// Test fixture mirroring `crates/bistre-protocol/src/presets.rs` (`PROVIDER_PRESETS`).
const List<EngineProviderPreset> kTestProviderPresets = <EngineProviderPreset>[
  EngineProviderPreset(
    name: 'OpenAI',
    dialect: 'openai',
    defaultBaseUrl: 'https://api.openai.com/v1',
    requiresApiKey: true,
    iconSlug: 'openai',
  ),
  EngineProviderPreset(
    name: 'Google Gemini',
    dialect: 'google_gemini',
    defaultBaseUrl: 'https://generativelanguage.googleapis.com',
    requiresApiKey: true,
    iconSlug: 'gemini',
  ),
  EngineProviderPreset(
    name: 'Anthropic',
    dialect: 'anthropic',
    defaultBaseUrl: 'https://api.anthropic.com/v1',
    requiresApiKey: true,
    iconSlug: 'claude',
  ),
  EngineProviderPreset(
    name: 'OpenRouter',
    dialect: 'custom_openai',
    defaultBaseUrl: 'https://openrouter.ai/api/v1',
    requiresApiKey: true,
    iconSlug: 'openrouter',
  ),
  EngineProviderPreset(
    name: 'Ollama',
    dialect: 'custom_openai',
    defaultBaseUrl: 'http://127.0.0.1:11434/v1',
    requiresApiKey: false,
    iconSlug: 'ollama',
  ),
  EngineProviderPreset(
    name: 'LM Studio',
    dialect: 'custom_openai',
    defaultBaseUrl: 'http://127.0.0.1:1234/v1',
    requiresApiKey: false,
    iconSlug: 'lmstudio',
  ),
  EngineProviderPreset(
    name: 'vLLM',
    dialect: 'custom_openai',
    defaultBaseUrl: 'http://127.0.0.1:8000/v1',
    requiresApiKey: false,
    iconSlug: 'vllm',
  ),
  EngineProviderPreset(
    name: 'DeepSeek',
    dialect: 'custom_openai',
    defaultBaseUrl: 'https://api.deepseek.com/v1',
    requiresApiKey: true,
    iconSlug: 'deepseek',
  ),
  EngineProviderPreset(
    name: 'Groq',
    dialect: 'custom_openai',
    defaultBaseUrl: 'https://api.groq.com/openai/v1',
    requiresApiKey: true,
    iconSlug: 'groq',
  ),
  EngineProviderPreset(
    name: 'xAI',
    dialect: 'custom_openai',
    defaultBaseUrl: 'https://api.x.ai/v1',
    requiresApiKey: true,
    iconSlug: 'xai',
  ),
  EngineProviderPreset(
    name: 'Mistral',
    dialect: 'custom_openai',
    defaultBaseUrl: 'https://api.mistral.ai/v1',
    requiresApiKey: true,
    iconSlug: 'mistral',
  ),
  EngineProviderPreset(
    name: 'Custom',
    dialect: 'custom_openai',
    defaultBaseUrl: 'http://127.0.0.1:11434/v1',
    requiresApiKey: false,
    iconSlug: 'server',
  ),
];

bool isLoopbackTestUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return host == 'localhost' || host == '127.0.0.1' || host == '::1';
}

bool requiresKeyTestEndpoint(String dialect, String baseUrl) {
  if (dialect != 'custom_openai') return true;
  final uri = Uri.tryParse(baseUrl.trim());
  if (uri == null || uri.scheme != 'https') return false;
  final host = uri.host.toLowerCase();
  if (host == 'openrouter.ai' || host.endsWith('.openrouter.ai')) return true;
  return kTestProviderPresets.any((p) {
    if (!p.requiresApiKey) return false;
    final pUri = Uri.tryParse(p.defaultBaseUrl);
    return pUri != null && pUri.host.toLowerCase() == host;
  });
}

EngineProvider stubCopyProvider(
  EngineProvider o,
  int ts, {
  String? name,
  String? baseUrl,
  String? defaultModel,
  String? keyHint,
  bool? hasApiKey,
  bool? isEnabled,
  bool? useServerStateCache,
  String? iconSlug,
  String? customIconPath,
}) {
  final nextUrl = baseUrl ?? o.baseUrl;
  return EngineProvider(
    id: o.id,
    name: name ?? o.name,
    dialect: o.dialect,
    baseUrl: nextUrl,
    defaultModel: defaultModel ?? o.defaultModel,
    keyHint: keyHint ?? o.keyHint,
    isLocal: isLoopbackTestUrl(nextUrl),
    requiresApiKey: requiresKeyTestEndpoint(o.dialect, nextUrl),
    hasApiKey: hasApiKey ?? o.hasApiKey,
    isEnabled: isEnabled ?? o.isEnabled,
    isBuiltin: o.isBuiltin,
    useServerStateCache: useServerStateCache ?? o.useServerStateCache,
    iconSlug: iconSlug ?? o.iconSlug,
    customIconPath: customIconPath ?? o.customIconPath,
    createdAtMs: o.createdAtMs,
    updatedAtMs: ts,
  );
}
