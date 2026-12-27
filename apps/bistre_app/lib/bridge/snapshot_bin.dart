import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';
import 'engine_settings_projection.dart';
import 'engine_thread_snapshot.dart';
import 'history_bin.dart';
import 'snapshot_bin_fields.dart';

const int kSnapshotBinVersion = 4;

/// Decodes a binary `boot_snapshot` payload produced by Rust `encode_boot_snapshot_ui`.
EngineBootSnapshot decodeBootSnapshotBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(kSnapshotBinVersion);
  final health = readHealthBin(r);
  final settings = readSettingsBin(r);
  final providers = readProvidersBin(r);
  final assistants = readAssistantsBin(r);
  final threads = readThreadSummaries(r);
  final uiPrefs = readUiPrefsBin(r);
  final uiSidebarTab = r.readOptString();
  final defaultModels = readDefaultModelsBin(r);
  final activeThreadId = r.readOptString();
  final activeHasEarlierNodes = r.readBool();
  final activeThreadSpendMicros = r.readOptI64();
  final activePendingSteering = readSteeringBin(r);
  final activeContextStartPin = r.readOptString();
  final activeCheckpoints = readCheckpointsBin(r);
  final activeDraft = r.readOptString();
  final EngineRenderProjection? activeRenderProjection;
  final List<EngineNode> activeNodes;
  switch (r.readU8()) {
    case 0:
      activeRenderProjection = null;
      activeNodes = readProjectedNodes(r);
    case 1:
      activeRenderProjection = EngineRenderProjection.fromBin(r.readBytes());
      activeNodes = const <EngineNode>[];
    default:
      throw const FormatException('binary_opt_render_tag');
  }
  final activeHistoryRev = r.readI64();
  final activePinnedNodeIds = r.readStrings();
  final activePinnedNodes = readProjectedNodes(r);
  final activeReplyPrefill = r.readOptString();
  final activeSpendLimitMicros = r.readOptI64();
  final activeExcludedNodeIds = r.readStrings();
  final activePersistentOverride = r.readOptBool();
  final activeTodos = readTodosBin(r);
  final activeBackgroundTasks = readBackgroundTasksBin(r);
  final activeGoal = readOptGoalBin(r);
  final eventCursor = r.readI64();
  r.finish();
  return EngineBootSnapshot(
    health: health,
    settings: settings,
    providers: providers,
    assistants: assistants,
    threads: threads,
    uiPrefs: uiPrefs,
    uiSidebarTab: uiSidebarTab,
    defaultModels: defaultModels,
    activeThreadId: activeThreadId,
    activeNodes: activeNodes,
    activeHasEarlierNodes: activeHasEarlierNodes,
    activeThreadSpendMicros: activeThreadSpendMicros,
    activePendingSteering: activePendingSteering,
    activeContextStartPin: activeContextStartPin,
    activeCheckpoints: activeCheckpoints,
    activeDraft: activeDraft,
    activeRenderProjection: activeRenderProjection,
    activeHistoryRev: activeHistoryRev,
    activePinnedNodeIds: activePinnedNodeIds,
    activePinnedNodes: activePinnedNodes,
    activeReplyPrefill: activeReplyPrefill,
    activeSpendLimitMicros: activeSpendLimitMicros,
    activeExcludedNodeIds: activeExcludedNodeIds,
    activePersistentOverride: activePersistentOverride,
    activeTodos: activeTodos,
    activeBackgroundTasks: activeBackgroundTasks,
    activeGoal: activeGoal,
    eventCursor: eventCursor,
  );
}

/// Decodes a binary `load_thread_snapshot` payload produced by Rust `encode_thread_snapshot_ui`.
EngineThreadSnapshot decodeThreadSnapshotBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(kSnapshotBinVersion);
  final threadId = r.readString();
  final hasEarlierNodes = r.readBool();
  final threadSpendMicros = r.readOptI64();
  final historyRev = r.readI64();
  final pendingSteering = readSteeringBin(r);
  final contextStartPin = r.readOptString();
  final checkpoints = readCheckpointsBin(r);
  final draft = r.readOptString();
  final pinnedNodeIds = r.readStrings();
  final pinnedNodes = readProjectedNodes(r);
  final replyPrefill = r.readString();
  final spendLimitMicros = r.readOptI64();
  final excludedNodeIds = r.readStrings();
  final goal = readOptGoalBin(r);
  final persistentOverride = r.readOptBool();
  final grounding = readGroundingBin(r);
  final todos = readTodosBin(r);
  final chatFiles = readChatFilesBin(r);
  final backgroundTasks = readBackgroundTasksBin(r);
  final renderProjection = EngineRenderProjection.fromBin(r.readBytes());
  final threadSummary = readOptThreadSummaryBin(r);
  final treeOutline = switch (r.readU8()) {
    0 => null,
    1 => readTreeOutline(r),
    _ => throw const FormatException('binary_opt_outline_tag'),
  };
  final searchHits = readOptSearchHitsBin(r);
  r.finish();
  return EngineThreadSnapshot(
    threadId: threadId,
    hasEarlierNodes: hasEarlierNodes,
    threadSpendMicros: threadSpendMicros,
    historyRev: historyRev,
    pendingSteering: pendingSteering,
    contextStartPin: contextStartPin,
    checkpoints: checkpoints,
    draft: draft,
    pinnedNodeIds: pinnedNodeIds,
    pinnedNodes: pinnedNodes,
    replyPrefill: replyPrefill,
    spendLimitMicros: spendLimitMicros,
    excludedNodeIds: excludedNodeIds,
    goal: goal,
    persistentOverride: persistentOverride,
    grounding: grounding,
    todos: todos,
    chatFiles: chatFiles,
    backgroundTasks: backgroundTasks,
    renderProjection: renderProjection,
    threadSummary: threadSummary,
    treeOutline: treeOutline,
    searchHits: searchHits,
  );
}
