import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import '../../chat/markdown/markdown_frame_cache.dart';
import 'folio_controller.dart';
import 'stores/render_projection_sync.dart'
    show renderProjectionKeyFor, seedThreadRenderProjection;

/// Coordinates thread activation, render projection commits, and post-run
/// thread snapshot refreshes.
class ThreadActivationController {
  ThreadActivationController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  ({String threadId, int rev})? _pendingViewedRev;

  ({String threadId, int rev})? takePendingViewedRev() {
    final pending = _pendingViewedRev;
    _pendingViewedRev = null;
    return pending;
  }

  bool isStillOn(String threadId, int generation) =>
      _folio.isCurrentEpoch(generation) && _ts.activeThread?.id == threadId;

  Future<void> refreshAfterRun(String threadId) => _folio.guardVoid(() async {
    final active = _ts.activeThread?.id == threadId;
    final generation = _folio.threadEpoch;
    final snapshotSeq = _ses.nextRunSnapshotSeq();
    final (
      threads,
      spend,
      health,
      stats,
      activeRuns,
      recentRuns,
      power,
      snap,
    ) = await (
      _gw.listThreads(),
      _gw.getWalletDailySpendMicros(),
      _gw.getHealth(),
      _gw.getStorageStats(),
      _gw.listAgentRuns(onlyActive: true),
      _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
      _gw.powerGuardStatus(),
      active
          ? _gw.loadThreadSnapshot(
              EngineThreadSnapshotRequest(
                threadId: threadId,
                nodeWindowLimit: _ts.activeWindowLimit < ThreadStore.kFeedPage
                    ? ThreadStore.kFeedPage
                    : _ts.activeWindowLimit,
                selectedChildren: Map<String, int>.of(_ts.selectedChildIndex),
                showThinkingCards: _prefs.uiPrefs.showThinkingCards,
                showToolCards: _prefs.uiPrefs.showToolCards,
                isStreaming: _folio.isThreadStreaming(threadId),
                includeThreadSummary: _prefs.workbenchOpen,
              ),
            )
          : Future<EngineThreadSnapshot?>.value(),
    ).wait;
    _ts
      ..threads = threads
      ..syncActiveThreadFromList();
    _cat.walletDailySpendMicros = spend;
    _ses.health = health;
    _cat.storageStats = stats;
    final activeChanged = _folio.agentRunController.applyRunsSnapshot(
      activeRuns,
      recentRuns,
      snapshotSeq: snapshotSeq,
      preserveStarted: true,
    );
    _ses.powerStatus = power;
    if (snap != null && isStillOn(threadId, generation)) {
      final activeThread = _ts.activeThread;
      if (activeThread != null) {
        _ts.commitThreadSnapshot(
          activeThread,
          snap,
          preserveBranchSelection: true,
        );
        _cat.library.checkpointsSlot.succeed(threadId);
        _cat.library.chatFiles = snap.chatFiles;
        _cat.library.chatFilesSlot.succeed(threadId);
        _ses.setPendingSteeringFor(threadId, snap.pendingSteering);
        _ses.chatState
          ..excluded = snap.excludedNodeIds.toSet()
          ..goal = snap.goal
          ..threadPersistentOverride = snap.persistentOverride
          ..backgroundTasks = snap.backgroundTasks;
        seedThreadRenderProjection(_folio, threadId, snap.renderProjection);
      }
    }
    _folio.notify(
      StoreMask.thread |
          StoreMask.catalog |
          (activeChanged
              ? StoreMask.run
              : (snap != null ? StoreMask.sessionComposer : StoreMask.session)),
    );
  }, threadId: threadId);

  Future<void> activateThread(
    EngineThread thread, {
    bool deferExtras = false,
    EngineBootSnapshot? snapshot,
  }) async {
    final token = _ts.transitions.beginSwitch(thread.id);
    _ts.ensureOpenTab(thread.id);
    if (snapshot == null) {
      if (!deferExtras) _ses.contextUsageDeferred = false;
      unawaited(_folio.composerDraftController.flushPendingDraft());
    }
    try {
      if (snapshot != null) {
        await _activateFromBootSnapshot(
          thread,
          token,
          snapshot,
          deferExtras: deferExtras,
        );
      } else {
        await _activateFromGateway(thread, token, deferExtras: deferExtras);
      }
      if (_ts.transitions.isCurrentToken(token)) _folio.syncChatFolder();
    } finally {
      _ts.transitions.finishSwitch(token);
    }
  }

