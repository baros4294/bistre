import 'package:flutter/foundation.dart' show immutable;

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

  final String globalProviderId, globalModelId, titleProviderId, titleModelId;
  final String titlePromptTemplate, summaryProviderId, summaryModelId;
  final String translationProviderId, translationModelId;
  final String translationTargetLanguage, speechProviderId, speechModelId;
  final String sttProviderId, sttModelId;
  final bool titleFollowGlobal, summaryFollowGlobal, translationFollowGlobal;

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

  Map<String, Object?> toJson() => {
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
