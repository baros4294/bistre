import 'engine_catalog_rpc.dart' show frbRpcBin;
import 'engine_records.dart' show EngineResolvedContextItem;
import 'engine_settings_record.dart';
import 'engine_thread_records.dart' show EngineSteeringMessage;
import 'record_bin.dart';

export 'engine_context_records.dart';
export 'engine_rewind_records.dart';
export 'engine_run_step.dart';

class EngineCheckpoint {
  const EngineCheckpoint({
    required this.id,
    required this.threadId,
    required this.filePath,
    required this.preHashBlake3,
    required this.postHashBlake3,
    required this.createdAtMs,
    this.preImageBytes = 0,
    this.runId,
    this.nodeId,
  });

  final String id, threadId, filePath, preHashBlake3, postHashBlake3;
  final String? runId, nodeId;
  final int createdAtMs, preImageBytes;
}

class EngineMcpServerConfig {
  const EngineMcpServerConfig({
    required this.id,
    required this.name,
    required this.transport,
    this.command = '',
    this.args = const [],
    this.url = '',
    this.enabled = true,
    this.env = const {},
    this.envSecretKeys = const [],
    this.authMode = 'bearer',
  });

  final String id, name, transport, command, url, authMode;
  final List<String> args, envSecretKeys;
  final Map<String, String> env;
  final bool enabled;

  EngineMcpServerConfig copyWith({
    String? name,
    String? transport,
    String? command,
    List<String>? args,
    String? url,
    bool? enabled,
    Map<String, String>? env,
    List<String>? envSecretKeys,
    String? authMode,
  }) => EngineMcpServerConfig(
    id: id,
    name: name ?? this.name,
    transport: transport ?? this.transport,
    command: command ?? this.command,
    args: args ?? this.args,
    url: url ?? this.url,
    enabled: enabled ?? this.enabled,
    env: env ?? this.env,
    envSecretKeys: envSecretKeys ?? this.envSecretKeys,
    authMode: authMode ?? this.authMode,
  );

  /// Returns a heap-safe copy after `agent.mcp_servers` has been saved to core: folds newly
  /// submitted non-empty `env` keys into sorted `envSecretKeys` and drops plaintext values.
  EngineMcpServerConfig withoutPlaintextEnv() {
    final keys = {...envSecretKeys};
    for (final e in env.entries) {
      e.value.isEmpty ? keys.remove(e.key) : keys.add(e.key);
    }
    return copyWith(env: const {}, envSecretKeys: keys.toList()..sort());
  }

  Map<String, Object?> toWireMap() => {
    'id': id,
    'name': name,
    'transport': transport,
    'command': command,
    'args': args,
    'url': url,
    'enabled': enabled,
    if (env.isNotEmpty) 'env': env,
    if (envSecretKeys.isNotEmpty) 'env_secret_keys': envSecretKeys,
    if (authMode.isNotEmpty && authMode != 'bearer') 'auth_mode': authMode,
  };
}

class EngineMcpRegistryPage {
  const EngineMcpRegistryPage({required this.entries, this.nextCursor});

  final List<EngineMcpRegistryEntry> entries;
  final String? nextCursor;
}

class EngineMcpRegistryEntry {
  const EngineMcpRegistryEntry({
    required this.name,
    required this.description,
    required this.version,
    required this.server,
  });

  final String name, description, version;
  final EngineMcpServerConfig server;
}

class EngineMcpDiscoveryReport {
  const EngineMcpDiscoveryReport({
    required this.negotiatedProtocol,
    this.toolNames = const [],
  });

  final String negotiatedProtocol;
  final List<String> toolNames;
}

class EngineMemoryEntry {
  const EngineMemoryEntry({
    required this.id,
    required this.scope,
    required this.scopeId,
    required this.key,
    required this.content,
    this.pinned = false,
    this.updatedAtMs = 0,
  });

  final String id, scope, scopeId, key, content;
  final bool pinned;
  final int updatedAtMs;
}

class EngineSkillIndex {
  const EngineSkillIndex({
    required this.name,
    required this.description,
    required this.path,
  });

  final String name, description, path;
}

class EngineCronJob {
  const EngineCronJob({
    this.id = '',
    required this.name,
    this.workspaceId = 'default',
    this.assistantId = 'default_assistant',
    required this.scheduleExpr,
    required this.prompt,
    this.mode = 'chat',
    this.unattendedPolicy = 'pause_and_notify',
    this.useWorktree = false,
    this.enabled = true,
    this.nextRunMs = 0,
    this.lastRunId,
    this.lastStatus = 'idle',
  });

  final String id, name, workspaceId, assistantId, scheduleExpr, prompt;
  final String mode, unattendedPolicy, lastStatus;
  final bool useWorktree, enabled;
  final int nextRunMs;
  final String? lastRunId;

