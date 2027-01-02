import 'dart:typed_data' show Uint8List;

import 'bin_reader.dart';
import 'engine_records.dart';
import 'engine_usage.dart';
import 'history_bin.dart'
    show readContextChipsBin, readProjectedAttachments, readProjectedNodes;

part 'engine_render_projection_bin.dart';

const int _kRenderBinVersion = 1;

typedef _J = Map<String, Object?>;

/// RPC request for `get_thread_render_projection`.
class EngineRenderProjectionRequest {
  const EngineRenderProjectionRequest({
    required this.threadId,
    this.selectedChildren = const <String, int>{},
    this.showThinkingCards = true,
    this.showToolCards = true,
    this.isStreaming = false,
    this.beforeNodeId,
    this.fromNodeId,
    this.limit,
  });

  final String threadId;
  final Map<String, int> selectedChildren;
  final bool showThinkingCards, showToolCards, isStreaming;
  final String? beforeNodeId, fromNodeId;
  final int? limit;

  _J toWireMap() => <String, Object?>{
    'thread_id': threadId,
    'selected_children': selectedChildren,
    'show_thinking_cards': showThinkingCards,
    'show_tool_cards': showToolCards,
    'is_streaming': isStreaming,
    if (beforeNodeId != null) 'before_node_id': beforeNodeId,
    if (fromNodeId != null) 'from_node_id': fromNodeId,
    if (limit != null) 'limit': limit,
  };
}

/// Presentation flags projected by Rust for one flat transcript row.
class EngineRenderRowStyle {
  const EngineRenderRowStyle({
    this.isExcluded = false,
    this.isPinnedContextStart = false,
    this.isPinnedReply = false,
    this.isIncomplete = false,
    this.isTruncated = false,
    this.showBottomDivider = false,
    this.canAct = false,
  });

  final bool isExcluded, isPinnedContextStart, isPinnedReply;
  final bool isIncomplete, isTruncated, showBottomDivider, canAct;
}

/// One interleaved thinking or committed tool step projected by Rust.
class EngineRenderStep {
  const EngineRenderStep({
    required this.id,
    required this.kind,
    required this.index,
    this.toolName = '',
    this.summary = '',
    this.status = 'completed',
    this.text = '',
    this.argumentsJson = '',
    this.riskTier = 'tier0_read_only',
    this.diffText,
    this.checkpointId,
    this.durationMs = 0,
    this.hasSignature = false,
    this.attachments = const <EngineNodeAttachment>[],
  });

  final String id, kind, toolName, summary, status, text;
  final String argumentsJson, riskTier;
  final int index, durationMs;
  final String? diffText, checkpointId;
  final bool hasSignature;
  final List<EngineNodeAttachment> attachments;
}

/// Grouped assistant turn metadata projected by Rust.
class EngineRenderTurn {
  const EngineRenderTurn({
    this.steps = const <EngineRenderStep>[],
    this.totalDurationMs = 0,
    this.toolCount = 0,
    this.hasSignature = false,
    this.turnUsage,
  });

  final List<EngineRenderStep> steps;
  final int totalDurationMs, toolCount;
  final bool hasSignature;
  final TurnUsageSummary? turnUsage;

  bool get hasSteps => steps.isNotEmpty;
}

/// Folded-branch summary banner projected from Stage 2 DAG `BranchFold` nodes.
class EngineRenderBranchFold {
  const EngineRenderBranchFold({
    this.foldedBranchHead,
    required this.foldedCount,
    required this.summary,
  });

  final String? foldedBranchHead;
  final int foldedCount;
  final String summary;
}

/// Sibling branch pager metadata projected by Rust for one transcript row.
class EngineRenderBranchPager {
  const EngineRenderBranchPager({
    required this.parentKey,
    required this.index,
    required this.total,
    this.siblingIds = const <String>[],
  });

  final String parentKey;
  final int index, total;
  final List<String> siblingIds;
}

/// One flat, stable-keyed transcript row projected by Rust.
class EngineRenderRow {
  EngineRenderRow({
    required this.key,
    String? slotKey,
    required this.kind,
    this.nodeId,
    this.parentId,
    this.nodeIndex,
    this.coveredNodeIds = const <String>[],
    this.role = 'user',
    this.createdAtMs = 0,
    this.title,
    this.body = '',
    this.contextChips = const <EngineContextChip>[],
    this.attachments = const <EngineNodeAttachment>[],
    this.providerMetaJson,
    this.actions = const <String>[],
    this.style = const EngineRenderRowStyle(),
    this.branchPager,
    this.turn,
    this.askQuestion,
    this.askOptions = const <String>[],
    this.planTitle,
    this.planSummary,
    this.branchFold,
    Uint8List? displayFrameBin,
    this.contentHash = 0,
  }) : slotKey = slotKey ?? key,
       _displayFrameBin = displayFrameBin;

