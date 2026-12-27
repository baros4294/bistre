import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';

String _normalizeTheme(String raw) => switch (raw) {
  'system' || 'day' || 'deep_sepia' || 'night' || 'pure_black' => raw,
  _ => 'day',
};

String _readVaultState(BinReader r) => switch (r.readU8()) {
  0 => 'unlocked',
  1 => 'key_mismatch',
  2 => 'corrupt',
  3 => 'locked',
  _ => throw const FormatException('binary_vault_state_tag'),
};

String _readTrustPreset(BinReader r) => switch (r.readU8()) {
  0 => 'off',
  1 => 'strict',
  2 => 'guided_craft',
  3 => 'unchained_sandbox',
  _ => throw const FormatException('binary_trust_preset_tag'),
};

String _readUnattendedPolicy(BinReader r) => switch (r.readU8()) {
  0 => 'pause_and_notify',
  1 => 'deny_tier2_and_continue',
  2 => 'sandbox_worktree_auto',
  _ => throw const FormatException('binary_unattended_policy_tag'),
};

String _readDialect(BinReader r) => switch (r.readU8()) {
  0 => 'openai',
  1 => 'google_gemini',
  2 => 'anthropic',
  3 => 'custom_openai',
  _ => throw const FormatException('binary_dialect_tag'),
};

String _readSteeringLane(BinReader r) => switch (r.readU8()) {
  0 => 'follow_up',
  1 => 'steer',
  _ => throw const FormatException('binary_steering_lane_tag'),
};

String _readTodoStatus(BinReader r) => switch (r.readU8()) {
  0 => 'pending',
  1 => 'in_progress',
  2 => 'completed',
  3 => 'cancelled',
  4 => 'unknown',
  _ => throw const FormatException('binary_todo_status_tag'),
};

String _readTodoProofKind(BinReader r) => switch (r.readU8()) {
  0 => 'node',
  1 => 'file',
  2 => 'command',
  3 => 'url',
  4 => 'note',
  5 => 'unknown',
  _ => throw const FormatException('binary_todo_proof_kind_tag'),
};

String _readBackgroundTaskStatus(BinReader r) => switch (r.readU8()) {
  0 => 'running',
  1 => 'completed',
  2 => 'failed',
  3 => 'killed',
  4 => 'interrupted',
  _ => throw const FormatException('binary_bg_task_status_tag'),
};

String _readGoalStatus(BinReader r) => switch (r.readU8()) {
  0 => 'active',
  1 => 'waiting_tasks',
  2 => 'checking',
  3 => 'completed',
  4 => 'stopped',
  _ => throw const FormatException('binary_goal_status_tag'),
};

EngineHealth readHealthBin(BinReader r) => EngineHealth(
  coreVersion: r.readString(),
  schemaVersion: r.readU32(),
  walModeActive: r.readBool(),
  threadCount: r.readU64(),
  nodeCount: r.readU64(),
  activeRuns: r.readU32(),
  statusKey: r.readString(),
  vaultState: _readVaultState(r),
  vaultDetail: r.readOptString(),
);

EngineSettings readSettingsBin(BinReader r) => EngineSettings(
  theme: _normalizeTheme(r.readString()),
  locale: r.readString(),
  trustPreset: _readTrustPreset(r),
  walletDailyCeilingMicros: r.readOptI64(),
  providerStatelessDefault: r.readBool(),
  fontSizePx: r.readU32(),
  lineHeightBps: r.readU32(),
  readingWidthPx: r.readU32(),
  proseFontFamily: r.readString(),
  proseFontPath: r.readString(),
  monoFontFamily: r.readString(),
  monoFontPath: r.readString(),
  accentPreset: r.readString(),
  customAccentHex: r.readString(),
  sidebarOpen: r.readBool(),
  sendOnEnter: r.readBool(),
  reduceMotionOverride: r.readBool(),
  showTokenMetrics: r.readBool(),
  activeProviderId: r.readString(),
  activeModelId: r.readString(),
  otaFeedUrl: r.readString(),
  otaChannel: r.readString(),
  otaAutoCheck: r.readBool(),
  windowBoundsJson: r.readString(),
  customShortcutsJson: r.readString(),
  keepAwakeWhileRunning: r.readBool(),
  windowsKeepAwakeOnBattery: r.readBool(),
  daemonKeepAliveWhenActive: r.readBool(),
  unattendedPolicy: _readUnattendedPolicy(r),
  reasoningEffort: r.readString(),
  termuxBridgeEnabled: r.readBool(),
  codeWrapMode: r.readString(),
  pricingAutoRefresh: r.readBool(),
  userDisplayName: r.readString(),
  autoCompactAtPercent: r.readU8(),
  persistentMode: r.readBool(),
  userAvatarPath: r.readString(),
  androidKeepReady: r.readBool(),
  disabledThinkingLevels: r.readStrings(),
  promptPresetsJson: r.readString(),
  maskWindowTitleAndNotifications: r.readBool(),
);

