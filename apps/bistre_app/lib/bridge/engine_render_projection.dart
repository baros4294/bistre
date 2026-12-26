import 'dart:typed_data' show Uint8List;

import 'bin_reader.dart';
import 'engine_records.dart';
import 'engine_usage.dart';

part 'engine_render_projection_bin.dart';

const int _kRenderBinVersion = 1;

typedef _J = Map<String, Object?>;

_J _map(Object? v) => (v as Map? ?? const {}).cast<String, Object?>();
String _str(_J j, String k, [String d = '']) => j[k] as String? ?? d;
int _int(_J j, String k, [int d = 0]) => (j[k] as num?)?.toInt() ?? d;
bool _bool(_J j, String k) => j[k] as bool? ?? false;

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

  _J toJson() => <String, Object?>{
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

  factory EngineRenderRowStyle.fromJson(_J j) => EngineRenderRowStyle(
    isExcluded: _bool(j, 'is_excluded'),
    isPinnedContextStart: _bool(j, 'is_pinned_context_start'),
    isPinnedReply: _bool(j, 'is_pinned_reply'),
    isIncomplete: _bool(j, 'is_incomplete'),
    isTruncated: _bool(j, 'is_truncated'),
    showBottomDivider: _bool(j, 'show_bottom_divider'),
    canAct: _bool(j, 'can_act'),
  );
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

  factory EngineRenderStep.fromJson(_J j) => EngineRenderStep(
    id: _str(j, 'id'),
    kind: _str(j, 'kind', 'tool_call'),
    index: _int(j, 'index'),
    toolName: _str(j, 'tool_name'),
    summary: _str(j, 'summary'),
    status: _str(j, 'status', 'completed'),
    text: _str(j, 'text'),
    argumentsJson: _str(j, 'arguments_json'),
    riskTier: _str(j, 'risk_tier', 'tier0_read_only'),
    diffText: j['diff_text'] as String?,
    checkpointId: j['checkpoint_id'] as String?,
    durationMs: _int(j, 'duration_ms'),
    hasSignature: _bool(j, 'has_signature'),
    attachments: [
      for (final a in j['attachments'] as List? ?? const [])
        EngineNodeAttachment.fromJson(_map(a)),
    ],
  );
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

  factory EngineRenderTurn.fromJson(_J j) {
    final u = j['usage'] is Map ? _map(j['usage']) : null;
    return EngineRenderTurn(
      steps: [
        for (final s in j['steps'] as List? ?? const [])
          EngineRenderStep.fromJson(_map(s)),
      ],
      totalDurationMs: _int(j, 'total_duration_ms'),
      toolCount: _int(j, 'tool_count'),
      hasSignature: _bool(j, 'has_signature'),
      turnUsage: u == null
          ? null
          : TurnUsageSummary(
              requestCount: _int(u, 'request_count', 1),
              totalInputTokens: _int(u, 'input_tokens'),
              totalOutputTokens: _int(u, 'output_tokens'),
              totalCachedInputTokens: _int(u, 'cached_input_tokens'),
              totalCacheCreationInputTokens: _int(
                u,
                'cache_creation_input_tokens',
              ),
              totalReasoningTokens: _int(u, 'reasoning_tokens'),
              totalCostMicros: _int(u, 'cost_micros'),
              allCostsKnown: u['cost_known'] as bool? ?? true,
              anyEstimated: _bool(u, 'usage_estimated'),
              totalElapsedMs: 0,
              totalDecodeMs: 0,
              totalDecodeTokens: 0,
              totalDecodeTokensNet: false,
              totalOutputChunks: 0,
              firstTokenMs: 0,
              firstVisibleMs: 0,
            ),
    );
  }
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

  factory EngineRenderBranchFold.fromJson(_J j) => EngineRenderBranchFold(
    foldedBranchHead: j['folded_branch_head'] as String?,
    foldedCount: _int(j, 'folded_count'),
    summary: _str(j, 'summary'),
  );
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

  factory EngineRenderBranchPager.fromJson(_J j) => EngineRenderBranchPager(
    parentKey: _str(j, 'parent_key'),
    index: _int(j, 'index'),
    total: _int(j, 'total'),
    siblingIds: [
      for (final id in j['sibling_ids'] as List? ?? const [])
        if (id is String) id,
    ],
  );
}

/// One flat, stable-keyed transcript row projected by Rust.
class EngineRenderRow {
  const EngineRenderRow({
    required this.key,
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
  });

