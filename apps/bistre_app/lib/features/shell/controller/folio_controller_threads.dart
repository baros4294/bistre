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
    if ((body.isEmpty && media.attachments.isEmpty) || active == null)
      return false;
    // Never send while another chat is loading; the text stays in the composer.
    if (isSwitchingThread) return false;
    final generation = threadStore.threadGeneration;
    if (isStreaming) {
      if (body.isEmpty) return false;
      return enqueueSteeringMessage(body);
    }

    final inlineRefs = media.attachments
        .where((a) => a.inlineReference.isNotEmpty)
        .map((a) => a.inlineReference)
        .toList(growable: false);
    final fileAttachments = media.attachments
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
        ? '$refPrefix> $threadStore.quotedExcerpt\n\n$body'
        : '$refPrefix$body';

    session.startingRuns.add(active.id);
    session.lastDiagnosticKey = null;
    final visible = visibleBranchNodes;
    final willAutoTitle =
        visible.isEmpty &&
        (isDefaultThreadTitle(active.title) || active.title.trim().isEmpty);
    if (willAutoTitle) threadStore.manuallyRenamedThreads.remove(active.id);
    // Start Android foreground service eagerly while the Activity is still visible.
    unawaited(syncAndroidService());
    notify();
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

      if (willAutoTitle) {
        final rawTitleSource = body.isNotEmpty
            ? body
            : (fileAttachments.isNotEmpty ? fileAttachments.first.name : '');
        final derived = rawTitleSource.replaceAll(RegExp(r'\s+'), ' ').trim();
        final shortTitle = clipText(derived, 44).trim();
        if (shortTitle.isNotEmpty) {
          final renamed = await gateway.updateThread(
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
      if (isStillOn(active.id, generation)) {
        if (!threadStore.nodes.any((n) => n.id == committed.id)) {
          threadStore.nodes = <EngineNode>[...threadStore.nodes, committed];
        }
        threadStore.quotedExcerpt = null;
        media.attachments = const <ComposerAttachment>[];
        draftSavedState.value = false;
      }
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      session.health = await gateway.getHealth();
      notify();
      return true;
    } catch (e) {
      session.startingRuns.remove(active.id);
      unawaited(syncAndroidService());
      fail(e);
      return false;
    }
  }

  Future<bool> editUserMessageAndResend(String nodeId, String newText) async {
    final active = threadStore.activeThread;
    final clean = newText.trim();
    if (active == null || clean.isEmpty) return false;
    session.startingRuns.add(active.id);
    session.lastDiagnosticKey = null;
    notify();
    try {
      final committed = await gateway.editUserNodeAndStream(
        threadId: active.id,
        nodeId: nodeId,
        newContent: clean,
      );
      await reloadActiveNodes(active.id);
      final parentKey = threadStore.parentKeyOf(committed);
      final siblings = threadStore.childrenByParent[parentKey];
      if (siblings != null && siblings.isNotEmpty) {
        threadStore.selectedChildIndex[parentKey] = siblings.length - 1;
        threadStore.branchSelectionVersion++;
      }
      notify();
      return true;
    } catch (e) {
      session.startingRuns.remove(active.id);
      fail(e);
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
    notify();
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
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (threadStore.activeThread?.id == updated.id)
        threadStore.activeThread = updated;
      catalog.walletDailySpendMicros = await gateway
          .getWalletDailySpendMicros();
    } catch (e) {
      if (!quiet) {
        fail(e);
      } else {
        noteNonFatal('auto_title', e);
      }
    } finally {
      session.chatState.generatingTitleThreads.remove(threadId);
      if (!session.disposed) notify();
    }
  }

  /// Translates [node] using Settings > Default models > Translation and selects the new sibling.
  Future<void> translateMessage(
    EngineNode node, {
    String? targetLanguage,
  }) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      session.lastDiagnosticKey = null;
      final created = await gateway.translateNode(
        threadId: active.id,
        nodeId: node.id,
        targetLanguage: targetLanguage,
      );
      if (session.disposed) return;
      await reloadActiveNodes(active.id);
      if (threadStore.activeThread?.id == active.id) {
        final parentKey = threadStore.parentKeyOf(created);
        final siblings = threadStore.childrenByParent[parentKey];
        if (siblings != null) {
          final idx = siblings.indexWhere((s) => s.id == created.id);
          if (idx >= 0) {
            threadStore.selectedChildIndex[parentKey] = idx;
            threadStore.branchSelectionVersion++;
          }
        }
      }
      catalog.walletDailySpendMicros = await gateway
          .getWalletDailySpendMicros();
      showToast(L10nKey.toastTranslated);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Copies the conversation up to [nodeId] into a new chat and opens it.
  Future<void> branchIntoNewChat(String nodeId) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      final fork = await gateway.forkThread(
        threadId: active.id,
        nodeId: nodeId,
      );
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      await activateThread(fork);
      showToast(L10nKey.toastBranched);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// `/rewind`: removes the last message the user sent with everything after it.
  Future<void> rewindLastTurn() async {
    final active = threadStore.activeThread;
    final lastUser = visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (active == null || lastUser == null) return;
    try {
      await gateway.deleteFromNode(threadId: active.id, nodeId: lastUser.id);
      await reloadActiveNodes(active.id);
      threadStore.selectedChildIndex.clear();
      threadStore.branchSelectionVersion++;
      showToast(L10nKey.toastNodeDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Deletes every message of the open chat and keeps the chat.
  Future<void> clearActiveMessages() async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      await gateway.clearThreadMessages(active.id);
      await reloadActiveNodes(active.id);
      threadStore.selectedChildIndex.clear();
      threadStore.branchSelectionVersion++;
      catalog.storageStats = await gateway.getStorageStats();
      showToast(L10nKey.toastMessagesCleared);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> deleteMessageNode(String nodeId) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      await gateway.deleteNode(threadId: active.id, nodeId: nodeId);
      await reloadActiveNodes(active.id);
      threadStore.selectedChildIndex.clear();
      threadStore.branchSelectionVersion++;
      catalog.storageStats = await gateway.getStorageStats();
      showToast(L10nKey.toastNodeDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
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
    session.startingRuns.add(tid);
    session.lastDiagnosticKey = null;
    notify();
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
          dismissToast();
          if (session.liveRuns.containsKey(tid)) {
            unawaited(cancelStreaming());
          }
          selectSiblingNodeById(parentUserId, previousNodeId);
        },
      );
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e);
    }
  }

  /// Resumes an interrupted or length-truncated assistant turn without adding a user message.
  Future<void> continueTurn(EngineNode assistantNode) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null || isStreaming) return;
    session.startingRuns.add(tid);
    session.lastDiagnosticKey = null;
    notify();
    try {
      await gateway.continueTurn(
        threadId: tid,
        assistantNodeId: assistantNode.id,
      );
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e);
    }
  }

  /// Generates a fresh reply branch directly from a user message (useful after a failed send).
  Future<void> regenerateFromUserNode(EngineNode userNode) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null || isStreaming) return;
    session.startingRuns.add(tid);
    session.lastDiagnosticKey = null;
    notify();
    try {
      await gateway.regenerateReply(threadId: tid, userNodeId: userNode.id);
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e);
    }
  }

  /// "Allow once" for `diag.wallet.price_unknown`: lets this chat's next run send requests
  /// whose price is unknown under a spending cap, then retries the last message.
  Future<void> allowUnpricedOnceAndRetry() async {
    final tid = threadStore.activeThread?.id;
    final lastUser = visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (tid == null || lastUser == null) return;
    session.startingRuns.add(tid);
    session.lastDiagnosticKey = null;
    notify();
    try {
      await gateway.allowUnpricedOnce(tid);
      await gateway.regenerateReply(threadId: tid, userNodeId: lastUser.id);
    } catch (e) {
      session.startingRuns.remove(tid);
      fail(e);
    }
  }

  Future<void> cancelStreaming() async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    session.startingRuns.remove(tid);
    notify();
    try {
      await gateway.cancelActiveRun(tid);
    } catch (e) {
      fail(e);
    }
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
    try {
      final hits = await gateway.searchNodes(
        trimmed,
        threadId: search.allThreads ? null : tid,
      );
      if (seq != threadStore.searchSeq || session.disposed) return;
      search.update(hits: hits);
    } catch (e) {
      fail(e);
    }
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

  Future<void> loadAgentWorkspaceConfig() async {
    try {
      threadStore.workspaceRootPath =
          (await gateway.getKvMeta('agent.workspace_root')) ?? '';
      catalog.webSearchEndpoint =
          (await gateway.getKvMeta('agent.web_search')) ?? '';
      prefs.profileAvatarPath = prefs.settings.userAvatarPath;
      final rawPerms = await gateway.getKvMeta('agent.tool_permissions');
      if (rawPerms != null && rawPerms.trim().isNotEmpty) {
        final decoded = jsonDecode(rawPerms);
        if (decoded is Map<String, Object?>) {
          threadStore.toolPermissions = <String, String>{
            for (final entry in decoded.entries)
              if (entry.value is String) entry.key: entry.value! as String,
          };
        }
      }
      final rawMcp = await gateway.getKvMeta('agent.mcp_servers');
      if (rawMcp != null && rawMcp.trim().isNotEmpty) {
        final decoded = jsonDecode(rawMcp);
        if (decoded is List<Object?>) {
          catalog.mcpServers = decoded
              .whereType<Map<String, Object?>>()
              .map(EngineMcpServerConfig.fromJson)
              .toList(growable: false);
        }
      }
    } catch (e) {
      noteNonFatal('agent_workspace_config_load', e);
    }
  }

  Future<void> loadThreadKvExtras(String threadId, int generation) async {
    final startVersion = ++threadStore.threadExtrasVersion;
    try {
      final rawPins = await gateway.getKvMeta('thread_pinned_nodes:$threadId');
      final rawLimit = await gateway.getKvMeta('thread_spend_limit:$threadId');
      final rawPrefill = await gateway.getKvMeta(
        'thread_reply_prefill:$threadId',
      );
      if (generation != threadStore.threadGeneration ||
          startVersion != threadStore.threadExtrasVersion ||
          session.disposed) {
        return;
      }
      final pins = <String>{};
      if (rawPins != null && rawPins.trim().isNotEmpty) {
        final decoded = jsonDecode(rawPins);
        if (decoded is List<Object?>) {
          for (final item in decoded) {
            if (item is String && item.isNotEmpty) pins.add(item);
          }
        }
      }
      threadStore.pinnedNodeIds = pins;
      // A pin older than the loaded page still shows in the pinned list.
      unawaited(
        loadEarlierUntil(
          () => pins.every((id) => threadStore.nodes.any((n) => n.id == id)),
        ),
      );
      threadStore.replyPrefill = rawPrefill ?? '';
      threadStore.activeChatSpendLimitMicros =
          rawLimit != null && rawLimit.trim().isNotEmpty
          ? int.tryParse(rawLimit.trim())
          : null;
      notify();
    } catch (e) {
      noteNonFatal('thread_kv_extras_load', e);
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
    notify();
  }

  Future<void> togglePinNode(String nodeId) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final next = Set<String>.from(threadStore.pinnedNodeIds);
    final pinned = next.add(nodeId);
    if (!pinned) next.remove(nodeId);
    threadStore.threadExtrasVersion++;
    threadStore.pinnedNodeIds = next;
    notify();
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
    notify();
  }

  void closePinnedPanel() {
    if (!prefs.pinnedPanelOpen) return;
    prefs.pinnedPanelOpen = false;
    notify();
  }

  Future<void> setProfileAvatarPath(String path) async {
    final clean = path.trim();
    prefs.profileAvatarPath = clean;
    notify();
    await updateSettings(prefs.settings.copyWith(userAvatarPath: clean));
    showToast(L10nKey.toastSettingsSaved);
  }

  Future<void> setActiveChatSpendLimitMicros(int? micros) async {
    final tid = threadStore.activeThread?.id;
    threadStore.threadExtrasVersion++;
    threadStore.activeChatSpendLimitMicros = micros;
    notify();
    if (tid == null) return;
    try {
      await gateway.setKvMeta(
        'thread_spend_limit:$tid',
        micros == null ? '' : micros.toString(),
      );
      showToast(L10nKey.toastSettingsSaved);
    } catch (e) {
      noteNonFatal('save_chat_spend_limit', e);
    }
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
    final next = Map<String, String>.from(threadStore.toolPermissions);
    next[toolId] = mode;
    threadStore.toolPermissions = next;
    notify();
    try {
      await gateway.setKvMeta('agent.tool_permissions', jsonEncode(next));
    } catch (e) {
      noteNonFatal('save_tool_permissions', e);
    }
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
    notify();
  }

  void closeAttachmentPreview() {
    if (media.previewingAttachment == null) return;
    media.previewingAttachment = null;
    notify();
  }

  void openTurnDetails(EngineNode node) {
    media.inspectingTurnNode = node;
    notify();
  }

  void closeTurnDetails() {
    if (media.inspectingTurnNode == null) return;
    media.inspectingTurnNode = null;
    notify();
  }

  void openSettingsAt(SettingsTab tab, [String? settingKey]) {
    prefs.highlightedSettingKey = (settingKey != null && settingKey.isNotEmpty)
        ? settingKey
        : null;
    openSettings(tab);
  }

  void clearHighlightedSetting() {
    if (prefs.highlightedSettingKey == null) return;
    prefs.highlightedSettingKey = null;
    notify();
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
      notify();
    }();
  }

  Future<void> setWorkspaceRootPath(String path) async {
    final clean = path.trim();
    threadStore.workspaceRootPath = clean;
    threadStore.workspaceEntriesRoot = null;
    threadStore.workspaceEntries = const <(String, bool)>[];
    try {
      // The folder's name on the Tools chip and in Settings is the confirmation.
      await gateway.setKvMeta('agent.workspace_root', clean);
      unawaited(refreshWorkspaceHooks());
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> setWebSearchEndpoint(String url) async {
    final clean = url.trim();
    catalog.webSearchEndpoint = clean;
    try {
      await gateway.setKvMeta('agent.web_search', clean);
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) async {
    catalog.mcpServers = <EngineMcpServerConfig>[...catalog.mcpServers, server];
    try {
      await gateway.setKvMeta(
        'agent.mcp_servers',
        jsonEncode(
          catalog.mcpServers.map((s) => s.toJson()).toList(growable: false),
        ),
      );
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> setMcpServerEnabled(String serverId, bool enabled) async {
    catalog.mcpServers = catalog.mcpServers
        .map(
          (s) => s.id == serverId
              ? EngineMcpServerConfig(
                  id: s.id,
                  name: s.name,
                  transport: s.transport,
                  command: s.command,
                  args: s.args,
                  url: s.url,
                  enabled: enabled,
                )
              : s,
        )
        .toList(growable: false);
    try {
      await gateway.setKvMeta(
        'agent.mcp_servers',
        jsonEncode(
          catalog.mcpServers.map((s) => s.toJson()).toList(growable: false),
        ),
      );
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> removeMcpServer(String serverId) async {
    catalog.mcpServers = catalog.mcpServers
        .where((s) => s.id != serverId)
        .toList(growable: false);
    try {
      await gateway.setKvMeta(
        'agent.mcp_servers',
        jsonEncode(
          catalog.mcpServers.map((s) => s.toJson()).toList(growable: false),
        ),
      );
      showToast(L10nKey.toastDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// One page of MCP Registry results; `null` when the registry could not be reached
  /// (logged with its diagnostic key).
  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) async {
    try {
      return await gateway.searchMcpRegistry(query, cursor: cursor);
    } catch (e) {
      noteNonFatal('mcp_registry', e);
      return null;
    }
  }

  Future<EngineMcpDiscoveryReport?> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      final report = await gateway.discoverMcpServer(server);
      session.lastDiagnosticKey = null;
      notify();
      return report;
    } catch (e) {
      fail(e);
      return null;
    }
  }

  /// The Thinking chip shows the level, so saving it needs no toast.
  Future<void> setReasoningEffort(String effort) async {
    await updateSettings(
      prefs.settings.copyWith(reasoningEffort: effort),
      quiet: true,
    );
  }

  Future<void> setTermuxBridgeEnabled(bool enabled) async {
    await updateSettings(prefs.settings.copyWith(termuxBridgeEnabled: enabled));
  }

  Future<void> setActiveThreadMode(String mode) async {
    final active = threadStore.activeThread;
    final normalized = mode == 'plan' ? 'plan' : 'act';
    if (active == null || active.mode == normalized) return;
    try {
      final updated = await gateway.updateThread(
        threadId: active.id,
        mode: normalized,
      );
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      // The mode belongs to the chat it was set on; another chat may be open by now.
      if (threadStore.activeThread?.id == updated.id) {
        threadStore.activeThread = updated;
      }
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// The context breakdown with [draft] counted as the next message (the ring's popover).
  /// Falls back to the last known usage without a draft when there is no visible branch.
  Future<EngineContextBreakdown> contextBreakdownWithDraft(String draft) async {
    final thread = threadStore.activeThread?.id;
    final leaf = visibleBranchNodes.lastOrNull?.id;
    if (thread == null || leaf == null) return contextBreakdown.value;
    return gateway.contextBreakdown(thread, leaf, draft: draft);
  }

  /// Condenses the open chat into a summary; [instructions] say what it should keep.
  Future<void> compactActiveThread({
    int keepRecentTurns = 4,
    String? instructions,
  }) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      await gateway.compactThread(
        threadId: active.id,
        keepRecentTurns: keepRecentTurns,
        instructions: instructions,
      );
      await reloadActiveNodes(active.id);
      session.lastDiagnosticKey = null;
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Saves the user's own text for a summary of the open chat. Returns whether it saved.
  Future<bool> rewriteCompactionSummary(String nodeId, String text) async {
    final active = threadStore.activeThread;
    if (active == null) return false;
    try {
      await gateway.rewriteCompactionSummary(
        threadId: active.id,
        nodeId: nodeId,
        content: text,
      );
      await reloadActiveNodes(active.id);
      session.lastDiagnosticKey = null;
      notify();
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  Future<void> undoCompaction(String compactionNodeId) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    try {
      await gateway.undoCompaction(
        threadId: active.id,
        compactionNodeId: compactionNodeId,
      );
      await reloadActiveNodes(active.id);
      showToast(L10nKey.toastNodeDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }
}
