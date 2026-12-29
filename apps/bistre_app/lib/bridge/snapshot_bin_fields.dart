import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';

const List<String> _kVaultStates = <String>[
  'unlocked',
  'key_mismatch',
  'corrupt',
  'locked',
];
const List<String> _kTrustPresets = <String>[
  'off',
  'strict',
  'guided_craft',
  'unchained_sandbox',
];
const List<String> _kUnattendedPolicies = <String>[
  'pause_and_notify',
  'deny_tier2_and_continue',
  'sandbox_worktree_auto',
];
const List<String> _kDialects = <String>[
  'openai',
  'google_gemini',
  'anthropic',
  'custom_openai',
];
const List<String> _kSteeringLanes = <String>['follow_up', 'steer'];
const List<String> _kTodoStatuses = <String>[
  'pending',
  'in_progress',
  'completed',
  'cancelled',
  'unknown',
];
const List<String> _kTodoProofKinds = <String>[
  'node',
  'file',
  'command',
  'url',
  'note',
  'unknown',
];
const List<String> _kBgTaskStatuses = <String>[
  'running',
  'completed',
  'failed',
  'killed',
  'interrupted',
];
const List<String> _kGoalStatuses = <String>[
  'active',
  'waiting_tasks',
  'checking',
  'completed',
  'stopped',
];
const List<String> _kRiskTiers = <String>[
  'tier0_read_only',
  'tier1_reversible_edit',
  'tier2_external_side_effect',
  'tier3_blocked',
];

String _normalizeTheme(String raw) => switch (raw) {
  'system' || 'day' || 'sepia' || 'night' || 'pure_black' => raw,
  _ => 'day',
};

String readUnattendedPolicyBin(BinReader r) =>
    r.readTag(_kUnattendedPolicies, 'binary_unattended_policy_tag');

String readRiskTierBin(BinReader r) =>
    r.readTag(_kRiskTiers, 'binary_risk_tier');

EngineHealth readHealthBin(BinReader r) => EngineHealth(
  coreVersion: r.readString(),
  schemaVersion: r.readU32(),
  walModeActive: r.readBool(),
  threadCount: r.readU64(),
  nodeCount: r.readU64(),
  activeRuns: r.readU32(),
  statusKey: r.readString(),
  vaultState: r.readTag(_kVaultStates, 'binary_vault_state_tag'),
  vaultDetail: r.readOptString(),
);

EngineSettings readSettingsBin(BinReader r, {bool tagEnums = true}) =>
    EngineSettings(
      theme: tagEnums ? _normalizeTheme(r.readString()) : r.readString(),
      locale: r.readString(),
      trustPreset: tagEnums
          ? r.readTag(_kTrustPresets, 'binary_trust_preset_tag')
          : r.readString(),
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
      unattendedPolicy: tagEnums ? readUnattendedPolicyBin(r) : r.readString(),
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
      maskWindowTitleAndNotifications: r.readBool(),
      clockFormat: r.readString(),
    );

