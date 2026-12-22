import 'engine_settings_record.dart';

export 'engine_context_records.dart';
export 'engine_rewind_records.dart';
export 'engine_subagent_records.dart';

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

  EngineCheckpoint.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      threadId = jsonStr(m, 'thread_id'),
      filePath = jsonStr(m, 'file_path'),
      preHashBlake3 = jsonStr(m, 'before_blake3'),
      postHashBlake3 = jsonStr(m, 'after_blake3'),
      createdAtMs = jsonInt(m, 'created_at_ms'),
      preImageBytes = jsonInt(m, 'pre_image_bytes'),
      runId = m['run_id'] as String?,
      nodeId = m['node_id'] as String?;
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

  Map<String, Object?> toJson() => {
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

  static EngineMcpServerConfig fromJson(Map<String, Object?> m) {
    final rawEnv = m['env'];
    final parsedEnv = <String, String>{
      if (rawEnv is Map<Object?, Object?>)
        for (final entry in rawEnv.entries)
          if (entry.key is String && entry.value is String)
            entry.key! as String: entry.value! as String,
    };
    return EngineMcpServerConfig(
      id: jsonStr(m, 'id'),
      name: jsonStr(m, 'name'),
      transport: jsonStr(m, 'transport', 'http'),
      command: jsonStr(m, 'command'),
      args: jsonStrList(m, 'args'),
      url: jsonStr(m, 'url'),
      enabled: jsonBool(m, 'enabled', true),
      env: parsedEnv,
      envSecretKeys: jsonStrList(m, 'env_secret_keys'),
      authMode: jsonStr(m, 'auth_mode', 'bearer'),
    );
  }
}

class EngineMcpRegistryPage {
  const EngineMcpRegistryPage({required this.entries, this.nextCursor});

  final List<EngineMcpRegistryEntry> entries;
  final String? nextCursor;

  EngineMcpRegistryPage.fromJson(Map<String, Object?> m)
    : entries = jsonMapList(m['entries'], EngineMcpRegistryEntry.fromJson),
      nextCursor = m['next_cursor'] as String?;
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

  EngineMcpRegistryEntry.fromJson(Map<String, Object?> m)
    : name = m['name']! as String,
      description = m['description']! as String,
      version = m['version']! as String,
      server = EngineMcpServerConfig.fromJson(
        m['server']! as Map<String, Object?>,
      );
}

class EngineMcpDiscoveryReport {
  const EngineMcpDiscoveryReport({
    required this.negotiatedProtocol,
    this.toolNames = const [],
  });

  final String negotiatedProtocol;
  final List<String> toolNames;

  static EngineMcpDiscoveryReport fromJson(Map<String, Object?> m) {
    final rawTools = m['tools'];
    return EngineMcpDiscoveryReport(
      negotiatedProtocol: jsonStr(m, 'negotiated_protocol'),
      toolNames: <String>[
        if (rawTools is List<Object?>)
          for (final item in rawTools)
            if (item is Map<String, Object?> && item['name'] is String)
              item['name']! as String,
      ],
    );
  }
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

  EngineMemoryEntry.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      scope = jsonStr(m, 'scope'),
      scopeId = jsonStr(m, 'scope_id'),
      key = jsonStr(m, 'key'),
      content = jsonStr(m, 'content'),
      pinned = jsonBool(m, 'pinned'),
      updatedAtMs = jsonInt(m, 'updated_at_ms');
}

class EngineSkillIndex {
  const EngineSkillIndex({
    required this.name,
    required this.description,
    required this.path,
  });

  final String name, description, path;

  EngineSkillIndex.fromJson(Map<String, Object?> m)
    : name = jsonStr(m, 'name'),
      description = jsonStr(m, 'description'),
      path = jsonStr(m, 'path');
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

