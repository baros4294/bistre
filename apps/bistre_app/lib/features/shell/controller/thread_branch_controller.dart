import 'dart:async';
import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';
import 'stores/render_projection_sync.dart';

/// Manages DAG branch navigation, unfolding, node reveal/window jumps, context
/// compaction, per-thread KV extras/pins, grounding sources, and branch todos.
class ThreadBranchController {
  ThreadBranchController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;

  int _kvExtrasSeq = 0;
  int _todoRefreshSeq = 0;
  int _todoOptimisticSeq = 0;
  bool _todoRefreshInFlight = false;

  Map<String, EngineNode> get unfoldedNodesById => _ts.unfoldedNodesById;
  List<EngineGroundingSource> get threadGrounding => _ts.threadGrounding;
  List<EngineTodoItemRecord> get activeTodos => _ts.activeTodos;
  bool get hasInFlightTodoRefresh => _todoRefreshInFlight;

  bool isUnfoldingBranch(String rowKey) =>
      _ts.unfoldingBranchKeys.contains(rowKey);

  List<EngineGroundingSource> groundingFor(String nodeId) =>
      _ts.groundingByNode[nodeId] ?? const <EngineGroundingSource>[];

  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) {
    final startSeq = ++_kvExtrasSeq;
    final startVersion = _ts.threadExtrasVersion;
    bool isStale() =>
        !_folio.isCurrentEpoch(generation) ||
        startSeq != _kvExtrasSeq ||
        startVersion != _ts.threadExtrasVersion;
    return _folio.runNonFatal('thread_kv_extras_load', () async {
      final (rawPins, rawLimit, rawPrefill) = await (
        _gw.getKvMeta('thread_pinned_nodes:$threadId'),
        _gw.getKvMeta('thread_spend_limit:$threadId'),
        _gw.getKvMeta('thread_reply_prefill:$threadId'),
      ).wait;
      if (isStale()) return 0;
      final pins = decodeKvStringList(rawPins)?.toSet() ?? <String>{};
      final pinnedNodes = pins.isEmpty
          ? const <EngineNode>[]
          : await _gw.listPinnedNodes(threadId);
      if (isStale()) return 0;
      final pinsChanged =
          _ts.pinnedNodeIds.length != pins.length ||
          !_ts.pinnedNodeIds.containsAll(pins);
      if (pinsChanged) _ts.threadExtrasVersion++;
      _ts
        ..pinnedNodeIds = pins
        ..pinnedNodesCache = pinnedNodes
        ..replyPrefill = rawPrefill ?? ''
        ..activeChatSpendLimitMicros = int.tryParse((rawLimit ?? '').trim());
      if (notifyOnComplete) _folio.notify(StoreMask.thread);
      return StoreMask.thread;
    }, 0);
  }

  Future<void> togglePinNode(String nodeId) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final next = Set<String>.from(_ts.pinnedNodeIds);
    final pinned = next.add(nodeId);
    if (!pinned) next.remove(nodeId);
    _ts.threadExtrasVersion++;
    _ts.pinnedNodeIds = next;
    if (!pinned) {
      _ts.pinnedNodesCache = [
        for (final n in _ts.pinnedNodesCache)
          if (n.id != nodeId) n,
      ];
    } else if (!_ts.pinnedNodesCache.any((n) => n.id == nodeId)) {
      if (_ts.nodeById(nodeId) case final n?) {
        _ts.pinnedNodesCache = [..._ts.pinnedNodesCache, n];
      }
    }
    _folio.notify(StoreMask.thread);
    await _folio.nonFatalVoid('toggle_pin_node', () async {
      await _gw.setKvMeta(
        'thread_pinned_nodes:$tid',
        jsonEncode(next.toList(growable: false)),
      );
      _folio.showToast(pinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
    });
  }

  Future<void> setActiveChatSpendLimitMicros(int? micros) async {
    final tid = _ts.activeThread?.id;
    final prev = _ts.activeChatSpendLimitMicros;
    _ts.threadExtrasVersion++;
    _ts.activeChatSpendLimitMicros = micros;
    _folio.notify(StoreMask.thread);
    if (tid == null) return;
    await persistControllerKv(
      _folio,
      'thread_spend_limit:$tid',
      micros == null ? '' : '$micros',
      savedToastKey: L10nKey.toastSettingsSaved,
      revert: () {
        if (_ts.activeThread?.id == tid &&
            _ts.activeChatSpendLimitMicros == micros) {
          _ts.threadExtrasVersion++;
          _ts.activeChatSpendLimitMicros = prev;
        }
      },
    );
  }

  Future<void> toggleContextStartPin(String nodeId) async {
    final active = _ts.activeThread;
    if (active == null) return;
    final nextPin = _ts.pinnedContextNodeId == nodeId ? null : nodeId;
    await _folio.guardVoid(() async {
      _ts.pinnedContextNodeId = await _gw.setContextStartPin(
        threadId: active.id,
        nodeId: nextPin,
      );
      _folio.showToast(
        nextPin != null ? L10nKey.toastPinned : L10nKey.toastUnpinned,
      );
      _folio.notify(StoreMask.threadCtx);
    });
  }

  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return 0;
    return _folio.runNonFatal('thread_grounding', () async {
      final sources = await _gw.listThreadGrounding(threadId);
      if (!_folio.isCurrentThread(threadId, generation)) return 0;
      _ts.threadGrounding = sources;
      final byNode = <String, List<EngineGroundingSource>>{};
      for (final s in sources) {
        (byNode[s.nodeId] ??= <EngineGroundingSource>[]).add(s);
      }
      _ts.groundingByNode = byNode;
      if (notifyOnComplete) _folio.notify(StoreMask.thread);
      return StoreMask.thread;
    }, 0);
  }

  Future<int> refreshTodos({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = _ts.activeThread?.id;
    final seq = ++_todoRefreshSeq;
    if (threadId == null) {
      _todoRefreshInFlight = false;
      if (_ts.activeTodos.isNotEmpty) {
        _ts.activeTodos = const <EngineTodoItemRecord>[];
        if (notifyOnComplete) _folio.notify(StoreMask.thread);
        return StoreMask.thread;
      }
      return 0;
    }
    final branch = _ts.transitions.branchTokenFor(epoch: generation);
    final headNodeId = _folio.visibleBranchNodes.lastOrNull?.id;
    _todoRefreshInFlight = true;
    try {
      return await _folio.runNonFatal('list_todos_for_branch', () async {
        final items = await _gw.listTodosForBranch(
          threadId,
          headNodeId: headNodeId,
        );
        if (seq != _todoRefreshSeq ||
            !_folio.isSameBranchState(threadId, branch)) {
          return 0;
        }
        _ts.activeTodos = List<EngineTodoItemRecord>.unmodifiable(items);
        if (notifyOnComplete) _folio.notify(StoreMask.thread);
        return StoreMask.thread;
      }, 0);
    } finally {
      if (seq == _todoRefreshSeq) _todoRefreshInFlight = false;
    }
  }

  void _setActiveTodos(List<EngineTodoItemRecord> items) {
    _ts.activeTodos = List<EngineTodoItemRecord>.unmodifiable(items);
    _folio.notify(StoreMask.thread);
  }

  void _rollbackTodoMutation(
    String threadId,
    BranchStateToken branch,
    List<EngineTodoItemRecord> previous,
    String where,
    Object err,
  ) {
    _folio.noteNonFatal(where, err);
    if (!_folio.isSameBranchState(threadId, branch)) return;
    _setActiveTodos(previous);
    _folio.fail(err, threadId: threadId);
  }

  Future<EngineTodoItemRecord?> createTodo(
    String title, {
    String details = '',
    String status = 'pending',
    int priority = 0,
    List<EngineTodoProofLink> proofLinks = const <EngineTodoProofLink>[],
  }) async {
    final trimmed = title.trim();
    final threadId = _ts.activeThread?.id;
    if (threadId == null || trimmed.isEmpty) return null;
    final branch = _ts.transitions.branchTokenFor();
    final leafNodeId = _folio.visibleBranchNodes.lastOrNull?.id;
    final completedAnchor = status == 'completed' ? leafNodeId : null;
    final prev = _ts.activeTodos;
    final tempId = '__optimistic_todo_${++_todoOptimisticSeq}';
    final nowMs = _folio.now().millisecondsSinceEpoch;
    final optimistic = EngineTodoItemRecord(
      id: tempId,
      threadId: threadId,
      title: trimmed,
      details: details,
      status: status,
      priority: priority,
      position: prev.isEmpty ? 0 : prev.last.position + 1,
      createdAtNodeId: leafNodeId,
      completedAtNodeId: completedAnchor,
      proofLinks: proofLinks,
      createdAtMs: nowMs,
      updatedAtMs: nowMs,
    );
    _setActiveTodos(<EngineTodoItemRecord>[...prev, optimistic]);
    try {
      final created = await _gw.createTodo(
        threadId: threadId,
        title: trimmed,
        details: details,
        status: status,
        priority: priority,
        createdAtNodeId: leafNodeId,
        completedAtNodeId: completedAnchor,
        proofLinks: proofLinks,
      );
      if (!_folio.isSameBranchState(threadId, branch)) return created;
      _setActiveTodos(<EngineTodoItemRecord>[
        for (final item in _ts.activeTodos)
          if (item.id == tempId) created else item,
      ]);
      return created;
    } on Object catch (err) {
      _rollbackTodoMutation(threadId, branch, prev, 'create_todo', err);
      return null;
    }
  }

  Future<EngineTodoItemRecord?> toggleTodoStatus(String todoId) {
    final current = _ts.activeTodos.where((t) => t.id == todoId).firstOrNull;
    if (current == null) return Future<EngineTodoItemRecord?>.value();
    final nextStatus = current.isCompleted ? 'pending' : 'completed';
    return updateTodo(
      todoId,
      status: nextStatus,
      completedAtNodeId: nextStatus == 'completed'
          ? _folio.visibleBranchNodes.lastOrNull?.id
          : null,
    );
  }

  Future<EngineTodoItemRecord?> updateTodo(
    String todoId, {
    String? title,
    String? details,
    String? status,
    int? priority,
    int? position,
    String? completedAtNodeId,
    List<EngineTodoProofLink>? proofLinks,
  }) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return null;
    final prev = _ts.activeTodos;
    final idx = prev.indexWhere((t) => t.id == todoId);
    if (idx < 0) return null;
    final trimmedTitle = title?.trim();
    if (title != null && (trimmedTitle == null || trimmedTitle.isEmpty)) {
      return null;
    }
    final branch = _ts.transitions.branchTokenFor();
    final effectiveCompleted = status == 'completed'
        ? (completedAtNodeId ?? _folio.visibleBranchNodes.lastOrNull?.id)
        : completedAtNodeId;
    final clearCompleted =
        status != null && status != 'completed' && effectiveCompleted == null;
    final optimistic = prev[idx].copyWith(
      title: trimmedTitle,
      details: details,
      status: status,
      priority: priority,
      position: position,
      completedAtNodeId: effectiveCompleted,
      clearCompletedAtNodeId: clearCompleted,
      proofLinks: proofLinks,
    );
    _setActiveTodos(<EngineTodoItemRecord>[
      for (var i = 0; i < prev.length; i++)
        if (i == idx) optimistic else prev[i],
    ]);
    try {
      final updated = await _gw.updateTodo(
        todoId,
        title: trimmedTitle,
        details: details,
        status: status,
        priority: priority,
        position: position,
        completedAtNodeId: effectiveCompleted,
        proofLinks: proofLinks,
      );
      if (!_folio.isSameBranchState(threadId, branch)) return updated;
      _setActiveTodos(<EngineTodoItemRecord>[
        for (final item in _ts.activeTodos)
          if (item.id == todoId) updated else item,
      ]);
      return updated;
    } on Object catch (err) {
      _rollbackTodoMutation(threadId, branch, prev, 'update_todo', err);
      return null;
    }
  }

  Future<bool> deleteTodo(String todoId) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return false;
    final prev = _ts.activeTodos;
    if (!prev.any((t) => t.id == todoId)) return false;
    final branch = _ts.transitions.branchTokenFor();
    _setActiveTodos(<EngineTodoItemRecord>[
      for (final item in prev)
        if (item.id != todoId) item,
    ]);
    try {
      return await _gw.deleteTodo(todoId);
    } on Object catch (err) {
      _rollbackTodoMutation(threadId, branch, prev, 'delete_todo', err);
      return false;
    }
  }

  Future<bool> unfoldBranch({
    required String rowKey,
    required String foldedBranchHead,
    String? foldNodeId,
  }) => unfoldThreadBranch(
    _folio,
    rowKey: rowKey,
    foldedBranchHead: foldedBranchHead,
    foldNodeId: foldNodeId,
  );

  Future<EngineContextBreakdown> contextBreakdownWithDraft(String draft) async {
    _ses.contextUsageDeferred = false;
    final thread = _ts.activeThread?.id;
    final leaf = _folio.visibleBranchNodes.lastOrNull?.id;
    if (thread == null || leaf == null) return _folio.contextBreakdown.value;
    return _gw.contextBreakdown(thread, leaf, draft: draft);
  }

  Future<bool> compactActiveThread({
    int keepRecentTurns = 4,
    int? targetTokens,
  }) async {
    final active = _ts.activeThread;
    if (active == null || _folio.isThreadStreaming(active.id)) {
      if (!_ses.disposed) _folio.showToast(L10nKey.chatCompactNoop);
      return false;
    }
    try {
      final result = await _gw.pruneThreadContext(
        threadId: active.id,
        keepRecentTurns: keepRecentTurns,
        targetTokens: targetTokens,
      );
      if (_ses.disposed || _ts.activeThread?.id != active.id) return false;
      final summary = result.handoffSummary?.trim() ?? '';
      final shrunk = result.pruned && result.tokensAfter < result.tokensBefore;
      if (shrunk && (result.reachedTarget || summary.isEmpty)) {
        final excluded = await _gw.listExcludedNodes(active.id);
        await _folio.reloadActiveNodes(active.id);
        if (_ses.disposed || _ts.activeThread?.id != active.id) return false;
        _ses.chatState.excluded = excluded.toSet();
        await _refreshContextBreakdownNow(active.id);
        _folio.showToast(L10nKey.chatCompactDone);
        _folio.notify(StoreMask.threadCtx | StoreMask.session | StoreMask.feed);
        return true;
      }
      if (!result.reachedTarget && summary.isNotEmpty) {
        return await _startContinuationThread(active, summary);
      }
      _folio.showToast(L10nKey.chatCompactNoop);
      return false;
    } on Object catch (err) {
      _folio.noteNonFatal('compact_active_thread', err);
      if (!_ses.disposed) _folio.showToast(L10nKey.chatCompactNoop);
      return false;
    }
  }

  Future<void> _refreshContextBreakdownNow(String threadId) async {
    final leaf = _folio.visibleBranchNodes.lastOrNull?.id;
    _ts.contextUsageKey = null;
    if (leaf == null) {
      _ts.contextBreakdown.value = EngineContextBreakdown.empty;
      return;
    }
    final seq = ++_ts.contextUsageSeq;
    final usage = await _gw.contextBreakdown(threadId, leaf);
    if (_ses.disposed || seq != _ts.contextUsageSeq) return;
    _ts.contextBreakdown.value = usage;
    _ts.contextUsageKey = '$threadId|$leaf|${_ts.pinnedContextNodeId}';
  }

  Future<bool> _startContinuationThread(
    EngineThread source,
    String summary,
  ) async {
    final created = await _gw.createThread(
      source.title.trim().isEmpty ? _ts.defaultThreadTitle : source.title,
      source.mode,
      topic: source.topic,
      assistantId: source.assistantId,
      projectId: source.workspaceId,
    );
    await _gw.appendNode(
      threadId: created.id,
      role: 'system',
      content: summary,
    );
    if (_ses.disposed) return false;
    _ts.upsertThread(created, reorder: true);
    await _folio.threadActivationController.activateThread(created);
    if (_ses.disposed) return false;
    await _refreshContextBreakdownNow(created.id);
    _folio.showToast(L10nKey.toastResumedFromSummary);
    _folio.notify(StoreMask.threadSwitch);
    return true;
  }

  void focusBranchNode(String targetNodeId) {
    for (final row in _ts.renderProjection.rows) {
      final pager = row.branchPager;
      if (pager == null) continue;
      final idx = pager.siblingIds.indexOf(targetNodeId);
      if (idx >= 0) {
        _ts.selectedChildIndex[pager.parentKey] = idx;
        _ts.branchSelectionVersion++;
        _ts.transitions.invalidateBranch();
        _folio.notify(StoreMask.threadCtx);
        return;
      }
    }
    unawaited(_focusBranchNodeFromEngine(targetNodeId));
  }

  Future<void> _focusBranchNodeFromEngine(String targetNodeId) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final all = await _gw.listNodes(tid);
    if (_ses.disposed || _ts.activeThread?.id != tid) return;
    final byId = <String, EngineNode>{for (final n in all) n.id: n};
    final grouped = <String, List<EngineNode>>{};
    for (final n in all) {
      final key = n.parentId != null && byId.containsKey(n.parentId)
          ? n.parentId!
          : '__root__';
      (grouped[key] ??= <EngineNode>[]).add(n);
    }
    var cursor = byId[targetNodeId];
    var guard = 0;
    while (cursor != null && guard < all.length + 1) {
      guard++;
      final parentKey =
          cursor.parentId != null && byId.containsKey(cursor.parentId)
          ? cursor.parentId!
          : '__root__';
      final siblings = grouped[parentKey];
      if (siblings != null) {
        final idx = siblings.indexWhere((s) => s.id == cursor!.id);
        if (idx >= 0) {
          _ts.selectedChildIndex[parentKey] = idx;
          _ts.branchSelectionVersion++;
          _ts.transitions.invalidateBranch();
        }
      }
      cursor = cursor.parentId != null ? byId[cursor.parentId!] : null;
    }
    _folio.notify(StoreMask.threadCtx);
  }

  Future<void> revealNode(String threadId, String nodeId) async {
    if (_ts.activeThread?.id != threadId) {
      await _folio.threadController.selectThread(threadId);
    }
    if (_ts.activeThread?.id != threadId) return;
    if (!_ts.hasNodeId(nodeId)) {
      await _jumpToNodeWindow(threadId, nodeId);
      if (_ts.activeThread?.id != threadId) return;
    }
    if (!_ts.hasNodeId(nodeId)) {
      await _focusBranchNodeFromEngine(nodeId);
      if (_ts.activeThread?.id != threadId) return;
    }
    _folio.revealRequest
      ..value = null
      ..value = nodeId;
  }

  Future<void> _jumpToNodeWindow(
    String threadId,
    String nodeId,
  ) => _folio.nonFatalVoid('reveal_node_window', () async {
    const int kJumpBefore = 30;
    final window = await _gw.listNodesWindowAround(
      threadId: threadId,
      anchorNodeId: nodeId,
      before: kJumpBefore + 1,
    );
    if (_ses.disposed || _ts.activeThread?.id != threadId || window.isEmpty) {
      return;
    }
    final hasEarlier = window.indexWhere((n) => n.id == nodeId) > kJumpBefore;
    final trimmed = hasEarlier ? window.sublist(1) : window;
    final overlapsExisting = trimmed.any((n) => _ts.hasNodeId(n.id));
    final String? fromNodeId;
    final int nextLimit;
    if (overlapsExisting) {
      final newCount = trimmed.where((n) => !_ts.hasNodeId(n.id)).length;
      nextLimit = _ts.renderProjection.rows.length + newCount;
      fromNodeId = _ts.hasNodeId(trimmed.first.id)
          ? _ts.oldestLoadedNodeId
          : trimmed.first.id;
    } else {
      nextLimit = trimmed.length;
      fromNodeId = trimmed.first.id;
    }
    _ts
      ..selectedChildIndex.remove('__root__')
      ..branchSelectionVersion += 1
      ..activeWindowLimit = nextLimit;
    if (!hasEarlier) _ts.partialThreadSpendMicros = null;
    await loadEarlierRenderProjectionPage(
      _folio,
      fromNodeId: fromNodeId,
      limit: nextLimit,
    );
    _folio.notify(StoreMask.thread);
  });
}