  final String key, kind, role, body;
  String get id => key;
  final String? nodeId, parentId, title, providerMetaJson;
  final String? askQuestion, planTitle, planSummary;
  final int? nodeIndex;
  final int createdAtMs;
  final List<String> coveredNodeIds, askOptions, actions;
  final List<EngineContextChip> contextChips;
  final List<EngineNodeAttachment> attachments;
  final EngineRenderRowStyle style;
  final EngineRenderBranchPager? branchPager;
  final EngineRenderTurn? turn;
  final EngineRenderBranchFold? branchFold;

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

  factory EngineRenderRow.fromJson(_J j) {
    final ask = j['ask_user'] is Map ? _map(j['ask_user']) : null;
    final plan = j['plan_approval'] is Map ? _map(j['plan_approval']) : null;
    final fold = j['branch_fold'] is Map ? _map(j['branch_fold']) : null;
    final pager = j['branch_pager'] is Map ? _map(j['branch_pager']) : null;
    return EngineRenderRow(
      key: _str(j, 'key'),
      kind: _str(j, 'kind', 'unknown'),
      nodeId: j['node_id'] as String?,
      parentId: j['parent_id'] as String?,
      nodeIndex: (j['node_index'] as num?)?.toInt(),
      coveredNodeIds: [
        for (final id in j['covered_node_ids'] as List? ?? const [])
          if (id is String) id,
      ],
      role: _str(j, 'role', 'unknown'),
      createdAtMs: _int(j, 'created_at_ms'),
      title: j['title'] as String?,
      body: _str(j, 'body'),
      contextChips: [
        for (final c in j['context_chips'] as List? ?? const [])
          EngineContextChip.fromJson(_map(c)),
      ],
      attachments: [
        for (final a in j['attachments'] as List? ?? const [])
          EngineNodeAttachment.fromJson(_map(a)),
      ],
      providerMetaJson: j['provider_meta_json'] as String?,
      actions: [
        for (final a in j['actions'] as List? ?? const [])
          if (a is String) a,
      ],
      style: EngineRenderRowStyle.fromJson(_map(j['style'])),
      branchPager: pager == null
          ? null
          : EngineRenderBranchPager.fromJson(pager),
      turn: j['turn'] is Map
          ? EngineRenderTurn.fromJson(_map(j['turn']))
          : null,
      askQuestion: ask?['question'] as String?,
      askOptions: [
        for (final o in ask?['options'] as List? ?? const [])
          if (o is String) o,
      ],
      planTitle: plan?['title'] as String?,
      planSummary: plan?['summary'] as String?,
      branchFold: fold == null ? null : EngineRenderBranchFold.fromJson(fold),
    );
  }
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

  factory EngineRenderProjection.fromJson(_J j) => EngineRenderProjection(
    schemaVersion: _int(j, 'schema_version', 1),
    threadId: _str(j, 'thread_id'),
    rows: [
      for (final r in j['rows'] as List? ?? const [])
        EngineRenderRow.fromJson(_map(r)),
    ],
    visibleNodeCount: _int(j, 'visible_node_count'),
    navTurnCount: _int(j, 'nav_turn_count'),
    committedToolCallIds: {
      for (final id in j['committed_tool_call_ids'] as List? ?? const [])
        if (id is String) id,
    },
    trailingLiveSteps: [
      for (final s in j['trailing_live_steps'] as List? ?? const [])
        EngineRenderStep.fromJson(_map(s)),
    ],
    trailingDurationMs: _int(j, 'trailing_duration_ms'),
    trailingHasSignature: _bool(j, 'trailing_has_signature'),
    hasEarlier: _bool(j, 'has_earlier'),
    oldestNodeId: j['oldest_node_id'] as String?,
  );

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

  _J toJson() => <String, Object?>{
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

  factory EngineUnfoldBranchResult.fromJson(_J j) => EngineUnfoldBranchResult(
    threadId: _str(j, 'thread_id'),
    foldedBranchHead: _str(j, 'folded_branch_head'),
    foldNodeId: j['fold_node_id'] as String?,
    nodes: [
      for (final n in j['nodes'] as List? ?? const [])
        EngineNode.fromJson(_map(n)),
    ],
    rows: [
      for (final r in j['rows'] as List? ?? const [])
        EngineRenderRow.fromJson(_map(r)),
    ],
  );
}
