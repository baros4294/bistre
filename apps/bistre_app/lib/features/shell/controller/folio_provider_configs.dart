import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart' show EngineProviderModel;
import '../../chat/composer/thinking_control.dart';

export '../../../bridge/default_models_config.dart';

/// Per-model limits, output modality, & USD/1M pricing overrides configured in Providers -> Model Settings.
@immutable
class ModelConfigOverride {
  const ModelConfigOverride({
    this.contextLimit = 128000,
    this.maxOutputTokens = 8192,
    this.inputPerMillion = '',
    this.outputPerMillion = '',
    this.cacheReadPerMillion = '',
    this.cacheWritePerMillion = '',
    this.cacheWriteLongPerMillion = '',
    this.reasoningPerMillion = '',
    this.outputKind = '',
  });

  final int contextLimit, maxOutputTokens;
  final String inputPerMillion, outputPerMillion, cacheReadPerMillion;
  final String cacheWritePerMillion, cacheWriteLongPerMillion;
  final String reasoningPerMillion, outputKind;

  Map<String, Object?> toWireMap() => {
    'contextLimit': contextLimit,
    'maxOutputTokens': maxOutputTokens,
    'inputPerMillion': inputPerMillion,
    'outputPerMillion': outputPerMillion,
    'cacheReadPerMillion': cacheReadPerMillion,
    'cacheWritePerMillion': cacheWritePerMillion,
    'cacheWriteLongPerMillion': cacheWriteLongPerMillion,
    'reasoningPerMillion': reasoningPerMillion,
    if (outputKind.isNotEmpty) 'outputKind': outputKind,
  };

  static ModelConfigOverride fromWireMap(Map<String, Object?> m) =>
      ModelConfigOverride(
        contextLimit: (m['contextLimit'] as num?)?.toInt() ?? 128000,
        maxOutputTokens: (m['maxOutputTokens'] as num?)?.toInt() ?? 8192,
        inputPerMillion: m['inputPerMillion'] as String? ?? '',
        outputPerMillion: m['outputPerMillion'] as String? ?? '',
        cacheReadPerMillion: m['cacheReadPerMillion'] as String? ?? '',
        cacheWritePerMillion: m['cacheWritePerMillion'] as String? ?? '',
        cacheWriteLongPerMillion:
            m['cacheWriteLongPerMillion'] as String? ?? '',
        reasoningPerMillion: m['reasoningPerMillion'] as String? ?? '',
        outputKind: m['outputKind'] as String? ?? '',
      );
}

/// Per-provider Advanced sub-page configuration (`kv_meta` key: `provider.adv:<id>`).
@immutable
class ProviderAdvancedConfig {
  const ProviderAdvancedConfig({
    this.customDialect = 'openai_chat',
    this.endpointPathOverride = '',
    this.authHeaderMode = 'native',
    this.autoFetchModels = true,
    this.useStatefulChaining = false,
    this.useLegacyFallback = true,
    this.defaultThinkingEffort = 'adaptive',
    this.anthropicCache1h = false,
    this.enableServerCompaction = true,
    this.providerTools = false,
    this.paidProviderTools = false,
    this.serviceTier = 'auto',
    this.backgroundLongDecode = false,
    this.modelOverrides = const {},
  });

  final String customDialect, endpointPathOverride, authHeaderMode;
  final String defaultThinkingEffort, serviceTier;
  final bool autoFetchModels, useStatefulChaining, useLegacyFallback;
  final bool anthropicCache1h, enableServerCompaction, providerTools;
  final bool paidProviderTools, backgroundLongDecode;
  final Map<String, ModelConfigOverride> modelOverrides;

  String wireFor(String dialect) => switch (dialect) {
    'custom_openai' => customDialect,
    'anthropic' => 'anthropic_messages',
    'google_gemini' => 'gemini_interactions',
    _ => 'openai_responses',
  };

