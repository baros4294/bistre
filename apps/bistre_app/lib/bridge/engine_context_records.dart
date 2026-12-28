import 'package:flutter/foundation.dart' show listEquals;

enum EngineStorageFileCategory {
  database('database'),
  attachments('attachments'),
  media('media'),
  updates('updates'),
  cache('cache'),
  other('other');

  const EngineStorageFileCategory(this.wire);

  final String wire;

  static EngineStorageFileCategory parse(String raw) =>
      switch (raw.trim().toLowerCase()) {
        'database' => database,
        'attachments' => attachments,
        'media' => media,
        'updates' => updates,
        'cache' => cache,
        _ => other,
      };
}

class EngineStorageFileEntry {
  const EngineStorageFileEntry({
    required this.relPath,
    required this.category,
    required this.sizeBytes,
    required this.modifiedMs,
    required this.deletable,
  });

  final String relPath;
  final EngineStorageFileCategory category;
  final int sizeBytes, modifiedMs;
  final bool deletable;
}

class EngineWorkspaceHook {
  const EngineWorkspaceHook({
    required this.event,
    required this.command,
    this.toolFilter,
  });

  final String event, command;
  final String? toolFilter;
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

class EngineDialectDescriptor {
  const EngineDialectDescriptor({
    required this.id,
    required this.defaultBaseUrl,
    required this.endpointPath,
    required this.requiresApiKey,
  });

  final String id, defaultBaseUrl, endpointPath;
  final bool requiresApiKey;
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
}

class EngineResolvedEndpoint {
  const EngineResolvedEndpoint({
    required this.chatUrl,
    required this.modelsUrl,
  });

  final String chatUrl, modelsUrl;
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

  final String id, threadId, label, command, status, outputTail;
  final String? runId, outputOverflowPath;
  final bool isDaemon;
  final int startedAtMs;
  final int? exitCode, finishedAtMs;

  bool get isRunning => status == 'running';
}
