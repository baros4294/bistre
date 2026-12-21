import 'dart:convert';

import 'engine_settings_record.dart';

class EngineStorageFileEntry {
  const EngineStorageFileEntry({
    required this.relPath,
    required this.category,
    required this.sizeBytes,
    required this.modifiedMs,
    required this.deletable,
  });

  final String relPath, category;
  final int sizeBytes, modifiedMs;
  final bool deletable;

  static EngineStorageFileEntry fromJson(Map<String, Object?> m) =>
      EngineStorageFileEntry(
        relPath: jsonStr(m, 'rel_path'),
        category: jsonStr(m, 'category'),
        sizeBytes: jsonInt(m, 'size_bytes'),
        modifiedMs: jsonInt(m, 'modified_ms'),
        deletable: jsonBool(m, 'deletable'),
      );
}

class EngineWorkspaceHook {
  const EngineWorkspaceHook({
    required this.event,
    required this.command,
    this.toolFilter,
  });

  final String event, command;
  final String? toolFilter;

  static EngineWorkspaceHook fromJson(Map<String, Object?> m) =>
      EngineWorkspaceHook(
        event: jsonStr(m, 'event'),
        command: jsonStr(m, 'command'),
        toolFilter: m['tool_filter'] as String?,
      );
}

class EngineWorkspaceHooksStatus {
  const EngineWorkspaceHooksStatus({
    required this.hooks,
    required this.digest,
    required this.approved,
  });

  final List<EngineWorkspaceHook> hooks;
  final String digest;
  final bool approved;

  static EngineWorkspaceHooksStatus fromJson(Map<String, Object?> m) =>
      EngineWorkspaceHooksStatus(
        hooks: _decodeMapList(m['hooks'], EngineWorkspaceHook.fromJson),
        digest: jsonStr(m, 'digest'),
        approved: jsonBool(m, 'approved'),
      );
}

class EngineGroundingSource {
  const EngineGroundingSource({
    required this.nodeId,
    required this.url,
    required this.title,
    this.citedText,
  });

  final String nodeId, url, title;
  final String? citedText;

  String get host => Uri.tryParse(url)?.host ?? url;
}

List<T> _decodeMapList<T>(Object? raw, T Function(Map<String, Object?>) fn) =>
    raw is List<Object?>
    ? [for (final e in raw.whereType<Map<String, Object?>>()) fn(e)]
    : List<T>.empty();

List<T> _decodeJsonList<T>(String raw, T Function(Map<String, Object?>) fn) =>
    _decodeMapList(jsonDecode(raw), fn);

class EngineDialectDescriptor {
  const EngineDialectDescriptor({
    required this.id,
    required this.defaultBaseUrl,
    required this.endpointPath,
    required this.requiresApiKey,
  });

  final String id, defaultBaseUrl, endpointPath;
  final bool requiresApiKey;

  static EngineDialectDescriptor fromJson(Map<String, Object?> m) =>
      EngineDialectDescriptor(
        id: jsonStr(m, 'id'),
        defaultBaseUrl: jsonStr(m, 'default_base_url'),
        endpointPath: jsonStr(m, 'endpoint_path'),
        requiresApiKey: jsonBool(m, 'requires_api_key', true),
      );

  static List<EngineDialectDescriptor> listFromJson(String raw) =>
      _decodeJsonList(raw, fromJson);
}

class EngineProviderPreset {
  const EngineProviderPreset({
    required this.name,
    required this.dialect,
    required this.defaultBaseUrl,
    required this.requiresApiKey,
    required this.iconSlug,
  });

  final String name, dialect, defaultBaseUrl, iconSlug;
  final bool requiresApiKey;

  static EngineProviderPreset fromJson(Map<String, Object?> m) =>
      EngineProviderPreset(
        name: jsonStr(m, 'name'),
        dialect: jsonStr(m, 'dialect'),
        defaultBaseUrl: jsonStr(m, 'default_base_url'),
        requiresApiKey: jsonBool(m, 'requires_api_key', true),
        iconSlug: jsonStr(m, 'icon_slug'),
      );

  static List<EngineProviderPreset> listFromJson(String raw) =>
      _decodeJsonList(raw, fromJson);
}

