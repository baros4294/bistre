import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/pasted_file_staging.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'mcp_json_import.dart';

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