  final String key, slotKey, kind, role, body;
  String get id => key;
  final String? nodeId, parentId, title, providerMetaJson;
  final String? askQuestion, planTitle, planSummary;
  final int? nodeIndex;
  final int createdAtMs, contentHash;
  final List<String> coveredNodeIds, askOptions, actions;
  final List<EngineContextChip> contextChips;
  final List<EngineNodeAttachment> attachments;
  final EngineRenderRowStyle style;
  final EngineRenderBranchPager? branchPager;
  final EngineRenderTurn? turn;
  final EngineRenderBranchFold? branchFold;
  Uint8List? _displayFrameBin;
  Uint8List? get displayFrameBin => _displayFrameBin;

  /// Detaches and returns any pre-projected `DisplayFrame` binary payload so
  /// this row does not pin raw bytes outside `IdleMemoryManager`.
  Uint8List? takeDisplayFrameBin() {
    final raw = _displayFrameBin;
    _displayFrameBin = null;
    return raw;
  }

  EngineNode toEngineNode(String threadId) => EngineNode(
    id: nodeId ?? key,
    threadId: threadId,
    parentId: parentId,
    role: kind == 'assistant_turn' ? 'assistant' : role,
    content: body,
    providerMetaJson: providerMetaJson,
    createdAtMs: createdAtMs,
    interrupted: style.isIncomplete && !style.isTruncated,
    truncated: style.isTruncated,
    attachments: attachments,
    contextChips: contextChips,
  );

  bool matchesNodeId(String targetId) =>
      nodeId == targetId || coveredNodeIds.contains(targetId);

  bool get isNavigableTurn =>
      kind != 'tool_activity_group' && kind != 'streaming_turn';
}

/// Complete flat transcript projection returned by Rust over FFI.
class EngineRenderProjection {
  const EngineRenderProjection({
    this.schemaVersion = 1,
    this.threadId = '',
    this.rows = const <EngineRenderRow>[],
    this.visibleNodeCount = 0,
    this.navTurnCount = 0,
    this.committedToolCallIds = const <String>{},
    this.trailingLiveSteps = const <EngineRenderStep>[],
    this.trailingDurationMs = 0,
    this.trailingHasSignature = false,
    this.hasEarlier = false,
    this.oldestNodeId,
  });

  static const EngineRenderProjection empty = EngineRenderProjection();

  final int schemaVersion, visibleNodeCount, navTurnCount, trailingDurationMs;
  final String threadId;
  final List<EngineRenderRow> rows;
  final Set<String> committedToolCallIds;
  final List<EngineRenderStep> trailingLiveSteps;
  final bool trailingHasSignature, hasEarlier;
  final String? oldestNodeId;

  /// Decodes a compact binary [RenderProjection] emitted by Rust `bistre_rpc_call_bin`.
  factory EngineRenderProjection.fromBin(Uint8List bytes) =>
      _decodeRenderProjectionBin(bytes);
}

/// RPC request for `unfold_branch`.
class EngineUnfoldBranchRequest {
  const EngineUnfoldBranchRequest({
    required this.threadId,
    required this.foldedBranchHead,
    this.foldNodeId,
    this.showThinkingCards = true,
    this.showToolCards = true,
  });

  final String threadId, foldedBranchHead;
  final String? foldNodeId;
  final bool showThinkingCards, showToolCards;

  _J toWireMap() => <String, Object?>{
    'thread_id': threadId,
    'folded_branch_head': foldedBranchHead,
    if (foldNodeId != null) 'fold_node_id': foldNodeId,
    'show_thinking_cards': showThinkingCards,
    'show_tool_cards': showToolCards,
  };
}

/// Losslessly replayed turns and projected rows returned by `unfold_branch`.
class EngineUnfoldBranchResult {
  const EngineUnfoldBranchResult({
    this.threadId = '',
    this.foldedBranchHead = '',
    this.foldNodeId,
    this.nodes = const <EngineNode>[],
    this.rows = const <EngineRenderRow>[],
  });

  final String threadId, foldedBranchHead;
  final String? foldNodeId;
  final List<EngineNode> nodes;
  final List<EngineRenderRow> rows;

  /// Decodes a compact binary [UnfoldBranchResponse] emitted by Rust `bistre_rpc_call_bin`.
  factory EngineUnfoldBranchResult.fromBin(Uint8List bytes) =>
      _decodeUnfoldBranchBin(bytes);
}
