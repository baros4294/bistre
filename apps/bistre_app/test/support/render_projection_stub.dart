import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

typedef _J = Map<String, Object?>;

/// Deterministic test-stub implementation of `get_thread_render_projection`
/// matching Rust's `bistre_protocol::render_row::project_thread_render_rows`.
EngineRenderProjection buildStubRenderProjection(
  RecordingStubGateway gw,
  EngineRenderProjectionRequest req,
) {
  final full = gw.nodesOf(req.threadId);
  final cap = (req.limit ?? 80).clamp(1, 10000);
  int startIdx;
  int endIdx;
  if (req.fromNodeId != null) {
    final anchorIdx = full.indexWhere((n) => n.id == req.fromNodeId);
    if (anchorIdx >= 0) {
      startIdx = anchorIdx;
      endIdx = (startIdx + cap).clamp(startIdx, full.length);
    } else {
      endIdx = full.length;
      startIdx = endIdx > cap ? endIdx - cap : 0;
    }
  } else {
    endIdx = full.length;
    if (req.beforeNodeId != null) {
      final anchorIdx = full.indexWhere((n) => n.id == req.beforeNodeId);
      endIdx = anchorIdx < 0 ? 0 : anchorIdx;
    }
    startIdx = endIdx > cap ? endIdx - cap : 0;
  }
  final hasEarlier = startIdx > 0;
  final all = full.sublist(startIdx, endIdx);
  final (visible, pagers) = _resolveBranch(all, req.selectedChildren);
  final pinnedReplies = _pinnedReplyIds(gw, req.threadId);
  final excludedIds = _excludedNodeIds(gw, req.threadId);
  final pinnedStart = gw.kvMeta['thread_context_start:${req.threadId}'];
  final parsed = _forMeta(visible);
  final callsById = <String, _Call>{};
  for (final m in parsed) {
    for (final c in m.toolCalls) {
      callsById[c.id] = c;
    }
  }
  final committedIds = <String>{
    for (final m in parsed)
      if (m.toolResultId != null && m.toolResultId!.isNotEmpty) m.toolResultId!,
  };
  final rows = <EngineRenderRow>[];
  var trailingSteps = const <EngineRenderStep>[];
  var trailingMs = 0;
  var trailingSig = false;
  var i = 0;
  while (i < visible.length) {
    final n = visible[i];
    final m = parsed[i];
    if (_isStepNode(n, m)) {
      final start = i;
      while (i < visible.length && _isStepNode(visible[i], parsed[i])) {
        i++;
      }
      final hasAnswer =
          i < visible.length &&
          visible[i].role == 'assistant' &&
          !_isStepNode(visible[i], parsed[i]);
      final end = hasAnswer ? i : i - 1;
      final groupNodes = visible.sublist(start, end + 1);
      final groupMetas = parsed.sublist(start, end + 1);
      final steps = _collectSteps(
        groupNodes,
        groupMetas,
        callsById,
        showThinking: req.showThinkingCards,
        showTools: req.showToolCards,
      );
      final durMs = groupMetas.fold<int>(0, (s, x) => s + x.durationMs);
      final hasSig = groupMetas.any((x) => x.hasSignature);
      if (hasAnswer) {
        final ans = visible[end];
        final am = parsed[end];
        final toolCount = steps.where((s) => s.kind == 'tool_call').length;
        final style = _styleOf(
          ans,
          am,
          pinnedReplies: pinnedReplies,
          excludedIds: excludedIds,
          pinnedStart: pinnedStart,
          isLast: end == visible.length - 1,
          isStreaming: req.isStreaming,
        );
        final pager = pagers[ans.id];
        rows.add(
          EngineRenderRow(
            key: 'turn:${ans.id}',
            slotKey: pager != null ? 'row:fork:${pager.parentKey}' : null,
            kind: 'assistant_turn',
            nodeId: ans.id,
            nodeIndex: end,
            coveredNodeIds: [for (final x in groupNodes) x.id],
            role: 'assistant',
            createdAtMs: ans.createdAtMs,
            parentId: ans.parentId,
            body: ans.content,
            attachments: ans.attachments,
            providerMetaJson: ans.providerMetaJson,
            actions: _assistantActions(
              idle: !req.isStreaming,
              isIncomplete: style.isIncomplete,
              hasPager: pager != null,
              hasBody: ans.content.trim().isNotEmpty,
            ),
            branchPager: pager,
            style: style,
            turn: EngineRenderTurn(
              steps: steps,
              totalDurationMs: durMs,
              toolCount: toolCount,
              hasSignature: hasSig,
              turnUsage: _mergeUsage(groupNodes),
            ),
          ),
        );
        i++;
      } else if (req.isStreaming && end == visible.length - 1) {
        trailingSteps = steps;
        trailingMs = durMs;
        trailingSig = hasSig;
      } else if (steps.isNotEmpty) {
        final anchor = visible[start];
        final pager = pagers[anchor.id];
        final toolCount = steps.where((s) => s.kind == 'tool_call').length;
        rows.add(
          EngineRenderRow(
            key: 'group:${anchor.id}',
            slotKey: pager != null ? 'row:fork:${pager.parentKey}' : null,
            kind: 'tool_activity_group',
            nodeId: anchor.id,
            nodeIndex: start,
            coveredNodeIds: [for (final x in groupNodes) x.id],
            role: 'assistant',
            createdAtMs: anchor.createdAtMs,
            parentId: anchor.parentId,
            providerMetaJson: anchor.providerMetaJson,
            branchPager: pager,
            style: _styleOf(
              anchor,
              parsed[start],
              pinnedReplies: pinnedReplies,
              excludedIds: excludedIds,
              pinnedStart: pinnedStart,
              isLast: end == visible.length - 1,
              isStreaming: req.isStreaming,
            ),
            turn: EngineRenderTurn(
              steps: steps,
              totalDurationMs: durMs,
              toolCount: toolCount,
              hasSignature: hasSig,
              turnUsage: _mergeUsage(groupNodes),
            ),
          ),
        );
      }
      continue;
    }
    rows.add(
      _singleRow(
        n,
        m,
        i,
        visible.length,
        callsById,
        pagers,
        pinnedReplies,
        excludedIds,
        pinnedStart,
        req,
      ),
    );
    i++;
  }
  return EngineRenderProjection(
    threadId: req.threadId,
    rows: rows,
    visibleNodeCount: visible.length,
    navTurnCount: rows.where((r) => r.isNavigableTurn).length,
    committedToolCallIds: committedIds,
    trailingLiveSteps: trailingSteps,
    trailingDurationMs: trailingMs,
    trailingHasSignature: trailingSig,
    hasEarlier: hasEarlier,
    oldestNodeId: all.firstOrNull?.id,
  );
}