  Map<String, Object?> toWireMap() => {
    'id': id,
    'name': name,
    'workspace_id': workspaceId,
    'assistant_id': assistantId,
    'schedule_expr': scheduleExpr,
    'prompt': prompt,
    'mode': mode == 'plan' ? 'plan' : 'act',
    'unattended_policy': unattendedPolicy,
    'use_worktree': useWorktree,
    'enabled': enabled,
    'next_run_ms': nextRunMs,
    'last_run_id': lastRunId,
    'last_status': lastStatus,
  };
}

class EngineModelCatalogInfo {
  const EngineModelCatalogInfo({
    this.contextWindow,
    this.maxOutputTokens,
    this.inputPerMtokMicros,
    this.outputPerMtokMicros,
    this.cachedInputPerMtokMicros,
    this.cacheWritePerMtokMicros,
    this.cacheWrite1hPerMtokMicros,
    this.reasoningPerMtokMicros,
    this.reasoning,
    this.supportsTools,
    this.effortLevels = const [],
    this.writesText = true,
    this.writesImages = false,
    this.writesVideo = false,
    this.writesAudio = false,
    this.writesEmbeddings = false,
    this.defaultVoice,
    this.aspectRatios = const [],
    this.resolutions = const [],
    this.durationsS = const <int>[],
    this.readsImages,
    this.readsAudio,
    this.readsVideo,
    this.readsPdf,
  });

  final int? contextWindow, maxOutputTokens, inputPerMtokMicros;
  final int? outputPerMtokMicros, cachedInputPerMtokMicros;
  final int? cacheWritePerMtokMicros, cacheWrite1hPerMtokMicros;
  final int? reasoningPerMtokMicros;
  final bool? reasoning, supportsTools;
  final bool? readsImages, readsAudio, readsVideo, readsPdf;
  final bool writesText, writesImages, writesVideo, writesAudio;
  final bool writesEmbeddings;
  final String? defaultVoice;
  final List<String> effortLevels, aspectRatios, resolutions;
  final List<int> durationsS;

  bool get hasMediaChoices =>
      writesImages ||
      writesVideo ||
      writesAudio ||
      aspectRatios.isNotEmpty ||
      resolutions.isNotEmpty ||
      durationsS.isNotEmpty;

  /// Canonical per-model `outputKind` override for the catalog entry output modalities.
  String get detectedOutputKind {
    if (writesEmbeddings && !writesText) return 'embeddings';
    if (writesText && writesImages) return 'text_image';
    if (writesText && writesAudio) return 'text_audio';
    if (writesText && writesVideo) return 'text_video';
    if (!writesText && writesVideo) return 'video';
    if (!writesText && writesImages) return 'image';
    if (!writesText && writesAudio) return 'audio';
    if (writesText) return 'text';
    return '';
  }

  Map<String, Object?> toWireMap() => <String, Object?>{
    if (contextWindow != null) 'context_window': contextWindow,
    if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
    if (inputPerMtokMicros != null) 'input_per_mtok_micros': inputPerMtokMicros,
    if (outputPerMtokMicros != null)
      'output_per_mtok_micros': outputPerMtokMicros,
    if (cachedInputPerMtokMicros != null)
      'cached_input_per_mtok_micros': cachedInputPerMtokMicros,
    if (cacheWritePerMtokMicros != null)
      'cache_write_per_mtok_micros': cacheWritePerMtokMicros,
    if (cacheWrite1hPerMtokMicros != null)
      'cache_write_1h_per_mtok_micros': cacheWrite1hPerMtokMicros,
    if (reasoningPerMtokMicros != null)
      'reasoning_per_mtok_micros': reasoningPerMtokMicros,
    if (reasoning != null) 'reasoning': reasoning,
    if (supportsTools != null) 'supports_tools': supportsTools,
    if (effortLevels.isNotEmpty) 'effort_levels': effortLevels,
    'writes_text': writesText,
    if (writesImages) 'writes_images': writesImages,
    if (writesVideo) 'writes_video': writesVideo,
    if (writesAudio) 'writes_audio': writesAudio,
    if (writesEmbeddings) 'writes_embeddings': writesEmbeddings,
    if (defaultVoice != null) 'default_voice': defaultVoice,
    if (aspectRatios.isNotEmpty) 'aspect_ratios': aspectRatios,
    if (resolutions.isNotEmpty) 'resolutions': resolutions,
    if (durationsS.isNotEmpty) 'durations_s': durationsS,
    if (readsImages != null) 'reads_images': readsImages,
    if (readsAudio != null) 'reads_audio': readsAudio,
    if (readsVideo != null) 'reads_video': readsVideo,
    if (readsPdf != null) 'reads_pdf': readsPdf,
  };
}

