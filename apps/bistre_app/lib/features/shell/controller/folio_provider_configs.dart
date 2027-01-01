import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart'
    show EngineModelCatalogInfo, EngineProviderModel;
import '../../../bridge/wire_map_helpers.dart';
import '../../../design/layout/formatters.dart';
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

  static String _fmtPrice(int? micros, String fallback) => micros == null
      ? fallback
      : formatMicrosUsd(micros, exact: true, includeSymbol: false);

  /// Returns a copy populated with available limits, output modality, and pricing from [info].
  ModelConfigOverride applyCatalogInfo(EngineModelCatalogInfo info) {
    final detectedKind = info.detectedOutputKind;
    return ModelConfigOverride(
      contextLimit: info.contextWindow != null && info.contextWindow! > 0
          ? info.contextWindow!
          : contextLimit,
      maxOutputTokens: info.maxOutputTokens != null && info.maxOutputTokens! > 0
          ? info.maxOutputTokens!
          : maxOutputTokens,
      inputPerMillion: _fmtPrice(info.inputPerMtokMicros, inputPerMillion),
      outputPerMillion: _fmtPrice(info.outputPerMtokMicros, outputPerMillion),
      cacheReadPerMillion: _fmtPrice(
        info.cachedInputPerMtokMicros,
        cacheReadPerMillion,
      ),
      cacheWritePerMillion: _fmtPrice(
        info.cacheWritePerMtokMicros,
        cacheWritePerMillion,
      ),
      cacheWriteLongPerMillion: _fmtPrice(
        info.cacheWrite1hPerMtokMicros,
        cacheWriteLongPerMillion,
      ),
      reasoningPerMillion: _fmtPrice(
        info.reasoningPerMtokMicros,
        reasoningPerMillion,
      ),
      outputKind: detectedKind.isNotEmpty ? detectedKind : outputKind,
    );
  }

  /// Populates only unset or default fields from [info], preserving explicit user overrides.
  ModelConfigOverride fillMissingFromCatalog(EngineModelCatalogInfo info) {
    const defaults = ModelConfigOverride();
    final detectedKind = info.detectedOutputKind;
    String fillPrice(String current, int? micros) =>
        current.isEmpty ? _fmtPrice(micros, current) : current;
    return ModelConfigOverride(
      contextLimit:
          contextLimit == defaults.contextLimit &&
              info.contextWindow != null &&
              info.contextWindow! > 0
          ? info.contextWindow!
          : contextLimit,
      maxOutputTokens:
          maxOutputTokens == defaults.maxOutputTokens &&
              info.maxOutputTokens != null &&
              info.maxOutputTokens! > 0
          ? info.maxOutputTokens!
          : maxOutputTokens,
      inputPerMillion: fillPrice(inputPerMillion, info.inputPerMtokMicros),
      outputPerMillion: fillPrice(outputPerMillion, info.outputPerMtokMicros),
      cacheReadPerMillion: fillPrice(
        cacheReadPerMillion,
        info.cachedInputPerMtokMicros,
      ),
      cacheWritePerMillion: fillPrice(
        cacheWritePerMillion,
        info.cacheWritePerMtokMicros,
      ),
      cacheWriteLongPerMillion: fillPrice(
        cacheWriteLongPerMillion,
        info.cacheWrite1hPerMtokMicros,
      ),
      reasoningPerMillion: fillPrice(
        reasoningPerMillion,
        info.reasoningPerMtokMicros,
      ),
      outputKind: outputKind.isEmpty && detectedKind.isNotEmpty
          ? detectedKind
          : outputKind,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ModelConfigOverride &&
          contextLimit == other.contextLimit &&
          maxOutputTokens == other.maxOutputTokens &&
          inputPerMillion == other.inputPerMillion &&
          outputPerMillion == other.outputPerMillion &&
          cacheReadPerMillion == other.cacheReadPerMillion &&
          cacheWritePerMillion == other.cacheWritePerMillion &&
          cacheWriteLongPerMillion == other.cacheWriteLongPerMillion &&
          reasoningPerMillion == other.reasoningPerMillion &&
          outputKind == other.outputKind;

  @override
  int get hashCode => Object.hash(
    contextLimit,
    maxOutputTokens,
    inputPerMillion,
    outputPerMillion,
    cacheReadPerMillion,
    cacheWritePerMillion,
    cacheWriteLongPerMillion,
    reasoningPerMillion,
    outputKind,
  );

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
        contextLimit: wireInt(m['contextLimit'], 128000),
        maxOutputTokens: wireInt(m['maxOutputTokens'], 8192),
        inputPerMillion: wireStr(m['inputPerMillion']),
        outputPerMillion: wireStr(m['outputPerMillion']),
        cacheReadPerMillion: wireStr(m['cacheReadPerMillion']),
        cacheWritePerMillion: wireStr(m['cacheWritePerMillion']),
        cacheWriteLongPerMillion: wireStr(m['cacheWriteLongPerMillion']),
        reasoningPerMillion: wireStr(m['reasoningPerMillion']),
        outputKind: wireStr(m['outputKind']),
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
      customDialect: wireStr(m['customDialect'], 'openai_chat'),
      endpointPathOverride: wireStr(m['endpointPathOverride']),
      authHeaderMode: wireStr(m['authHeaderMode'], 'native'),
      autoFetchModels: wireBool(m['autoFetchModels'], true),
      useStatefulChaining: wireBool(m['useStatefulChaining']),
      useLegacyFallback: wireBool(m['useLegacyFallback'], true),
      defaultThinkingEffort: normalizeThinkingValue(
        wireStr(m['defaultThinkingEffort'], 'adaptive'),
      ),
      anthropicCache1h: wireBool(m['anthropicCache1h']),
      enableServerCompaction: wireBool(m['enableServerCompaction'], true),
      providerTools: wireBool(m['providerTools']),
      paidProviderTools: wireBool(m['paidProviderTools']),
      serviceTier: wireStr(m['serviceTier'], 'auto'),
      backgroundLongDecode: wireBool(m['backgroundLongDecode']),
      modelOverrides: models,
    );
  }
}

/// Picks the first text-capable model ID from [models] using Rust-enriched
/// catalog modalities (`writesText && !writesEmbeddings`), falling back to
/// uncatalogued custom/local models and finally the first returned ID.
String? pickDefaultTextModel(List<EngineProviderModel> models) {
  String? firstUncatalogued;
  String? firstAny;
  for (final model in models) {
    final id = model.id.trim();
    if (id.isEmpty) continue;
    firstAny ??= id;
    final catalog = model.catalog;
    if (catalog == null) {
      firstUncatalogued ??= id;
    } else if (catalog.writesText && !catalog.writesEmbeddings) {
      return id;
    }
  }
  return firstUncatalogued ?? firstAny;
}