EngineRenderRow _singleRow(
  EngineNode n,
  _Meta m,
  int idx,
  int total,
  Map<String, _Call> callsById,
  Map<String, EngineRenderBranchPager> pagers,
  Set<String> pinnedReplies,
  Set<String> excludedIds,
  String? pinnedStart,
  EngineRenderProjectionRequest req,
) {
  final isLast = idx == total - 1;
  final style = _styleOf(
    n,
    m,
    pinnedReplies: pinnedReplies,
    excludedIds: excludedIds,
    pinnedStart: pinnedStart,
    isLast: isLast,
    isStreaming: req.isStreaming,
    canAct: !req.isStreaming && isLast,
  );
  final pager = pagers[n.id];
  final slotKey = pager != null ? 'row:fork:${pager.parentKey}' : null;
  if (n.role == 'tool' && m.toolResultName == 'ask_user') {
    final args = _decodeMap(callsById[m.toolResultId]?.argsJson);
    return EngineRenderRow(
      key: 'ask:${n.id}',
      slotKey: slotKey,
      kind: 'ask_user_prompt',
      nodeId: n.id,
      nodeIndex: idx,
      coveredNodeIds: [n.id],
      role: 'tool',
      createdAtMs: n.createdAtMs,
      parentId: n.parentId,
      body: n.content,
      providerMetaJson: n.providerMetaJson,
      branchPager: pager,
      style: style,
      askQuestion: args['question'] as String? ?? n.content,
      askOptions: [
        for (final o in args['options'] as List? ?? const [])
          if (o is String) o,
      ],
    );
  }
  if (n.role == 'tool' && m.toolResultName == 'exit_plan_mode') {
    final args = _decodeMap(callsById[m.toolResultId]?.argsJson);
    return EngineRenderRow(
      key: 'plan:${n.id}',
      slotKey: slotKey,
      kind: 'plan_approval',
      nodeId: n.id,
      nodeIndex: idx,
      coveredNodeIds: [n.id],
      role: 'tool',
      createdAtMs: n.createdAtMs,
      parentId: n.parentId,
      body: n.content,
      providerMetaJson: n.providerMetaJson,
      branchPager: pager,
      style: style,
      planTitle: args['title'] as String?,
      planSummary: args['summary'] as String? ?? n.content,
    );
  }
  final kind = switch (n.role) {
    'compaction_summary' => 'compaction_summary',
    'system' when m.compactedCount > 0 => 'compaction_summary',
    'user' when m.isBgWakeup => 'background_task_wakeup',
    'user' when m.isGoalCheck => 'goal_check_note',
    'user' => 'user_message',
    'assistant' => 'assistant_turn',
    _ => 'system_note',
  };
  final turn =
      n.role == 'assistant' && (m.thinking.isNotEmpty || m.hasSignature)
      ? EngineRenderTurn(
          steps: req.showThinkingCards && m.thinking.isNotEmpty
              ? [
                  EngineRenderStep(
                    id: 'think:${n.id}',
                    kind: 'thought',
                    index: 0,
                    text: m.thinking,
                    durationMs: m.durationMs,
                    hasSignature: m.hasSignature,
                  ),
                ]
              : const <EngineRenderStep>[],
          totalDurationMs: m.durationMs,
          hasSignature: m.hasSignature,
          turnUsage: _mergeUsage([n]),
        )
      : null;
  final body = n.content;
  final contextChips = n.contextChips;
  final hasBody = body.trim().isNotEmpty;
  final hasPager = pager != null;
  final actions = switch (kind) {
    'user_message' => _userActions(
      idle: !req.isStreaming,
      hasPager: hasPager,
      hasBody: hasBody,
    ),
    'assistant_turn' => _assistantActions(
      idle: !req.isStreaming,
      isIncomplete: style.isIncomplete,
      hasPager: hasPager,
      hasBody: hasBody,
    ),
    _ => const <String>[],
  };
  return EngineRenderRow(
    key: 'node:${n.id}',
    slotKey: slotKey,
    kind: kind,
    nodeId: n.id,
    nodeIndex: idx,
    coveredNodeIds: [n.id],
    role: n.role,
    createdAtMs: n.createdAtMs,
    parentId: n.parentId,
    body: body,
    contextChips: contextChips,
    attachments: n.attachments,
    providerMetaJson: n.providerMetaJson,
    actions: actions,
    branchPager: pager,
    style: style,
    turn: turn,
  );
}