EngineProvider readProviderBin(BinReader r) => EngineProvider(
  id: r.readString(),
  name: r.readString(),
  dialect: _readDialect(r),
  baseUrl: r.readString(),
  defaultModel: r.readString(),
  keyHint: r.readString(),
  hasApiKey: r.readBool(),
  isEnabled: r.readBool(),
  isBuiltin: r.readBool(),
  useServerStateCache: r.readBool(),
  iconSlug: r.readString(),
  customIconPath: r.readString(),
  createdAtMs: r.readI64(),
  updatedAtMs: r.readI64(),
  isLocal: r.readBool(),
  requiresApiKey: r.readBool(),
);

List<EngineProvider> readProvidersBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineProvider>[];
  return List<EngineProvider>.generate(
    n,
    (_) => readProviderBin(r),
    growable: false,
  );
}

EngineAssistant readAssistantBin(BinReader r) => EngineAssistant(
  id: r.readString(),
  name: r.readString(),
  roleSubtitle: r.readString(),
  systemPrompt: r.readString(),
  defaultMode: readThreadMode(r),
  badgeCode: r.readString(),
  iconSlug: r.readString(),
  defaultProviderId: r.readString(),
  defaultModelId: r.readString(),
  temperatureMilli: r.readOptU32(),
  maxOutputTokens: r.readOptU32(),
  topPMilli: r.readOptU32(),
  isBuiltin: r.readBool(),
  createdAtMs: r.readI64(),
);

List<EngineAssistant> readAssistantsBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineAssistant>[];
  return List<EngineAssistant>.generate(
    n,
    (_) => readAssistantBin(r),
    growable: false,
  );
}

EngineSteeringMessage readSteeringMessageBin(BinReader r) =>
    EngineSteeringMessage(
      id: r.readString(),
      threadId: r.readString(),
      runId: r.readOptString(),
      content: r.readString(),
      attachmentsJson: r.readString(),
      status: r.readString(),
      lane: _readSteeringLane(r),
      createdAtMs: r.readI64(),
    );

List<EngineSteeringMessage> readSteeringBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineSteeringMessage>[];
  return List<EngineSteeringMessage>.generate(
    n,
    (_) => readSteeringMessageBin(r),
    growable: false,
  );
}

List<EngineCheckpoint> readCheckpointsBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineCheckpoint>[];
  return List<EngineCheckpoint>.generate(n, (_) {
    final id = r.readString();
    final threadId = r.readString();
    final runId = r.readOptString();
    final nodeId = r.readOptString();
    final filePath = r.readString();
    final preHash = r.readString();
    final postHash = r.readString();
    final preImageBytes = r.readU64();
    final createdAtMs = r.readI64();
    return EngineCheckpoint(
      id: id,
      threadId: threadId,
      runId: runId,
      nodeId: nodeId,
      filePath: filePath,
      preHashBlake3: preHash,
      postHashBlake3: postHash,
      preImageBytes: preImageBytes,
      createdAtMs: createdAtMs,
    );
  }, growable: false);
}

List<EngineTodoItemRecord> readTodosBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineTodoItemRecord>[];
  return List<EngineTodoItemRecord>.generate(n, (_) {
    final id = r.readString();
    final threadId = r.readString();
    final title = r.readString();
    final details = r.readString();
    final status = _readTodoStatus(r);
    final priority = r.readU8();
    final position = r.readI64();
    final createdAtNodeId = r.readOptString();
    final completedAtNodeId = r.readOptString();
    final proofLen = r.readLen();
    final proofLinks = proofLen == 0
        ? const <EngineTodoProofLink>[]
        : List<EngineTodoProofLink>.generate(
            proofLen,
            (_) => EngineTodoProofLink(
              kind: _readTodoProofKind(r),
              target: r.readString(),
              label: r.readOptString(),
            ),
            growable: false,
          );
    return EngineTodoItemRecord(
      id: id,
      threadId: threadId,
      title: title,
      details: details,
      status: status,
      priority: priority,
      position: position,
      createdAtNodeId: createdAtNodeId,
      completedAtNodeId: completedAtNodeId,
      proofLinks: proofLinks,
      createdAtMs: r.readI64(),
      updatedAtMs: r.readI64(),
    );
  }, growable: false);
}

