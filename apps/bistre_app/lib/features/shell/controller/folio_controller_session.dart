import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import 'folio_controller_base.dart';
import 'session_store.dart';
import 'stores/thread_workspace_helpers.dart';

/// Engine events, run refreshes, steering, chat switching, and per-chat overrides of
/// [FolioController].
mixin FolioSessionMixin on FolioControllerBase {
  /// Active provider resolved with the same precedence as Rust core (`lib.rs`).
  EngineProvider? get activeProvider => catalog.resolveActiveProvider(
    activeThread: threadStore.activeThread,
    activeAssistant: activeAssistant,
    settings: prefs.settings,
  );

  /// Active model resolved with the same precedence as Rust core (`lib.rs`).
  String get activeModelId => catalog.resolveActiveModelId(
    activeThread: threadStore.activeThread,
    activeAssistant: activeAssistant,
    selectedProvider: activeProvider,
    settings: prefs.settings,
  );

  /// Compact display string for the active provider + model (empty if unconfigured).
  String get activeProviderModelDisplay {
    final p = activeProvider;
    if (p == null || !p.isReady) return '';
    final m = activeModelId;
    return m.isEmpty ? p.name : m;
  }

  // --- Engine Event Bus ---

  void handleEngineEvent(BistreEvent event) {
    if (session.disposed || !session.acceptEventWatermark(event)) return;
    switch (event) {
      case RunStartedEvent():
        session.clearBackoffFor(event.threadId);
        onRunStarted(event.threadId, event.nodeId);
        unawaited(syncAndroidService());
        unawaited(refreshRunsAndPower());
        notify(StoreMask.run);
      case DeltaBatchEvent():
        // Leaf-only update: no notifyListeners() on the hot path.
        if (session.backoffFor(event.threadId) != null) {
          session.clearBackoffFor(event.threadId);
          if (event.threadId == threadStore.activeThread?.id) {
            notify(StoreMask.sessionComposer);
          }
        }
        for (final chunk in event.effectiveChunks) {
          onTextDelta(event.threadId, chunk.textDelta, chunk.nodeId);
        }
      case ThinkingDeltaEvent():
        onThinkingDelta(event.threadId, event.delta, event.nodeId);
      case RunStateChangedEvent() || PowerStatusChangedEvent():
        unawaited(refreshRunsAndPower());
      case SteeringQueueChangedEvent():
        unawaited(_refreshPendingSteering(event.threadId));
      case NodeCommittedEvent():
        onStepCommitted(event.node);
        threadStore.bumpThreadRevision(event.node.threadId);
        if (threadStore.activeThread?.id == event.node.threadId) {
          final exists = threadStore.nodes.any((n) => n.id == event.node.id);
          if (!exists) {
            threadStore.nodes = <EngineNode>[...threadStore.nodes, event.node];
            final parentKey = threadStore.parentKeyOf(event.node);
            final siblings = threadStore.childrenByParent[parentKey];
            if (siblings != null && siblings.isNotEmpty) {
              threadStore.selectedChildIndex[parentKey] = siblings.length - 1;
              threadStore.branchSelectionVersion++;
              threadStore.branchGeneration++;
            }
          }
          notify(StoreMask.threadCtx);
        }
      case RunFinishedEvent():
        onRunFinished(event.threadId, event.nodeId, cancelled: event.cancelled);
        threadStore.bumpThreadRevision(event.threadId);
        if (event.threadId == threadStore.activeThread?.id) {
          unawaited(refreshThreadGrounding());
          // `goal_complete` may have closed the goal; the reply may have created files.
          unawaited(refreshChatActionState());
          unawaited(refreshChatFiles());
          unawaited(refreshCheckpoints());
        }
        unawaited(syncAndroidService());
        if (!event.cancelled && prefs.uiPrefs.desktopNotifyOnComplete) {
          final body = prefs.settings.maskWindowTitleAndNotifications
              ? ''
              : (threadStore.threads
                        .where((t) => t.id == event.threadId)
                        .firstOrNull
                        ?.title ??
                    threadStore.defaultThreadTitle);
          unawaited(() async {
            if (await BistreDesktopHost.isWindowFocused() || session.disposed) {
              return;
            }
            await BistreDesktopHost.showNotification(
              title: 'Bistre',
              body: body,
              playSound: prefs.uiPrefs.desktopNotifySound,
            );
          }());
        }
        unawaited(_refreshAfterRun(event.threadId));
        notify(StoreMask.run);
      case DraftSavedEvent():
        // The save's own completion already set [draftSavedState]; the echo changes nothing,
        // so it must not rebuild the shell.
        break;
      case DiagnosticRaisedEvent():
        session.applyDiagnosticEvent(
          event,
          threadStore.activeThread?.id,
          FolioControllerBase.extractDiagReason,
        );
        recordUiLog(
          'warn',
          'event_diag',
          '${event.key} ${event.detailCode ?? ''}'.trim(),
        );
        notify(StoreMask.sessionComposer);
      case LiveVoiceStateEvent():
        handleLiveVoiceStateEvent(event);
      case LiveVoiceTranscriptEvent():
        handleLiveVoiceTranscriptEvent(event);
      case LiveVoiceAudioEvent():
        handleLiveVoiceAudioEvent(event);
      case HostActionRequestedEvent():
        unawaited(handleHostActionRequested(event));
      case ToolApprovalRequestedEvent():
        if (session.isToolActivityTerminal(
          event.threadId,
          event.runId,
          event.callId,
        )) {
          return;
        }
        recordToolActivity(
          SessionStore.entryFromApproval(
            event,
            approvalSummary(event.toolName, event.argumentsJson),
          ),
        );
      case ToolExecutionUpdatedEvent():
        if (event.status != 'awaiting_approval') {
          session.markApprovalResolved(event.runId, event.callId);
        }
        recordToolActivity(SessionStore.entryFromExecution(event));
        if (event.threadId == threadStore.activeThread?.id &&
            event.checkpointId != null &&
            event.checkpointId!.isNotEmpty) {
          unawaited(refreshCheckpoints());
        }
      case UpdateDownloadProgressEvent():
        // Leaf-only update: zero shell rebuilds while downloading chunks.
        updateDownloadProgress.value = event.progress;
      case BackgroundTaskUpdatedEvent():
        if (threadStore.activeThread == null ||
            event.task.threadId == threadStore.activeThread!.id) {
          session.upsertBackgroundTask(event.task);
          unawaited(syncAndroidService());
          notify(StoreMask.session);
        }
      case GoalUpdatedEvent():
        if (threadStore.activeThread?.id == event.threadId) {
          session.applyGoalUpdate(event);
          notify(StoreMask.session);
        }
      case EventsLaggedEvent():
        recordUiLog('warn', 'event_bus', 'events_lagged');
        unawaited(_reconcileEventsLagged());
      case WindowActionRequestedEvent():
        if (event.action == 'open') {
          unawaited(
            BistreDesktopHost.presentWindow(
              activationToken: event.activationToken,
            ),
          );
        } else if (event.action == 'quit') {
          unawaited(BistreDesktopHost.quitWindow());
        }
      case EventStreamRestoredEvent():
        session.markEventStreamRestored();
        unawaited(reconcileAfterReconnect());
        notify(StoreMask.sessionComposer);
      case SubagentTranscriptUpdatedEvent() || SubagentMailboxUpdatedEvent():
        notify(StoreMask.run);
      case ContextStateInvalidatedEvent():
        if (event.threadId == null ||
            event.threadId == threadStore.activeThread?.id) {
          invalidateContextUsage();
          if (event.domain == 'skills') runRefreshSkillsState(this);
          notify(StoreMask.threadCtx);
        }
      case UnknownEngineEvent():
        debugPrint('Ignoring unknown engine event kind: ${event.kind}');
    }
  }

  Future<void> _reconcileEventsLagged() async {
    final tid = threadStore.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      if (tid != null)
        _refreshAfterRun(tid)
      else
        gateway.listThreads().then((list) {
          if (!session.disposed) {
            threadStore.threads = withoutPendingDeletes(list);
          }
        }),
      reconcileLiveRuns(),
      restorePendingApprovals(),
      refreshBackgroundTasks(notifyOnComplete: false),
      if (tid != null) ...<Future<void>>[
        refreshChatActionState(notifyOnComplete: false),
        refreshThreadGrounding(notifyOnComplete: false),
        refreshCheckpoints(),
        refreshChatFiles(notifyOnComplete: false),
      ],
    ]);
    notify(StoreMask.threadSwitch | StoreMask.catalog);
  }

  Future<void> _refreshAfterRun(String threadId) async {
    try {
      final active = threadStore.activeThread?.id == threadId;
      final (
        threads,
        dailySpend,
        health,
        stats,
        activeRuns,
        recentRuns,
        power,
        steering,
        _,
      ) = await (
        gateway.listThreads(),
        gateway.getWalletDailySpendMicros(),
        gateway.getHealth(),
        gateway.getStorageStats(),
        gateway.listAgentRuns(onlyActive: true),
        gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
        gateway.powerGuardStatus(),
        active
            ? gateway.listPendingSteering(threadId)
            : Future<List<EngineSteeringMessage>?>.value(),
        active ? reloadActiveNodes(threadId) : Future<void>.value(),
      ).wait;
      threadStore
        ..threads = withoutPendingDeletes(threads)
        ..syncActiveThreadFromList();
      catalog.walletDailySpendMicros = dailySpend;
      session.health = health;
      catalog.storageStats = stats;
      session.agentRuns = SessionStore.mergeActiveAndRecentRuns(
        activeRuns,
        recentRuns,
      );
      session.syncLiveRunsFromAgentRuns(session.agentRuns);
      session.powerStatus = power;
      if (steering != null) {
        session.setPendingSteeringFor(threadId, steering);
      }
      final mask = steering != null
          ? StoreMask.sessionComposer
          : StoreMask.session;
      notify(StoreMask.thread | StoreMask.catalog | mask);
    } catch (e) {
      fail(e, threadId: threadId);
    }
  }

  Future<void> refreshRunsAndPower() async {
    try {
      final (activeRuns, recentRuns, power) = await (
        gateway.listAgentRuns(onlyActive: true),
        gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
        gateway.powerGuardStatus(),
      ).wait;
      if (session.disposed) return;
      session.agentRuns = SessionStore.mergeActiveAndRecentRuns(
        activeRuns,
        recentRuns,
      );
      session.syncLiveRunsFromAgentRuns(session.agentRuns);
      session.fullAgentRunsLoaded = true;
      session.powerStatus = power;
      notify(StoreMask.session);
    } catch (e) {
      noteNonFatal('runs_power_refresh', e);
    }
  }

  Future<void> _refreshPendingSteering(String threadId) async {
    try {
      final list = await gateway.listPendingSteering(threadId);
      if (session.disposed) return;
      session.setPendingSteeringFor(threadId, list);
      if (threadStore.activeThread?.id == threadId) {
        notify(StoreMask.sessionComposer);
      }
    } catch (e) {
      noteNonFatal('steering_refresh', e);
    }
  }

  Future<bool> enqueueSteeringMessage(String rawText) async {
    final clean = rawText.trim();
    final targetThreadId = threadStore.activeThread?.id;
    if (clean.isEmpty || targetThreadId == null) return false;
    try {
      await gateway.enqueueSteering(threadId: targetThreadId, content: clean);
      final list = await gateway.listPendingSteering(targetThreadId);
      if (session.disposed) return false;
      session.setPendingSteeringFor(targetThreadId, list);
      showToast(L10nKey.toastSteeringQueued);
      notify(StoreMask.sessionComposer);
      return true;
    } catch (e) {
      fail(e, threadId: targetThreadId);
      return false;
    }
  }

  Future<void> removeSteeringMessage(String steeringId) async {
    final targetThreadId = threadStore.activeThread?.id;
    if (targetThreadId == null) return;
    try {
      await gateway.deleteSteering(steeringId);
      final list = await gateway.listPendingSteering(targetThreadId);
      if (session.disposed) return;
      session.setPendingSteeringFor(targetThreadId, list);
      notify(StoreMask.sessionComposer);
    } catch (e) {
      fail(e, threadId: targetThreadId);
    }
  }

  Future<void> resolveIndeterminateRun(
    String runId, {
    required bool confirmCompleted,
  }) => guardVoid(() async {
    await gateway.resolveIndeterminateRun(
      runId: runId,
      confirmCompleted: confirmCompleted,
    );
    await refreshRunsAndPower();
  });

  /// Whether async work started for [threadId] at [generation] may still change chat state:
  /// the same chat is open and no switch happened since.
  bool isStillOn(String threadId, int generation) =>
      !session.disposed &&
      generation == threadStore.threadGeneration &&
      threadStore.activeThread?.id == threadId;

  /// Opens [thread]. Its messages, draft, pins and checkpoints load first and are committed
  /// together with the active chat, so nothing can act on a half-switched state.
  @override
  Future<void> activateThread(
    EngineThread thread, {
    bool deferExtras = false,
    EngineBootSnapshot? snapshot,
  }) async {
    if (snapshot == null) {
      if (!deferExtras) session.contextUsageDeferred = false;
      await flushPendingDraft();
    }
    final generation = ++threadStore.threadGeneration;
    threadStore.ensureOpenTab(thread.id);
    threadStore.switchingToThreadId = thread.id;
    try {
      if (snapshot != null) {
        _finalizeThreadCommit(
          thread,
          generation,
          steering: snapshot.activePendingSteering,
          deferExtras: deferExtras,
          commitStore: () => threadStore.commitSnapshot(thread, snapshot),
        );
      } else {
        await _loadAndCommitThread(
          thread,
          generation,
          deferExtras: deferExtras,
        );
      }
      if (generation == threadStore.threadGeneration) syncChatFolder();
    } finally {
      if (generation == threadStore.threadGeneration) {
        threadStore.switchingToThreadId = null;
      }
    }
  }

  void _finalizeThreadCommit(
    EngineThread thread,
    int generation, {
    required List<EngineSteeringMessage> steering,
    required bool deferExtras,
    required VoidCallback commitStore,
  }) {
    swapLiveTurnFor(threadStore.activeThread?.id, thread.id);
    session.unreadDone.remove(thread.id);
    session.activeThreadId = thread.id;
    catalog.activeAssistantId = thread.assistantId;
    commitStore();
    session.setPendingSteeringFor(thread.id, steering);
    session.chatState
      ..excluded = const <String>{}
      ..goal = null
      ..sideQuestion = ''
      ..sideAnswer = null;
    syncContextUsage();
    if (!deferExtras) flushDeferredThreadExtras(thread.id, generation);
  }

  @override
  void flushDeferredThreadExtras(String threadId, int generation) {
    if (!isStillOn(threadId, generation)) return;
    unawaited(markThreadViewed(threadId));
    unawaited(_flushDeferredThreadExtrasBatch(threadId, generation));
  }

  Future<void> _flushDeferredThreadExtrasBatch(
    String threadId,
    int generation,
  ) async {
    final masks = await Future.wait<int>(<Future<int>>[
      loadThreadKvExtras(threadId, generation, notifyOnComplete: false),
      refreshThreadGrounding(notifyOnComplete: false, generation: generation),
      refreshChatActionState(notifyOnComplete: false, generation: generation),
      refreshChatFiles(notifyOnComplete: false, generation: generation),
      refreshBackgroundTasks(notifyOnComplete: false, generation: generation),
      if (prefs.inspectorOpen || prefs.studioPaneOpen)
        refreshThreadSummary(notifyOnComplete: false),
      if (prefs.sessionTreeOpen) refreshTreeOutline(notifyOnComplete: false),
    ]);
    if (!isStillOn(threadId, generation)) return;
    notify(masks.fold(0, (acc, m) => acc | m));
  }

  Future<void> _loadAndCommitThread(
    EngineThread thread,
    int generation, {
    bool deferExtras = false,
  }) async {
    final query = search.query;
    final (page, steering, pin, checkpoints, draft, hits) = await (
      loadNodes(thread.id),
      gateway.listPendingSteering(thread.id),
      gateway.getContextStartPin(thread.id),
      gateway.listCheckpoints(thread.id),
      gateway.loadDraft(thread.id),
      query.isNotEmpty && !search.allThreads
          ? gateway.searchNodes(query, threadId: thread.id)
          : Future<List<EngineSearchHit>?>.value(),
    ).wait;
    final spend = page.earlier
        ? await gateway.getThreadSpendMicros(thread.id)
        : null;
    if (generation != threadStore.threadGeneration || session.disposed) return;
    _finalizeThreadCommit(
      thread,
      generation,
      steering: steering,
      deferExtras: deferExtras,
      commitStore: () => threadStore.commitActiveThread(
        thread: thread,
        nodes: page.nodes,
        hasEarlierNodes: page.earlier,
        partialSpendMicros: spend,
        pinnedContextNodeId: pin,
        checkpoints: checkpoints,
        draft: draft,
      ),
    );
    if (hits != null && search.query == query) search.update(hits: hits);
  }

  Future<void> selectThread(String threadId) async {
    final target = threadStore.threads
        .where((t) => t.id == threadId)
        .firstOrNull;
    if (target == null) return;
    if (threadStore.activeThread?.id != target.id) {
      session.chatState.dictationSeq++;
    }
    await guardVoid(() async {
      await activateThread(target);
      notify(StoreMask.threadSwitch);
    });
  }

  /// Starts a chat (in [projectId] when given) and opens it.
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => guardVoid(() async {
    final resolvedAssistantId = assistantId ?? activeAssistantId;
    final resolvedTitle = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : threadStore.defaultThreadTitle;
    final created = await gateway.createThread(
      resolvedTitle,
      'act',
      topic: 'general',
      assistantId: resolvedAssistantId,
      projectId: projectId,
    );
    if (session.disposed) return;
    threadStore.upsertThread(created, reorder: true);
    final (_, health, stats) = await (
      activateThread(created),
      gateway.getHealth(),
      gateway.getStorageStats(),
    ).wait;
    if (session.disposed) return;
    session.health = health;
    catalog.storageStats = stats;
    notify(StoreMask.threadSwitch | StoreMask.catalog);
  });

  Future<void> togglePinThread(String threadId) async {
    final target = threadStore.threads
        .where((t) => t.id == threadId)
        .firstOrNull;
    if (target == null) return;
    await guardVoid(() async {
      final nextPinned = !target.isPinned;
      final updated = await gateway.updateThread(
        threadId: threadId,
        isPinned: nextPinned,
      );
      if (session.disposed) return;
      threadStore.upsertThread(updated, reorder: true);
      showToast(nextPinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
      notify(StoreMask.thread);
    });
  }

  Future<void> updateActiveThreadOverrides({
    String? threadId,
    String? providerIdOverride,
    bool clearProviderOverride = false,
    String? modelIdOverride,
    bool clearModelOverride = false,
    String? systemPromptOverride,
    bool clearSystemPromptOverride = false,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) async {
    final targetId = threadId ?? threadStore.activeThread?.id;
    if (targetId == null) return;
    await threadStore.runSerializedOverride(() async {
      if (session.disposed) return;
      await guardVoid(() async {
        final updated = await gateway.updateThread(
          threadId: targetId,
          providerIdOverride: providerIdOverride,
          clearProviderOverride: clearProviderOverride,
          modelIdOverride: modelIdOverride,
          clearModelOverride: clearModelOverride,
          systemPromptOverride: systemPromptOverride,
          clearSystemPromptOverride: clearSystemPromptOverride,
          temperatureMilli: temperatureMilli,
          clearTemperature: clearTemperature,
          maxOutputTokens: maxOutputTokens,
          clearMaxOutputTokens: clearMaxOutputTokens,
          topPMilli: topPMilli,
          clearTopP: clearTopP,
        );
        if (session.disposed) return;
        threadStore.upsertThread(updated);
        notify(StoreMask.thread);
      });
    });
  }
}