List<String> _userActions({
  required bool idle,
  required bool hasPager,
  required bool hasBody,
}) => <String>[
  'copy',
  'pin_reply',
  'inspect_turn',
  if (hasBody) 'copy_plain',
  if (hasPager) 'branch_switch',
  if (idle) ...[
    'edit',
    'regenerate',
    'delete',
    'pin_context',
    'toggle_exclude',
    'branch_new_chat',
    if (hasBody) 'translate',
  ],
];

List<String> _assistantActions({
  required bool idle,
  required bool isIncomplete,
  required bool hasPager,
  required bool hasBody,
}) => <String>[
  'copy',
  'pin_reply',
  'reply',
  'speak',
  'inspect_turn',
  if (hasBody) ...['copy_plain', 'save_skill'],
  if (hasPager) 'branch_switch',
  if (idle) ...[
    'edit',
    'regenerate',
    'regenerate_with_model',
    'delete',
    'pin_context',
    'toggle_exclude',
    'branch_new_chat',
    if (hasBody) 'translate',
    if (isIncomplete) 'continue',
  ],
];

List<EngineRenderStep> _collectSteps(
  List<EngineNode> nodes,
  List<_Meta> metas,
  Map<String, _Call> callsById, {
  required bool showThinking,
  required bool showTools,
}) {
  final out = <EngineRenderStep>[];
  var stepIdx = 0;
  for (var i = 0; i < nodes.length; i++) {
    final n = nodes[i];
    final m = metas[i];
    if (n.role == 'assistant' && showThinking && m.thinking.isNotEmpty) {
      out.add(
        EngineRenderStep(
          id: 'think:${n.id}',
          kind: 'thought',
          index: stepIdx++,
          text: m.thinking,
          durationMs: m.durationMs,
          hasSignature: m.hasSignature,
        ),
      );
    } else if (n.role == 'tool' && showTools) {
      final name = m.toolResultName ?? '';
      final call = callsById[m.toolResultId];
      out.add(
        EngineRenderStep(
          id: m.toolResultId?.isNotEmpty == true ? m.toolResultId! : n.id,
          kind: 'tool_call',
          index: stepIdx++,
          toolName: name,
          summary: _toolSummary(name, call?.argsJson),
          status: m.isError ? 'failed' : 'completed',
          text: n.content,
          argumentsJson: call?.argsJson ?? '',
          riskTier: m.riskTier,
          diffText: m.diffText,
          checkpointId: m.checkpointId,
          durationMs: m.durationMs,
          attachments: m.attachments,
        ),
      );
    }
  }
  return out;
}