  Map<String, Object?> toJson() => {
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

  EngineCronJob.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      name = jsonStr(m, 'name'),
      workspaceId = jsonStr(m, 'workspace_id', 'default'),
      assistantId = jsonStr(m, 'assistant_id', 'default_assistant'),
      scheduleExpr = jsonStr(m, 'schedule_expr'),
      prompt = jsonStr(m, 'prompt'),
      mode = jsonStr(m, 'mode', 'act'),
      unattendedPolicy = jsonStr(m, 'unattended_policy', 'pause_and_notify'),
      useWorktree = jsonBool(m, 'use_worktree'),
      enabled = jsonBool(m, 'enabled', true),
      nextRunMs = jsonInt(m, 'next_run_ms'),
      lastRunId = m['last_run_id'] as String?,
      lastStatus = jsonStr(m, 'last_status', 'idle');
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
    this.reasoning,
    this.effortLevels = const [],
    this.writesText = true,
    this.writesImages = false,
    this.writesVideo = false,
    this.writesAudio = false,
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
  final bool? reasoning, readsImages, readsAudio, readsVideo, readsPdf;
  final bool writesText, writesImages, writesVideo, writesAudio;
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

  static EngineModelCatalogInfo fromJson(Map<String, Object?> m) {
    final rawDur = m['durations_s'];
    return EngineModelCatalogInfo(
      contextWindow: jsonOptInt(m, 'context_window'),
      maxOutputTokens: jsonOptInt(m, 'max_output_tokens'),
      inputPerMtokMicros: jsonOptInt(m, 'input_per_mtok_micros'),
      outputPerMtokMicros: jsonOptInt(m, 'output_per_mtok_micros'),
      cachedInputPerMtokMicros: jsonOptInt(m, 'cached_input_per_mtok_micros'),
      cacheWritePerMtokMicros: jsonOptInt(m, 'cache_write_per_mtok_micros'),
      cacheWrite1hPerMtokMicros: jsonOptInt(
        m,
        'cache_write_1h_per_mtok_micros',
      ),
      reasoning: m['reasoning'] as bool?,
      effortLevels: jsonStrList(m, 'effort_levels'),
      writesText: jsonBool(m, 'writes_text', true),
      writesImages: jsonBool(m, 'writes_images'),
      writesVideo: jsonBool(m, 'writes_video'),
      writesAudio: jsonBool(m, 'writes_audio'),
      defaultVoice: m['default_voice'] as String?,
      aspectRatios: jsonStrList(m, 'aspect_ratios'),
      resolutions: jsonStrList(m, 'resolutions'),
      durationsS: [
        if (rawDur is List<Object?>)
          for (final n in rawDur)
            if (n is num) n.toInt(),
      ],
      readsImages: m['reads_images'] as bool?,
      readsAudio: m['reads_audio'] as bool?,
      readsVideo: m['reads_video'] as bool?,
      readsPdf: m['reads_pdf'] as bool?,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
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
    if (reasoning != null) 'reasoning': reasoning,
    if (effortLevels.isNotEmpty) 'effort_levels': effortLevels,
    'writes_text': writesText,
    if (writesImages) 'writes_images': writesImages,
    if (writesVideo) 'writes_video': writesVideo,
    if (writesAudio) 'writes_audio': writesAudio,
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

  Map<String, Object?> toJson() => {
    'name': name,
    'mime_type': mimeType,
    'local_path': localPath,
  };
}

enum EngineSpendPurpose { chat, helper, title, summary, translation, voice }

class EnginePurposeUsage {
  const EnginePurposeUsage({
    required this.purpose,
    required this.requests,
    required this.costMicros,
    this.inputTokens = 0,
    this.outputTokens = 0,
  });

  final EngineSpendPurpose purpose;
  final int requests, costMicros, inputTokens, outputTokens;

  int get totalTokens => inputTokens + outputTokens;

  static EnginePurposeUsage fromJson(Map<String, Object?> m) {
    final p = switch (jsonStr(m, 'purpose')) {
      'helper' => EngineSpendPurpose.helper,
      'title' => EngineSpendPurpose.title,
      'summary' => EngineSpendPurpose.summary,
      'translation' => EngineSpendPurpose.translation,
      'voice' => EngineSpendPurpose.voice,
      _ => EngineSpendPurpose.chat,
    };
    return EnginePurposeUsage(
      purpose: p,
      requests: jsonInt(m, 'requests'),
      costMicros: jsonInt(m, 'cost'),
      inputTokens: jsonInt(m, 'input_tokens'),
      outputTokens: jsonInt(m, 'output_tokens'),
    );
  }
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

  EngineUnreadDoneEntry.fromJson(Map<String, Object?> m)
    : threadId = jsonStr(m, 'thread_id'),
      latestRev = jsonInt(m, 'latest_rev'),
      lastViewedRev = jsonInt(m, 'last_viewed_rev'),
      hasViewedRev = jsonBool(m, 'has_viewed_rev');
}

/// Lightweight thread counts, token usage, and settled spend (`A-076`).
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

  EngineThreadSummary.fromJson(Map<String, Object?> m)
    : threadId = jsonStr(m, 'thread_id'),
      totalNodes = jsonInt(m, 'total_nodes'),
      userTurns = jsonInt(m, 'user_turns'),
      assistantTurns = jsonInt(m, 'assistant_turns'),
      pinnedCount = jsonInt(m, 'pinned_count'),
      totalInputTokens = jsonInt(m, 'total_input_tokens'),
      totalOutputTokens = jsonInt(m, 'total_output_tokens'),
      settledCostMicros = jsonInt(m, 'settled_cost_micros'),
      historyRev = jsonInt(m, 'history_rev');
}

/// Compact node entry for tree navigation overlays without full bodies or metadata (`A-076`).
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

  EngineTreeOutlineNode.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      parentId = m['parent_id'] as String?,
      role = jsonStr(m, 'role', 'user'),
      preview = jsonStr(m, 'preview'),
      createdAtMs = jsonInt(m, 'created_at_ms');
}