  ProviderAdvancedConfig copyWith({
    String? customDialect,
    String? endpointPathOverride,
    String? authHeaderMode,
    bool? autoFetchModels,
    bool? useStatefulChaining,
    bool? useLegacyFallback,
    String? defaultThinkingEffort,
    bool? anthropicCache1h,
    bool? enableServerCompaction,
    bool? providerTools,
    bool? paidProviderTools,
    String? serviceTier,
    bool? backgroundLongDecode,
    Map<String, ModelConfigOverride>? modelOverrides,
  }) => ProviderAdvancedConfig(
    customDialect: customDialect ?? this.customDialect,
    endpointPathOverride: endpointPathOverride ?? this.endpointPathOverride,
    authHeaderMode: authHeaderMode ?? this.authHeaderMode,
    autoFetchModels: autoFetchModels ?? this.autoFetchModels,
    useStatefulChaining: useStatefulChaining ?? this.useStatefulChaining,
    useLegacyFallback: useLegacyFallback ?? this.useLegacyFallback,
    defaultThinkingEffort: defaultThinkingEffort ?? this.defaultThinkingEffort,
    anthropicCache1h: anthropicCache1h ?? this.anthropicCache1h,
    enableServerCompaction:
        enableServerCompaction ?? this.enableServerCompaction,
    providerTools: providerTools ?? this.providerTools,
    paidProviderTools: paidProviderTools ?? this.paidProviderTools,
    serviceTier: serviceTier ?? this.serviceTier,
    backgroundLongDecode: backgroundLongDecode ?? this.backgroundLongDecode,
    modelOverrides: modelOverrides ?? this.modelOverrides,
  );

  Map<String, Object?> toWireMap() => {
    'customDialect': customDialect,
    'endpointPathOverride': endpointPathOverride,
    'authHeaderMode': authHeaderMode,
    'autoFetchModels': autoFetchModels,
    'useStatefulChaining': useStatefulChaining,
    'useLegacyFallback': useLegacyFallback,
    'defaultThinkingEffort': defaultThinkingEffort,
    'anthropicCache1h': anthropicCache1h,
    'enableServerCompaction': enableServerCompaction,
    'providerTools': providerTools,
    'paidProviderTools': paidProviderTools,
    'serviceTier': serviceTier,
    'backgroundLongDecode': backgroundLongDecode,
    'modelOverrides': <String, Object?>{
      for (final e in modelOverrides.entries) e.key: e.value.toWireMap(),
    },
  };

  static ProviderAdvancedConfig fromWireMap(Map<String, Object?> m) {
    final rawModels = m['modelOverrides'];
    final models = <String, ModelConfigOverride>{
      if (rawModels is Map<String, Object?>)
        for (final e in rawModels.entries)
          if (e.value is Map<String, Object?>)
            e.key: ModelConfigOverride.fromWireMap(
              e.value! as Map<String, Object?>,
            ),
    };
    return ProviderAdvancedConfig(
      customDialect: m['customDialect'] as String? ?? 'openai_chat',
      endpointPathOverride: m['endpointPathOverride'] as String? ?? '',
      authHeaderMode: m['authHeaderMode'] as String? ?? 'native',
      autoFetchModels: m['autoFetchModels'] as bool? ?? true,
      useStatefulChaining: m['useStatefulChaining'] as bool? ?? false,
      useLegacyFallback: m['useLegacyFallback'] as bool? ?? true,
      defaultThinkingEffort: normalizeThinkingValue(
        m['defaultThinkingEffort'] as String? ?? 'adaptive',
      ),
      anthropicCache1h: m['anthropicCache1h'] as bool? ?? false,
      enableServerCompaction: m['enableServerCompaction'] as bool? ?? true,
      providerTools: m['providerTools'] as bool? ?? false,
      paidProviderTools: m['paidProviderTools'] as bool? ?? false,
      serviceTier: m['serviceTier'] as String? ?? 'auto',
      backgroundLongDecode: m['backgroundLongDecode'] as bool? ?? false,
      modelOverrides: models,
    );
  }
}

final RegExp _kNonChatModelPattern = RegExp(
  r'embed|tts|whisper|transcribe|moderation|dall-e|imagen|veo|audio|realtime',
  caseSensitive: false,
);

/// Picks the first text-capable model ID from [models], skipping non-chat
/// models and falling back to the first returned model ID when all match.
String? pickDefaultTextModel(List<EngineProviderModel> models) {
  final ids = models.map((m) => m.id.trim()).where((id) => id.isNotEmpty);
  return ids.where((id) => !_kNonChatModelPattern.hasMatch(id)).firstOrNull ??
      ids.firstOrNull;
}
