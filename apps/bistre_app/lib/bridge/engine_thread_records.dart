import 'dart:convert';

import 'engine_settings_record.dart';
import 'engine_todo_context_records.dart';
import 'engine_usage.dart';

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

  EngineThread.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      workspaceId = jsonStr(m, 'workspace_id'),
      title = jsonStr(m, 'title'),
      mode = jsonStr(m, 'mode', 'act'),
      topic = jsonStr(m, 'topic', 'general'),
      assistantId = jsonStr(m, 'assistant_id', 'default_assistant'),
      isPinned = jsonBool(m, 'is_pinned'),
      activeHeadNodeId = m['active_head_node_id'] as String?,
      providerIdOverride = m['provider_id_override'] as String?,
      modelIdOverride = m['model_id_override'] as String?,
      systemPromptOverride = m['system_prompt_override'] as String?,
      temperatureMilli = jsonOptInt(m, 'temperature_milli'),
      maxOutputTokens = jsonOptInt(m, 'max_output_tokens'),
      topPMilli = jsonOptInt(m, 'top_p_milli'),
      createdAtMs = jsonInt(m, 'created_at_ms'),
      updatedAtMs = jsonInt(m, 'updated_at_ms');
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

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'folder_path': folderPath,
    'instructions': instructions,
    'created_at_ms': createdAtMs,
  };

  EngineProject.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      name = jsonStr(m, 'name'),
      folderPath = jsonStr(m, 'folder_path'),
      instructions = jsonStr(m, 'instructions'),
      createdAtMs = jsonInt(m, 'created_at_ms');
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

  EngineNode.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      threadId = jsonStr(m, 'thread_id'),
      parentId = m['parent_id'] as String?,
      role = jsonStr(m, 'role', 'user'),
      content = jsonStr(m, 'content'),
      providerMetaJson = m['provider_meta_json'] as String?,
      createdAtMs = jsonInt(m, 'created_at_ms'),
      attachments = jsonMapList(
        m['attachments'],
        EngineNodeAttachment.fromJson,
      ),
      contextChips = jsonMapList(
        m['context_chips'],
        EngineContextChip.fromJson,
      ),
      interrupted = jsonBool(m, 'interrupted'),
      truncated = jsonBool(m, 'truncated');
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

  EngineNodeAttachment.fromJson(Map<String, Object?> m)
    : name = jsonStr(m, 'name'),
      mimeType = jsonStr(m, 'mime_type'),
      sizeBytes = jsonInt(m, 'size_bytes'),
      blobRelPath = jsonStr(m, 'blob_rel_path');
}

typedef EngineSearchHighlightRange = ({int start, int end});

