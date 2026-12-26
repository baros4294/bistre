import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'stores/render_projection_sync.dart';

/// Branch navigation/comparison, model context-limit resolution, agent-run refresh,
/// projects, and windowed history paging operations mixed into [FolioController].
mixin FolioBranchPagingMixin on FolioControllerBase {
  FolioController get _self => this as FolioController;
  // --- Branch Navigation & Compare ---

  BranchSlotInfo? branchInfoFor(EngineNode node) {
    final pager = threadStore.branchPagerForNode(node.id);
    if (pager == null || pager.total <= 1) return null;
    return BranchSlotInfo(
      parentKey: pager.parentKey,
      index: pager.index,
      total: pager.total,
    );
  }

  void selectSiblingBranch(String parentKey, int delta) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    selectSiblingBranchIndex(parentKey, pager.index + delta);
  }

  void selectSiblingBranchIndex(String parentKey, int index) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final clamped = index.clamp(0, pager.total - 1);
    threadStore.selectedChildIndex[parentKey] = clamped;
    if (threadStore.compareSiblingIndex[parentKey] == clamped) {
      threadStore.compareSiblingIndex[parentKey] = clamped > 0
          ? clamped - 1
          : 1;
    }
    threadStore.branchSelectionVersion++;
    threadStore.transitions.invalidateBranch();
    notify(StoreMask.thread);
  }

  List<EngineNode> siblingNodesFor(String parentKey) {
    final cached = threadStore.compareSiblingsByParent[parentKey];
    if (cached != null) return cached;
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.siblingIds.length <= 1) {
      return const <EngineNode>[];
    }
    unawaited(_hydrateCompareSiblings(parentKey));
    final tid = threadStore.activeThread?.id ?? '';
    return [
      for (final id in pager.siblingIds)
        threadStore.nodeById(id) ??
            EngineNode(
              id: id,
              threadId: tid,
              parentId: parentKey == '__root__' ? null : parentKey,
              role: 'assistant',
              content: '',
              createdAtMs: 0,
            ),
    ];
  }

  int descendantCountFor(String rootNodeId) =>
      threadStore.compareDescendantsById[rootNodeId] ?? 1;

  Future<void> _hydrateCompareSiblings(String parentKey) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final all = await gateway.listNodes(tid);
    if (session.disposed || threadStore.activeThread?.id != tid) return;
    final loaded = <String>{for (final n in all) n.id};
    final byParent = <String, List<EngineNode>>{};
    for (final n in all) {
      final k = n.parentId != null && loaded.contains(n.parentId)
          ? n.parentId!
          : '__root__';
      (byParent[k] ??= <EngineNode>[]).add(n);
    }
    final siblings = byParent[parentKey] ?? const <EngineNode>[];
    threadStore.compareSiblingsByParent[parentKey] = siblings;
    for (final s in siblings) {
      var count = 0;
      final stack = <String>[s.id];
      final visited = <String>{};
      while (stack.isNotEmpty && count < 512) {
        final id = stack.removeLast();
        if (!visited.add(id)) continue;
        count++;
        for (final child in byParent[id] ?? const <EngineNode>[]) {
          stack.add(child.id);
        }
      }
      threadStore.compareDescendantsById[s.id] = count;
    }
    notify(StoreMask.thread);
  }

  bool isComparingBranch(String parentKey) =>
      threadStore.comparingBranchParents.contains(parentKey);

  int? compareSiblingIndexFor(String parentKey) =>
      threadStore.compareSiblingIndex[parentKey];

  void toggleBranchCompare(String parentKey) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    if (threadStore.comparingBranchParents.remove(parentKey)) {
      threadStore.compareSiblingsByParent.remove(parentKey);
      if (threadStore.comparingBranchParents.isEmpty) {
        threadStore.compareDescendantsById.clear();
      }
    } else {
      threadStore.comparingBranchParents.add(parentKey);
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    notify(StoreMask.thread);
  }

  void setCompareBranchIndex(String parentKey, int index) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    threadStore.compareSiblingIndex[parentKey] = index.clamp(
      0,
      pager.total - 1,
    );
    threadStore.comparingBranchParents.add(parentKey);
    if (!threadStore.compareSiblingsByParent.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    notify(StoreMask.thread);
  }

  void toggleLatestForkCompare() {
    for (final node in visibleBranchNodes.reversed) {
      final info = branchInfoFor(node);
      if (info != null) {
        toggleBranchCompare(info.parentKey);
        revealRequest
          ..value = null
          ..value = node.id;
        return;
      }
    }
  }

  void jumpToPreviousUserPrompt() {
    final prompts = visibleBranchNodes
        .where((n) => n.role == 'user')
        .toList(growable: false);
    if (prompts.isEmpty) return;
    final lastId = threadStore.lastJumpedPromptNodeId;
    final idx = lastId == null
        ? prompts.length - 1
        : prompts.indexWhere((n) => n.id == lastId);
    final nextIdx = idx <= 0 ? prompts.length - 1 : idx - 1;
    final target = prompts[nextIdx];
    threadStore.lastJumpedPromptNodeId = target.id;
    revealRequest
      ..value = null
      ..value = target.id;
  }

  void selectSiblingNodeById(String parentKey, String nodeId) {
    final pager = threadStore.branchPagerForParent(parentKey);
    final idx = pager?.siblingIds.indexOf(nodeId) ?? -1;
    if (idx < 0) return;
    threadStore.selectedChildIndex[parentKey] = idx;
    threadStore.branchSelectionVersion++;
    threadStore.transitions.invalidateBranch();
    notify(StoreMask.threadCtx);
  }

  // --- Context Limit & Model Capabilities ---

  int? get activeContextLimitOrFetch {
    _ensureContextLimit();
    return activeContextLimit;
  }

  int? get activeContextLimit => catalog.contextLimitModel == _contextLimitKey
      ? catalog.contextLimit
      : null;

  EngineModelCatalogInfo? get activeModelInfo {
    _ensureContextLimit();
    return catalog.contextLimitModel == _contextLimitKey
        ? catalog.modelInfo
        : null;
  }

  String get _contextLimitKey =>
      '${activeProvider?.id ?? ''}\n${_self.activeModelId}';

  void _ensureContextLimit() {
    final pid = activeProvider?.id ?? '',
        model = _self.activeModelId,
        key = _contextLimitKey;
    if (pid.isEmpty || model.isEmpty || key == catalog.contextLimitModel) {
      return;
    }
    catalog
      ..contextLimitModel = key
      ..contextLimit = null
      ..modelInfo = null;
    void fetch<T>(String tag, Future<T> future, void Function(T) assign) =>
        unawaited(
          future
              .then((v) {
                if (catalog.contextLimitModel != key) return;
                assign(v);
                notify(StoreMask.provider);
              })
              .catchError((Object e) => noteNonFatal(tag, e)),
        );
    fetch('model_info', gateway.lookupModelCatalogInfo(pid, model), (v) {
      catalog.modelInfo = v;
      shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: catalog.contextLimit,
        supportsVision: v?.readsImages ?? false,
        supportsTools: v?.writesText ?? true,
        supportsThinking: v?.reasoning ?? false,
      );
    });
    fetch('context_limit', gateway.modelContextTokens(pid, model), (v) {
      catalog.contextLimit = v;
      final info = catalog.modelInfo;
      shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: v,
        supportsVision: info?.readsImages ?? false,
        supportsTools: info?.writesText ?? true,
        supportsThinking: info?.reasoning ?? false,
      );
    });
  }

  // --- Agent Runs & Projects ---

  Future<bool> refreshAgentRuns() => runNonFatal('list_agent_runs', () async {
    final snapshotSeq = session.nextRunSnapshotSeq();
    final (active, recent) = await (
      gateway.listAgentRuns(onlyActive: true),
      gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
    ).wait;
    if (session.disposed) return false;
    final activeChanged = _self.agentRunController.applyRunsSnapshot(
      active,
      recent,
      snapshotSeq: snapshotSeq,
    );
    notify(activeChanged ? StoreMask.run : StoreMask.session);
    return true;
  }, false);

  List<EngineProject> get projects => catalog.projects;

  Future<void> moveThreadToProject(String threadId, String? projectId) =>
      guardVoid(() async {
        await gateway.moveThreadsToProjectBatch([threadId], projectId);
        await _reloadProjectsAndChats();
      });

  Future<void> createChatInProject(String projectId) =>
      _self.createNewFolio(projectId: projectId);

  Future<void> _reloadProjectsAndChats({int extraMask = 0}) async {
    final threads = await gateway.listThreads();
    threadStore
      ..threads = threads
      ..syncActiveThreadFromList();
    syncChatFolder();
    notify(StoreMask.thread | StoreMask.catalog | extraMask);
  }

  void syncChatFolder() {
    if (workspaceRootPath.trim() != threadStore.branchRoot) {
      unawaited(_self.threadWorkspaceController.refreshGitBranch());
    }
  }

  // --- Windowed History Paging & Thread Metadata ---

  Future<({List<EngineNode> nodes, bool earlier})> loadNodes(
    String threadId, {
    int keep = 0,
  }) async {
    final nodes = <EngineNode>[];
    String? before;
    while (true) {
      final page = await gateway.listNodesWindow(
        threadId: threadId,
        beforeNodeId: before,
        limit: ThreadStore.kFeedPage + 1,
      );
      final more = page.length > ThreadStore.kFeedPage;
      nodes.insertAll(0, more ? page.sublist(1) : page);
      if (!more) return (nodes: nodes, earlier: false);
      if (nodes.length >= keep) return (nodes: nodes, earlier: true);
      before = nodes.first.id;
    }
  }

  Future<bool> loadEarlierNodes() async {
    final thread = threadStore.activeThread?.id;
    final anchor = threadStore.oldestLoadedNodeId;
    if (thread == null ||
        anchor == null ||
        !threadStore.hasEarlierNodes ||
        threadStore.loadingEarlierNodes) {
      return false;
    }
    threadStore.loadingEarlierNodes = true;
    try {
      return await guardOr<bool>(false, () async {
        final page = await gateway.listNodesWindow(
          threadId: thread,
          beforeNodeId: anchor,
          limit: ThreadStore.kFeedPage + 1,
        );
        if (threadStore.activeThread?.id != thread ||
            threadStore.oldestLoadedNodeId != anchor) {
          return false;
        }
        final more = page.length > ThreadStore.kFeedPage;
        final trimmed = more ? page.sublist(1) : page;
        if (trimmed.isEmpty) return false;
        final prevLimit = threadStore.activeWindowLimit;
        threadStore
          ..activeWindowLimit = prevLimit + trimmed.length
          ..selectedChildIndex.remove('__root__')
          ..branchSelectionVersion += 1;
        await loadEarlierRenderProjectionPage(
          _self,
          fromNodeId: trimmed.first.id,
        );
        if (!more) {
          threadStore.partialThreadSpendMicros = null;
        }
        notify(StoreMask.thread);
        return true;
      });
    } finally {
      threadStore.loadingEarlierNodes = false;
    }
  }

  Future<void> loadEarlierUntil(bool Function() found) async {
    while (!found() && threadStore.hasEarlierNodes) {
      if (!await loadEarlierNodes()) return;
    }
  }

  Future<int> _refreshActiveThreadMeta(
    String tag,
    Future<bool> Function(String tid, bool Function() isAlive) loader, {
    bool notifyOnComplete = true,
    int mask = StoreMask.thread,
  }) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return 0;
    final gen = threadEpoch;
    return runNonFatal(tag, () async {
      if (!await loader(tid, () => isStillOn(tid, gen))) return 0;
      if (notifyOnComplete) notify(mask);
      return mask;
    }, 0);
  }

  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'thread_summary',
        (tid, alive) => threadStore.loadThreadSummary(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
        mask: StoreMask.panel,
      );

  Future<int> refreshTreeOutline({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'tree_outline',
        (tid, alive) => threadStore.loadTreeOutline(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
      );

  Future<EngineResolveContextResponse> resolveContextMentions(
    List<EngineContextMentionRequest> mentions,
  ) {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null || mentions.isEmpty) {
      return Future<EngineResolveContextResponse>.value(
        const EngineResolveContextResponse(),
      );
    }
    return gateway.resolveContextMentions(threadId, mentions);
  }
}
