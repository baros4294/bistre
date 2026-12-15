import 'dart:convert';

/// Per-assistant tool and agent overrides persisted at `kv_meta["assistant.tools:<id>"]`.
///
/// Null / empty fields inherit global settings.
class AssistantToolConfig {
  const AssistantToolConfig({
    this.trustPreset,
    this.webSearchEndpoint,
    this.toolPermissions = const <String, String>{},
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
  }) => AssistantToolConfig(
    trustPreset: identical(trustPreset, _unset)
        ? this.trustPreset
        : trustPreset as String?,
    webSearchEndpoint: identical(webSearchEndpoint, _unset)
        ? this.webSearchEndpoint
        : webSearchEndpoint as String?,
    toolPermissions: toolPermissions ?? this.toolPermissions,
    workspaceRoot: identical(workspaceRoot, _unset)
        ? this.workspaceRoot
        : workspaceRoot as String?,
  );

  Map<String, Object?> toJson() => <String, Object?>{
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
    final rawPerms = decoded['tool_permissions'];
    final perms = <String, String>{};
    if (rawPerms is Map) {
      for (final entry in rawPerms.entries) {
        if (entry.key is String && entry.value is String) {
          perms[entry.key as String] = entry.value as String;
        }
      }
    }
    return AssistantToolConfig(
      trustPreset: decoded['trust_preset'] is String
          ? decoded['trust_preset'] as String
          : null,
      webSearchEndpoint: decoded['web_search_endpoint'] is String
          ? decoded['web_search_endpoint'] as String
          : null,
      toolPermissions: perms,
      workspaceRoot: decoded['workspace_root'] is String
          ? decoded['workspace_root'] as String
          : null,
    );
  }

  static const Object _unset = Object();
}