  Future<void> _activateFromBootSnapshot(
    EngineThread thread,
    ThreadTransitionToken token,
    EngineBootSnapshot snapshot, {
    required bool deferExtras,
  }) async {
    var proj = snapshot.activeRenderProjection;
    if (proj == null || proj.threadId != thread.id) {
      final fetched = await _loadInitialProjection(
        thread.id,
        limit: snapshot.activeNodes.length > ThreadStore.kFeedPage
            ? snapshot.activeNodes.length
            : ThreadStore.kFeedPage,
      );
      if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
      proj =
          (fetched == null ||
              (fetched.rows.isEmpty && snapshot.activeNodes.isNotEmpty))
          ? null
          : fetched;
    }
    if (proj != null) {
      MarkdownFrameCache.hydrateFromProjection(proj);
    }
    _finalizeThreadCommit(
      thread,
      token.epoch,
      steering: snapshot.activePendingSteering,
      excluded: snapshot.activeExcludedNodeIds,
      goal: snapshot.activeGoal,
      persistentOverride: snapshot.activePersistentOverride,
      backgroundTasks: snapshot.activeBackgroundTasks,
      renderProjection: proj,
      historyRev: snapshot.activeHistoryRev,
      deferExtras: deferExtras,
      commitStore: () {
        _ts.commitSnapshot(thread, snapshot, renderProjection: proj);
        if (proj != null && proj.threadId == thread.id) {
          _ts.renderProjectionKey = renderProjectionKeyFor(_folio, thread.id);
        }
      },
    );
  }

  Future<void> _activateFromGateway(
    EngineThread thread,
    ThreadTransitionToken token, {
    required bool deferExtras,
  }) async {
    await _ts.transitions.awaitDraftSave(thread.id);
    if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
    final query = _folio.search.query;
    final snap = await _gw.loadThreadSnapshot(
      EngineThreadSnapshotRequest(
        threadId: thread.id,
        nodeWindowLimit: ThreadStore.kFeedPage,
        showThinkingCards: _prefs.uiPrefs.showThinkingCards,
        showToolCards: _prefs.uiPrefs.showToolCards,
        isStreaming: _folio.isThreadStreaming(thread.id),
        includeThreadSummary: _prefs.workbenchOpen,
        searchQuery: query.isNotEmpty ? query : null,
      ),
    );
    if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
    _finalizeThreadCommit(
      thread,
      token.epoch,
      steering: snap.pendingSteering,
      excluded: snap.excludedNodeIds,
      goal: snap.goal,
      persistentOverride: snap.persistentOverride,
      backgroundTasks: snap.backgroundTasks,
      chatFiles: snap.chatFiles,
      renderProjection: snap.renderProjection,
      historyRev: snap.historyRev,
      deferExtras: deferExtras,
      commitStore: () => _ts.commitThreadSnapshot(thread, snap),
    );
    if (snap.searchHits != null && _folio.search.query == query) {
      _folio.threadSearchController.refreshInlineFindMatches(
        hits: snap.searchHits,
      );
    }
  }

  void _finalizeThreadCommit(
    EngineThread thread,
    int generation, {
    required List<EngineSteeringMessage> steering,
    required List<String> excluded,
    required EngineThreadGoal? goal,
    required bool? persistentOverride,
    required List<EngineBackgroundTask> backgroundTasks,
    List<EngineChatFile>? chatFiles,
    required EngineRenderProjection? renderProjection,
    required int historyRev,
    required bool deferExtras,
    required VoidCallback commitStore,
  }) {
    final prevThreadId = _ts.activeThread?.id;
    if (prevThreadId != null && prevThreadId != thread.id) {
      MarkdownFolioView.clearParseCache();
    }
    _folio.agentRunController.swapLiveTurnFor(prevThreadId, thread.id);
    _ses.unreadDone.remove(thread.id);
    _ses.activeThreadId = thread.id;
    _cat.activeAssistantId = thread.assistantId;
    commitStore();
    _cat.library.checkpointsSlot.succeed(thread.id);
    if (chatFiles != null) {
      _cat.library.chatFiles = chatFiles;
      _cat.library.chatFilesSlot.succeed(thread.id);
    }
    _ses.setPendingSteeringFor(thread.id, steering);
    _ses.chatState
      ..excluded = excluded.toSet()
      ..goal = goal
      ..threadPersistentOverride = persistentOverride
      ..backgroundTasks = backgroundTasks
      ..sideQuestion = ''
      ..sideAnswer = null;
    if (renderProjection != null) {
      seedThreadRenderProjection(_folio, thread.id, renderProjection);
    }
    _folio.syncContextUsage();
    if (deferExtras) {
      _pendingViewedRev = (threadId: thread.id, rev: historyRev);
    } else if (isStillOn(thread.id, generation)) {
      _pendingViewedRev = null;
      unawaited(
        _folio.agentRunController.markThreadViewed(
          thread.id,
          historyRev: historyRev,
        ),
      );
      _folio.agentRunController.maybeEnsureSubagentRunsLoaded();
    }
  }

  Future<EngineRenderProjection?> _loadInitialProjection(
    String threadId, {
    int limit = ThreadStore.kFeedPage,
  }) async {
    try {
      return await _gw.getThreadRenderProjection(
        EngineRenderProjectionRequest(
          threadId: threadId,
          showThinkingCards: _prefs.uiPrefs.showThinkingCards,
          showToolCards: _prefs.uiPrefs.showToolCards,
          isStreaming: _folio.isThreadStreaming(threadId),
          limit: limit,
        ),
      );
    } on Object catch (e) {
      _folio.noteNonFatal('render_projection', e);
      return null;
    }
  }
}
