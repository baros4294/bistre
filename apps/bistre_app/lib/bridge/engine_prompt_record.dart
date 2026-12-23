import 'engine_settings_record.dart';

/// Structured reusable prompt template stored in local SQLite (`prompt_templates`).
class EnginePromptTemplate {
  const EnginePromptTemplate({
    this.id = '',
    required this.title,
    required this.body,
    this.tags = const <String>[],
    this.scope = 'user',
    this.isBuiltin = false,
    this.isHidden = false,
    this.usageCount = 0,
    this.createdAtMs = 0,
    this.updatedAtMs = 0,
  });

  final String id, title, body, scope;
  final List<String> tags;
  final bool isBuiltin, isHidden;
  final int usageCount, createdAtMs, updatedAtMs;

  bool get isUserScope => scope == 'user';
  bool get isSystemScope => scope == 'system';

  EnginePromptTemplate copyWith({
    String? id,
    bool? isBuiltin,
    bool? isHidden,
    int? usageCount,
    int? createdAtMs,
    int? updatedAtMs,
  }) => EnginePromptTemplate(
    id: id ?? this.id,
    title: title,
    body: body,
    tags: tags,
    scope: scope,
    isBuiltin: isBuiltin ?? this.isBuiltin,
    isHidden: isHidden ?? this.isHidden,
    usageCount: usageCount ?? this.usageCount,
    createdAtMs: createdAtMs ?? this.createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'title': title,
    'body': body,
    'tags': tags,
    'scope': scope,
    'is_builtin': isBuiltin,
    'is_hidden': isHidden,
    'usage_count': usageCount,
    'created_at_ms': createdAtMs,
    'updated_at_ms': updatedAtMs,
  };

  static EnginePromptTemplate fromJson(Map<String, Object?> m) =>
      EnginePromptTemplate(
        id: jsonStr(m, 'id'),
        title: jsonStr(m, 'title'),
        body: jsonStr(m, 'body'),
        tags: List<String>.unmodifiable(
          jsonStrList(
            m,
            'tags',
          ).map((t) => t.trim()).where((t) => t.isNotEmpty),
        ),
        scope: jsonStr(m, 'scope', 'user'),
        isBuiltin: jsonBool(m, 'is_builtin'),
        isHidden: jsonBool(m, 'is_hidden'),
        usageCount: jsonInt(m, 'usage_count'),
        createdAtMs: jsonInt(m, 'created_at_ms'),
        updatedAtMs: jsonInt(m, 'updated_at_ms'),
      );
}

/// Narrow prompt-template gateway implemented by [BistreEngineGateway].
abstract interface class EnginePromptGateway {
  Future<List<EnginePromptTemplate>> listPromptTemplates({
    String? scope,
    bool includeHidden = false,
  });
  Future<EnginePromptTemplate> savePromptTemplate(EnginePromptTemplate prompt);
  Future<void> deletePromptTemplate(String id);
  Future<EnginePromptTemplate> setPromptTemplateHidden(
    String id, {
    required bool isHidden,
  });
  Future<void> incrementPromptTemplateUsage(String id);
  Future<String> exportPromptTemplatesJson();
  Future<int> importPromptTemplatesJson(String rawJson);
}

/// Mixin implementing prompt library RPCs on [FrbBistreEngineGateway].
mixin FrbPromptRpcMixin {
  Future<Map<String, Object?>> _promptCmd(Map<String, Object?> cmd) =>
      frbRpcObj('prompt_library_command', (m) => m, [cmd]);

  Future<EnginePromptTemplate> _promptSaved(Map<String, Object?> cmd) async =>
      EnginePromptTemplate.fromJson(
        (await _promptCmd(cmd))['prompt']! as Map<String, Object?>,
      );

  Future<List<EnginePromptTemplate>> listPromptTemplates({
    String? scope,
    bool includeHidden = false,
  }) => frbRpcList('list_prompt_templates', EnginePromptTemplate.fromJson, [
    scope,
    includeHidden,
  ]);

  Future<EnginePromptTemplate> savePromptTemplate(
    EnginePromptTemplate prompt,
  ) => _promptSaved({'op': 'save', 'prompt': prompt.toJson()});

  Future<void> deletePromptTemplate(String id) =>
      _promptCmd({'op': 'delete', 'id': id}).then((_) {});

  Future<EnginePromptTemplate> setPromptTemplateHidden(
    String id, {
    required bool isHidden,
  }) => _promptSaved({'op': 'set_hidden', 'id': id, 'is_hidden': isHidden});

  Future<void> incrementPromptTemplateUsage(String id) =>
      _promptCmd({'op': 'increment_usage', 'id': id}).then((_) {});

  Future<String> exportPromptTemplatesJson() async =>
      jsonStr(await _promptCmd(const {'op': 'export_json'}), 'json');

  Future<int> importPromptTemplatesJson(String rawJson) async => jsonInt(
    await _promptCmd({'op': 'import_json', 'raw_json': rawJson}),
    'count',
  );

  Future<String> exportThread({
    required String threadId,
    required String format,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => frbRpcStr('export_thread', [
    threadId,
    format,
    branchScope,
    includeThinking,
    includeTools,
  ]);
}