Set<String> _pinnedReplyIds(RecordingStubGateway gw, String threadId) {
  final raw = gw.kvMeta['thread_pinned_nodes:$threadId'];
  if (raw == null || raw.trim().isEmpty) return const <String>{};
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?>) return const <String>{};
  return decoded.whereType<String>().where((s) => s.isNotEmpty).toSet();
}

Set<String> _excludedNodeIds(RecordingStubGateway gw, String threadId) {
  final raw = gw.kvMeta['__stub_excluded:$threadId'];
  if (raw == null || raw.trim().isEmpty) return const <String>{};
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?>) return const <String>{};
  return decoded.whereType<String>().where((s) => s.isNotEmpty).toSet();
}

EngineRenderRowStyle _styleOf(
  EngineNode n,
  _Meta m, {
  required Set<String> pinnedReplies,
  required Set<String> excludedIds,
  required String? pinnedStart,
  required bool isLast,
  required bool isStreaming,
  bool? canAct,
}) => EngineRenderRowStyle(
  isIncomplete: n.interrupted || m.interrupted,
  isTruncated: n.truncated || m.truncated,
  isExcluded: excludedIds.contains(n.id),
  isPinnedContextStart: pinnedStart == n.id,
  isPinnedReply: pinnedReplies.contains(n.id),
  showBottomDivider: (!isLast || isStreaming) && n.role == 'assistant',
  canAct: canAct ?? (n.role == 'user' || n.role == 'assistant'),
);

String _toolSummary(String name, String? argsJson) {
  final args = _decodeMap(argsJson);
  for (final k in const [
    'path',
    'from',
    'pattern',
    'command',
    'url',
    'query',
  ]) {
    final raw = args[k];
    if (raw is! String) continue;
    final clean = raw.trim().replaceAll('\n', ' ');
    if (clean.isEmpty) continue;
    final clipped = clean.length > 120 ? clean.substring(0, 120) : clean;
    return '$name $clipped';
  }
  return name;
}

