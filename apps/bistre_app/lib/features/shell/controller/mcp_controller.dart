import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../../platform/target_platform.dart' show kTargetIsAndroid;
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages MCP server configurations, bearer tokens, registry search, tool
/// discovery, and JSON/file import.
class McpController {
  McpController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  Future<bool> hasMcpToken(String serverId) => _folio.runNonFatal(
    'mcp_token_load',
    () => _gw.hasMcpToken(serverId),
    false,
  );

  Future<bool> setMcpToken(String serverId, String token) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.setMcpToken(serverId: serverId, token: token.trim()),
        L10nKey.toastSettingsSaved,
        ToastTone.ok,
      );

  Future<bool> _persistMcpList(
    List<EngineMcpServerConfig> list, {
    L10nKey? toast,
  }) => persistControllerKv(
    _folio,
    'agent.mcp_servers',
    jsonEncode([for (final s in list) s.toWireMap()]),
    savedToastKey: toast,
  );

  Future<bool> addMcpServer(EngineMcpServerConfig server) async {
    final list = _cat.mcpServers;
    final ok = await _persistMcpList([
      ...list,
      server,
    ], toast: L10nKey.toastSettingsSaved);
    if (ok) {
      _cat.mcpServers = [...list, server.withoutPlaintextEnv()];
      _folio.notify(StoreMask.catalog);
    }
    return ok;
  }

  Future<void> removeMcpServer(String serverId) async {
    final next = _cat.mcpServers
        .where((s) => s.id != serverId)
        .toList(growable: false);
    if (await _persistMcpList(next, toast: L10nKey.toastDeleted)) {
      _cat.mcpServers = next;
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => _folio.runNonFatal(
    'mcp_registry',
    () => _gw.searchMcpRegistry(query, cursor: cursor),
    null,
  );

  Future<McpDiscoveryOutcome> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      final report = await _gw.discoverMcpServer(server);
      _cat.mcpCachedTools = {
        ..._cat.mcpCachedTools,
        server.id: List.unmodifiable(report.toolNames.toSet().toList()..sort()),
      };
      if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
      _folio.notify(StoreMask.catalog);
      return (report: report, failure: null);
    } catch (e) {
      _folio.noteNonFatal('mcp_discover', e);
      final detail = FolioControllerBase.extractDiagDetail(e);
      return (
        report: null,
        failure: (
          diagnosticKey: FolioControllerBase.extractDiagKey(e),
          detail: detail,
          reason: FolioControllerBase.extractDiagReason(detail),
        ),
      );
    }
  }

  Future<int> importMcpJsonText(String rawJson) =>
      _folio.runNonFatal('mcp_import', () async {
        final entries = parseMcpJsonEntries(
          rawJson,
          fallbackName: _folio.tKey(L10nKey.settingsAgentMcpImportedDefault),
        );
        if (entries.isEmpty) return 0;
        var imported = 0;
        for (final entry in entries) {
          if (!await addMcpServer(entry.server)) continue;
          imported++;
          final token = entry.bearerToken;
          if (token != null && token.isNotEmpty) {
            await setMcpToken(entry.server.id, token);
          }
        }
        if (imported > 0) {
          _folio.showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
        }
        return imported;
      }, 0);

  Future<int> importMcpJsonFile(String filePath) => _folio.runNonFatal(
    'mcp_import',
    () async => importMcpJsonText(
      await readFileStringCapped(File(filePath), kMaxMcpConfigBytes),
    ),
    0,
  );
}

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

/// Parsed MCP server entry and optional HTTP Bearer token from an imported JSON payload.
class ParsedMcpImportEntry {
  const ParsedMcpImportEntry({required this.server, this.bearerToken});

  final EngineMcpServerConfig server;
  final String? bearerToken;
}

final RegExp _kBearerHeaderPattern = RegExp(
  r'^bearer\s+(.+)$',
  caseSensitive: false,
);

Map<String, String> _parseEnvMap(Object? rawEnv) {
  if (rawEnv is! Map<Object?, Object?>) return const <String, String>{};
  final parsed = <String, String>{};
  for (final entry in rawEnv.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value is! String) continue;
    final cleanKey = key.trim();
    if (cleanKey.isEmpty || value.isEmpty) continue;
    parsed[cleanKey] = value;
  }
  return parsed;
}

String? _extractBearerToken(Object? rawHeaders) {
  if (rawHeaders is! Map<Object?, Object?>) return null;
  for (final entry in rawHeaders.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value is! String) continue;
    if (key.trim().toLowerCase() != 'authorization') continue;
    final match = _kBearerHeaderPattern.firstMatch(value.trim());
    final token = match?.group(1)?.trim();
    if (token != null && token.isNotEmpty) return token;
  }
  return null;
}

ParsedMcpImportEntry? _parseMcpEntry(
  String name,
  Map<String, Object?> obj, {
  required bool android,
  required int stamp,
  required int index,
  required String fallbackName,
}) {
  final url = (obj['url'] as String? ?? '').trim();
  final cmd = android ? '' : (obj['command'] as String? ?? '').trim();
  final rawArgs = obj['args'];
  final argList = rawArgs is List<Object?>
      ? rawArgs.whereType<String>().toList(growable: false)
      : const <String>[];
  if (url.isEmpty && cmd.isEmpty) return null;
  final env = _parseEnvMap(obj['env']);
  final bearerToken = url.isNotEmpty
      ? _extractBearerToken(obj['headers'])
      : null;
  return ParsedMcpImportEntry(
    server: EngineMcpServerConfig(
      id: 'mcp_imp_${stamp}_$index',
      name: name.trim().isEmpty ? fallbackName : name.trim(),
      transport: url.isNotEmpty ? 'http' : 'stdio',
      url: url,
      command: cmd,
      args: argList,
      enabled: false,
      env: env,
    ),
    bearerToken: bearerToken,
  );
}

/// Parses standard `.mcp.json` / `mcpServers` JSON text into MCP server configs (`enabled: false`).
///
/// Enforces [kMaxMcpConfigBytes] on the UTF-8 byte length before decoding. Throws
/// [FormatException] when [rawJson] is not valid JSON.
List<ParsedMcpImportEntry> parseMcpJsonEntries(
  String rawJson, {
  bool? isAndroid,
  required String fallbackName,
}) {
  if (rawJson.length > kMaxMcpConfigBytes ||
      utf8.encode(rawJson).length > kMaxMcpConfigBytes) {
    return const [];
  }
  final decoded = jsonDecode(rawJson);
  final android = isAndroid ?? kTargetIsAndroid;
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final imported = <ParsedMcpImportEntry>[];

  void addIfValid(String name, Map<String, Object?> obj) {
    final entry = _parseMcpEntry(
      name,
      obj,
      android: android,
      stamp: stamp,
      index: imported.length,
      fallbackName: fallbackName,
    );
    if (entry != null) imported.add(entry);
  }

  if (decoded is Map<String, Object?>) {
    final servers = decoded['mcpServers'] ?? decoded['servers'];
    if (servers is Map<String, Object?>) {
      for (final e in servers.entries) {
        if (e.value is Map<String, Object?>) {
          addIfValid(e.key, e.value! as Map<String, Object?>);
        }
      }
    }
  } else if (decoded is List<Object?>) {
    for (final item in decoded.whereType<Map<String, Object?>>()) {
      addIfValid(item['name'] as String? ?? '', item);
    }
  }
  return imported;
}