class EngineResolvedEndpoint {
  const EngineResolvedEndpoint({
    required this.chatUrl,
    required this.modelsUrl,
  });

  final String chatUrl, modelsUrl;

  static EngineResolvedEndpoint fromJson(Map<String, Object?> m) =>
      EngineResolvedEndpoint(
        chatUrl: jsonStr(m, 'chat_url'),
        modelsUrl: jsonStr(m, 'models_url'),
      );
}

class EngineContextCategory {
  const EngineContextCategory({
    required this.kind,
    required this.tokens,
    this.count,
    this.sent = true,
  });

  final String kind;
  final int tokens;
  final int? count;
  final bool sent;

  static EngineContextCategory fromJson(Map<String, Object?> m) =>
      EngineContextCategory(
        kind: jsonStr(m, 'kind'),
        tokens: jsonInt(m, 'tokens'),
        count: jsonOptInt(m, 'count'),
        sent: jsonBool(m, 'sent', true),
      );

  @override
  bool operator ==(Object other) =>
      other is EngineContextCategory &&
      other.kind == kind &&
      other.tokens == tokens &&
      other.count == count &&
      other.sent == sent;

  @override
  int get hashCode => Object.hash(kind, tokens, count, sent);
}

class EngineMcpToolUsage {
  const EngineMcpToolUsage({
    required this.name,
    required this.tokens,
    required this.deferred,
    this.disabled = false,
  });

  final String name;
  final int tokens;
  final bool deferred;
  final bool disabled;

  static EngineMcpToolUsage fromJson(Map<String, Object?> m) =>
      EngineMcpToolUsage(
        name: jsonStr(m, 'name'),
        tokens: jsonInt(m, 'tokens'),
        deferred: jsonBool(m, 'deferred'),
        disabled: jsonBool(m, 'disabled'),
      );

  @override
  bool operator ==(Object other) =>
      other is EngineMcpToolUsage &&
      other.name == name &&
      other.tokens == tokens &&
      other.deferred == deferred &&
      other.disabled == disabled;

  @override
  int get hashCode => Object.hash(name, tokens, deferred, disabled);
}

class EngineMcpServerUsage {
  const EngineMcpServerUsage({
    required this.serverId,
    required this.label,
    required this.tools,
  });

  final String serverId, label;
  final List<EngineMcpToolUsage> tools;

  int get tokens => tools.fold(0, (sum, t) => sum + t.tokens);

  static EngineMcpServerUsage fromJson(Map<String, Object?> m) =>
      EngineMcpServerUsage(
        serverId: jsonStr(m, 'server_id'),
        label: jsonStr(m, 'label'),
        tools: _decodeMapList(m['tools'], EngineMcpToolUsage.fromJson),
      );

  @override
  bool operator ==(Object other) =>
      other is EngineMcpServerUsage &&
      other.serverId == serverId &&
      other.label == label &&
      EngineContextBreakdown._listEquals(other.tools, tools);

  @override
  int get hashCode => Object.hash(serverId, label, Object.hashAll(tools));
}

class EngineContextBreakdown {
  const EngineContextBreakdown({
    this.categories = const <EngineContextCategory>[],
    this.totalSent = 0,
    this.limitTokens,
    this.reserveTokens = 0,
    this.mcp = const <EngineMcpServerUsage>[],
    this.mcpTruncated = false,
    this.promptCacheHitPct,
  });

  static const EngineContextBreakdown empty = EngineContextBreakdown();

  final List<EngineContextCategory> categories;
  final int totalSent, reserveTokens;
  final int? limitTokens, promptCacheHitPct;
  final List<EngineMcpServerUsage> mcp;
  final bool mcpTruncated;

  int tokensOf(String kind) =>
      categories.where((c) => c.kind == kind).firstOrNull?.tokens ?? 0;

  int? countOf(String kind) =>
      categories.where((c) => c.kind == kind).firstOrNull?.count;

