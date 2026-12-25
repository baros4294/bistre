import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;

import 'engine_settings_record.dart';

class EngineStorageFileEntry {
  const EngineStorageFileEntry({
    required this.relPath,
    required this.category,
    required this.sizeBytes,
    required this.modifiedMs,
    required this.deletable,
  });

  EngineStorageFileEntry.fromJson(Map<String, Object?> m)
    : relPath = jsonStr(m, 'rel_path'),
      category = jsonStr(m, 'category'),
      sizeBytes = jsonInt(m, 'size_bytes'),
      modifiedMs = jsonInt(m, 'modified_ms'),
      deletable = jsonBool(m, 'deletable');

  final String relPath, category;
  final int sizeBytes, modifiedMs;
  final bool deletable;
}

class EngineWorkspaceHook {
  const EngineWorkspaceHook({
    required this.event,
    required this.command,
    this.toolFilter,
  });

  EngineWorkspaceHook.fromJson(Map<String, Object?> m)
    : event = jsonStr(m, 'event'),
      command = jsonStr(m, 'command'),
      toolFilter = m['tool_filter'] as String?;

  final String event, command;
  final String? toolFilter;
}

class EngineWorkspaceHooksStatus {
  const EngineWorkspaceHooksStatus({
    required this.hooks,
    required this.digest,
    required this.approved,
  });

  EngineWorkspaceHooksStatus.fromJson(Map<String, Object?> m)
    : hooks = jsonMapList(m['hooks'], EngineWorkspaceHook.fromJson),
      digest = jsonStr(m, 'digest'),
      approved = jsonBool(m, 'approved');

  final List<EngineWorkspaceHook> hooks;
  final String digest;
  final bool approved;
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

List<T> _decodeJsonList<T>(String raw, T Function(Map<String, Object?>) fn) =>
    jsonMapList(jsonDecode(raw), fn);

class EngineDialectDescriptor {
  const EngineDialectDescriptor({
    required this.id,
    required this.defaultBaseUrl,
    required this.endpointPath,
    required this.requiresApiKey,
  });

  EngineDialectDescriptor.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      defaultBaseUrl = jsonStr(m, 'default_base_url'),
      endpointPath = jsonStr(m, 'endpoint_path'),
      requiresApiKey = jsonBool(m, 'requires_api_key', true);

  final String id, defaultBaseUrl, endpointPath;
  final bool requiresApiKey;

  static List<EngineDialectDescriptor> listFromJson(String raw) =>
      _decodeJsonList(raw, EngineDialectDescriptor.fromJson);
}

class EngineProviderPreset {
  const EngineProviderPreset({
    required this.name,
    required this.dialect,
    required this.defaultBaseUrl,
    required this.requiresApiKey,
    required this.iconSlug,
  });

  EngineProviderPreset.fromJson(Map<String, Object?> m)
    : name = jsonStr(m, 'name'),
      dialect = jsonStr(m, 'dialect'),
      defaultBaseUrl = jsonStr(m, 'default_base_url'),
      requiresApiKey = jsonBool(m, 'requires_api_key', true),
      iconSlug = jsonStr(m, 'icon_slug');

  final String name, dialect, defaultBaseUrl, iconSlug;
  final bool requiresApiKey;

  static List<EngineProviderPreset> listFromJson(String raw) =>
      _decodeJsonList(raw, EngineProviderPreset.fromJson);
}

class EngineResolvedEndpoint {
  const EngineResolvedEndpoint({
    required this.chatUrl,
    required this.modelsUrl,
  });

  EngineResolvedEndpoint.fromJson(Map<String, Object?> m)
    : chatUrl = jsonStr(m, 'chat_url'),
      modelsUrl = jsonStr(m, 'models_url');

  final String chatUrl, modelsUrl;
}

class EngineContextCategory {
  const EngineContextCategory({
    required this.kind,
    required this.tokens,
    this.count,
    this.sent = true,
  });

  EngineContextCategory.fromJson(Map<String, Object?> m)
    : kind = jsonStr(m, 'kind'),
      tokens = jsonInt(m, 'tokens'),
      count = jsonOptInt(m, 'count'),
      sent = jsonBool(m, 'sent', true);

  final String kind;
  final int tokens;
  final int? count;
  final bool sent;

  @override
  bool operator ==(Object other) =>
      other is EngineContextCategory &&
      (other.kind, other.tokens, other.count, other.sent) ==
          (kind, tokens, count, sent);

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

  EngineMcpToolUsage.fromJson(Map<String, Object?> m)
    : name = jsonStr(m, 'name'),
      tokens = jsonInt(m, 'tokens'),
      deferred = jsonBool(m, 'deferred'),
      disabled = jsonBool(m, 'disabled');

  final String name;
  final int tokens;
  final bool deferred;
  final bool disabled;

  @override
  bool operator ==(Object other) =>
      other is EngineMcpToolUsage &&
      (other.name, other.tokens, other.deferred, other.disabled) ==
          (name, tokens, deferred, disabled);

  @override
  int get hashCode => Object.hash(name, tokens, deferred, disabled);
}

class EngineMcpServerUsage {
  const EngineMcpServerUsage({
    required this.serverId,
    required this.label,
    required this.tools,
  });

  EngineMcpServerUsage.fromJson(Map<String, Object?> m)
    : serverId = jsonStr(m, 'server_id'),
      label = jsonStr(m, 'label'),
      tools = jsonMapList(m['tools'], EngineMcpToolUsage.fromJson);

  final String serverId, label;
  final List<EngineMcpToolUsage> tools;

