import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_base.dart';
import 'session_store.dart';
import 'thread_store.dart';

/// Engine events, run refreshes, steering, chat switching, and per-chat overrides of
/// [FolioController].
mixin FolioSessionMixin on FolioControllerBase {
  /// Active provider resolved with the same precedence as Rust core (`lib.rs`):
  /// thread override -> assistant default -> Settings > Default Models -> last pick -> ready.
  EngineProvider? get activeProvider {
    final overrideId =
        threadStore.activeThread?.providerIdOverride?.trim() ?? '';
    if (overrideId.isNotEmpty) {
      for (final p in catalog.providers) {
        if (p.id == overrideId) return p;
      }
    }
    final asstProviderId = activeAssistant?.defaultProviderId.trim() ?? '';
    if (asstProviderId.isNotEmpty) {
      for (final p in catalog.providers) {
        if (p.id == asstProviderId && p.isEnabled) return p;
      }
    }
    final globalProviderId = catalog.defaultModels.globalProviderId.trim();
    if (globalProviderId.isNotEmpty) {
      for (final p in catalog.providers) {
        if (p.id == globalProviderId && p.isEnabled) return p;
      }
    }
    final settingsProviderId = prefs.settings.activeProviderId.trim();
    if (settingsProviderId.isNotEmpty) {
      for (final p in catalog.providers) {
        if (p.id == settingsProviderId && p.isEnabled) return p;
      }
    }
    for (final p in catalog.providers) {
      if (p.isReady) return p;
    }
    return null;
  }

  /// Active model resolved with the same precedence as Rust core (`lib.rs`).
  String get activeModelId {
    final overrideModel =
        threadStore.activeThread?.modelIdOverride?.trim() ?? '';
    if (overrideModel.isNotEmpty) return overrideModel;
    final asstModel = activeAssistant?.defaultModelId.trim() ?? '';
    if (asstModel.isNotEmpty) return asstModel;
    final selected = activeProvider;
    final globalModel = catalog.defaultModels.globalModelId.trim();
    final globalPid = catalog.defaultModels.globalProviderId.trim();
    if (globalModel.isNotEmpty &&
        (globalPid.isEmpty || selected == null || globalPid == selected.id)) {
      return globalModel;
    }
    final settingsModel = prefs.settings.activeModelId.trim();
    final settingsPid = prefs.settings.activeProviderId.trim();
    if (settingsModel.isNotEmpty &&
        (settingsPid.isEmpty ||
            selected == null ||
            settingsPid == selected.id)) {
      return settingsModel;
    }
    return selected?.defaultModel ?? '';
  }

  /// Compact display string for the active provider + model (empty if unconfigured).
  String get activeProviderModelDisplay {
    final p = activeProvider;
    if (p == null || !p.isReady) return '';
    final m = activeModelId;
    if (m.isEmpty) return p.name;
    return m;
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
        notify();
      case DeltaBatchEvent():
        // Leaf-only update: no notifyListeners() on the hot path.
        if (session.backoffFor(event.threadId) != null) {
          session.clearBackoffFor(event.threadId);
          if (event.threadId == threadStore.activeThread?.id) notify();
        }
        onTextDelta(event.threadId, event.textDelta, event.nodeId);
      case ThinkingDeltaEvent():
        onThinkingDelta(event.threadId, event.delta, event.nodeId);
      case RunStateChangedEvent():
        unawaited(refreshRunsAndPower());
      case SteeringQueueChangedEvent():
        unawaited(_refreshPendingSteering(event.threadId));
      case PowerStatusChangedEvent():
        unawaited(refreshRunsAndPower());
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
          notify();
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
          final finishedTitle =
              threadStore.threads
                  .where((t) => t.id == event.threadId)
                  .firstOrNull
                  ?.title ??
              threadStore.defaultThreadTitle;
          unawaited(() async {
            final focused = await BistreDesktopHost.isWindowFocused();
            if (!focused && !session.disposed) {
              await BistreDesktopHost.showNotification(
                title: 'Bistre',
                body: finishedTitle,
                playSound: prefs.uiPrefs.desktopNotifySound,
              );
            }
          }());
        }
        unawaited(_refreshAfterRun(event.threadId));
        notify();
      case DraftSavedEvent():
        // The save's own completion already set [draftSavedState]; the echo changes nothing,
        // so it must not rebuild the shell.
        break;
      case DiagnosticRaisedEvent():
        final targetTid = (event.threadId != null && event.threadId!.isNotEmpty)
            ? event.threadId
            : threadStore.activeThread?.id;
        if (event.key == 'diag.run.backoff_waiting') {
          session.recordBackoffFromDetail(targetTid, event.detailCode);
        } else {
          session.setDiagnosticFor(
            targetTid,
            event.key,
            detail: event.detailCode,
            reason: FolioControllerBase.extractDiagReason(event.detailCode),
          );
          if (targetTid == threadStore.activeThread?.id) {
            session.chatState.lastDiagnosticDetail = event.detailCode;
          }
        }
        recordUiLog(
          'warn',
          'event_diag',
          '${event.key} ${event.detailCode ?? ''}'.trim(),
        );
        notify();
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
        // Recorded for its own chat, open or not; it waits there until answered.
        recordToolActivity(
          ToolActivityEntry(
            id: event.callId,
            toolName: event.toolName,
            // The tool and what it acts on, like every other tool row; the full
            // arguments stay in the expanded detail.
            summary: approvalSummary(event.toolName, event.argumentsJson),
            status: 'awaiting_approval',
            argumentsJson: event.argumentsJson,
            riskTier: event.riskTier,
            outputText: event.argumentsJson,
            threadId: event.threadId,
            runId: event.runId,
          ),
        );
      case ToolExecutionUpdatedEvent():
        {
          if (event.status != 'awaiting_approval') {
            session.markApprovalResolved(event.runId, event.callId);
          }
          recordToolActivity(
            ToolActivityEntry(
              id: event.callId,
              toolName: event.toolName,
              summary: event.summary,
              status: event.status,
              argumentsJson: event.argumentsJson,
              riskTier: event.riskTier,
              outputText: event.outputText,
              diffText: event.diffText,
              checkpointId: event.checkpointId,
              durationMs: event.durationMs,
              threadId: event.threadId,
              runId: event.runId,
            ),
          );
          if (event.threadId == threadStore.activeThread?.id &&
              event.checkpointId != null &&
              event.checkpointId!.isNotEmpty) {
            unawaited(refreshCheckpoints());
          }
        }
      case UpdateDownloadProgressEvent():
        // Leaf-only update: zero shell rebuilds while downloading chunks.
        updateDownloadProgress.value = event.progress;
      case BackgroundTaskUpdatedEvent():
        if (threadStore.activeThread == null ||
            event.task.threadId == threadStore.activeThread!.id) {
          final next = <EngineBackgroundTask>[
            event.task,
            for (final t in session.chatState.backgroundTasks)
              if (t.id != event.task.id) t,
          ];
          session.chatState.backgroundTasks = next;
          unawaited(syncAndroidService());
          notify();
        }
      case GoalUpdatedEvent():
        if (threadStore.activeThread?.id == event.threadId) {
          session.chatState.goal = event.objective.trim().isEmpty
              ? null
              : EngineThreadGoal(
                  objective: event.objective,
                  completed: event.completed,
                  summary: event.summary,
                  verification: event.verification,
                  status: event.status,
                  checkCount: event.checkCount,
                  maxChecks: event.maxChecks,
                );
          notify();
        }
      case EventsLaggedEvent():
        recordUiLog('warn', 'event_bus', 'events_lagged');
        final threadId = threadStore.activeThread?.id;
        if (threadId != null) unawaited(_refreshAfterRun(threadId));
        unawaited(reconcileLiveRuns());
        unawaited(restorePendingApprovals());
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
      case UnknownEngineEvent():
        debugPrint('Ignoring unknown engine event kind: ${event.kind}');
    }
  }

  Future<void> _refreshAfterRun(String threadId) async {
    try {
      final active = threadStore.activeThread?.id == threadId;
      final (
        threads,
        dailySpend,
        health,
        stats,
        runs,
        power,
        steering,
        _,
      ) = await (
        gateway.listThreads(),
        gateway.getWalletDailySpendMicros(),
        gateway.getHealth(),
        gateway.getStorageStats(),
        gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
        gateway.powerGuardStatus(),
        active
            ? gateway.listPendingSteering(threadId)
            : Future<List<EngineSteeringMessage>?>.value(),
        active ? reloadActiveNodes(threadId) : Future<void>.value(),
      ).wait;
      threadStore.threads = withoutPendingDeletes(threads);
      final activeId = threadStore.activeThread?.id;
      if (activeId != null) {
        final refreshed = threadStore.threads
            .where((t) => t.id == activeId)
            .firstOrNull;
        if (refreshed != null) threadStore.activeThread = refreshed;
      }
      catalog.walletDailySpendMicros = dailySpend;
      session.health = health;
      catalog.storageStats = stats;
      session.agentRuns = runs;
      session.powerStatus = power;
      if (steering != null) {
        session.setPendingSteeringFor(threadId, steering);
      }
      if (!session.disposed) notify();
    } catch (e) {
      fail(e, threadId: threadId);
    }
  }

  Future<void> refreshRunsAndPower() async {
    try {
      final (runs, power) = await (
        gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
        gateway.powerGuardStatus(),
      ).wait;
      if (session.disposed) return;
      session.agentRuns = runs;
      session.fullAgentRunsLoaded = true;
      session.powerStatus = power;
      notify();
    } catch (e) {
      noteNonFatal('runs_power_refresh', e);
    }
  }

  Future<void> _refreshPendingSteering(String threadId) async {
    try {
      final list = await gateway.listPendingSteering(threadId);
      if (session.disposed) return;
      session.setPendingSteeringFor(threadId, list);
      if (threadStore.activeThread?.id == threadId) notify();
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
      notify();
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
      notify();
    } catch (e) {
      fail(e, threadId: targetThreadId);
    }
  }

  Future<void> resolveIndeterminateRun(
    String runId, {
    required bool confirmCompleted,
  }) async {
    try {
      await gateway.resolveIndeterminateRun(
        runId: runId,
        confirmCompleted: confirmCompleted,
      );
      await refreshRunsAndPower();
    } catch (e) {
      fail(e);
    }
  }

  /// Whether async work started for [threadId] at [generation] may still change chat state:
  /// the same chat is open and no switch happened since.
  bool isStillOn(String threadId, int generation) =>
      !session.disposed &&
      generation == threadStore.threadGeneration &&
      threadStore.activeThread?.id == threadId;

  /// Opens [thread]. Its messages, draft, pins and checkpoints load first and are committed
  /// together with the active chat, so nothing can act on a half-switched state.
  Future<void> activateThread(EngineThread thread) async {
    await flushPendingDraft();
    final generation = ++threadStore.threadGeneration;
    if (!threadStore.openTabIds.contains(thread.id)) {
      threadStore.openTabIds.add(thread.id);
      if (threadStore.openTabIds.length > ThreadStore.kMaxOpenTabs)
        threadStore.openTabIds.removeAt(0);
    }
    threadStore.switchingToThreadId = thread.id;
    try {
      await _loadAndCommitThread(thread, generation);
      if (generation == threadStore.threadGeneration) syncChatFolder();
    } finally {
      if (generation == threadStore.threadGeneration)
        threadStore.switchingToThreadId = null;
    }
  }

  Future<void> _loadAndCommitThread(EngineThread thread, int generation) async {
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
    swapLiveTurnFor(threadStore.activeThread?.id, thread.id);
    session.unreadDone.remove(thread.id);
    unawaited(markThreadViewed(thread.id));
    threadStore.activeThread = thread;
    session.activeThreadId = thread.id;
    catalog.activeAssistantId = thread.assistantId;
    threadStore.selectedChildIndex.clear();
    threadStore.branchSelectionVersion++;
    threadStore.branchGeneration++;
    threadStore.quotedExcerpt = null;
    threadStore.nodes = page.nodes;
    threadStore.hasEarlierNodes = page.earlier;
    threadStore.partialThreadSpendMicros = spend;
    session.setPendingSteeringFor(thread.id, steering);
    threadStore.pinnedContextNodeId = pin;
    threadStore.pinnedNodesCache = const <EngineNode>[];
    threadStore.activeThreadSummary = null;
    threadStore.treeOutline = const <EngineTreeOutlineNode>[];
    threadStore.checkpoints = checkpoints;
    threadStore.inspectedRequest = null;
    threadStore.inspectedRequestError = null;
    threadStore.restoredDraft = draft ?? '';
    threadStore.draftEpoch++;
    draftSavedState.value = threadStore.restoredDraft.isNotEmpty;
    if (hits != null && search.query == query) search.update(hits: hits);
    session.chatState
      ..excluded = const <String>{}
      ..goal = null
      ..sideQuestion = ''
      ..sideAnswer = null;
    unawaited(loadThreadKvExtras(thread.id, generation));
    if (prefs.inspectorOpen || prefs.studioPaneOpen) {
      unawaited(refreshThreadSummary());
    }
    if (prefs.sessionTreeOpen) {
      unawaited(refreshTreeOutline());
    }
    unawaited(refreshThreadGrounding());
    unawaited(refreshChatActionState());
    unawaited(refreshChatFiles());
    unawaited(refreshBackgroundTasks());
  }

  Future<void> selectThread(String threadId) async {
    final target = threadStore.threads
        .where((t) => t.id == threadId)
        .firstOrNull;
    if (target == null) return;
    try {
      await activateThread(target);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Starts a chat (in [projectId] when given) and opens it.
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) async {
    try {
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
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      await activateThread(created);
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> togglePinThread(String threadId) async {
    final target = threadStore.threads
        .where((t) => t.id == threadId)
        .firstOrNull;
    if (target == null) return;
    try {
      final nextPinned = !target.isPinned;
      final updated = await gateway.updateThread(
        threadId: threadId,
        isPinned: nextPinned,
      );
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (threadStore.activeThread?.id == threadId) {
        if (threadStore.activeThread?.id == updated.id)
          threadStore.activeThread = updated;
      }
      showToast(nextPinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> updateActiveThreadOverrides({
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
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      final updated = await gateway.updateThread(
        threadId: active.id,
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
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (threadStore.activeThread?.id == updated.id)
        threadStore.activeThread = updated;
      notify();
    } catch (e) {
      fail(e);
    }
  }
}