EngineProvider readProviderBin(BinReader r) => EngineProvider(
  id: r.readString(),
  name: r.readString(),
  dialect: r.readTag(_kDialects, 'binary_dialect_tag'),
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

List<EngineProvider> readProvidersBin(BinReader r) =>
    r.readList(readProviderBin);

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

List<EngineAssistant> readAssistantsBin(BinReader r) =>
    r.readList(readAssistantBin);

EngineSteeringMessage readSteeringMessageBin(BinReader r) =>
    EngineSteeringMessage(
      id: r.readString(),
      threadId: r.readString(),
      runId: r.readOptString(),
      content: r.readString(),
      attachmentsJson: r.readString(),
      status: r.readString(),
      lane: r.readTag(_kSteeringLanes, 'binary_steering_lane_tag'),
      createdAtMs: r.readI64(),
    );

List<EngineSteeringMessage> readSteeringBin(BinReader r) =>
    r.readList(readSteeringMessageBin);

EngineCheckpoint _readCheckpointBin(BinReader r) => EngineCheckpoint(
  id: r.readString(),
  threadId: r.readString(),
  runId: r.readOptString(),
  nodeId: r.readOptString(),
  filePath: r.readString(),
  preHashBlake3: r.readString(),
  postHashBlake3: r.readString(),
  preImageBytes: r.readU64(),
  createdAtMs: r.readI64(),
);

List<EngineCheckpoint> readCheckpointsBin(BinReader r) =>
    r.readList(_readCheckpointBin);

EngineTodoProofLink _readTodoProofLinkBin(BinReader r) => EngineTodoProofLink(
  kind: r.readTag(_kTodoProofKinds, 'binary_todo_proof_kind_tag'),
  target: r.readString(),
  label: r.readOptString(),
);

EngineTodoItemRecord _readTodoItemBin(BinReader r) => EngineTodoItemRecord(
  id: r.readString(),
  threadId: r.readString(),
  title: r.readString(),
  details: r.readString(),
  status: r.readTag(_kTodoStatuses, 'binary_todo_status_tag'),
  priority: r.readU8(),
  position: r.readI64(),
  createdAtNodeId: r.readOptString(),
  completedAtNodeId: r.readOptString(),
  proofLinks: r.readList(_readTodoProofLinkBin),
  createdAtMs: r.readI64(),
  updatedAtMs: r.readI64(),
);

List<EngineTodoItemRecord> readTodosBin(BinReader r) =>
    r.readList(_readTodoItemBin);

EngineBackgroundTask readBackgroundTaskBin(BinReader r) => EngineBackgroundTask(
  id: r.readString(),
  threadId: r.readString(),
  runId: r.readOptString(),
  label: r.readString(),
  command: r.readString(),
  status: r.readTag(_kBgTaskStatuses, 'binary_bg_task_status_tag'),
  isDaemon: r.readBool(),
  exitCode: r.readOptI32(),
  outputTail: r.readString(),
  outputOverflowPath: r.readOptString(),
  startedAtMs: r.readI64(),
  finishedAtMs: r.readOptI64(),
);

List<EngineBackgroundTask> readBackgroundTasksBin(BinReader r) =>
    r.readList(readBackgroundTaskBin);

EngineThreadGoal _readGoalBin(BinReader r) => EngineThreadGoal(
  objective: r.readString(),
  completed: r.readBool(),
  summary: r.readString(),
  verification: r.readString(),
  status: r.readTag(_kGoalStatuses, 'binary_goal_status_tag'),
  checkCount: r.readU32(),
  maxChecks: r.readU32(),
  updatedAtMs: r.readI64(),
);

EngineThreadGoal? readOptGoalBin(BinReader r) => r.readOpt(_readGoalBin);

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

EngineChatFile _readChatFileBin(BinReader r) => EngineChatFile(
  nodeId: r.readString(),
  fromUser: r.readBool(),
  name: r.readString(),
  mimeType: r.readString(),
  sizeBytes: r.readU64(),
  blobRelPath: r.readString(),
  createdAtMs: r.readI64(),
);

List<EngineChatFile> readChatFilesBin(BinReader r) =>
    r.readList(_readChatFileBin);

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
    r.readOpt(readThreadSummaryBin);

EngineSearchHighlightRange readHighlightRangeBin(BinReader r) =>
    (start: r.readU32(), end: r.readU32());

EngineSearchHit _readTaggedSearchHitBin(BinReader r) => EngineSearchHit(
  nodeId: r.readString(),
  threadId: r.readString(),
  threadTitle: r.readString(),
  workspaceId: r.readString(),
  role: readNodeRole(r),
  snippet: r.readString(),
  highlightRanges: r.readList(readHighlightRangeBin),
  createdAtMs: r.readI64(),
);

List<EngineSearchHit> _readTaggedSearchHitsBin(BinReader r) =>
    r.readList(_readTaggedSearchHitBin);

List<EngineSearchHit>? readOptSearchHitsBin(BinReader r) =>
    r.readOpt(_readTaggedSearchHitsBin);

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