  int get tokens => tools.fold(0, (sum, t) => sum + t.tokens);

  @override
  bool operator ==(Object other) =>
      other is EngineMcpServerUsage &&
      other.serverId == serverId &&
      other.label == label &&
      listEquals(other.tools, tools);

  @override
  int get hashCode => Object.hash(serverId, label, Object.hashAll(tools));
}

class EngineContextBreakdown {
  const EngineContextBreakdown({
    this.categories = const [],
    this.totalSent = 0,
    this.limitTokens,
    this.reserveTokens = 0,
    this.mcp = const [],
    this.mcpTruncated = false,
    this.estimatedRequestCostMicros,
    this.promptCacheHitPct,
  });

  static const EngineContextBreakdown empty = EngineContextBreakdown();

  final List<EngineContextCategory> categories;
  final int totalSent, reserveTokens;
  final int? limitTokens, promptCacheHitPct, estimatedRequestCostMicros;
  final List<EngineMcpServerUsage> mcp;
  final bool mcpTruncated;

  int tokensOf(String kind) =>
      categories.where((c) => c.kind == kind).firstOrNull?.tokens ?? 0;

  int? countOf(String kind) =>
      categories.where((c) => c.kind == kind).firstOrNull?.count;

  static EngineContextBreakdown fromJson(Map<String, Object?> m) {
    final cats = jsonMapList(m['categories'], EngineContextCategory.fromJson);
    return EngineContextBreakdown(
      categories: cats,
      totalSent: cats.where((c) => c.sent).fold(0, (s, c) => s + c.tokens),
      limitTokens: jsonOptInt(m, 'limit_tokens'),
      reserveTokens: jsonInt(m, 'reserve_tokens'),
      mcp: jsonMapList(m['mcp'], EngineMcpServerUsage.fromJson),
      mcpTruncated: jsonBool(m, 'mcp_truncated'),
      estimatedRequestCostMicros: jsonOptInt(
        m,
        'estimated_request_cost_micros',
      ),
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
      other.estimatedRequestCostMicros == estimatedRequestCostMicros &&
      other.promptCacheHitPct == promptCacheHitPct &&
      listEquals(other.mcp, mcp) &&
      listEquals(other.categories, categories);

  @override
  int get hashCode => Object.hash(
    totalSent,
    limitTokens,
    reserveTokens,
    mcpTruncated,
    estimatedRequestCostMicros,
    promptCacheHitPct,
    Object.hashAll(mcp),
    Object.hashAll(categories),
  );
}

class EnginePruneThreadContextResult {
  const EnginePruneThreadContextResult({
    this.pruned = false,
    this.tokensBefore = 0,
    this.tokensAfter = 0,
    this.targetTokens = 0,
    this.maskedToolCount = 0,
    this.excludedNodeCount = 0,
    this.reachedTarget = false,
    this.handoffSummary,
  });

  static const EnginePruneThreadContextResult empty =
      EnginePruneThreadContextResult();

  final bool pruned, reachedTarget;
  final int tokensBefore, tokensAfter, targetTokens;
  final int maskedToolCount, excludedNodeCount;
  final String? handoffSummary;

  static EnginePruneThreadContextResult fromJson(Map<String, Object?> m) =>
      EnginePruneThreadContextResult(
        pruned: jsonBool(m, 'pruned'),
        tokensBefore: jsonInt(m, 'tokens_before'),
        tokensAfter: jsonInt(m, 'tokens_after'),
        targetTokens: jsonInt(m, 'target_tokens'),
        maskedToolCount: jsonInt(m, 'masked_tool_count'),
        excludedNodeCount: jsonInt(m, 'excluded_node_count'),
        reachedTarget: jsonBool(m, 'reached_target'),
        handoffSummary: m['handoff_summary'] as String?,
      );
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

  EngineInspectedRequest.fromJson(Map<String, Object?> m)
    : method = jsonStr(m, 'method'),
      url = jsonStr(m, 'url'),
      dialect = jsonStr(m, 'dialect'),
      model = jsonStr(m, 'model'),
      headers = [
        if (m['headers'] case final List<Object?> rawH)
          for (final p in rawH)
            if (p is List<Object?> && p.length >= 2)
              (p[0] as String? ?? '', p[1] as String? ?? ''),
      ],
      bodyJson = jsonStr(m, 'body_json');

  final String method, url, dialect, model, bodyJson;
  final List<(String, String)> headers;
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

  double? get fraction =>
      totalBytes <= 0 ? null : (downloadedBytes / totalBytes).clamp(0.0, 1.0);

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const kb = 1024.0, mb = kb * 1024.0, gb = mb * 1024.0;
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

  EngineBackgroundTask.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      threadId = jsonStr(m, 'thread_id'),
      runId = m['run_id'] as String?,
      label = jsonStr(m, 'label'),
      command = jsonStr(m, 'command'),
      status = jsonStr(m, 'status', 'failed'),
      isDaemon = jsonBool(m, 'is_daemon'),
      exitCode = jsonOptInt(m, 'exit_code'),
      outputTail = jsonStr(m, 'output_tail'),
      outputOverflowPath = m['output_overflow_path'] as String?,
      startedAtMs = jsonInt(m, 'started_at_ms'),
      finishedAtMs = jsonOptInt(m, 'finished_at_ms');

  final String id, threadId, label, command, status, outputTail;
  final String? runId, outputOverflowPath;
  final bool isDaemon;
  final int startedAtMs;
  final int? exitCode, finishedAtMs;

  bool get isRunning => status == 'running';
}
