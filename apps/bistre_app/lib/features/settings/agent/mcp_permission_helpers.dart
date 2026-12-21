import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/stores/thread_workspace_helpers.dart';

/// Permission key for a whole MCP server in `agent.tool_permissions`.
String mcpServerPermissionKey(String serverId) => 'mcp_server:$serverId';

/// Permission key for a single MCP tool in `agent.tool_permissions`.
String mcpToolPermissionKey(String serverId, String toolName) =>
    'mcp_tool:$serverId:$toolName';

/// Cached discovered tool names for [serverId], sorted alphabetically.
List<String> cachedMcpToolsFor(FolioControllerBase ctrl, String serverId) =>
    ctrl.catalog.mcpCachedTools[serverId] ?? const <String>[];

/// Explicit override (`'ask'`, `'allow'`, `'off'`) for [key], or `'inherit'` when unset.
String mcpPermissionOverrideFor(FolioControllerBase ctrl, String key) =>
    ctrl.threadStore.toolPermissions[key] ?? 'inherit';

/// Effective permission for [serverId] (`server` -> global `'mcp'`).
String effectiveMcpServerPermissionFor(
  FolioControllerBase ctrl,
  String serverId,
) =>
    ctrl.threadStore.toolPermissions[mcpServerPermissionKey(serverId)] ??
    ctrl.threadStore.toolPermissions['mcp'] ??
    'ask';

/// Effective permission for `(serverId, toolName)` (`tool` -> `server` -> global `'mcp'`).
String effectiveMcpToolPermissionFor(
  FolioControllerBase ctrl,
  String serverId,
  String toolName,
) =>
    ctrl.threadStore.toolPermissions[mcpToolPermissionKey(
      serverId,
      toolName,
    )] ??
    effectiveMcpServerPermissionFor(ctrl, serverId);

/// Persists or clears (`mode == 'inherit'`) an MCP permission override at [key].
Future<void> setMcpPermissionOverride(
  FolioControllerBase ctrl,
  String key,
  String mode,
) => persistToolPermission(ctrl, key, mode == 'inherit' ? null : mode);

/// Toggles an MCP tool from the composer context panel: writes `'off'` when disabling,
/// or clears the tool override to restore inherited behavior when enabling (falling back
/// to `'ask'` if the inherited server/global default is `'off'`).
Future<void> setMcpToolEnabledFromContext(
  FolioControllerBase ctrl,
  String serverId,
  String toolName,
  bool enabled,
) {
  final key = mcpToolPermissionKey(serverId, toolName);
  if (!enabled) return setMcpPermissionOverride(ctrl, key, 'off');
  final inherited = effectiveMcpServerPermissionFor(ctrl, serverId);
  return setMcpPermissionOverride(
    ctrl,
    key,
    inherited == 'off' ? 'ask' : 'inherit',
  );
}

/// Loads cached discovered tool names (`mcp.tools_cache:<server_id>`) for all configured MCP servers.
Future<Map<String, List<String>>> loadCachedMcpToolsForServers(
  FolioControllerBase ctrl,
  List<EngineMcpServerConfig> servers,
) async {
  if (servers.isEmpty) return const <String, List<String>>{};
  final rawList = await Future.wait<String?>(
    servers.map((s) => ctrl.gateway.getKvMeta('mcp.tools_cache:${s.id}')),
  );
  final result = <String, List<String>>{};
  for (var i = 0; i < servers.length; i++) {
    final raw = rawList[i];
    if (raw == null || raw.trim().isEmpty) continue;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List<Object?>) {
        final names = <String>[
          for (final item in decoded)
            if (item is Map<String, Object?> && item['name'] is String)
              (item['name']! as String).trim(),
        ].where((n) => n.isNotEmpty).toSet().toList()..sort();
        if (names.isNotEmpty) {
          result[servers[i].id] = List<String>.unmodifiable(names);
        }
      }
    } on FormatException catch (e) {
      ctrl.noteNonFatal('mcp_tools_cache_decode', e);
    }
  }
  return result;
}
