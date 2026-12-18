import 'engine_settings_record.dart';

export 'engine_context_records.dart';

class EngineCheckpoint {
  const EngineCheckpoint({
    required this.id,
    required this.threadId,
    required this.filePath,
    required this.preHashBlake3,
    required this.postHashBlake3,
    required this.createdAtMs,
  });

  final String id, threadId, filePath, preHashBlake3, postHashBlake3;
  final int createdAtMs;

  static EngineCheckpoint fromJson(Map<String, Object?> m) => EngineCheckpoint(
    id: jsonStr(m, 'id'),
    threadId: jsonStr(m, 'thread_id'),
    filePath: jsonStr(m, 'file_path'),
    preHashBlake3: jsonStr(m, 'before_blake3'),
    postHashBlake3: jsonStr(m, 'after_blake3'),
    createdAtMs: jsonInt(m, 'created_at_ms'),
  );
}

class EngineMcpServerConfig {
  const EngineMcpServerConfig({
    required this.id,
    required this.name,
    required this.transport,
    this.command = '',
    this.args = const <String>[],
    this.url = '',
    this.enabled = true,
  });

  final String id, name, transport, command, url;
  final List<String> args;
  final bool enabled;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'transport': transport,
    'command': command,
    'args': args,
    'url': url,
    'enabled': enabled,
  };

  static EngineMcpServerConfig fromJson(Map<String, Object?> m) =>
      EngineMcpServerConfig(
        id: jsonStr(m, 'id'),
        name: jsonStr(m, 'name'),
        transport: jsonStr(m, 'transport', 'http'),
        command: jsonStr(m, 'command'),
        args: jsonStrList(m, 'args'),
        url: jsonStr(m, 'url'),
        enabled: jsonBool(m, 'enabled', true),
      );
}

class EngineMcpRegistryPage {
  const EngineMcpRegistryPage({required this.entries, this.nextCursor});

  final List<EngineMcpRegistryEntry> entries;
  final String? nextCursor;

  static EngineMcpRegistryPage fromJson(Map<String, Object?> m) =>
      EngineMcpRegistryPage(
        entries: <EngineMcpRegistryEntry>[
          for (final e in m['entries']! as List<Object?>)
            EngineMcpRegistryEntry.fromJson(e! as Map<String, Object?>),
        ],
        nextCursor: m['next_cursor'] as String?,
      );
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

  static EngineMcpRegistryEntry fromJson(Map<String, Object?> m) =>
      EngineMcpRegistryEntry(
        name: m['name']! as String,
        description: m['description']! as String,
        version: m['version']! as String,
        server: EngineMcpServerConfig.fromJson(
          m['server']! as Map<String, Object?>,
        ),
      );
}

class EngineMcpDiscoveryReport {
  const EngineMcpDiscoveryReport({
    required this.negotiatedProtocol,
    this.toolNames = const <String>[],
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

  static EngineMemoryEntry fromJson(Map<String, Object?> m) =>
      EngineMemoryEntry(
        id: jsonStr(m, 'id'),
        scope: jsonStr(m, 'scope'),
        scopeId: jsonStr(m, 'scope_id'),
        key: jsonStr(m, 'key'),
        content: jsonStr(m, 'content'),
        pinned: jsonBool(m, 'pinned'),
        updatedAtMs: jsonInt(m, 'updated_at_ms'),
      );
}

class EngineSkillIndex {
  const EngineSkillIndex({
    required this.name,
    required this.description,
    required this.path,
  });

  final String name, description, path;

  static EngineSkillIndex fromJson(Map<String, Object?> m) => EngineSkillIndex(
    name: jsonStr(m, 'name'),
    description: jsonStr(m, 'description'),
    path: jsonStr(m, 'path'),
  );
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

  Map<String, Object?> toJson() => <String, Object?>{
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

  static EngineCronJob fromJson(Map<String, Object?> m) => EngineCronJob(
    id: jsonStr(m, 'id'),
    name: jsonStr(m, 'name'),
    workspaceId: jsonStr(m, 'workspace_id', 'default'),
    assistantId: jsonStr(m, 'assistant_id', 'default_assistant'),
    scheduleExpr: jsonStr(m, 'schedule_expr'),
    prompt: jsonStr(m, 'prompt'),
    mode: jsonStr(m, 'mode', 'act'),
    unattendedPolicy: jsonStr(m, 'unattended_policy', 'pause_and_notify'),
    useWorktree: jsonBool(m, 'use_worktree'),
    enabled: jsonBool(m, 'enabled', true),
    nextRunMs: jsonInt(m, 'next_run_ms'),
    lastRunId: m['last_run_id'] as String?,
    lastStatus: jsonStr(m, 'last_status', 'idle'),
  );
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
    this.effortLevels = const <String>[],
    this.writesText = true,
    this.writesImages = false,
    this.writesVideo = false,
    this.writesAudio = false,
    this.defaultVoice,
    this.aspectRatios = const <String>[],
    this.resolutions = const <String>[],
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
      durationsS: rawDur is List<Object?>
          ? rawDur
                .whereType<num>()
                .map((n) => n.toInt())
                .toList(growable: false)
          : const <int>[],
      readsImages: m['reads_images'] as bool?,
      readsAudio: m['reads_audio'] as bool?,
      readsVideo: m['reads_video'] as bool?,
      readsPdf: m['reads_pdf'] as bool?,
    );
  }
}

class EngineAttachmentInput {
  const EngineAttachmentInput({
    required this.name,
    required this.mimeType,
    required this.localPath,
  });

  final String name, mimeType, localPath;

  Map<String, Object?> toJson() => <String, Object?>{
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
  });

  final EngineSpendPurpose purpose;
  final int requests, costMicros;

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
    );
  }
}