List<EngineSearchHighlightRange> _parseHighlightRanges(Object? raw) {
  if (raw is! List<Object?> || raw.isEmpty) {
    return const <EngineSearchHighlightRange>[];
  }
  final out = <EngineSearchHighlightRange>[];
  for (final item in raw) {
    if (item is Map<Object?, Object?>) {
      final start = item['start'];
      final end = item['end'];
      if (start is num && end is num) {
        out.add((start: start.toInt(), end: end.toInt()));
      }
    }
  }
  return out;
}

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

  EngineSearchHit.fromJson(Map<String, Object?> m)
    : nodeId = jsonStr(m, 'node_id'),
      threadId = jsonStr(m, 'thread_id'),
      threadTitle = jsonStr(m, 'thread_title'),
      workspaceId = jsonStr(m, 'workspace_id'),
      role = jsonStr(m, 'role', 'user'),
      snippet = jsonStr(m, 'snippet'),
      highlightRanges = _parseHighlightRanges(m['highlight_ranges']),
      createdAtMs = jsonInt(m, 'created_at_ms');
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

  final String id, threadId, mode, status, unattendedPolicy;
  final String? parentRunId, rootNodeId, worktreePath, errorKey;
  final String? subRunId, worktreeOwner, heldBy, stopReason;
  final String partialTextBuffer, partialThinkingBuffer;
  final int stepIndex, maxSteps, lastHeartbeatMs, costMicros, spawnDepth;
  final int createdAtMs, updatedAtMs;
  final int? retryAfterMs;

  bool get isActive =>
      status == 'running' ||
      status == 'waiting_approval' ||
      status == 'waiting_for_tasks' ||
      status == 'backoff_wait' ||
      status == 'sleep_paused';
  bool get isSubagent => parentRunId != null && parentRunId!.isNotEmpty;
  bool get isReviewPending => status == 'review_pending';
  bool get isConflictPreserved => status == 'conflict_preserved';
  bool get hasPendingWorktreeReview => isReviewPending || isConflictPreserved;

  static EngineAgentRun fromJson(Map<String, Object?> m) => EngineAgentRun(
    id: jsonStr(m, 'id'),
    threadId: jsonStr(m, 'thread_id'),
    parentRunId: m['parent_run_id'] as String?,
    rootNodeId: m['root_node_id'] as String?,
    mode: jsonStr(m, 'mode', 'act'),
    status: jsonStr(m, 'status', 'failed'),
    stepIndex: jsonInt(m, 'step_index'),
    maxSteps: jsonInt(m, 'max_steps'),
    unattendedPolicy: jsonStr(m, 'unattended_policy', 'pause_and_notify'),
    worktreePath: m['worktree_path'] as String?,
    retryAfterMs: jsonOptInt(m, 'retry_after_ms'),
    lastHeartbeatMs: jsonInt(m, 'last_heartbeat_ms'),
    costMicros: jsonInt(m, 'cost_micros'),
    errorKey: m['error_key'] as String?,
    partialTextBuffer: jsonStr(m, 'partial_text_buffer'),
    partialThinkingBuffer: jsonStr(m, 'partial_thinking_buffer'),
    spawnDepth: jsonInt(m, 'spawn_depth'),
    subRunId: m['sub_run_id'] as String?,
    worktreeOwner: m['worktree_owner'] as String?,
    heldBy: m['held_by'] as String?,
    stopReason: m['stop_reason'] as String?,
    createdAtMs: jsonInt(m, 'created_at_ms'),
    updatedAtMs: jsonInt(m, 'updated_at_ms'),
  );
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
              if (e is Map<String, Object?>) EngineNodeAttachment.fromJson(e),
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
                  if (e is Map<String, Object?>)
                    EngineNodeAttachment.fromJson(e),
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

  EngineSteeringMessage.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      threadId = jsonStr(m, 'thread_id'),
      runId = m['run_id'] as String?,
      content = jsonStr(m, 'content'),
      attachmentsJson = jsonStr(m, 'attachments_json', '[]'),
      status = jsonStr(m, 'status'),
      lane = jsonStr(m, 'lane', 'follow_up'),
      createdAtMs = jsonInt(m, 'created_at_ms');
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

  static EnginePowerGuardStatus fromJson(Map<String, Object?> m) =>
      EnginePowerGuardStatus(
        platform: jsonStr(m, 'platform', 'windows'),
        keepAwakeActive: jsonBool(m, 'keep_awake_active'),
        batteryOverrideActive: jsonBool(m, 'battery_override_active'),
        daemonConnected: jsonBool(m, 'daemon_connected'),
        onAcPower: jsonBool(m, 'on_ac_power', true),
        sleepPreventedReason: jsonStr(m, 'sleep_prevented_reason'),
        androidFgsActive: jsonBool(m, 'android_fgs_active'),
        androidBatteryUnrestricted: jsonBool(m, 'android_battery_unrestricted'),
        activeRunCount: jsonInt(m, 'active_run_count'),
      );
}

/// Shared optional typed-object JSON-RPC call helper for FFI gateway mixins.
Future<T?> frbRpcOpt<T>(
  String method,
  T Function(Map<String, Object?>) parse, [
  List<Object?> params = const [],
]) async => switch (await frbRpcJson(method, params)) {
  final Map<String, Object?> v => parse(v),
  _ => null,
};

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
    return frbRpcList(
      filtered ? 'search_nodes_filtered' : 'search_nodes',
      EngineSearchHit.fromJson,
      params,
    );
  }
}