  static EngineContextBreakdown fromJson(Map<String, Object?> m) {
    final cats = _decodeMapList(
      m['categories'],
      EngineContextCategory.fromJson,
    );
    return EngineContextBreakdown(
      categories: cats,
      totalSent: cats.where((c) => c.sent).fold(0, (s, c) => s + c.tokens),
      limitTokens: jsonOptInt(m, 'limit_tokens'),
      reserveTokens: jsonInt(m, 'reserve_tokens'),
      mcp: _decodeMapList(m['mcp'], EngineMcpServerUsage.fromJson),
      mcpTruncated: jsonBool(m, 'mcp_truncated'),
      promptCacheHitPct: jsonOptInt(m, 'prompt_cache_hit_pct'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is EngineContextBreakdown &&
      other.totalSent == totalSent &&
      other.limitTokens == limitTokens &&
      other.reserveTokens == reserveTokens &&
      other.mcpTruncated == mcpTruncated &&
      other.promptCacheHitPct == promptCacheHitPct &&
      _listEquals(other.mcp, mcp) &&
      _listEquals(other.categories, categories);

  @override
  int get hashCode => Object.hash(
    totalSent,
    limitTokens,
    reserveTokens,
    mcpTruncated,
    promptCacheHitPct,
    Object.hashAll(mcp),
    Object.hashAll(categories),
  );

  static bool _listEquals(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class EngineInspectedRequest {
  const EngineInspectedRequest({
    required this.method,
    required this.url,
    required this.dialect,
    required this.model,
    required this.headers,
    required this.bodyJson,
  });

  final String method, url, dialect, model, bodyJson;
  final List<(String, String)> headers;

  static EngineInspectedRequest fromJson(Map<String, Object?> m) {
    final rawH = m['headers'];
    final headers = <(String, String)>[];
    if (rawH is List<Object?>) {
      for (final pair in rawH) {
        if (pair is List<Object?> && pair.length >= 2) {
          headers.add((pair[0] as String? ?? '', pair[1] as String? ?? ''));
        }
      }
    }
    return EngineInspectedRequest(
      method: jsonStr(m, 'method'),
      url: jsonStr(m, 'url'),
      dialect: jsonStr(m, 'dialect'),
      model: jsonStr(m, 'model'),
      headers: headers,
      bodyJson: jsonStr(m, 'body_json'),
    );
  }
}

class UpdateDownloadProgress {
  const UpdateDownloadProgress({
    required this.version,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.phase,
  });

  final String version, phase;
  final int downloadedBytes, totalBytes;

  bool get isDownloading => phase == 'downloading';
  bool get isVerifying => phase == 'verifying';
  bool get isReady => phase == 'ready';
  bool get isFailed => phase == 'failed';

  double? get fraction =>
      totalBytes <= 0 ? null : (downloadedBytes / totalBytes).clamp(0.0, 1.0);

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const kb = 1024.0;
    const mb = kb * 1024.0;
    const gb = mb * 1024.0;
    if (bytes < mb) return '${(bytes / kb).toStringAsFixed(1)} KB';
    if (bytes < gb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    return '${(bytes / gb).toStringAsFixed(2)} GB';
  }
}

class EngineBackgroundTask {
  const EngineBackgroundTask({
    required this.id,
    required this.threadId,
    this.runId,
    required this.label,
    required this.command,
    required this.status,
    this.isDaemon = false,
    this.exitCode,
    this.outputTail = '',
    this.outputOverflowPath,
    required this.startedAtMs,
    this.finishedAtMs,
  });

  final String id, threadId, label, command, status, outputTail;
  final String? runId, outputOverflowPath;
  final bool isDaemon;
  final int startedAtMs;
  final int? exitCode, finishedAtMs;

  bool get isRunning => status == 'running';

  static EngineBackgroundTask fromJson(Map<String, Object?> m) =>
      EngineBackgroundTask(
        id: jsonStr(m, 'id'),
        threadId: jsonStr(m, 'thread_id'),
        runId: m['run_id'] as String?,
        label: jsonStr(m, 'label'),
        command: jsonStr(m, 'command'),
        status: jsonStr(m, 'status', 'failed'),
        isDaemon: jsonBool(m, 'is_daemon'),
        exitCode: jsonOptInt(m, 'exit_code'),
        outputTail: jsonStr(m, 'output_tail'),
        outputOverflowPath: m['output_overflow_path'] as String?,
        startedAtMs: jsonInt(m, 'started_at_ms'),
        finishedAtMs: jsonOptInt(m, 'finished_at_ms'),
      );
}
