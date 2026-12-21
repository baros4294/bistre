import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/stores/thread_workspace_helpers.dart';

String mcpServerPermissionKey(String serverId) => 'mcp_server:$serverId';

String mcpToolPermissionKey(String serverId, String toolName) =>
    'mcp_tool:$serverId:$toolName';

List<String> cachedMcpToolsFor(FolioControllerBase ctrl, String serverId) =>
    ctrl.catalog.mcpCachedTools[serverId] ?? const <String>[];

String mcpPermissionOverrideFor(FolioControllerBase ctrl, String key) =>
    ctrl.threadStore.toolPermissions[key] ?? 'inherit';

String effectiveMcpServerPermissionFor(FolioControllerBase ctrl, String id) =>
    ctrl.threadStore.toolPermissions[mcpServerPermissionKey(id)] ??
    ctrl.threadStore.toolPermissions['mcp'] ??
    'ask';

String effectiveMcpToolPermissionFor(
  FolioControllerBase c,
  String id,
  String t,
) =>
    c.threadStore.toolPermissions[mcpToolPermissionKey(id, t)] ??
    effectiveMcpServerPermissionFor(c, id);

Future<void> setMcpPermissionOverride(
  FolioControllerBase c,
  String key,
  String mode,
) => persistToolPermission(c, key, mode == 'inherit' ? null : mode);

Future<void> setMcpToolEnabledFromContext(
  FolioControllerBase c,
  String sid,
  String tool,
  bool enabled,
) {
  final mode = !enabled
      ? 'off'
      : (effectiveMcpServerPermissionFor(c, sid) == 'off' ? 'ask' : 'inherit');
  return setMcpPermissionOverride(c, mcpToolPermissionKey(sid, tool), mode);
}

/// Loads cached discovered tool names (`mcp.tools_cache:<server_id>`) for all configured MCP servers.
Future<Map<String, List<String>>> loadCachedMcpToolsForServers(
  FolioControllerBase ctrl,
  List<EngineMcpServerConfig> servers,
) async {
  if (servers.isEmpty) return const {};
  final raws = await Future.wait(
    servers.map((s) => ctrl.gateway.getKvMeta('mcp.tools_cache:${s.id}')),
  );
  final out = <String, List<String>>{};
  for (var i = 0; i < servers.length; i++) {
    final raw = raws[i]?.trim() ?? '';
    if (raw.isEmpty) continue;
    try {
      if (jsonDecode(raw) case final List<Object?> items) {
        final names = {
          for (final x in items)
            if (x case {'name': final String n} when n.trim().isNotEmpty)
              n.trim(),
        }.toList()..sort();
        if (names.isNotEmpty) out[servers[i].id] = List.unmodifiable(names);
      }
    } on FormatException catch (e) {
      ctrl.noteNonFatal('mcp_tools_cache_decode', e);
    }
  }
  return out;
}
