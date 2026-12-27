import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';

typedef _J = Map<String, Object?>;

/// RPC request for the single-transaction `load_thread_snapshot` query.
class EngineThreadSnapshotRequest {
  const EngineThreadSnapshotRequest({
    required this.threadId,
    this.nodeWindowLimit = 80,
    this.selectedChildren = const <String, int>{},
    this.showThinkingCards = true,
    this.showToolCards = true,
    this.isStreaming = false,
    this.includeThreadSummary = false,
    this.includeTreeOutline = false,
    this.searchQuery,
  });

  final String threadId;
  final int nodeWindowLimit;
  final Map<String, int> selectedChildren;
  final bool showThinkingCards, showToolCards, isStreaming;
  final bool includeThreadSummary, includeTreeOutline;
  final String? searchQuery;

  _J toWireMap() => <String, Object?>{
    'thread_id': threadId,
    'node_window_limit': nodeWindowLimit,
    'selected_children': selectedChildren,
    'show_thinking_cards': showThinkingCards,
    'show_tool_cards': showToolCards,
    'is_streaming': isStreaming,
    'include_thread_summary': includeThreadSummary,
    'include_tree_outline': includeTreeOutline,
    if (searchQuery != null && searchQuery!.trim().isNotEmpty)
      'search_query': searchQuery,
  };
}

/// Single-RPC thread switch and post-run refresh payload returned by Rust.
class EngineThreadSnapshot {
  const EngineThreadSnapshot({
    required this.threadId,
    this.nodes = const <EngineNode>[],
    this.hasEarlierNodes = false,
    this.threadSpendMicros,
    this.historyRev = 0,
    this.pendingSteering = const <EngineSteeringMessage>[],
    this.contextStartPin,
    this.checkpoints = const <EngineCheckpoint>[],
    this.draft,
    this.pinnedNodeIds = const <String>[],
    this.pinnedNodes = const <EngineNode>[],
    this.replyPrefill = '',
    this.spendLimitMicros,
    this.excludedNodeIds = const <String>[],
    this.goal,
    this.persistentOverride,
    this.grounding = const <EngineGroundingSource>[],
    this.todos = const <EngineTodoItemRecord>[],
    this.chatFiles = const <EngineChatFile>[],
    this.backgroundTasks = const <EngineBackgroundTask>[],
    this.renderProjection = EngineRenderProjection.empty,
    this.threadSummary,
    this.treeOutline,
    this.searchHits,
  });

  final String threadId;
  final List<EngineNode> nodes;
  final bool hasEarlierNodes;
  final int? threadSpendMicros;
  final int historyRev;
  final List<EngineSteeringMessage> pendingSteering;
  final String? contextStartPin, draft;
  final List<EngineCheckpoint> checkpoints;
  final List<String> pinnedNodeIds;
  final List<EngineNode> pinnedNodes;
  final String replyPrefill;
  final int? spendLimitMicros;
  final List<String> excludedNodeIds;
  final EngineThreadGoal? goal;
  final bool? persistentOverride;
  final List<EngineGroundingSource> grounding;
  final List<EngineTodoItemRecord> todos;
  final List<EngineChatFile> chatFiles;
  final List<EngineBackgroundTask> backgroundTasks;
  final EngineRenderProjection renderProjection;
  final EngineThreadSummary? threadSummary;
  final List<EngineTreeOutlineNode>? treeOutline;
  final List<EngineSearchHit>? searchHits;
}
