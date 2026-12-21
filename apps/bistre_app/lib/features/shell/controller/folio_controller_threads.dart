import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/feed/plain_preview.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';
import 'thread_store.dart';

/// Draft, message, branch, agent-workspace, MCP, and tool actions of [FolioController].
mixin FolioThreadsMixin on FolioControllerBase {
  // --- Drafts, Messages, Branch Edit & Delete ---

  /// Saves [text] as the open chat's draft after a short pause in typing. The composer calls
  /// this for every change to its text, including its own clears after a send or a command
  /// , so a stored draft never outlives the text it came from.
  void scheduleDraftSave(String text) {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    draftSavedState.value = false;
    threadStore.draftDebounce?.cancel();
    if (text.isEmpty) {
      // Clear persisted drafts immediately on send/clear so reopening or closing
      // within the debounce window never resurrects a sent message.
      threadStore.pendingDraft = null;
      unawaited(_persistDraftNow(tid, ''));
      return;
    }
    threadStore.pendingDraft = (threadId: tid, text: text);
    wakeContextUsage();
    threadStore.draftDebounce = Timer(
      const Duration(milliseconds: 220),
      () => unawaited(flushPendingDraft()),
    );
  }

  /// Saves the draft still waiting in the debounce now (the app is paused, closing, or
  /// the composer goes away), so the last keystrokes are never lost.
  Future<void> flushPendingDraft() async {
    threadStore.draftDebounce?.cancel();
    final pending = threadStore.pendingDraft;
    threadStore.pendingDraft = null;
    if (pending == null) return;
    await _persistDraftNow(pending.threadId, pending.text);
  }

  Future<void> _persistDraftNow(String threadId, String text) async {
    try {
      await gateway.saveDraft(threadId, text);
      if (session.disposed) return;
      if (threadStore.activeThread?.id == threadId) {
        draftSavedState.value = text.isNotEmpty;
      }
    } catch (e) {
      fail(e);
    }
  }

  Future<bool> submitPassage(String rawText) async {
    final body = rawText.trim();
    final active = threadStore.activeThread;
    if (active == null) return false;
    wakeContextUsage();
    final threadAttachments = media.attachmentsFor(active.id);
    if (body.isEmpty && threadAttachments.isEmpty) return false;
    // Never send while another chat is loading; the text stays in the composer.
    if (isSwitchingThread) return false;
    final generation = threadStore.threadGeneration;
    if (isThreadStreaming(active.id)) {
      if (body.isEmpty) return false;
      return enqueueSteeringMessage(body);
    }
    await flushPendingNodeDeletes(threadId: active.id);
    if (!isStillOn(active.id, generation)) return false;

    final inlineRefs = threadAttachments
        .where((a) => a.inlineReference.isNotEmpty)
        .map((a) => a.inlineReference)
        .toList(growable: false);
    final fileAttachments = threadAttachments
        .where((a) => a.inlineReference.isEmpty && a.path.isNotEmpty)
        .map(
          (a) => EngineAttachmentInput(
            name: a.name,
            mimeType: a.mimeType,
            localPath: a.path,
          ),
        )
        .toList(growable: false);
    final refPrefix = inlineRefs.isEmpty ? '' : '${inlineRefs.join('\n')}\n\n';
    final fullPrompt = threadStore.quotedExcerpt != null
        ? '$refPrefix> ${threadStore.quotedExcerpt}\n\n$body'
        : '$refPrefix$body';

    session.startingRuns.add(active.id);
    session.clearDiagnosticFor(active.id);
    final visible = visibleBranchNodes;
    final willAutoTitle =
        visible.isEmpty &&
        (isDefaultThreadTitle(active.title) || active.title.trim().isEmpty);
    if (willAutoTitle) threadStore.manuallyRenamedThreads.remove(active.id);
    // Start Android foreground service eagerly while the Activity is still visible.
    unawaited(syncAndroidService());
    notify(StoreMask.run);
    try {
      final parentId = visible.isEmpty ? null : visible.last.id;
      final committed = fileAttachments.isNotEmpty
          ? await gateway.sendAndStreamReplyWithAttachments(
              threadId: active.id,
              parentId: parentId,
              userContent: fullPrompt,
              attachments: fileAttachments,
            )
          : await gateway.sendAndStreamReply(
              threadId: active.id,
              parentId: parentId,
              userContent: fullPrompt,
            );

      EngineThread? renamed;
      if (willAutoTitle) {
        final rawTitleSource = body.isNotEmpty
            ? body
            : (fileAttachments.isNotEmpty ? fileAttachments.first.name : '');
        final derived = rawTitleSource.replaceAll(RegExp(r'\s+'), ' ').trim();
        final shortTitle = clipText(derived, 44).trim();
        if (shortTitle.isNotEmpty) {
          renamed = await gateway.updateThread(
            threadId: active.id,
            title: shortTitle,
          );
          if (isStillOn(active.id, generation))
            threadStore.activeThread = renamed;
        }
        // Trigger AI title generation immediately on the first message in parallel with the reply.
        if (body.isNotEmpty || fileAttachments.isNotEmpty) {
          unawaited(
            regenerateThreadTitle(
              active.id,
              quiet: true,
              respectManualRename: true,
            ),
          );
        }
      }

      // The user may have switched chats while this send was in flight.
      if (session.disposed) return false;
      media.clearAttachmentsFor(active.id);
      threadStore.bumpThreadRevision(active.id);
      if (isStillOn(active.id, generation)) {
        if (!threadStore.nodes.any((n) => n.id == committed.id)) {
          threadStore.nodes = <EngineNode>[...threadStore.nodes, committed];
        }
        threadStore.quotedExcerpt = null;
        draftSavedState.value = false;
      }
      final health = await gateway.getHealth();
      if (session.disposed) return false;
      final base =
          renamed ??
          threadStore.threads.where((t) => t.id == active.id).firstOrNull ??
          active;
      final ts = committed.createdAtMs > 0
          ? committed.createdAtMs
          : now().millisecondsSinceEpoch;
      threadStore.upsertThread(
        ts > base.updatedAtMs ? base.copyWith(updatedAtMs: ts) : base,
        reorder: true,
      );
      session.health = health;
      notify(StoreMask.thread | StoreMask.session | StoreMask.media);
      return true;
    } catch (e) {
      session.startingRuns.remove(active.id);
      unawaited(syncAndroidService());
      fail(e, threadId: active.id);
      return false;
    }
  }

  Future<bool> editUserMessageAndResend(String nodeId, String newText) async {
    final active = threadStore.activeThread;
    final clean = newText.trim();
    if (active == null || clean.isEmpty) return false;
    final tid = active.id;
    final gen = threadStore.threadGeneration;
    final bGen = threadStore.branchGeneration;
    await flushPendingNodeDeletes(threadId: tid);
    if (!isSameBranchState(tid, gen, bGen)) return false;
    session.startingRuns.add(tid);
    session.clearDiagnosticFor(tid);
    notify(StoreMask.run);
    try {
      final committed = await gateway.editUserNodeAndStream(
        threadId: tid,
        nodeId: nodeId,
        newContent: clean,
      );
      threadStore.bumpThreadRevision(tid);
      if (!isSameBranchState(tid, gen, bGen)) return !session.disposed;
      await reloadActiveNodes(tid);
      if (!isSameBranchState(tid, gen, bGen)) return !session.disposed;
      final parentKey = threadStore.parentKeyOf(committed);
      final siblings = threadStore.childrenByParent[parentKey];
      if (siblings != null && siblings.isNotEmpty) {
        threadStore.selectedChildIndex[parentKey] = siblings.length - 1;
        threadStore.branchSelectionVersion++;
        threadStore.branchGeneration++;
      }
      notify(StoreMask.threadCtx);
      return true;
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e, threadId: tid);
      return false;
    }
  }

  /// Asks core's Title model (Settings > Default models) for a short title for [threadId].
  Future<void> regenerateThreadTitle(
    String threadId, {
    bool quiet = false,
    bool respectManualRename = false,
  }) async {
    if (!session.chatState.generatingTitleThreads.add(threadId)) return;
    notify(StoreMask.thread | StoreMask.session);
    try {
      final updated = await gateway.generateThreadTitle(threadId);
      if (session.disposed) return;
      if (respectManualRename &&
          threadStore.manuallyRenamedThreads.contains(threadId)) {
        // Restore the user's manual title if they renamed the chat while generation ran.
        final manual = threadStore.threads
            .where((t) => t.id == threadId)
            .firstOrNull
            ?.title;
        if (manual != null && manual.isNotEmpty && manual != updated.title) {
          await gateway.updateThread(threadId: threadId, title: manual);
        }
        return;
      }
      threadStore.upsertThread(updated);
      final spend = await gateway.getWalletDailySpendMicros();
      if (session.disposed) return;
      catalog.walletDailySpendMicros = spend;
    } catch (e) {
      if (!quiet) {
        fail(e);
      } else {
        noteNonFatal('auto_title', e);
      }
    } finally {
      session.chatState.generatingTitleThreads.remove(threadId);
      if (!session.disposed) {
        notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
      }
    }
  }

  /// Translates [node] using Settings > Default models > Translation and selects the new sibling.
  Future<void> translateMessage(
    EngineNode node, {
    String? targetLanguage,
  }) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final gen = threadStore.threadGeneration;
    final bGen = threadStore.branchGeneration;
    try {
      session.clearDiagnosticFor(tid);
      final created = await gateway.translateNode(
        threadId: tid,
        nodeId: node.id,
        targetLanguage: targetLanguage,
      );
      threadStore.bumpThreadRevision(tid);
      if (session.disposed) return;
      if (isSameBranchState(tid, gen, bGen)) {
        await reloadActiveNodes(tid);
        if (isSameBranchState(tid, gen, bGen)) {
          final parentKey = threadStore.parentKeyOf(created);
          final siblings = threadStore.childrenByParent[parentKey];
          final idx = siblings?.indexWhere((s) => s.id == created.id) ?? -1;
          if (idx >= 0) {
            threadStore.selectedChildIndex[parentKey] = idx;
            threadStore.branchSelectionVersion++;
            threadStore.branchGeneration++;
          }
        }
      }
      final spend = await gateway.getWalletDailySpendMicros();
      if (session.disposed) return;
      catalog.walletDailySpendMicros = spend;
      showToast(L10nKey.toastTranslated);
      notify(StoreMask.thread | StoreMask.sessionComposer | StoreMask.catalog);
    } catch (e) {
      fail(e, threadId: tid);
    }
  }

  /// Copies the conversation up to [nodeId] into a new chat and opens it.
  Future<void> branchIntoNewChat(String nodeId) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    try {
      final fork = await gateway.forkThread(threadId: tid, nodeId: nodeId);
      if (session.disposed) return;
      threadStore.upsertThread(fork, reorder: true);
      await activateThread(fork);
      if (session.disposed) return;
      showToast(L10nKey.toastBranched);
      notify(StoreMask.threadSwitch);
    } catch (e) {
      fail(e, threadId: tid);
    }
  }

  Future<void> _finishBranchMutation({
    required String tid,
    required int gen,
    required int bGen,
    required L10nKey toast,
    bool refreshStorage = false,
  }) async {
    threadStore.bumpThreadRevision(tid);
    if (isSameBranchState(tid, gen, bGen)) {
      await reloadActiveNodes(tid);
      if (isSameBranchState(tid, gen, bGen)) {
        threadStore.selectedChildIndex.clear();
        threadStore.branchSelectionVersion++;
        threadStore.branchGeneration++;
      }
    }
    if (refreshStorage && !session.disposed) {
      catalog.storageStats = await gateway.getStorageStats();
    }
    if (session.disposed) return;
    showToast(toast);
    notify(StoreMask.thread | (refreshStorage ? StoreMask.catalog : 0));
  }

  Future<void> _mutateBranch(
    String tid,
    Future<void> Function() action, {
    required L10nKey toast,
    bool refreshStorage = false,
  }) async {
    final gen = threadStore.threadGeneration;
    final bGen = threadStore.branchGeneration;
    try {
      await flushPendingNodeDeletes(threadId: tid);
      if (!isSameBranchState(tid, gen, bGen)) return;
      await action();
      await _finishBranchMutation(
        tid: tid,
        gen: gen,
        bGen: bGen,
        toast: toast,
        refreshStorage: refreshStorage,
      );
    } catch (e) {
      fail(e, threadId: tid);
    }
  }

  /// `/rewind`: removes the last message the user sent with everything after it.
  Future<void> rewindLastTurn() async {
    final tid = threadStore.activeThread?.id;
    final lastUser = visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (tid == null || lastUser == null) return;
    await _mutateBranch(
      tid,
      () => gateway.deleteFromNode(threadId: tid, nodeId: lastUser.id),
      toast: L10nKey.toastNodeDeleted,
    );
  }

  /// Deletes every message of the open chat and keeps the chat.
  Future<void> clearActiveMessages() async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    await _mutateBranch(
      tid,
      () => gateway.clearThreadMessages(tid),
      toast: L10nKey.toastMessagesCleared,
      refreshStorage: true,
    );
  }

  /// Regenerates [assistantNode]; a non-empty [guidance] is the direction the new reply
  /// follows (`/guide`).
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
  }) async {
    final tid = threadStore.activeThread?.id;
    final parentUserId = assistantNode.parentId;
    if (tid == null || parentUserId == null) return;
    final previousNodeId = assistantNode.id;
    final gen = threadStore.threadGeneration;
    await flushPendingNodeDeletes(threadId: tid);
    if (!isStillOn(tid, gen)) return;
    session.startingRuns.add(tid);
    session.clearDiagnosticFor(tid);
    notify(StoreMask.run);
    try {
      if (guidance.isEmpty) {
        await gateway.regenerateReply(threadId: tid, userNodeId: parentUserId);
      } else {
        await gateway.regenerateReplyGuided(
          threadId: tid,
          userNodeId: parentUserId,
          guidance: guidance,
        );
      }
      if (session.disposed) return;
      showToast(
        L10nKey.toastRegenerated,
        actionKey: L10nKey.toastRegeneratedPrevious,
        duration: const Duration(seconds: 8),
        onAction: () {
          if (session.disposed) return;
          dismissToast();
          if (session.liveRuns.containsKey(tid) ||
              session.startingRuns.contains(tid)) {
            unawaited(cancelStreamingFor(tid));
          }
          if (isStillOn(tid, gen)) {
            selectSiblingNodeById(parentUserId, previousNodeId);
          }
        },
      );
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e, threadId: tid);
    }
  }

  Future<void> _startThreadRun(String tid, Future<void> Function() run) async {
    session.startingRuns.add(tid);
    session.clearDiagnosticFor(tid);
    notify(StoreMask.run);
    try {
      await run();
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e, threadId: tid);
    }
  }

  /// Resumes an interrupted or length-truncated assistant turn without adding a user message.
  Future<void> continueTurn(EngineNode assistantNode) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null || isThreadStreaming(tid)) return;
    final gen = threadStore.threadGeneration;
    await flushPendingNodeDeletes(threadId: tid);
    if (!isStillOn(tid, gen) || isThreadStreaming(tid)) return;
    await _startThreadRun(
      tid,
      () => gateway.continueTurn(
        threadId: tid,
        assistantNodeId: assistantNode.id,
      ),
    );
  }

  /// Generates a fresh reply branch directly from a user message (useful after a failed send).
  Future<void> regenerateFromUserNode(EngineNode userNode) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null || isThreadStreaming(tid)) return;
    await _startThreadRun(
      tid,
      () => gateway.regenerateReply(threadId: tid, userNodeId: userNode.id),
    );
  }

  /// "Allow once" for `diag.wallet.price_unknown`: lets this chat's next run send requests
  /// whose price is unknown under a spending cap, then retries the last message.
  Future<void> allowUnpricedOnceAndRetry() async {
    final tid = threadStore.activeThread?.id;
    final lastUser = visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (tid == null || lastUser == null) return;
    await _startThreadRun(tid, () async {
      await gateway.allowUnpricedOnce(tid);
      if (session.disposed) return;
      await gateway.regenerateReply(threadId: tid, userNodeId: lastUser.id);
    });
  }

  @override
  Future<void> cancelStreamingFor(String threadId) async {
    if (session.disposed) return;
    session.startingRuns.remove(threadId);
    notify(StoreMask.run);
    try {
      await gateway.cancelActiveRun(threadId);
    } catch (e) {
      fail(e, threadId: threadId);
    }
  }

  Future<void> cancelStreaming() async {
    final tid = threadStore.activeThread?.id;
    if (tid != null) await cancelStreamingFor(tid);
  }

  Future<void> updateSearch(String query) async {
    final seq = ++threadStore.searchSeq;
    final trimmed = query.trim();
    final tid = threadStore.activeThread?.id;
    if (trimmed.isEmpty) {
      search.clear();
      return;
    }
    search.update(query: trimmed);
    // Debounce keystrokes; only the newest query may publish results.
    await Future<void>.delayed(ThreadStore.searchDebounce);
    if (seq != threadStore.searchSeq || session.disposed) return;
    await guardVoid(() async {
      final hits = await gateway.searchNodes(
        trimmed,
        threadId: search.allThreads ? null : tid,
      );
      if (seq != threadStore.searchSeq || session.disposed) return;
      search.update(hits: hits);
    });
  }

  // --- Agent Workspace, MCP, Compaction, Pin, and Tool Controls ---

  /// The app's open folder (Settings); a chat works in [workspaceRootPath].
  String get appWorkspaceRootPath => threadStore.workspaceRootPath;

  String get webSearchEndpoint => catalog.webSearchEndpoint;

  List<EngineMcpServerConfig> get mcpServers => catalog.mcpServers;

  String? get pinnedContextNodeId => threadStore.pinnedContextNodeId;

  /// The open chat's tool rows: never another chat's.
  List<ToolActivityEntry> get toolActivities =>
      session.toolActivitiesByThread[threadStore.activeThread?.id] ??
      const <ToolActivityEntry>[];

  List<EngineCheckpoint> get checkpoints => threadStore.checkpoints;

  String get activeThreadMode => threadStore.activeThread?.mode ?? 'act';

  static Object? _decodeKv(String? raw) =>
      raw != null && raw.trim().isNotEmpty ? jsonDecode(raw) : null;

  Future<void> loadAgentWorkspaceConfig() async {
    try {
      final (rawRoot, rawSearch, rawPerms, rawMcp) = await (
        gateway.getKvMeta('agent.workspace_root'),
        gateway.getKvMeta('agent.web_search'),
        gateway.getKvMeta('agent.tool_permissions'),
        gateway.getKvMeta('agent.mcp_servers'),
      ).wait;
      if (session.disposed) return;
      threadStore.workspaceRootPath = rawRoot ?? '';
      catalog.webSearchEndpoint = rawSearch ?? '';
      prefs.profileAvatarPath = prefs.settings.userAvatarPath;
      if (_decodeKv(rawPerms) case final Map<String, Object?> perms) {
        threadStore.toolPermissions = <String, String>{
          for (final e in perms.entries)
            if (e.value is String) e.key: e.value! as String,
        };
      }
      if (_decodeKv(rawMcp) case final List<Object?> servers) {
        catalog.mcpServers = servers
            .whereType<Map<String, Object?>>()
            .map(EngineMcpServerConfig.fromJson)
            .toList(growable: false);
      }
    } catch (e) {
      noteNonFatal('agent_workspace_config_load', e);
    }
  }

  @override
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) async {
    final startVersion = ++threadStore.threadExtrasVersion;
    bool isStale() =>
        generation != threadStore.threadGeneration ||
        startVersion != threadStore.threadExtrasVersion ||
        session.disposed;
    try {
      final (rawPins, rawLimit, rawPrefill) = await (
        gateway.getKvMeta('thread_pinned_nodes:$threadId'),
        gateway.getKvMeta('thread_spend_limit:$threadId'),
        gateway.getKvMeta('thread_reply_prefill:$threadId'),
      ).wait;
      if (isStale()) return 0;
      final pins = switch (_decodeKv(rawPins)) {
        final List<Object?> items =>
          items.whereType<String>().where((s) => s.isNotEmpty).toSet(),
        _ => <String>{},
      };
      final pinnedNodes = pins.isEmpty
          ? const <EngineNode>[]
          : await gateway.listPinnedNodes(threadId);
      if (isStale()) return 0;
      threadStore
        ..pinnedNodeIds = pins
        ..pinnedNodesCache = pinnedNodes
        ..replyPrefill = rawPrefill ?? ''
        ..activeChatSpendLimitMicros = int.tryParse((rawLimit ?? '').trim());
      if (notifyOnComplete) notify(StoreMask.thread);
      return StoreMask.thread;
    } catch (e) {
      noteNonFatal('thread_kv_extras_load', e);
      return 0;
    }
  }

  void setReplyPrefill(String text) {
    if (threadStore.replyPrefill == text) return;
    threadStore.replyPrefill = text;
    final tid = threadStore.activeThread?.id;
    if (tid != null) {
      unawaited(
        gateway
            .setKvMeta('thread_reply_prefill:$tid', text)
            .catchError((Object e) => noteNonFatal('save_reply_prefill', e)),
      );
    }
    notify(StoreMask.thread);
  }

  Future<void> togglePinNode(String nodeId) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final next = Set<String>.from(threadStore.pinnedNodeIds);
    final pinned = next.add(nodeId);
    if (!pinned) next.remove(nodeId);
    threadStore.threadExtrasVersion++;
    threadStore.pinnedNodeIds = next;
    if (!pinned) {
      threadStore.pinnedNodesCache = threadStore.pinnedNodesCache
          .where((n) => n.id != nodeId)
          .toList(growable: false);
    } else if (!threadStore.pinnedNodesCache.any((n) => n.id == nodeId)) {
      final loaded = threadStore.nodes.where((n) => n.id == nodeId).firstOrNull;
      if (loaded != null) {
        threadStore.pinnedNodesCache = <EngineNode>[
          ...threadStore.pinnedNodesCache,
          loaded,
        ];
      }
    }
    notify(StoreMask.thread);
    try {
      await gateway.setKvMeta(
        'thread_pinned_nodes:$tid',
        jsonEncode(next.toList(growable: false)),
      );
      showToast(pinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
    } catch (e) {
      noteNonFatal('toggle_pin_node', e);
    }
  }

  void togglePinnedPanel() {
    prefs.pinnedPanelOpen = !prefs.pinnedPanelOpen;
    notify(StoreMask.prefs);
  }

  void closePinnedPanel() {
    if (!prefs.pinnedPanelOpen) return;
    prefs.pinnedPanelOpen = false;
    notify(StoreMask.prefs);
  }

  Future<void> setProfileAvatarPath(String path) {
    final clean = path.trim();
    return persistOptimistic<String>(
      this,
      clean,
      () => prefs.profileAvatarPath,
      (v) => prefs.profileAvatarPath = v,
      () => updateSettings(prefs.settings.copyWith(userAvatarPath: clean)),
      notifyMask: StoreMask.prefs,
    );
  }

  Future<void> setActiveChatSpendLimitMicros(int? micros) async {
    final tid = threadStore.activeThread?.id;
    final prev = threadStore.activeChatSpendLimitMicros;
    threadStore.threadExtrasVersion++;
    threadStore.activeChatSpendLimitMicros = micros;
    notify(StoreMask.thread);
    if (tid == null) return;
    await persistControllerKv(
      this,
      'thread_spend_limit:$tid',
      micros == null ? '' : '$micros',
      savedToastKey: L10nKey.toastSettingsSaved,
      revert: () {
        if (threadStore.activeThread?.id == tid &&
            threadStore.activeChatSpendLimitMicros == micros) {
          threadStore.threadExtrasVersion++;
          threadStore.activeChatSpendLimitMicros = prev;
        }
      },
    );
  }

  String toolPermissionFor(String toolId) =>
      threadStore.toolPermissions[toolId] ??
      switch (toolId) {
        'read_file' || 'grep' || 'glob' => 'allow',
        // Subagents stay hidden from the model until the user turns them on.
        'agent_delegate' => 'off',
        _ => 'ask',
      };

  Future<void> setToolPermission(String toolId, String mode) async {
    final next = Map<String, String>.from(threadStore.toolPermissions)
      ..[toolId] = mode;
    await persistOptimistic<Map<String, String>>(
      this,
      next,
      () => threadStore.toolPermissions,
      (v) => threadStore.toolPermissions = v,
      () =>
          persistControllerKv(this, 'agent.tool_permissions', jsonEncode(next)),
      notifyMask: StoreMask.thread,
    );
  }

  /// Where a file sent with a message lives on disk, in the data directory.
  String sentAttachmentPath(EngineNodeAttachment attachment) {
    final dir = catalog.storageStats?.dataDir ?? session.bootDataDir ?? '';
    final sep = Platform.pathSeparator;
    final rel = attachment.blobRelPath.replaceAll('/', sep);
    return dir.isEmpty ? rel : '$dir$sep$rel';
  }

  /// Opens a file that was sent with a message, from the data directory.
  void openSentAttachment(EngineNodeAttachment attachment) {
    openAttachmentPreview(
      ComposerAttachment(
        id: attachment.blobRelPath,
        name: attachment.name,
        mimeType: attachment.mimeType,
        path: sentAttachmentPath(attachment),
        sizeBytes: attachment.sizeBytes,
        isImage: attachment.mimeType.startsWith('image/'),
      ),
    );
  }

  void openAttachmentPreview(ComposerAttachment attachment) {
    media.previewingAttachment = attachment;
    notify(StoreMask.media);
  }

  void closeAttachmentPreview() {
    if (media.previewingAttachment == null) return;
    media.previewingAttachment = null;
    notify(StoreMask.media);
  }

  void openTurnDetails(EngineNode node) {
    media.inspectingTurnNode = node;
    notify(StoreMask.media);
  }

  void closeTurnDetails() {
    if (media.inspectingTurnNode == null) return;
    media.inspectingTurnNode = null;
    notify(StoreMask.media);
  }

  void clearHighlightedSetting() {
    if (prefs.highlightedSettingKey == null) return;
    prefs.highlightedSettingKey = null;
    notify(StoreMask.prefs);
  }

  /// The workspace's top-level entries for the `@` menu, as last read.
  List<(String, bool)> get workspaceEntries =>
      threadStore.workspaceEntriesRoot == workspaceRootPath.trim()
      ? threadStore.workspaceEntries
      : const <(String, bool)>[];

  /// How many times the workspace was read for the `@` menu (tests check it stays at one).
  int get workspaceEntryLoads => threadStore.workspaceEntryLoads;

  /// Reads the workspace's top-level entries once per root, asynchronously (the old
  /// `listSync` per keystroke froze the window on Windows, where the UI and platform
  /// threads are one).
  Future<void> loadWorkspaceEntries() {
    final root = workspaceRootPath.trim();
    if (root.isEmpty || !BistreDesktopHost.isSafeLocalFolder(root)) {
      return Future<void>.value();
    }
    if (threadStore.workspaceEntriesRoot == root) return Future<void>.value();
    return threadStore.workspaceEntriesLoading ??= () async {
      threadStore.workspaceEntryLoads++;
      final found = <(String, bool)>[];
      try {
        await for (final ent in Directory(root).list(followLinks: false)) {
          final name = ent.path
              .replaceAll(r'\', '/')
              .split('/')
              .where((p) => p.isNotEmpty)
              .lastOrNull;
          if (name == null || name.startsWith('.')) continue;
          found.add((name, ent is Directory));
          if (found.length >= kMaxWorkspaceEntries) break;
        }
      } on FileSystemException catch (e) {
        noteNonFatal('workspace_entries', e);
      }
      threadStore.workspaceEntries = found;
      threadStore.workspaceEntriesRoot = root;
      threadStore.workspaceEntriesLoading = null;
      notify(StoreMask.thread);
    }();
  }

  Future<void> setWorkspaceRootPath(String path) async {
    final clean = path.trim();
    threadStore.workspaceRootPath = clean;
    threadStore.workspaceEntriesRoot = null;
    threadStore.workspaceEntries = const <(String, bool)>[];
    if (await persistControllerKv(this, 'agent.workspace_root', clean)) {
      unawaited(refreshWorkspaceHooks());
      notify(StoreMask.thread);
    }
  }

  Future<void> setWebSearchEndpoint(String url) async {
    final clean = url.trim();
    catalog.webSearchEndpoint = clean;
    if (await persistControllerKv(
      this,
      'agent.web_search',
      clean,
      savedToastKey: L10nKey.toastSettingsSaved,
    )) {
      notify(StoreMask.catalog);
    }
  }

  /// The Thinking chip shows the level, so saving it needs no toast.
  Future<void> setReasoningEffort(String effort) => updateSettings(
    prefs.settings.copyWith(reasoningEffort: effort),
    quiet: true,
  );

  Future<void> setTermuxBridgeEnabled(bool enabled) =>
      updateSettings(prefs.settings.copyWith(termuxBridgeEnabled: enabled));

  Future<void> setActiveThreadMode(String mode) async {
    final active = threadStore.activeThread;
    final normalized = mode == 'plan' ? 'plan' : 'act';
    if (active == null || active.mode == normalized) return;
    await guardVoid(() async {
      final updated = await gateway.updateThread(
        threadId: active.id,
        mode: normalized,
      );
      // The mode belongs to the chat it was set on; another chat may be open by now.
      threadStore
        ..threads = withoutPendingDeletes(await gateway.listThreads())
        ..replaceActiveIfMatch(updated);
      notify(StoreMask.thread);
    });
  }

  /// The context breakdown with [draft] counted as the next message (the ring's popover).
  /// Falls back to the last known usage without a draft when there is no visible branch.
  Future<EngineContextBreakdown> contextBreakdownWithDraft(String draft) async {
    session.contextUsageDeferred = false;
    final thread = threadStore.activeThread?.id;
    final leaf = visibleBranchNodes.lastOrNull?.id;
    if (thread == null || leaf == null) return contextBreakdown.value;
    return gateway.contextBreakdown(thread, leaf, draft: draft);
  }

  Future<bool> _mutateCompaction(
    Future<void> Function(String threadId) action, {
    L10nKey? toast,
    bool clearDiagnostic = false,
  }) async {
    final active = threadStore.activeThread;
    if (active == null) return false;
    final gen = threadStore.threadGeneration;
    try {
      await flushPendingNodeDeletes(threadId: active.id);
      if (!isStillOn(active.id, gen)) return false;
      await action(active.id);
      await reloadActiveNodes(active.id);
      if (clearDiagnostic) session.lastDiagnosticKey = null;
      if (toast != null) showToast(toast);
      notify(
        clearDiagnostic
            ? StoreMask.thread | StoreMask.sessionComposer
            : StoreMask.thread,
      );
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// Condenses the open chat into a summary; [instructions] say what it should keep.
  Future<void> compactActiveThread({
    int keepRecentTurns = 4,
    String? instructions,
  }) => _mutateCompaction(
    (id) => gateway.compactThread(
      threadId: id,
      keepRecentTurns: keepRecentTurns,
      instructions: instructions,
    ),
    clearDiagnostic: true,
  );

  /// Saves the user's own text for a summary of the open chat. Returns whether it saved.
  Future<bool> rewriteCompactionSummary(String nodeId, String text) =>
      _mutateCompaction(
        (id) => gateway.rewriteCompactionSummary(
          threadId: id,
          nodeId: nodeId,
          content: text,
        ),
        clearDiagnostic: true,
      );

  Future<void> undoCompaction(String compactionNodeId) => _mutateCompaction(
    (id) => gateway.undoCompaction(
      threadId: id,
      compactionNodeId: compactionNodeId,
    ),
    toast: L10nKey.toastNodeDeleted,
  );
}