class EngineAttachmentInput {
  const EngineAttachmentInput({
    required this.name,
    required this.mimeType,
    required this.localPath,
  });

  final String name, mimeType, localPath;

  Map<String, Object?> toWireMap() => {
    'name': name,
    'mime_type': mimeType,
    'local_path': localPath,
  };
}

/// One thread with a finished, non-cancelled run newer than its last-viewed revision.
class EngineUnreadDoneEntry {
  const EngineUnreadDoneEntry({
    required this.threadId,
    required this.latestRev,
    required this.lastViewedRev,
    this.hasViewedRev = true,
  });

  final String threadId;
  final int latestRev, lastViewedRev;
  final bool hasViewedRev;
}

/// Lightweight thread counts, token usage, and settled spend.
class EngineThreadSummary {
  const EngineThreadSummary({
    required this.threadId,
    required this.totalNodes,
    required this.userTurns,
    required this.assistantTurns,
    required this.pinnedCount,
    required this.totalInputTokens,
    required this.totalOutputTokens,
    required this.settledCostMicros,
    required this.historyRev,
  });

  final String threadId;
  final int totalNodes, userTurns, assistantTurns, pinnedCount;
  final int totalInputTokens, totalOutputTokens, settledCostMicros, historyRev;
}

/// Compact node entry for tree navigation overlays without full bodies or metadata.
class EngineTreeOutlineNode {
  const EngineTreeOutlineNode({
    required this.id,
    this.parentId,
    required this.role,
    required this.preview,
    required this.createdAtMs,
  });

  final String id, role, preview;
  final String? parentId;
  final int createdAtMs;
}

String normalizeApprovalDecision(String raw) =>
    switch (raw.trim().toLowerCase()) {
      'approve_once' || 'once' || 'allow' => 'approve_once',
      'approve_for_thread' ||
      'thread' ||
      'chat' ||
      'allow_chat' => 'approve_for_thread',
      'stop' => 'stop',
      _ => 'deny',
    };

/// Scoped tool approval RPCs.
abstract interface class EngineSubagentGateway {
  Future<bool> respondToolApprovalScoped({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  });
}

/// FFI RPC implementations for scoped approval, steering, and skill-state methods.
mixin FrbSubagentRpcMixin {
  Future<bool> respondToolApprovalScoped({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  }) => frbRpcBool('respond_tool_approval_scoped', [
    threadId,
    runId,
    callId,
    <String, Object?>{
      'decision': normalizeApprovalDecision(decision),
      'feedback': ?feedback,
      'save_allowlist': saveAllowlist,
    },
  ]);

  Future<EngineSteeringMessage> enqueueSteering({
    required String threadId,
    required String content,
    String lane = 'steer',
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    List<EngineResolvedContextItem> contextItems =
        const <EngineResolvedContextItem>[],
  }) => frbRpcBin('enqueue_steering', decodeSteeringMessageBin, [
    threadId,
    content,
    lane,
    [for (final a in attachments) a.toWireMap()],
    [for (final c in contextItems) c.toWireMap()],
  ]);

  Future<List<EngineSteeringMessage>> listPendingSteering(String id) =>
      frbRpcBin('list_pending_steering', decodeSteeringMessagesBin, [id]);

  Future<void> deleteSteering(String id) => frbRpcJson('delete_steering', [id]);

  Future<EngineSteeringMessage?> promoteSteering(String id) =>
      frbRpcBin('promote_steering', decodeOptSteeringMessageBin, [id]);

  Future<EngineSteeringMessage?> takeSteeringMessage(
    String threadId, {
    String? steeringId,
  }) => frbRpcBin('take_steering_message', decodeOptSteeringMessageBin, [
    threadId,
    steeringId,
  ]);

  Future<List<EngineSkillStateEntry>> listSkillsState({String? threadId}) =>
      frbRpcBin('list_skills_state', decodeSkillStateEntriesBin, [threadId]);

  Future<EngineSkillStateEntry> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => frbRpcBin('set_skill_enabled', decodeSkillStateEntryBin, [
    slug,
    enabled,
    threadId,
  ]);
}

/// Unified skill enablement and runtime state entry (`agentskills.io`).
class EngineSkillStateEntry {
  const EngineSkillStateEntry({
    required this.slug,
    required this.name,
    required this.description,
    required this.source,
    required this.enabledGlobal,
    this.enabledThread,
    required this.effectiveEnabled,
    required this.notSent,
  });

  final String slug, name, description, source;
  final bool enabledGlobal, effectiveEnabled, notSent;
  final bool? enabledThread;
}
