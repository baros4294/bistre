import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../chat/markdown/markdown_frame_cache.dart';
import 'folio_controller.dart';
import 'stores/render_projection_sync.dart'
    show isRenderProjectionFresh, seedThreadRenderProjection;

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
  int _appliedThreadSnapshotSeq = 0;
  Future<void>? _inFlightSettingsMetricsRefresh;

  Future<void> refreshStaleSettingsMetrics() {
    if (!_ses.settingsMetricsStale || _ses.disposed) {
      return Future<void>.value();
    }
    return _inFlightSettingsMetricsRefresh ??= () async {
      try {
        final (health, stats) = await (
          _gw.getHealth(),
          _gw.getStorageStats(),
        ).wait;
        if (_ses.disposed) return;
        _ses
          ..health = health
          ..settingsMetricsStale = false;
        _cat.storageStats = stats;
        _folio.notify(StoreMask.session | StoreMask.catalog);
      } catch (e) {
        _folio.noteNonFatal('settings_metrics_refresh', e);
      } finally {
        _inFlightSettingsMetricsRefresh = null;
      }
    }();
  }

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
    final requestedIsStreaming = _folio.isThreadStreaming(threadId);
    final requestedShowThinkingCards = _prefs.uiPrefs.showThinkingCards;
    final requestedShowToolCards = _prefs.uiPrefs.showToolCards;
    final fetchSettingsMetrics = _prefs.settingsOpen;
    final fetchRecentRuns = _prefs.workbenchOpen;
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
      fetchSettingsMetrics ? _gw.getHealth() : Future<EngineHealth?>.value(),
      fetchSettingsMetrics
          ? _gw.getStorageStats()
          : Future<EngineStorageStats?>.value(),
      _gw.listAgentRuns(onlyActive: true),
      fetchRecentRuns
          ? _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit)
          : Future<List<EngineAgentRun>?>.value(),
      _gw.powerGuardStatus(),
      active
          ? _gw.loadThreadSnapshot(
              EngineThreadSnapshotRequest(
                threadId: threadId,
                nodeWindowLimit: _ts.activeWindowLimit < ThreadStore.kFeedPage
                    ? ThreadStore.kFeedPage
                    : _ts.activeWindowLimit,
                selectedChildren: Map<String, int>.of(_ts.selectedChildIndex),
                showThinkingCards: requestedShowThinkingCards,
                showToolCards: requestedShowToolCards,
                isStreaming: requestedIsStreaming,
                includeThreadSummary: _prefs.workbenchOpen,
                includeTreeOutline: true,
              ),
            )
          : Future<EngineThreadSnapshot?>.value(),
    ).wait;
    _ts
      ..threads = threads
      ..syncActiveThreadFromList();
    _cat.walletDailySpendMicros = spend;
    if (fetchSettingsMetrics) {
      _ses
        ..health = health
        ..settingsMetricsStale = false;
      _cat.storageStats = stats;
    } else {
      _ses.settingsMetricsStale = true;
    }
    final activeChanged = _folio.agentRunController.applyRunsSnapshot(
      activeRuns,
      recentRuns ?? const <EngineAgentRun>[],
      snapshotSeq: snapshotSeq,
      preserveStarted: true,
    );
    if (fetchRecentRuns) {
      _ses
        ..fullAgentRunsLoaded = true
        ..recentRunsStale = false;
    } else {
      _ses
        ..fullAgentRunsLoaded = false
        ..recentRunsStale = true;
    }
    _ses.powerStatus = power;
    if (snap != null &&
        isStillOn(threadId, generation) &&
        snapshotSeq >= _appliedThreadSnapshotSeq) {
      _appliedThreadSnapshotSeq = snapshotSeq;
      final activeThread = _ts.activeThread;
      if (activeThread != null) {
        _ts.commitThreadSnapshot(
          activeThread,
          snap,
          preserveBranchSelection: true,
          applyRenderProjection: false,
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
        seedThreadRenderProjection(
          _folio,
          threadId,
          snap.renderProjection,
          requestedIsStreaming: requestedIsStreaming,
          requestedShowThinkingCards: requestedShowThinkingCards,
          requestedShowToolCards: requestedShowToolCards,
        );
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
      if (_ts.transitions.isCurrentToken(token))
        _folio.diagnosticsController.syncChatFolder();
    } finally {
      _ts.transitions.finishSwitch(token);
    }
  }

  /// Synchronously commits [snapshot] when its pre-projected active-thread
  /// render projection already matches [thread], avoiding any async frame gap.
  bool activateFromBootSnapshotSync(
    EngineThread thread,
    EngineBootSnapshot snapshot, {
    required bool deferExtras,
  }) {
    final proj = snapshot.activeRenderProjection;
    if (proj == null || proj.threadId != thread.id) return false;
    final token = _ts.transitions.beginSwitch(thread.id);
    try {
      _commitPreprojectedBootSnapshot(
        thread,
        token,
        snapshot,
        proj,
        requestedIsStreaming: false,
        requestedShowThinkingCards: _prefs.uiPrefs.showThinkingCards,
        requestedShowToolCards: _prefs.uiPrefs.showToolCards,
        deferExtras: deferExtras,
      );
      if (_ts.transitions.isCurrentToken(token))
        _folio.diagnosticsController.syncChatFolder();
      return true;
    } finally {
      _ts.transitions.finishSwitch(token);
    }
  }

  void _commitPreprojectedBootSnapshot(
    EngineThread thread,
    ThreadTransitionToken token,
    EngineBootSnapshot snapshot,
    EngineRenderProjection? proj, {
    required bool requestedIsStreaming,
    required bool requestedShowThinkingCards,
    required bool requestedShowToolCards,
    required bool deferExtras,
  }) {
    _finalizeThreadCommit(
      thread,
      token.epoch,
      steering: snapshot.activePendingSteering,
      excluded: snapshot.activeExcludedNodeIds,
      goal: snapshot.activeGoal,
      persistentOverride: snapshot.activePersistentOverride,
      backgroundTasks: snapshot.activeBackgroundTasks,
      renderProjection: proj,
      requestedIsStreaming: requestedIsStreaming,
      requestedShowThinkingCards: requestedShowThinkingCards,
      requestedShowToolCards: requestedShowToolCards,
      historyRev: snapshot.activeHistoryRev,
      deferExtras: deferExtras,
      commitStore: () {
        final fresh =
            proj != null &&
            isRenderProjectionFresh(
              _folio,
              requestedIsStreaming: requestedIsStreaming,
              requestedShowThinkingCards: requestedShowThinkingCards,
              requestedShowToolCards: requestedShowToolCards,
            );
        _ts.commitSnapshot(
          thread,
          snapshot,
          renderProjection: fresh ? proj : null,
        );
      },
    );
  }

  Future<void> _activateFromBootSnapshot(
    EngineThread thread,
    ThreadTransitionToken token,
    EngineBootSnapshot snapshot, {
    required bool deferExtras,
  }) async {
    var proj = snapshot.activeRenderProjection;
    var requestedIsStreaming = false;
    var requestedShowThinkingCards = _prefs.uiPrefs.showThinkingCards;
    var requestedShowToolCards = _prefs.uiPrefs.showToolCards;
    if (proj == null || proj.threadId != thread.id) {
      requestedIsStreaming = _folio.isThreadStreaming(thread.id);
      requestedShowThinkingCards = _prefs.uiPrefs.showThinkingCards;
      requestedShowToolCards = _prefs.uiPrefs.showToolCards;
      final fetched = await _loadInitialProjection(
        thread.id,
        isStreaming: requestedIsStreaming,
        showThinkingCards: requestedShowThinkingCards,
        showToolCards: requestedShowToolCards,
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
    _commitPreprojectedBootSnapshot(
      thread,
      token,
      snapshot,
      proj,
      requestedIsStreaming: requestedIsStreaming,
      requestedShowThinkingCards: requestedShowThinkingCards,
      requestedShowToolCards: requestedShowToolCards,
      deferExtras: deferExtras,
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
    final requestedIsStreaming = _folio.isThreadStreaming(thread.id);
    final requestedShowThinkingCards = _prefs.uiPrefs.showThinkingCards;
    final requestedShowToolCards = _prefs.uiPrefs.showToolCards;
    final snap = await _gw.loadThreadSnapshot(
      EngineThreadSnapshotRequest(
        threadId: thread.id,
        nodeWindowLimit: ThreadStore.kFeedPage,
        showThinkingCards: requestedShowThinkingCards,
        showToolCards: requestedShowToolCards,
        isStreaming: requestedIsStreaming,
        includeThreadSummary: _prefs.workbenchOpen,
        includeTreeOutline: true,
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
      requestedIsStreaming: requestedIsStreaming,
      requestedShowThinkingCards: requestedShowThinkingCards,
      requestedShowToolCards: requestedShowToolCards,
      historyRev: snap.historyRev,
      deferExtras: deferExtras,
      commitStore: () => _ts.commitThreadSnapshot(
        thread,
        snap,
        applyRenderProjection: isRenderProjectionFresh(
          _folio,
          requestedIsStreaming: requestedIsStreaming,
          requestedShowThinkingCards: requestedShowThinkingCards,
          requestedShowToolCards: requestedShowToolCards,
        ),
      ),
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
    required bool requestedIsStreaming,
    required bool requestedShowThinkingCards,
    required bool requestedShowToolCards,
    required int historyRev,
    required bool deferExtras,
    required VoidCallback commitStore,
  }) {
    final prevThreadId = _ts.activeThread?.id;
    if (renderProjection != null) {
      MarkdownFrameCache.hydrateFromProjection(renderProjection);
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
      seedThreadRenderProjection(
        _folio,
        thread.id,
        renderProjection,
        requestedIsStreaming: requestedIsStreaming,
        requestedShowThinkingCards: requestedShowThinkingCards,
        requestedShowToolCards: requestedShowToolCards,
      );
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
      if (_ts.treeOutline.isEmpty && _ts.visibleBranchNodes.isNotEmpty) {
        unawaited(_folio.historyWindowController.refreshTreeOutline());
      }
    }
  }

  Future<EngineRenderProjection?> _loadInitialProjection(
    String threadId, {
    required bool isStreaming,
    required bool showThinkingCards,
    required bool showToolCards,
    int limit = ThreadStore.kFeedPage,
  }) async {
    try {
      return await _gw.getThreadRenderProjection(
        EngineRenderProjectionRequest(
          threadId: threadId,
          showThinkingCards: showThinkingCards,
          showToolCards: showToolCards,
          isStreaming: isStreaming,
          limit: limit,
        ),
      );
    } on Object catch (e) {
      _folio.noteNonFatal('render_projection', e);
      return null;
    }
  }
}