EngineBackgroundTask readBackgroundTaskBin(BinReader r) => EngineBackgroundTask(
  id: r.readString(),
  threadId: r.readString(),
  runId: r.readOptString(),
  label: r.readString(),
  command: r.readString(),
  status: _readBackgroundTaskStatus(r),
  isDaemon: r.readBool(),
  exitCode: r.readOptI32(),
  outputTail: r.readString(),
  outputOverflowPath: r.readOptString(),
  startedAtMs: r.readI64(),
  finishedAtMs: r.readOptI64(),
);

List<EngineBackgroundTask> readBackgroundTasksBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineBackgroundTask>[];
  return List<EngineBackgroundTask>.generate(
    n,
    (_) => readBackgroundTaskBin(r),
    growable: false,
  );
}

EngineThreadGoal? readOptGoalBin(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => EngineThreadGoal(
    objective: r.readString(),
    completed: r.readBool(),
    summary: r.readString(),
    verification: r.readString(),
    status: _readGoalStatus(r),
    checkCount: r.readU32(),
    maxChecks: r.readU32(),
    updatedAtMs: r.readI64(),
  ),
  _ => throw const FormatException('binary_opt_goal_tag'),
};

List<EngineGroundingSource> readGroundingBin(BinReader r) {
  final groupCount = r.readLen();
  if (groupCount == 0) return const <EngineGroundingSource>[];
  final out = <EngineGroundingSource>[];
  for (var i = 0; i < groupCount; i++) {
    final nodeId = r.readString();
    final srcCount = r.readLen();
    for (var j = 0; j < srcCount; j++) {
      out.add(
        EngineGroundingSource(
          nodeId: nodeId,
          url: r.readString(),
          title: r.readString(),
          citedText: r.readOptString(),
        ),
      );
    }
  }
  return out;
}

List<EngineChatFile> readChatFilesBin(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineChatFile>[];
  return List<EngineChatFile>.generate(
    n,
    (_) => EngineChatFile(
      nodeId: r.readString(),
      fromUser: r.readBool(),
      name: r.readString(),
      mimeType: r.readString(),
      sizeBytes: r.readU64(),
      blobRelPath: r.readString(),
      createdAtMs: r.readI64(),
    ),
    growable: false,
  );
}

EngineThreadSummary readThreadSummaryBin(BinReader r) => EngineThreadSummary(
  threadId: r.readString(),
  totalNodes: r.readU64(),
  userTurns: r.readU64(),
  assistantTurns: r.readU64(),
  pinnedCount: r.readU64(),
  totalInputTokens: r.readU64(),
  totalOutputTokens: r.readU64(),
  settledCostMicros: r.readI64(),
  historyRev: r.readI64(),
);

EngineThreadSummary? readOptThreadSummaryBin(BinReader r) =>
    switch (r.readU8()) {
      0 => null,
      1 => readThreadSummaryBin(r),
      _ => throw const FormatException('binary_opt_summary_tag'),
    };

List<EngineSearchHighlightRange> _readHighlightRanges(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineSearchHighlightRange>[];
  return List<EngineSearchHighlightRange>.generate(
    n,
    (_) => (start: r.readU32(), end: r.readU32()),
    growable: false,
  );
}

List<EngineSearchHit>? readOptSearchHitsBin(BinReader r) =>
    switch (r.readU8()) {
      0 => null,
      1 => () {
        final n = r.readLen();
        if (n == 0) return const <EngineSearchHit>[];
        return List<EngineSearchHit>.generate(
          n,
          (_) => EngineSearchHit(
            nodeId: r.readString(),
            threadId: r.readString(),
            threadTitle: r.readString(),
            workspaceId: r.readString(),
            role: readNodeRole(r),
            snippet: r.readString(),
            highlightRanges: _readHighlightRanges(r),
            createdAtMs: r.readI64(),
          ),
          growable: false,
        );
      }(),
      _ => throw const FormatException('binary_opt_search_hits_tag'),
    };

DefaultModelsConfig readDefaultModelsBin(BinReader r) => DefaultModelsConfig(
  globalProviderId: r.readString(),
  globalModelId: r.readString(),
  titleFollowGlobal: r.readBool(),
  titleProviderId: r.readString(),
  titleModelId: r.readString(),
  titlePromptTemplate: r.readString(),
  summaryFollowGlobal: r.readBool(),
  summaryProviderId: r.readString(),
  summaryModelId: r.readString(),
  translationFollowGlobal: r.readBool(),
  translationProviderId: r.readString(),
  translationModelId: r.readString(),
  translationTargetLanguage: r.readString(),
  speechProviderId: r.readString(),
  speechModelId: r.readString(),
  sttProviderId: r.readString(),
  sttModelId: r.readString(),
);