bool _isStepNode(EngineNode n, _Meta m) {
  if (n.role == 'tool') {
    return m.toolResultName != 'ask_user' &&
        m.toolResultName != 'exit_plan_mode';
  }
  return n.role == 'assistant' &&
      m.toolCalls.isNotEmpty &&
      n.content.trim().isEmpty;
}

(List<EngineNode>, Map<String, EngineRenderBranchPager>) _resolveBranch(
  List<EngineNode> all,
  Map<String, int> selected,
) {
  if (all.isEmpty) {
    return (const <EngineNode>[], const <String, EngineRenderBranchPager>{});
  }
  final loadedIds = <String>{for (final n in all) n.id};
  final byParent = <String?, List<EngineNode>>{};
  for (final n in all) {
    final key = n.parentId != null && loadedIds.contains(n.parentId)
        ? n.parentId
        : null;
    (byParent[key] ??= <EngineNode>[]).add(n);
  }
  final out = <EngineNode>[];
  final pagers = <String, EngineRenderBranchPager>{};
  String? cur;
  final seen = <String>{};
  while (true) {
    final kids = byParent[cur];
    if (kids == null || kids.isEmpty) break;
    final rawPick = cur == null
        ? (selected['__root__'] ?? selected[''])
        : selected[cur];
    final pick = (rawPick ?? kids.length - 1).clamp(0, kids.length - 1);
    final next = kids[pick];
    if (!seen.add(next.id)) break;
    if (kids.length > 1 && (cur != null || next.parentId == null)) {
      pagers[next.id] = EngineRenderBranchPager(
        parentKey: cur ?? '__root__',
        index: pick,
        total: kids.length,
        siblingIds: [for (final k in kids) k.id],
      );
    }
    out.add(next);
    cur = next.id;
  }
  return (out, pagers);
}

TurnUsageSummary? _mergeUsage(List<EngineNode> nodes) {
  var reqs = 0,
      inp = 0,
      out = 0,
      cached = 0,
      cacheCreate = 0,
      reason = 0,
      cost = 0,
      elapsed = 0,
      decodeMs = 0,
      decodeTokens = 0,
      outputChunks = 0,
      firstTokenMs = 0,
      firstVisibleMs = 0;
  var known = true, est = false;
  for (final n in nodes) {
    final u = n.usageMeta;
    if (u == null) continue;
    if (reqs == 0) {
      firstTokenMs = u.firstTokenMs;
      firstVisibleMs = u.firstVisibleMs;
    }
    reqs++;
    inp += u.inputTokens;
    out += u.outputTokens;
    cached += u.cachedInputTokens;
    cacheCreate += u.cacheCreationInputTokens;
    reason += u.reasoningTokens;
    cost += u.costMicros;
    known = known && u.costKnown;
    est = est || u.usageEstimated;
    elapsed += u.elapsedMs;
    decodeMs += u.decodeMs;
    decodeTokens += u.decodeTokensNet
        ? u.decodeTokens
        : (u.decodeTokens > 0 ? u.decodeTokens - 1 : 0);
    outputChunks += u.outputChunks;
  }
  if (reqs == 0) return null;
  return TurnUsageSummary(
    requestCount: reqs,
    totalInputTokens: inp,
    totalOutputTokens: out,
    totalCachedInputTokens: cached,
    totalCacheCreationInputTokens: cacheCreate,
    totalReasoningTokens: reason,
    totalCostMicros: cost,
    allCostsKnown: known,
    anyEstimated: est,
    totalElapsedMs: elapsed,
    totalDecodeMs: decodeMs,
    totalDecodeTokens: decodeTokens,
    totalDecodeTokensNet: decodeTokens > 0,
    totalOutputChunks: outputChunks,
    firstTokenMs: firstTokenMs,
    firstVisibleMs: firstVisibleMs,
  );
}

