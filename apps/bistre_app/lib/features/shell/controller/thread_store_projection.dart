part of 'thread_store.dart';

mixin _ThreadStoreProjection on _ThreadStoreState {
  static bool _isCommittedRow(EngineRenderRow r) =>
      r.kind != 'tool_activity_group' &&
      r.kind != 'streaming_turn' &&
      r.kind != 'branch_fold_banner';

  static int _projectionSpendMicros(EngineRenderProjection proj) {
    var total = 0;
    for (final r in proj.rows.where(_isCommittedRow)) {
      final turnCost = r.turn?.turnUsage?.totalCostMicros;
      if (turnCost != null && turnCost > 0) {
        total += turnCost;
      } else if (r.providerMetaJson case final raw? when raw.isNotEmpty) {
        total += NodeUsageMeta.tryParse(raw)?.costMicros ?? 0;
      }
    }
    return total;
  }

  int computeLoadedNodesSpendMicros() {
    final proj = renderProjection;
    if (proj.rows.isEmpty) return 0;
    if (identical(_loadedSpendFor, proj)) return _loadedSpendMicros;
    _loadedSpendFor = proj;
    return _loadedSpendMicros = _projectionSpendMicros(proj);
  }

  String? get lastVisibleNodeId {
    final rows = renderProjection.rows;
    for (var i = rows.length - 1; i >= 0; i--) {
      if (_isCommittedRow(rows[i])) return rows[i].nodeId;
    }
    return null;
  }

  ThreadDagProjection get dagProjection {
    final proj = renderProjection;
    final sig = Object.hash(
      identityHashCode(proj),
      identityHashCode(treeOutline),
      treeOutline.length,
      branchSelectionVersion,
      Object.hashAllUnordered(comparingBranchParents),
    );
    if (_dagProjection != null && _dagProjectionSig == sig) {
      return _dagProjection!;
    }
    _dagProjectionSig = sig;
    return _dagProjection = ThreadDagProjection.build(
      outline: treeOutline,
      projection: proj,
      comparingParents: comparingBranchParents,
    );
  }

  List<EngineNode> get visibleBranchNodes {
    final proj = renderProjection;
    if (proj.rows.isEmpty) return const <EngineNode>[];
    if (identical(_visibleNodesCacheFor, proj)) return _visibleNodesCache;
    final tid = _effectiveThreadId(proj);
    _visibleNodesCacheFor = proj;
    return _visibleNodesCache = List<EngineNode>.unmodifiable([
      for (final r in proj.rows)
        if (_isCommittedRow(r)) r.toEngineNode(tid),
    ]);
  }

  String _effectiveThreadId(EngineRenderProjection proj) =>
      proj.threadId.isNotEmpty ? proj.threadId : (activeThread?.id ?? '');

  EngineRenderBranchPager? branchPagerForParent(String parentKey) =>
      renderProjection.rows
          .map((r) => r.branchPager)
          .where((p) => p != null && p.parentKey == parentKey)
          .firstOrNull;

  EngineRenderBranchPager? branchPagerForNode(String nodeId) => renderProjection
      .rows
      .where((r) => r.matchesNodeId(nodeId))
      .firstOrNull
      ?.branchPager;

  EngineNode? nodeById(String nodeId) {
    final proj = renderProjection;
    final row = proj.rows.where((r) => r.matchesNodeId(nodeId)).firstOrNull;
    if (row != null) return row.toEngineNode(_effectiveThreadId(proj));
    return unfoldedBranches.values
        .expand((res) => res.nodes)
        .where((n) => n.id == nodeId)
        .firstOrNull;
  }

  bool hasNodeId(String nodeId) =>
      renderProjection.rows.any((r) => r.matchesNodeId(nodeId)) ||
      unfoldedBranches.values.any(
        (res) => res.nodes.any((n) => n.id == nodeId),
      );

  void commitSnapshot(
    EngineThread thread,
    EngineBootSnapshot snap, {
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    final effectiveProjection =
        renderProjection ??
        snap.activeRenderProjection ??
        _projectionFromBootNodes(
          thread.id,
          snap.activeNodes,
          hasEarlier: snap.activeHasEarlierNodes,
        );
    commitActiveThread(
      thread: thread,
      partialSpendMicros: _snapshotSpendMicros(
        snap.activeThreadSpendMicros,
        snap.activeNodes,
        effectiveProjection,
      ),
      pinnedContextNodeId: snap.activeContextStartPin,
      checkpoints: snap.activeCheckpoints,
      draft: snap.activeDraft,
      renderProjection: effectiveProjection,
      renderProjectionKey: renderProjectionKey,
    );
    _applyThreadExtras(
      pinnedNodeIds: snap.activePinnedNodeIds,
      pinnedNodes: snap.activePinnedNodes,
      replyPrefill: snap.activeReplyPrefill,
      spendLimitMicros: snap.activeSpendLimitMicros,
      todos: snap.activeTodos,
      grounding: const <EngineGroundingSource>[],
    );
  }

  static EngineRenderProjection? _projectionFromBootNodes(
    String threadId,
    List<EngineNode> nodes, {
    required bool hasEarlier,
  }) => nodes.isEmpty
      ? null
      : EngineRenderProjection(
          threadId: threadId,
          rows: [
            for (var i = 0; i < nodes.length; i++)
              _optimisticRowForNode(nodes[i], i),
          ],
          visibleNodeCount: nodes.length,
          navTurnCount: nodes.length,
          hasEarlier: hasEarlier,
          oldestNodeId: nodes.first.id,
        );

  static EngineRenderRow _optimisticRowForNode(EngineNode node, int index) =>
      EngineRenderRow(
        key: 'node:${node.id}',
        kind: node.role == 'user' ? 'user_message' : 'assistant_turn',
        nodeId: node.id,
        parentId: node.parentId,
        nodeIndex: index,
        coveredNodeIds: <String>[node.id],
        role: node.role,
        createdAtMs: node.createdAtMs,
        body: node.content,
        contextChips: node.contextChips,
        attachments: node.attachments,
        providerMetaJson: node.providerMetaJson,
      );

  void appendOptimisticNode(EngineNode node) {
    final tid = activeThread?.id;
    if (tid == null || tid != node.threadId || hasNodeId(node.id)) return;
    final cur = renderProjection;
    renderProjection = EngineRenderProjection(
      schemaVersion: cur.schemaVersion,
      threadId: tid,
      rows: <EngineRenderRow>[
        ...cur.rows,
        _optimisticRowForNode(node, cur.rows.length),
      ],
      visibleNodeCount: cur.visibleNodeCount + 1,
      navTurnCount: cur.navTurnCount + 1,
      committedToolCallIds: cur.committedToolCallIds,
      trailingLiveSteps: cur.trailingLiveSteps,
      trailingDurationMs: cur.trailingDurationMs,
      trailingHasSignature: cur.trailingHasSignature,
      hasEarlier: cur.hasEarlier,
      oldestNodeId: cur.oldestNodeId ?? node.id,
    );
    renderProjectionKey = null;
    setThreadSnippet(tid, node.content);
  }

  static int? _snapshotSpendMicros(
    int? explicitSpend,
    List<EngineNode> nodes,
    EngineRenderProjection? projection,
  ) {
    if (explicitSpend != null) return explicitSpend;
    final total = nodes.isNotEmpty
        ? nodes.fold<int>(0, (s, n) => s + (n.usageMeta?.costMicros ?? 0))
        : (projection == null || projection.rows.isEmpty
              ? 0
              : _projectionSpendMicros(projection));
    return total > 0 ? total : null;
  }

  void commitThreadSnapshot(
    EngineThread thread,
    EngineThreadSnapshot snap, {
    bool preserveBranchSelection = false,
    bool applyRenderProjection = true,
  }) {
    final spend = _snapshotSpendMicros(
      snap.threadSpendMicros,
      snap.nodes,
      snap.renderProjection,
    );
    if (preserveBranchSelection) {
      activeThread = thread;
      if (applyRenderProjection &&
          snap.renderProjection.threadId == thread.id) {
        renderProjection = snap.renderProjection;
      }
      partialThreadSpendMicros = spend;
      pinnedContextNodeId = snap.contextStartPin;
      checkpoints = snap.checkpoints;
    } else {
      commitActiveThread(
        thread: thread,
        partialSpendMicros: spend,
        pinnedContextNodeId: snap.contextStartPin,
        checkpoints: snap.checkpoints,
        draft: snap.draft,
        renderProjection: applyRenderProjection ? snap.renderProjection : null,
      );
    }
    _applyThreadExtras(
      pinnedNodeIds: snap.pinnedNodeIds,
      pinnedNodes: snap.pinnedNodes,
      replyPrefill: snap.replyPrefill,
      spendLimitMicros: snap.spendLimitMicros,
      todos: snap.todos,
      grounding: snap.grounding,
      threadSummary: snap.threadSummary,
      treeOutline: snap.treeOutline,
      preserveOptionalPanels: preserveBranchSelection,
    );
  }

  void _applyThreadExtras({
    required List<String> pinnedNodeIds,
    required List<EngineNode> pinnedNodes,
    required String? replyPrefill,
    required int? spendLimitMicros,
    required List<EngineTodoItemRecord> todos,
    required List<EngineGroundingSource> grounding,
    EngineThreadSummary? threadSummary,
    List<EngineTreeOutlineNode>? treeOutline,
    bool preserveOptionalPanels = false,
  }) {
    this.pinnedNodeIds = pinnedNodeIds.toSet();
    pinnedNodesCache = pinnedNodes;
    this.replyPrefill = replyPrefill ?? '';
    activeChatSpendLimitMicros = spendLimitMicros;
    activeTodos = List<EngineTodoItemRecord>.unmodifiable(todos);
    threadGrounding = grounding;
    groundingByNode = <String, List<EngineGroundingSource>>{};
    for (final s in grounding) {
      (groundingByNode[s.nodeId] ??= <EngineGroundingSource>[]).add(s);
    }
    if (threadSummary != null || !preserveOptionalPanels) {
      activeThreadSummary = threadSummary;
    }
    if (treeOutline != null || !preserveOptionalPanels) {
      this.treeOutline = treeOutline ?? const <EngineTreeOutlineNode>[];
      _dagProjection = null;
    }
  }

  void commitActiveThread({
    required EngineThread thread,
    required int? partialSpendMicros,
    required String? pinnedContextNodeId,
    required List<EngineCheckpoint> checkpoints,
    required String? draft,
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    if (activeThread?.id != thread.id) {
      MarkdownFolioView.clearParseCache();
      activeWindowLimit = ThreadStore.kFeedPage;
      if (unfoldedThreadId != null && unfoldedThreadId != thread.id) {
        resetUnfoldedBranches();
      }
    }
    activeThread = thread;
    renderProjectionSeq++;
    this.renderProjectionKey = renderProjectionKey;
    this.renderProjection =
        renderProjection != null && renderProjection.threadId == thread.id
        ? renderProjection
        : EngineRenderProjection.empty;
    final rows = this.renderProjection.rows;
    final snippet =
        rows.reversed
            .map((r) => r.body.trim())
            .where((b) => b.isNotEmpty)
            .firstOrNull ??
        draft?.trim();
    if (snippet != null && snippet.isNotEmpty) {
      setThreadSnippet(thread.id, snippet);
    }
    selectedChildIndex.clear();
    branchSelectionVersion++;
    lastProjectedBranchVersion = branchSelectionVersion;
    transitions.invalidateBranch();
    quotedExcerpt = null;
    partialThreadSpendMicros = partialSpendMicros;
    this.pinnedContextNodeId = pinnedContextNodeId;
    pinnedNodesCache = const <EngineNode>[];
    activeThreadSummary = null;
    treeOutline = const <EngineTreeOutlineNode>[];
    this.checkpoints = checkpoints;
    inspectedRequest = null;
    inspectedRequestError = null;
    restoredDraft = draft ?? '';
    draftEpoch++;
    if (!_disposed) draftSavedState.value = restoredDraft.isNotEmpty;
  }

  List<EngineNode> get pinnedNodes {
    if (pinnedNodeIds.isEmpty) return const [];
    final seen = <String>{};
    return [
      for (final n in pinnedNodesCache)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
      for (final n in visibleBranchNodes)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
    ];
  }

  Future<bool> loadThreadSummary(
    EngineThreadGateway gateway,
    String tid,
    bool Function() isCurrent,
  ) async {
    final result = await gateway.listThreadSummary(tid);
    if (!isCurrent()) return false;
    activeThreadSummary = result;
    return true;
  }

  Future<bool> loadTreeOutline(
    EngineThreadGateway gateway,
    String tid,
    bool Function() isCurrent,
  ) async {
    final result = await gateway.listTreeOutline(tid);
    if (!isCurrent()) return false;
    treeOutline = result;
    _dagProjection = null;
    return true;
  }
}
