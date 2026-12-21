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

  final String id;
  final String title;
  final String body;
  final List<String> tags;
  final String scope;
  final bool isBuiltin;
  final bool isHidden;
  final int usageCount;
  final int createdAtMs;
  final int updatedAtMs;

  bool get isUserScope => scope == 'user';
  bool get isSystemScope => scope == 'system';

  EnginePromptTemplate copyWith({
    String? id,
    String? title,
    String? body,
    List<String>? tags,
    String? scope,
    bool? isBuiltin,
    bool? isHidden,
    int? usageCount,
    int? createdAtMs,
    int? updatedAtMs,
  }) => EnginePromptTemplate(
    id: id ?? this.id,
    title: title ?? this.title,
    body: body ?? this.body,
    tags: tags ?? this.tags,
    scope: scope ?? this.scope,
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

  static EnginePromptTemplate fromJson(Map<String, Object?> m) {
    final rawTags = m['tags'];
    final tags = rawTags is List
        ? <String>[
            for (final t in rawTags)
              if (t is String && t.trim().isNotEmpty) t.trim(),
          ]
        : const <String>[];
    return EnginePromptTemplate(
      id: jsonStr(m, 'id'),
      title: jsonStr(m, 'title'),
      body: jsonStr(m, 'body'),
      tags: List<String>.unmodifiable(tags),
      scope: jsonStr(m, 'scope', 'user'),
      isBuiltin: jsonBool(m, 'is_builtin'),
      isHidden: jsonBool(m, 'is_hidden'),
      usageCount: jsonInt(m, 'usage_count'),
      createdAtMs: jsonInt(m, 'created_at_ms'),
      updatedAtMs: jsonInt(m, 'updated_at_ms'),
    );
  }
}