List<_Meta> _forMeta(List<EngineNode> nodes) => [
  for (final n in nodes) _Meta.parse(n.providerMetaJson),
];

_J _decodeMap(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final v = jsonDecode(raw);
    return v is Map ? v.cast<String, Object?>() : const {};
  } on FormatException {
    return const {};
  }
}

class _Call {
  const _Call(this.id, this.argsJson);
  final String id, argsJson;
}

class _Meta {
  const _Meta({
    this.toolCalls = const [],
    this.toolResultId,
    this.toolResultName,
    this.isError = false,
    this.thinking = '',
    this.hasSignature = false,
    this.durationMs = 0,
    this.riskTier = 'tier0_read_only',
    this.diffText,
    this.checkpointId,
    this.attachments = const [],
    this.interrupted = false,
    this.truncated = false,
    this.isBgWakeup = false,
    this.isGoalCheck = false,
    this.compactedCount = 0,
  });

  final List<_Call> toolCalls;
  final String? toolResultId, toolResultName, diffText, checkpointId;
  final bool isError,
      hasSignature,
      interrupted,
      truncated,
      isBgWakeup,
      isGoalCheck;
  final String thinking, riskTier;
  final int durationMs, compactedCount;
  final List<EngineNodeAttachment> attachments;

  factory _Meta.parse(String? raw) {
    final j = _decodeMap(raw);
    if (j.isEmpty) return const _Meta();
    final tr = j['tool_result'] is Map
        ? (j['tool_result']! as Map).cast<String, Object?>()
        : null;
    final blocks = j['reasoning_blocks'] as List? ?? const [];
    final blockSig = blocks.any(
      (b) => b is Map && (b['signature'] as String?)?.isNotEmpty == true,
    );
    return _Meta(
      toolCalls: [
        for (final c in j['tool_calls'] as List? ?? const [])
          if (c is Map)
            _Call(
              (c['call_id'] as String?) ?? (c['id'] as String?) ?? '',
              (c['arguments_json'] as String?) ??
                  (c['arguments'] as String?) ??
                  '',
            ),
      ],
      toolResultId:
          (tr?['call_id'] as String?) ?? (j['tool_call_id'] as String?),
      toolResultName: (tr?['name'] as String?) ?? (j['name'] as String?),
      isError: tr?['is_error'] as bool? ?? false,
      thinking:
          (j['thinking_text'] as String?) ??
          (j['reasoning_text'] as String?) ??
          (j['thinking'] as String?) ??
          '',
      hasSignature:
          (j['thought_signature'] as String?)?.isNotEmpty == true ||
          (j['reasoning_signature'] as String?)?.isNotEmpty == true ||
          (j['thinking_signature'] as String?)?.isNotEmpty == true ||
          blockSig,
      durationMs:
          (j['duration_ms'] as num?)?.toInt() ??
          (j['thinking_duration_ms'] as num?)?.toInt() ??
          0,
      riskTier: j['risk_tier'] as String? ?? 'tier0_read_only',
      diffText: j['diff_text'] as String?,
      checkpointId: j['checkpoint_id'] as String?,
      attachments: [
        for (final a in j['attachments'] as List? ?? const [])
          if (a is Map)
            EngineNodeAttachment(
              name: a['name'] as String? ?? '',
              mimeType: a['mime_type'] as String? ?? '',
              sizeBytes: (a['size_bytes'] as num?)?.toInt() ?? 0,
              blobRelPath: a['blob_rel_path'] as String? ?? '',
            ),
      ],
      interrupted: j['interrupted'] as bool? ?? false,
      truncated: j['truncated'] as bool? ?? false,
      isBgWakeup: j['bg_task_wakeup'] as bool? ?? false,
      isGoalCheck: j['goal_check'] as bool? ?? false,
      compactedCount: (j['compacted_count'] as num?)?.toInt() ?? 0,
    );
  }
}
