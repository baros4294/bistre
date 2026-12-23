import 'dart:convert';

/// Per-assistant tool and agent overrides persisted at `kv_meta["assistant.tools:<id>"]`.
///
/// Null / empty fields inherit global settings.
class AssistantToolConfig {
  const AssistantToolConfig({
    this.trustPreset,
    this.webSearchEndpoint,
    this.toolPermissions = const {},
    this.workspaceRoot,
  });

  static const String kvPrefix = 'assistant.tools:';

  static const AssistantToolConfig empty = AssistantToolConfig();

  /// Override global trust preset (`off`, `strict`, `guided_craft`, `unchained_sandbox`),
  /// or `null` to inherit global.
  final String? trustPreset;

  /// Override global web search: `null` inherits global, `''` forces off,
  /// `'duckduckgo'` or an `http(s)` URL enables.
  final String? webSearchEndpoint;

  /// Per-tool permission overrides (`tool -> 'allow' | 'ask' | 'off'`).
  final Map<String, String> toolPermissions;

  /// Optional workspace folder path override (`null` inherits global/project).
  final String? workspaceRoot;

  bool get isEmpty =>
      trustPreset == null &&
      webSearchEndpoint == null &&
      toolPermissions.isEmpty &&
      (workspaceRoot == null || workspaceRoot!.trim().isEmpty);

  bool get hasCustomOverrides => !isEmpty;

  AssistantToolConfig copyWith({
    Object? trustPreset = _unset,
    Object? webSearchEndpoint = _unset,
    Map<String, String>? toolPermissions,
    Object? workspaceRoot = _unset,
  }) {
    String? pick(Object? v, String? cur) =>
        identical(v, _unset) ? cur : v as String?;
    return AssistantToolConfig(
      trustPreset: pick(trustPreset, this.trustPreset),
      webSearchEndpoint: pick(webSearchEndpoint, this.webSearchEndpoint),
      toolPermissions: toolPermissions ?? this.toolPermissions,
      workspaceRoot: pick(workspaceRoot, this.workspaceRoot),
    );
  }

  Map<String, Object?> toJson() => {
    if (trustPreset != null) 'trust_preset': trustPreset,
    if (webSearchEndpoint != null) 'web_search_endpoint': webSearchEndpoint,
    if (toolPermissions.isNotEmpty) 'tool_permissions': toolPermissions,
    if (workspaceRoot != null && workspaceRoot!.trim().isNotEmpty)
      'workspace_root': workspaceRoot!.trim(),
  };

  String toJsonString() => jsonEncode(toJson());

  static AssistantToolConfig fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return empty;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) return empty;
    String? str(String k) => decoded[k] is String ? decoded[k] as String : null;
    return AssistantToolConfig(
      trustPreset: str('trust_preset'),
      webSearchEndpoint: str('web_search_endpoint'),
      toolPermissions: {
        if (decoded['tool_permissions'] case final Map<Object?, Object?> m)
          for (final MapEntry(:key, :value) in m.entries)
            if (key is String && value is String) key: value,
      },
      workspaceRoot: str('workspace_root'),
    );
  }

  static const Object _unset = Object();
}
