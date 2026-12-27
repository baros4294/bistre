import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller_base.dart';
import 'stores/thread_workspace_helpers.dart';

/// Persists an updated MCP server record via `agent.mcp_servers`, letting core seal any
/// submitted `env` values into `LocalSecretVault` while stripping plaintext values from heap.
Future<void> updateMcpServerConfig(
  FolioControllerBase ctrl,
  EngineMcpServerConfig updated, {
  bool quiet = false,
}) => ctrl.guardVoid(() async {
  List<EngineMcpServerConfig> replace(EngineMcpServerConfig item) => [
    for (final s in ctrl.catalog.mcpServers) s.id == updated.id ? item : s,
  ];
  await ctrl.gateway.setKvMeta(
    'agent.mcp_servers',
    jsonEncode([for (final s in replace(updated)) s.toWireMap()]),
  );
  ctrl.catalog.mcpServers = replace(updated.withoutPlaintextEnv());
  if (!quiet) ctrl.showToast(L10nKey.toastSettingsSaved);
  ctrl.notify();
});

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

Future<void> setMcpPermissionOverride(
  FolioControllerBase c,
  String k,
  String m,
) => persistToolPermission(c, k, m == 'inherit' ? null : m);

Future<void> setMcpToolEnabledFromContext(
  FolioControllerBase c,
  String sid,
  String tool,
  bool enabled,
) => setMcpPermissionOverride(
  c,
  mcpToolPermissionKey(sid, tool),
  !enabled
      ? 'off'
      : (effectiveMcpServerPermissionFor(c, sid) == 'off' ? 'ask' : 'inherit'),
);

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
