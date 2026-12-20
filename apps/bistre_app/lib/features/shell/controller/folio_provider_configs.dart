import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart' show EngineProviderModel;
import '../../chat/composer/thinking_control.dart';

/// Persisted Default Models configuration (`kv_meta` key: `settings.default_models`).
@immutable
class DefaultModelsConfig {
  const DefaultModelsConfig({
    this.globalProviderId = '',
    this.globalModelId = '',
    this.titleFollowGlobal = true,
    this.titleProviderId = '',
    this.titleModelId = '',
    this.titlePromptTemplate = '',
    this.summaryFollowGlobal = true,
    this.summaryProviderId = '',
    this.summaryModelId = '',
    this.translationFollowGlobal = true,
    this.translationProviderId = '',
    this.translationModelId = '',
    this.translationTargetLanguage = 'English',
    this.speechProviderId = '',
    this.speechModelId = '',
    this.sttProviderId = '',
    this.sttModelId = '',
  });

  final String globalProviderId;
  final String globalModelId;
  final bool titleFollowGlobal;
  final String titleProviderId;
  final String titleModelId;
  final String titlePromptTemplate;
  final bool summaryFollowGlobal;
  final String summaryProviderId;
  final String summaryModelId;
  final bool translationFollowGlobal;
  final String translationProviderId;
  final String translationModelId;
  final String translationTargetLanguage;
  final String speechProviderId;
  final String speechModelId;
  final String sttProviderId;
  final String sttModelId;

  DefaultModelsConfig copyWith({
    String? globalProviderId,
    String? globalModelId,
    bool? titleFollowGlobal,
    String? titleProviderId,
    String? titleModelId,
    String? titlePromptTemplate,
    bool? summaryFollowGlobal,
    String? summaryProviderId,
    String? summaryModelId,
    bool? translationFollowGlobal,
    String? translationProviderId,
    String? translationModelId,
    String? translationTargetLanguage,
    String? speechProviderId,
    String? speechModelId,
    String? sttProviderId,
    String? sttModelId,
  }) => DefaultModelsConfig(
    globalProviderId: globalProviderId ?? this.globalProviderId,
    globalModelId: globalModelId ?? this.globalModelId,
    titleFollowGlobal: titleFollowGlobal ?? this.titleFollowGlobal,
    titleProviderId: titleProviderId ?? this.titleProviderId,
    titleModelId: titleModelId ?? this.titleModelId,
    titlePromptTemplate: titlePromptTemplate ?? this.titlePromptTemplate,
    summaryFollowGlobal: summaryFollowGlobal ?? this.summaryFollowGlobal,
    summaryProviderId: summaryProviderId ?? this.summaryProviderId,
    summaryModelId: summaryModelId ?? this.summaryModelId,
    translationFollowGlobal:
        translationFollowGlobal ?? this.translationFollowGlobal,
    translationProviderId: translationProviderId ?? this.translationProviderId,
    translationModelId: translationModelId ?? this.translationModelId,
    translationTargetLanguage:
        translationTargetLanguage ?? this.translationTargetLanguage,
    speechProviderId: speechProviderId ?? this.speechProviderId,
    speechModelId: speechModelId ?? this.speechModelId,
    sttProviderId: sttProviderId ?? this.sttProviderId,
    sttModelId: sttModelId ?? this.sttModelId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'globalProviderId': globalProviderId,
    'globalModelId': globalModelId,
    'titleFollowGlobal': titleFollowGlobal,
    'titleProviderId': titleProviderId,
    'titleModelId': titleModelId,
    'titlePromptTemplate': titlePromptTemplate,
    'summaryFollowGlobal': summaryFollowGlobal,
    'summaryProviderId': summaryProviderId,
    'summaryModelId': summaryModelId,
    'translationFollowGlobal': translationFollowGlobal,
    'translationProviderId': translationProviderId,
    'translationModelId': translationModelId,
    'translationTargetLanguage': translationTargetLanguage,
    'speechProviderId': speechProviderId,
    'speechModelId': speechModelId,
    'sttProviderId': sttProviderId,
    'sttModelId': sttModelId,
  };

  static DefaultModelsConfig fromJson(Map<String, Object?> m) =>
      DefaultModelsConfig(
        globalProviderId: m['globalProviderId'] as String? ?? '',
        globalModelId: m['globalModelId'] as String? ?? '',
        titleFollowGlobal: m['titleFollowGlobal'] as bool? ?? true,
        titleProviderId: m['titleProviderId'] as String? ?? '',
        titleModelId: m['titleModelId'] as String? ?? '',
        titlePromptTemplate: m['titlePromptTemplate'] as String? ?? '',
        summaryFollowGlobal: m['summaryFollowGlobal'] as bool? ?? true,
        summaryProviderId: m['summaryProviderId'] as String? ?? '',
        summaryModelId: m['summaryModelId'] as String? ?? '',
        translationFollowGlobal: m['translationFollowGlobal'] as bool? ?? true,
        translationProviderId: m['translationProviderId'] as String? ?? '',
        translationModelId: m['translationModelId'] as String? ?? '',
        translationTargetLanguage:
            m['translationTargetLanguage'] as String? ?? 'English',
        speechProviderId: m['speechProviderId'] as String? ?? '',
        speechModelId: m['speechModelId'] as String? ?? '',
        sttProviderId: m['sttProviderId'] as String? ?? '',
        sttModelId: m['sttModelId'] as String? ?? '',
      );
}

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

  final int contextLimit;
  final int maxOutputTokens;
  final String inputPerMillion;
  final String outputPerMillion;
  final String cacheReadPerMillion;
  final String cacheWritePerMillion;
  final String cacheWriteLongPerMillion;
  final String reasoningPerMillion;
  final String outputKind;

  Map<String, Object?> toJson() => <String, Object?>{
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

  static ModelConfigOverride fromJson(Map<String, Object?> m) =>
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
    this.modelOverrides = const <String, ModelConfigOverride>{},
  });

  final String customDialect;
  final String endpointPathOverride;
  final String authHeaderMode;
  final bool autoFetchModels;
  final bool useStatefulChaining;
  final bool useLegacyFallback;
  final String defaultThinkingEffort;
  final bool anthropicCache1h;
  final bool enableServerCompaction;
  final bool providerTools;
  final bool paidProviderTools;
  final String serviceTier;
  final bool backgroundLongDecode;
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

  Map<String, Object?> toJson() => <String, Object?>{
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
      for (final e in modelOverrides.entries) e.key: e.value.toJson(),
    },
  };

  static ProviderAdvancedConfig fromJson(Map<String, Object?> m) {
    final rawModels = m['modelOverrides'];
    final models = <String, ModelConfigOverride>{};
    if (rawModels is Map<String, Object?>) {
      for (final e in rawModels.entries) {
        if (e.value is Map<String, Object?>) {
          models[e.key] = ModelConfigOverride.fromJson(
            e.value! as Map<String, Object?>,
          );
        }
      }
    }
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
  for (final m in models) {
    final id = m.id.trim();
    if (id.isNotEmpty && !_kNonChatModelPattern.hasMatch(id)) return id;
  }
  final first = models.firstOrNull?.id.trim() ?? '';
  return first.isEmpty ? null : first;
}
