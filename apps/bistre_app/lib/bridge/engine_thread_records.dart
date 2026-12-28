import 'dart:convert';

import 'engine_catalog_rpc.dart' show frbRpcBin;
import 'engine_todo_context_records.dart';
import 'engine_usage.dart';
import 'record_bin.dart' show decodeSearchHitsBin;

class EngineThread {
  const EngineThread({
    required this.id,
    required this.workspaceId,
    required this.title,
    required this.mode,
    this.topic = 'general',
    this.assistantId = 'default_assistant',
    this.isPinned = false,
    this.activeHeadNodeId,
    this.providerIdOverride,
    this.modelIdOverride,
    this.systemPromptOverride,
    this.temperatureMilli,
    this.maxOutputTokens,
    this.topPMilli,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String id, workspaceId, title, mode, topic, assistantId;
  final bool isPinned;
  final String? activeHeadNodeId, providerIdOverride, modelIdOverride;
  final String? systemPromptOverride;
  final int? temperatureMilli, maxOutputTokens, topPMilli;
  final int createdAtMs, updatedAtMs;

  bool get hasAnyOverride =>
      providerIdOverride != null ||
      modelIdOverride != null ||
      systemPromptOverride != null ||
      temperatureMilli != null ||
      maxOutputTokens != null ||
      topPMilli != null;

  EngineThread copyWith({String? workspaceId, int? updatedAtMs}) =>
      EngineThread(
        id: id,
        workspaceId: workspaceId ?? this.workspaceId,
        title: title,
        mode: mode,
        topic: topic,
        assistantId: assistantId,
        isPinned: isPinned,
        activeHeadNodeId: activeHeadNodeId,
        providerIdOverride: providerIdOverride,
        modelIdOverride: modelIdOverride,
        systemPromptOverride: systemPromptOverride,
        temperatureMilli: temperatureMilli,
        maxOutputTokens: maxOutputTokens,
        topPMilli: topPMilli,
        createdAtMs: createdAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      );

  EngineThread withWorkspace(String workspace) =>
      copyWith(workspaceId: workspace);
}

class EngineProject {
  const EngineProject({
    this.id = '',
    required this.name,
    this.folderPath = '',
    this.instructions = '',
    this.createdAtMs = 0,
  });

  final String id, name, folderPath, instructions;
  final int createdAtMs;

  EngineProject copyWith({
    String? name,
    String? folderPath,
    String? instructions,
  }) => EngineProject(
    id: id,
    name: name ?? this.name,
    folderPath: folderPath ?? this.folderPath,
    instructions: instructions ?? this.instructions,
    createdAtMs: createdAtMs,
  );
}

class EngineNode {
  const EngineNode({
    required this.id,
    required this.threadId,
    this.parentId,
    required this.role,
    required this.content,
    this.providerMetaJson,
    required this.createdAtMs,
    this.attachments = const [],
    this.contextChips = const [],
    this.interrupted = false,
    this.truncated = false,
  });

  final String id, threadId, role, content;
  final String? parentId, providerMetaJson;
  final int createdAtMs;
  final List<EngineNodeAttachment> attachments;
  final List<EngineContextChip> contextChips;
  final bool interrupted, truncated;

  bool get isIncomplete => interrupted || truncated;

  NodeUsageMeta? get usageMeta {
    final cached = _usageCache[this];
    if (cached != null) return cached.meta;
    final meta = NodeUsageMeta.tryParse(providerMetaJson);
    _usageCache[this] = _UsageBox(meta);
    return meta;
  }

  static final Expando<_UsageBox> _usageCache = Expando<_UsageBox>('usageMeta');
}

class _UsageBox {
  const _UsageBox(this.meta);
  final NodeUsageMeta? meta;
}

class EngineNodeAttachment {
  const EngineNodeAttachment({
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
    required this.blobRelPath,
  });

  final String name, mimeType, blobRelPath;
  final int sizeBytes;
}

EngineNodeAttachment _attachmentFromMap(Map<String, Object?> m) =>
    EngineNodeAttachment(
      name: m['name'] as String? ?? '',
      mimeType: m['mime_type'] as String? ?? '',
      sizeBytes: (m['size_bytes'] as num?)?.toInt() ?? 0,
      blobRelPath: m['blob_rel_path'] as String? ?? '',
    );

typedef EngineSearchHighlightRange = ({int start, int end});

class EngineSearchHit {
  const EngineSearchHit({
    required this.nodeId,
    required this.threadId,
    this.threadTitle = '',
    this.workspaceId = '',
    required this.role,
    required this.snippet,
    this.highlightRanges = const <EngineSearchHighlightRange>[],
    required this.createdAtMs,
  });

  final String nodeId, threadId, threadTitle, workspaceId, role, snippet;
  final List<EngineSearchHighlightRange> highlightRanges;
  final int createdAtMs;
}

/// Lifecycle status of a durable agent run, matching Rust `bistre_protocol::RunStatus`
/// binary wire tags (`0..13`) in declaration order.
enum EngineRunStatus {
  running('running'),
  waitingApproval('waiting_approval'),
  waitingForTasks('waiting_for_tasks'),
  backoffWait('backoff_wait'),
  sleepPaused('sleep_paused'),
  indeterminateHalt('indeterminate_halt'),
  completed('completed'),
  incomplete('incomplete'),
  cancelled('cancelled'),
  stopped('stopped'),
  interrupted('interrupted'),
  reviewPending('review_pending'),
  conflictPreserved('conflict_preserved'),
  failed('failed');

  const EngineRunStatus(this.wireValue);

  final String wireValue;

  bool get isActive => switch (this) {
    running ||
    waitingApproval ||
    waitingForTasks ||
    backoffWait ||
    sleepPaused => true,
    indeterminateHalt ||
    completed ||
    incomplete ||
    cancelled ||
    stopped ||
    interrupted ||
    reviewPending ||
    conflictPreserved ||
    failed => false,
  };

  /// Parses a wire or legacy run status string (case-insensitive), or returns null.
  static EngineRunStatus? tryParse(String raw) =>
      switch (raw.trim().toLowerCase()) {
        'running' => running,
        'waiting_approval' || 'awaiting_approval' => waitingApproval,
        'waiting_for_tasks' => waitingForTasks,
        'backoff_wait' => backoffWait,
        'sleep_paused' => sleepPaused,
        'indeterminate_halt' => indeterminateHalt,
        'completed' => completed,
        'incomplete' => incomplete,
        'cancelled' => cancelled,
        'stopped' => stopped,
        'interrupted' => interrupted,
        'review_pending' => reviewPending,
        'conflict_preserved' => conflictPreserved,
        'failed' => failed,
        _ => null,
      };
}

class EngineAgentRun {
  const EngineAgentRun({
    required this.id,
    required this.threadId,
    this.parentRunId,
    this.rootNodeId,
    required this.mode,
    required this.status,
    required this.stepIndex,
    required this.maxSteps,
    required this.unattendedPolicy,
    this.worktreePath,
    this.retryAfterMs,
    required this.lastHeartbeatMs,
    required this.costMicros,
    this.errorKey,
    this.partialTextBuffer = '',
    this.partialThinkingBuffer = '',
    this.spawnDepth = 0,
    this.subRunId,
    this.worktreeOwner,
    this.heldBy,
    this.stopReason,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String id, threadId, mode, unattendedPolicy;
  final EngineRunStatus status;
  final String? parentRunId, rootNodeId, worktreePath, errorKey;
  final String? subRunId, worktreeOwner, heldBy, stopReason;
  final String partialTextBuffer, partialThinkingBuffer;
  final int stepIndex, maxSteps, lastHeartbeatMs, costMicros, spawnDepth;
  final int createdAtMs, updatedAtMs;
  final int? retryAfterMs;

  bool get isActive => status.isActive;
  bool get isSubagent => parentRunId != null && parentRunId!.isNotEmpty;
  bool get isReviewPending => status == EngineRunStatus.reviewPending;
  bool get isConflictPreserved => status == EngineRunStatus.conflictPreserved;
  bool get hasPendingWorktreeReview => isReviewPending || isConflictPreserved;
}

class EngineSteeringMessage {
  const EngineSteeringMessage({
    required this.id,
    required this.threadId,
    this.runId,
    required this.content,
    this.attachmentsJson = '[]',
    required this.status,
    this.lane = 'follow_up',
    required this.createdAtMs,
  });

  final String id, threadId, content, attachmentsJson, status, lane;
  final String? runId;
  final int createdAtMs;

  bool get isSteerLane => lane == 'steer';

  (List<EngineNodeAttachment>, int) _parsePayload() {
    final raw = attachmentsJson.trim();
    if (raw.isEmpty || raw == '[]') {
      return (const <EngineNodeAttachment>[], 0);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List<Object?>) {
        return (
          [
            for (final e in decoded)
              if (e is Map<String, Object?>) _attachmentFromMap(e),
          ],
          0,
        );
      }
      if (decoded is Map<String, Object?>) {
        final rawAtts = decoded['attachments'];
        final rawCtx = decoded['context_attachments'];
        final atts = rawAtts is List<Object?>
            ? [
                for (final e in rawAtts)
                  if (e is Map<String, Object?>) _attachmentFromMap(e),
              ]
            : const <EngineNodeAttachment>[];
        final ctxCount = rawCtx is List<Object?> ? rawCtx.length : 0;
        return (atts, ctxCount);
      }
    } on FormatException {
      return (const <EngineNodeAttachment>[], 0);
    }
    return (const <EngineNodeAttachment>[], 0);
  }

  List<EngineNodeAttachment> get attachments => _parsePayload().$1;
  int get contextAttachmentCount => _parsePayload().$2;
}

class EnginePowerGuardStatus {
  const EnginePowerGuardStatus({
    this.platform = 'windows',
    this.keepAwakeActive = false,
    this.batteryOverrideActive = false,
    this.daemonConnected = false,
    this.onAcPower = true,
    this.sleepPreventedReason = '',
    this.androidFgsActive = false,
    this.androidBatteryUnrestricted = false,
    this.activeRunCount = 0,
  });

  final String platform, sleepPreventedReason;
  final bool keepAwakeActive, batteryOverrideActive, daemonConnected;
  final bool onAcPower, androidFgsActive, androidBatteryUnrestricted;
  final int activeRunCount;
}

/// Mixin implementing filtered full-text search RPC on [FrbBistreEngineGateway].
mixin FrbSearchRpcMixin {
  Future<List<EngineSearchHit>> searchNodes(
    String query, {
    String? threadId,
    int limit = 20,
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
  }) async {
    final filtered =
        workspaceId != null ||
        role != null ||
        createdAfterMs != null ||
        createdBeforeMs != null;
    final params = <Object?>[
      query,
      threadId,
      limit,
      if (filtered)
        <String, Object?>{
          'workspace_id': workspaceId,
          'role': role,
          'created_after_ms': createdAfterMs,
          'created_before_ms': createdBeforeMs,
        },
    ];
    return frbRpcBin(
      filtered ? 'search_nodes_filtered' : 'search_nodes',
      decodeSearchHitsBin,
      params,
    );
  }
}
