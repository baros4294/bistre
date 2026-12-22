import 'dart:convert';
import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../platform/pasted_file_staging.dart';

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

ParsedMcpImportEntry? _parseEntry(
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
  final android = isAndroid ?? Platform.isAndroid;
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final imported = <ParsedMcpImportEntry>[];

  void addIfValid(String name, Map<String, Object?> obj) {
    final entry = _parseEntry(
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
