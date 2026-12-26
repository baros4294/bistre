import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/file_transfer_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/composer_context_mentions.dart';
import '../../chat/feed/plain_preview.dart';
import '../chrome/shell_search_coordinator.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/render_projection_sync.dart';
import 'stores/thread_workspace_helpers.dart';

const Duration _kInlineScanDebounce = Duration(milliseconds: 50);

/// Direct thread, message, branch, search, export, and workspace controller.
///
/// Calls [BistreEngineGateway] directly for all mutations (including deletes)
/// with no undo-timer queues.
class ThreadController {
  ThreadController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  CatalogStore get _cat => _folio.catalog;
  MediaVoiceStore get _med => _folio.media;
  UiPrefsStore get _prefs => _folio.prefs;

  // --- Drafts, Sending & Message Mutations ---

  void scheduleDraftSave(String text) {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    _folio.draftSavedState.value = false;
    _ts.draftDebounce?.cancel();
    if (text.isEmpty) {
      _ts.pendingDraft = null;
      unawaited(_persistDraftNow(tid, ''));
      return;
    }
    _ts.pendingDraft = (threadId: tid, text: text);
    _folio.wakeContextUsage();
    _ts.draftDebounce = Timer(
      const Duration(milliseconds: 220),
      () => unawaited(flushPendingDraft()),
    );
  }

  Future<void> flushPendingDraft() async {
    _ts.draftDebounce?.cancel();
    final pending = _ts.pendingDraft;
    _ts.pendingDraft = null;
    if (pending == null) return;
    await _persistDraftNow(pending.threadId, pending.text);
  }

  Future<void> _persistDraftNow(String threadId, String text) =>
      _ts.transitions.trackDraftSave(
        threadId,
        () => _folio.guardVoid(() async {
          await _gw.saveDraft(threadId, text);
          if (!_ses.disposed && _ts.activeThread?.id == threadId) {
            _folio.draftSavedState.value = text.isNotEmpty;
          }
        }),
      );

  void restoreSteeringAttachments(List<EngineNodeAttachment> items) {
    final tid = _ts.activeThread?.id;
    if (tid == null || items.isEmpty) return;
    for (final att in items) {
      _folio.attachmentController.addAttachment(
        buildSentAttachmentPreview(_folio, att),
        threadId: tid,
      );
    }
  }

  Future<
    ({
      String fullPrompt,
      List<EngineAttachmentInput> fileAttachments,
      List<EngineResolvedContextItem> resolvedContextItems,
      List<EngineResolvedContextItem> failedMentions,
    })?
  >
  _packageDraft(
    String threadId,
    int generation,
    String body,
    List<ComposerAttachment> threadAttachments,
  ) async {
    if (!_folio.threadActivationController.isStillOn(threadId, generation))
      return null;
    final inlineRefs = [
      for (final a in threadAttachments)
        if (a.inlineReference.isNotEmpty) a.inlineReference,
    ];
    final fileAttachments = [
      for (final a in threadAttachments)
        if (a.inlineReference.isEmpty && a.path.isNotEmpty)
          EngineAttachmentInput(
            name: a.name,
            mimeType: a.mimeType,
            localPath: a.path,
          ),
    ];
    final mentions = parseComposerContextMentions(body);
    var resolvedContextItems = const <EngineResolvedContextItem>[];
    var failedMentions = const <EngineResolvedContextItem>[];
    if (mentions.isNotEmpty) {
      final resolved = await _folio.runNonFatal(
        'resolve_context_mentions',
        () => _gw.resolveContextMentions(threadId, mentions),
        const EngineResolveContextResponse(),
      );
      if (!_folio.threadActivationController.isStillOn(threadId, generation)) {
        return null;
      }
      final partitioned = partitionResolvedContextItems(resolved.items);
      resolvedContextItems = partitioned.attached;
      failedMentions = partitioned.failed;
    }
    final refPrefix = inlineRefs.isEmpty ? '' : '${inlineRefs.join('\n')}\n\n';
    final fullPrompt = _ts.quotedExcerpt == null
        ? '$refPrefix$body'
        : '$refPrefix${_ts.quotedExcerpt!.split('\n').map((l) => '> $l').join('\n')}\n\n$body';
    return (
      fullPrompt: fullPrompt,
      fileAttachments: fileAttachments,
      resolvedContextItems: resolvedContextItems,
      failedMentions: failedMentions,
    );
  }

  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) async {
    final body = rawText.trim();
    final active = _ts.activeThread;
    if (active == null) return false;
    _folio.wakeContextUsage();
    final threadAttachments = _med.attachmentsFor(active.id);
    if (body.isEmpty && threadAttachments.isEmpty) return false;
    if (_folio.isSwitchingThread) return false;
    final generation = _folio.threadEpoch;
    final draft = await _packageDraft(
      active.id,
      generation,
      body,
      threadAttachments,
    );
    if (draft == null) return false;
    final (
      :fullPrompt,
      :fileAttachments,
      :resolvedContextItems,
      :failedMentions,
    ) = draft;

    _ses.clearDiagnosticFor(active.id);
    if (failedMentions.isNotEmpty) {
      _ses.setDiagnosticFor(
        active.id,
        'diag.context.mention_failed',
        reason: formatFailedContextMentionsNotice(failedMentions),
      );
    }

    if (_folio.isThreadStreaming(active.id)) {
      final queued = await _folio.sessionOpsController.enqueueSteeringMessage(
        fullPrompt,
        lane: lane,
        attachments: fileAttachments,
        contextItems: resolvedContextItems,
      );
      if (_ses.disposed) return false;
      if (queued) {
        _med.clearAttachmentsFor(active.id);
        if (_folio.threadActivationController.isStillOn(
          active.id,
          generation,
        )) {
          _ts.quotedExcerpt = null;
          _folio.draftSavedState.value = false;
        }
        _folio.notify(
          StoreMask.thread | StoreMask.media | StoreMask.sessionComposer,
        );
      } else if (failedMentions.isNotEmpty) {
        _folio.notify(StoreMask.sessionComposer);
      }
      return queued;
    }

    final startGen = _ses.beginPendingRunStart(active.id, _folio.now());
    final visible = _folio.visibleBranchNodes;
    final willAutoTitle =
        visible.isEmpty &&
        (_folio.isDefaultThreadTitle(active.title) ||
            active.title.trim().isEmpty);
    if (willAutoTitle) _ts.manuallyRenamedThreads.remove(active.id);
    unawaited(_folio.hostHandoffController.syncAndroidService());
    _folio.notify(
      failedMentions.isNotEmpty
          ? StoreMask.run | StoreMask.sessionComposer
          : StoreMask.run,
    );
    try {
      final parentId = visible.isEmpty ? null : visible.last.id;
      final committed = resolvedContextItems.isNotEmpty
          ? await _gw.sendAndStreamReplyWithContext(
              threadId: active.id,
              parentId: parentId,
              userContent: fullPrompt,
              attachments: fileAttachments,
              contextItems: resolvedContextItems,
            )
          : fileAttachments.isNotEmpty
          ? await _gw.sendAndStreamReplyWithAttachments(
              threadId: active.id,
              parentId: parentId,
              userContent: fullPrompt,
              attachments: fileAttachments,
            )
          : await _gw.sendAndStreamReply(
              threadId: active.id,
              parentId: parentId,
              userContent: fullPrompt,
            );

      EngineThread? renamed;
      if (willAutoTitle) {
        final raw = body.isNotEmpty
            ? body
            : (fileAttachments.firstOrNull?.name ?? '');
        final shortTitle = clipText(
          raw.replaceAll(RegExp(r'\s+'), ' ').trim(),
          44,
        ).trim();
        if (shortTitle.isNotEmpty) {
          renamed = await _gw.updateThread(
            threadId: active.id,
            title: shortTitle,
          );
          if (_folio.threadActivationController.isStillOn(
            active.id,
            generation,
          )) {
            _ts.activeThread = renamed;
          }
        }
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

      if (_ses.disposed) return false;
      _med.clearAttachmentsFor(active.id);
      _ts.bumpThreadRevision(active.id);
      if (_folio.threadActivationController.isStillOn(active.id, generation)) {
        _ts.appendOptimisticNode(committed);
        _ts.quotedExcerpt = null;
        _folio.draftSavedState.value = false;
      }
      final health = await _gw.getHealth();
      if (_ses.disposed) return false;
      final base = renamed ?? _ts.findThread(active.id) ?? active;
      final ts = committed.createdAtMs > 0
          ? committed.createdAtMs
          : _folio.now().millisecondsSinceEpoch;
      _ts.upsertThread(
        ts > base.updatedAtMs ? base.copyWith(updatedAtMs: ts) : base,
        reorder: true,
      );
      _ses.health = health;
      _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.media);
      return true;
    } catch (e) {
      _ses.clearPendingRunStart(active.id, generation: startGen);
      unawaited(_folio.hostHandoffController.syncAndroidService());
      _folio.fail(e, threadId: active.id);
      return false;
    }
  }

  Future<bool> editUserMessageAndResend(String nodeId, String newText) async {
    final active = _ts.activeThread;
    final clean = newText.trim();
    if (active == null || clean.isEmpty) return false;
    final tid = active.id;
    final branch = _folio.branchToken;
    return _startThreadRun<bool>(tid, false, () async {
      final committed = await _gw.editUserNodeAndStream(
        threadId: tid,
        nodeId: nodeId,
        newContent: clean,
      );
      _ts.bumpThreadRevision(tid);
      if (!_folio.isSameBranchState(tid, branch)) return !_ses.disposed;
      await _folio.reloadActiveNodes(tid);
      if (!_folio.isSameBranchState(tid, branch)) return !_ses.disposed;
      _selectBranchChild(committed, last: true);
      _folio.notify(StoreMask.threadCtx);
      return true;
    });
  }

  Future<void> regenerateThreadTitle(
    String threadId, {
    bool quiet = false,
    bool respectManualRename = false,
  }) async {
    if (!_ses.chatState.generatingTitleThreads.add(threadId)) return;
    _folio.notify(StoreMask.thread | StoreMask.session);
    try {
      final updated = await _gw.generateThreadTitle(threadId);
      if (_ses.disposed) return;
      if (respectManualRename &&
          _ts.manuallyRenamedThreads.contains(threadId)) {
        final manual = _ts.findThread(threadId)?.title;
        if (manual != null && manual.isNotEmpty && manual != updated.title) {
          await _gw.updateThread(threadId: threadId, title: manual);
        }
        return;
      }
      _ts.upsertThread(updated);
      final spend = await _gw.getWalletDailySpendMicros();
      if (_ses.disposed) return;
      _cat.walletDailySpendMicros = spend;
    } catch (e) {
      quiet ? _folio.noteNonFatal('auto_title', e) : _folio.fail(e);
    } finally {
      _ses.chatState.generatingTitleThreads.remove(threadId);
      if (!_ses.disposed) {
        _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
      }
    }
  }

  Future<void> translateMessage(
    EngineNode node, {
    String? targetLanguage,
  }) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final branch = _folio.branchToken;
    await _folio.guardVoid(() async {
      _ses.clearDiagnosticFor(tid);
      final created = await _gw.translateNode(
        threadId: tid,
        nodeId: node.id,
        targetLanguage: targetLanguage,
      );
      _ts.bumpThreadRevision(tid);
      if (_ses.disposed) return;
      if (_folio.isSameBranchState(tid, branch)) {
        await _folio.reloadActiveNodes(tid);
        if (_folio.isSameBranchState(tid, branch)) {
          _selectBranchChild(created);
        }
      }
      final spend = await _gw.getWalletDailySpendMicros();
      if (_ses.disposed) return;
      _cat.walletDailySpendMicros = spend;
      _folio.showToast(L10nKey.toastTranslated);
      _folio.notify(
        StoreMask.thread | StoreMask.sessionComposer | StoreMask.catalog,
      );
    }, threadId: tid);
  }

  Future<void> branchIntoNewChat(String nodeId) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _folio.guardVoid(() async {
      final fork = await _gw.forkThread(threadId: tid, nodeId: nodeId);
      if (_ses.disposed) return;
      _ts.upsertThread(fork, reorder: true);
      await _folio.threadActivationController.activateThread(fork);
      if (_ses.disposed) return;
      _folio.showToast(L10nKey.toastBranched);
      _folio.notify(StoreMask.threadSwitch);
    }, threadId: tid);
  }

  void _selectBranchChild(EngineNode node, {bool last = false}) {
    final parentKey = node.parentId ?? '__root__';
    if (last) {
      _ts.selectedChildIndex.remove(parentKey);
      _ts.branchSelectionVersion++;
      _ts.transitions.invalidateBranch();
      return;
    }
    final pager = _ts.branchPagerForParent(parentKey);
    final idx = pager?.siblingIds.indexOf(node.id) ?? -1;
    if (idx >= 0) {
      _ts.selectedChildIndex[parentKey] = idx;
      _ts.branchSelectionVersion++;
      _ts.transitions.invalidateBranch();
    } else {
      _ts.selectedChildIndex.remove(parentKey);
      _ts.branchSelectionVersion++;
      _ts.transitions.invalidateBranch();
    }
  }

  Future<void> _mutateBranch(
    String tid,
    Future<void> Function() action, {
    required L10nKey toast,
    bool refreshStorage = false,
  }) {
    final branch = _folio.branchToken;
    return _folio.guardVoid(() async {
      await action();
      await reloadBranchAfterMutation(_folio, tid, branch);
      if (refreshStorage && !_ses.disposed) {
        _cat.storageStats = await _gw.getStorageStats();
      }
      if (_ses.disposed) return;
      await refreshTodos(notifyOnComplete: false, generation: branch.epoch);
      if (_ses.disposed) return;
      _folio.showToast(toast);
      _folio.notify(
        StoreMask.thread | (refreshStorage ? StoreMask.catalog : 0),
      );
    }, threadId: tid);
  }

  Future<void> clearActiveMessages() async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _mutateBranch(
      tid,
      () => _gw.clearThreadMessages(tid),
      toast: L10nKey.toastMessagesCleared,
      refreshStorage: true,
    );
  }

  Future<void> deleteMessageNode(String nodeId) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _mutateBranch(
      tid,
      () => _gw.deleteNode(threadId: tid, nodeId: nodeId),
      toast: L10nKey.toastNodeDeleted,
      refreshStorage: true,
    );
  }

  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
    String? providerId,
    String? modelId,
  }) async {
    final tid = _ts.activeThread?.id;
    final parentUserId = assistantNode.parentId;
    if (tid == null || parentUserId == null) return;
    final previousNodeId = assistantNode.id;
    final gen = _folio.threadEpoch;
    final guided =
        guidance.isNotEmpty ||
        (providerId?.trim().isNotEmpty ?? false) ||
        (modelId?.trim().isNotEmpty ?? false);
    await _startThreadRun<void>(tid, null, () async {
      await (guided
          ? _gw.regenerateReplyGuided(
              threadId: tid,
              userNodeId: parentUserId,
              guidance: guidance,
              providerId: providerId,
              modelId: modelId,
            )
          : _gw.regenerateReply(threadId: tid, userNodeId: parentUserId));
      if (_ses.disposed) return;
      _folio.showToast(
        L10nKey.toastRegenerated,
        actionKey: L10nKey.toastRegeneratedPrevious,
        duration: const Duration(seconds: 8),
        onAction: () {
          if (_ses.disposed) return;
          _folio.dismissToast();
          if (_folio.isThreadStreaming(tid)) {
            unawaited(cancelStreamingFor(tid));
          }
          if (_folio.threadActivationController.isStillOn(tid, gen)) {
            _folio.selectSiblingNodeById(parentUserId, previousNodeId);
          }
        },
      );
    });
  }

  Future<T> _startThreadRun<T>(
    String tid,
    T fallback,
    Future<T> Function() run,
  ) async {
    final startGen = _ses.beginPendingRunStart(tid, _folio.now());
    _ses.clearDiagnosticFor(tid);
    _folio.notify(StoreMask.run);
    try {
      return await run();
    } catch (e) {
      _ses.clearPendingRunStart(tid, generation: startGen);
      _folio.fail(e, threadId: tid);
      return fallback;
    }
  }

  Future<void> continueTurn(EngineNode assistantNode) async {
    final tid = _ts.activeThread?.id;
    if (tid == null || _folio.isThreadStreaming(tid)) return;
    await _startThreadRun<void>(
      tid,
      null,
      () => _gw.continueTurn(threadId: tid, assistantNodeId: assistantNode.id),
    );
  }

  Future<void> regenerateFromUserNode(EngineNode userNode) async {
    final tid = _ts.activeThread?.id;
    if (tid == null || _folio.isThreadStreaming(tid)) return;
    await _startThreadRun<void>(
      tid,
      null,
      () => _gw.regenerateReply(threadId: tid, userNodeId: userNode.id),
    );
  }

  Future<void> allowUnpricedOnceAndRetry() async {
    final tid = _ts.activeThread?.id;
    final lastUser = _folio.lastVisibleByRole('user');
    if (tid == null || lastUser == null) return;
    await _startThreadRun<void>(tid, null, () async {
      await _gw.allowUnpricedOnce(tid);
      if (_ses.disposed) return;
      await _gw.regenerateReply(threadId: tid, userNodeId: lastUser.id);
    });
  }

  Future<void> cancelStreamingFor(String threadId) async {
    if (_ses.disposed) return;
    _ses.clearPendingRunStart(threadId);
    if (_ses.eventStreamDisconnected) {
      _ses.endLiveRun(threadId, now: _folio.now());
    }
    _folio.notify(StoreMask.run);
    try {
      await _gw.cancelActiveRun(threadId);
    } catch (e) {
      _ses.endLiveRun(threadId, now: _folio.now());
      _folio.fail(e, threadId: threadId);
    }
  }

  Future<void> cancelStreaming() async {
    final tid = _ts.activeThread?.id;
    if (tid != null) await cancelStreamingFor(tid);
  }

  Future<String?> draftNextMessage(String note) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return null;
    return _folio.guardNullable<String>(() async {
      final text = await _gw.draftNextMessage(
        threadId: threadId,
        note: note.trim(),
      );
      _folio.notify(StoreMask.thread);
      return text;
    });
  }

  Future<void> guideLastReply(String direction) async {
    final last = _folio.visibleBranchNodes.lastOrNull;
    if (last == null || last.role != 'assistant' || _folio.isStreaming) return;
    await regenerateFromAssistantNode(last, guidance: direction.trim());
  }

  // --- Thread CRUD (Direct Deletes, No Undo Queue) ---

  Future<void> selectThread(String threadId) async {
    final target = _ts.findThread(threadId);
    if (target == null) return;
    if (_ts.activeThread?.id != target.id) _ses.chatState.dictationSeq++;
    await _folio.guardVoid(() async {
      await _folio.threadActivationController.activateThread(target);
      _folio.notify(
        StoreMask.threadSwitch |
            _folio.settingsController.dismissSettingsForChatMask(),
      );
    });
  }

  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => _folio.guardVoid(() async {
    final requested = assistantId ?? _folio.activeAssistantId;
    final resolvedAssistantId =
        _cat.assistants.isEmpty || _cat.assistants.any((a) => a.id == requested)
        ? requested
        : _cat.assistants.first.id;
    final created = await _gw.createThread(
      title != null && title.trim().isNotEmpty
          ? title.trim()
          : _ts.defaultThreadTitle,
      'act',
      topic: 'general',
      assistantId: resolvedAssistantId,
      projectId: projectId,
    );
    if (_ses.disposed) return;
    _ts.upsertThread(created, reorder: true);
    final (_, health, stats) = await (
      _folio.threadActivationController.activateThread(created),
      _gw.getHealth(),
      _gw.getStorageStats(),
    ).wait;
    if (_ses.disposed) return;
    _ses.health = health;
    _cat.storageStats = stats;
    _folio.notify(
      StoreMask.threadSwitch |
          StoreMask.catalog |
          _folio.settingsController.dismissSettingsForChatMask(),
    );
  });

  Future<void> deleteThread(String threadId) async {
    if (_ts.pendingDraft?.threadId == threadId) {
      _ts.draftDebounce?.cancel();
      _ts.pendingDraft = null;
    }
    _ts.transitions.cancelForThread(threadId);
    await _folio.nonFatalVoid(
      'delete_cancel_run',
      () => _gw.cancelActiveRun(threadId),
    );
    _folio.cleanupThreadState(threadId);
    _ts.openTabIds.remove(threadId);
    await _folio.guardVoid(() async {
      await _gw.deleteThread(threadId);
      if (_ses.disposed) return;
      _ts.threads = await _gw.listThreads();
      if (_ses.disposed) return;
      if (_ts.threads.isEmpty) {
        await createNewFolio();
      } else if (_ts.activeThread?.id == threadId) {
        await (_prefs.uiPrefs.newChatAfterDelete
            ? createNewFolio()
            : _folio.threadActivationController.activateThread(
                _ts.threads.first,
              ));
      }
      if (_ses.disposed) return;
      await refreshStorageHealth(_folio);
      _folio.showToast(L10nKey.toastDeleted);
      _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
    });
  }

  Future<void> clearAllThreads() async {
    _ts.draftDebounce?.cancel();
    _ts.pendingDraft = null;
    _ts.transitions.cancelAll();
    final ids = <String>{for (final t in _ts.threads) t.id};
    final activeIds = _folio.activeThreadIdsIn(ids);
    ids.forEach(_folio.cleanupThreadState);
    _ts
      ..openTabIds.clear()
      ..threads = const <EngineThread>[]
      ..activeThread = null
      ..renderProjection = EngineRenderProjection.empty
      ..activeTodos = const <EngineTodoItemRecord>[];
    _ses.activeThreadId = null;
    _folio.liveTurn.clear();
    await cancelActiveRunsBounded(_folio, activeIds, 'clear_all_cancel');
    if (ids.isNotEmpty) {
      await _folio.nonFatalVoid(
        'clear_all_delete',
        () => _gw.deleteThreadsBatch(ids.toList()),
      );
    }
    if (_ses.disposed) return;
    await createNewFolio();
    if (_ses.disposed) return;
    await _folio.nonFatalVoid(
      'clear_all_stats',
      () => refreshStorageHealth(_folio),
    );
    if (_ses.disposed) return;
    _folio.showToast(L10nKey.toastChatsCleared);
    _folio.notify(StoreMask.threadSwitch | StoreMask.catalog | StoreMask.prefs);
  }

  Future<void> renameThread(String threadId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    _ts.manuallyRenamedThreads.add(threadId);
    await _folio.guardVoid(() async {
      final updated = await _gw.updateThread(
        threadId: threadId,
        title: trimmed,
      );
      if (_ses.disposed) return;
      _ts.upsertThread(updated);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> togglePinThread(String threadId) async {
    final target = _ts.findThread(threadId);
    if (target == null) return;
    await _folio.guardVoid(() async {
      final nextPinned = !target.isPinned;
      final updated = await _gw.updateThread(
        threadId: threadId,
        isPinned: nextPinned,
      );
      if (_ses.disposed) return;
      _ts.upsertThread(updated, reorder: true);
      _folio.showToast(
        nextPinned ? L10nKey.toastPinned : L10nKey.toastUnpinned,
      );
      _folio.notify(StoreMask.thread);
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
    final targetId = threadId ?? _ts.activeThread?.id;
    if (targetId == null) return;
    await _ts.runSerializedOverride(() async {
      if (_ses.disposed) return;
      await _folio.guardVoid(() async {
        final updated = await _gw.updateThread(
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
        if (_ses.disposed) return;
        _ts.upsertThread(updated);
        _folio.notify(StoreMask.thread);
      });
    });
  }

  Future<void> setActiveThreadMode(String mode) async {
    final active = _ts.activeThread;
    final normalized = mode == 'plan' ? 'plan' : 'act';
    if (active == null || active.mode == normalized) return;
    await _folio.guardVoid(() async {
      final updated = await _gw.updateThread(
        threadId: active.id,
        mode: normalized,
      );
      _ts
        ..threads = await _gw.listThreads()
        ..replaceActiveIfMatch(updated);
      _folio.notify(StoreMask.thread);
    });
  }

  // --- Message Context, Goal, Side Question & Replies ---

  Future<void> toggleNodeExcluded(String nodeId) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return;
    final leaveOut = !_ses.chatState.excluded.contains(nodeId);
    await _folio.guardVoid(() async {
      final ids = await _gw.setNodeExcluded(
        threadId: threadId,
        nodeId: nodeId,
        excluded: leaveOut,
      );
      if (_ts.activeThread?.id != threadId) return;
      _ses.chatState.excluded = ids.toSet();
      _folio.showToast(
        leaveOut ? L10nKey.toastLeftOut : L10nKey.toastBroughtBack,
      );
      _folio.notify(StoreMask.session | StoreMask.feed);
    });
  }

  Future<bool> editReplyAsNewVersion(String nodeId, String content) async {
    final active = _ts.activeThread;
    if (active == null || content.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      final node = await _gw.editReply(
        threadId: active.id,
        nodeId: nodeId,
        content: content,
      );
      await _folio.reloadActiveNodes(active.id);
      _selectBranchChild(node);
      _folio.showToast(L10nKey.toastVersionSaved);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> askSideQuestion(String question) async {
    final threadId = _ts.activeThread?.id;
    final q = question.trim();
    if (threadId == null || q.isEmpty || _ses.chatState.sideBusy) return;
    _ses.chatState
      ..sideQuestion = q
      ..sideAnswer = null
      ..sideBusy = true;
    _folio.notify(StoreMask.sessionComposer);
    try {
      final answer = await _gw.askSideQuestion(threadId: threadId, question: q);
      if (_ts.activeThread?.id == threadId) {
        _ses.chatState.sideAnswer = answer;
      }
    } catch (e) {
      _ses.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      _ses.chatState.sideQuestion = '';
    } finally {
      _ses.chatState.sideBusy = false;
      _folio.notify(StoreMask.sessionComposer);
    }
  }

  void dismissSideQuestion() {
    _ses.chatState
      ..sideQuestion = ''
      ..sideAnswer = null;
    _folio.notify(StoreMask.sessionComposer);
  }

  Future<void> summarizeIntoNewChat() async {}

  Future<void> setThreadGoal(String objective, {int? maxChecks}) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return;
    final clean = objective.trim();
    final encoded = (clean.isNotEmpty && maxChecks != null)
        ? '--checks ${maxChecks.clamp(1, 10)} $clean'
        : clean;
    await _folio.guardVoid(() async {
      final goal = await _gw.setThreadGoal(
        threadId: threadId,
        objective: encoded,
      );
      if (_ts.activeThread?.id != threadId) return;
      _ses.chatState.goal = goal;
      _folio.showToast(
        goal == null ? L10nKey.toastGoalCleared : L10nKey.toastGoalSet,
      );
      _folio.notify(StoreMask.sessionComposer);
    });
  }

  Future<EngineRawExchange?> rawExchangeFor(EngineNode node) {
    final requestId = node.usageMeta?.requestId ?? '';
    return requestId.isEmpty
        ? Future<EngineRawExchange?>.value()
        : _folio.runNonFatal(
            'raw_exchange',
            () => _gw.rawExchange(requestId),
            null,
          );
  }

  void insertDraftText(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final nextEpoch = (_ts.draftInsert?.epoch ?? 0) + 1;
    _ts.draftInsert = (epoch: nextEpoch, text: clean);
    _folio.notify(StoreMask.thread);
  }

  ({int epoch, String text})? get draftInsert => _ts.draftInsert;

  void _setQuote(String? excerpt) {
    _ts.quotedExcerpt = excerpt;
    _folio.notify(StoreMask.thread);
  }

  void replyToPassage(String content) =>
      _setQuote(clipText(content.replaceAll(RegExp(r'\s+'), ' ').trim(), 96));

  void quoteSelectedText(String content) {
    final normalized = content.replaceAll(RegExp(r'\r\n?'), '\n').trim();
    if (normalized.isNotEmpty) _setQuote(clipText(normalized, 4000));
  }

  void clearQuote() => _setQuote(null);

  // --- Thread Extras, Pins, Checkpoints, Grounding, Workspace & Inspector ---

  Future<void> loadAgentWorkspaceConfig() =>
      loadAgentWorkspaceConfigIntoStore(_folio);

  int _kvExtrasSeq = 0;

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

  void setReplyPrefill(String text) {
    if (_ts.replyPrefill == text) return;
    _ts.replyPrefill = text;
    final tid = _ts.activeThread?.id;
    if (tid != null) {
      unawaited(
        _gw
            .setKvMeta('thread_reply_prefill:$tid', text)
            .catchError(
              (Object e) => _folio.noteNonFatal('save_reply_prefill', e),
            ),
      );
    }
    _folio.notify(StoreMask.thread);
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

  String toolPermissionFor(String toolId) =>
      _ts.toolPermissions[toolId] ??
      switch (toolId) {
        'read_file' || 'grep' || 'glob' => 'allow',
        'agent_delegate' => 'off',
        _ => 'ask',
      };

  Future<void> setToolPermission(String toolId, String mode) =>
      persistToolPermission(_folio, toolId, mode);

  Map<String, List<String>> get shellPrefixAllowlist =>
      _ts.shellPrefixAllowlist;

  Future<void> refreshShellPrefixAllowlist() =>
      reloadShellPrefixAllowlist(_folio);

  Future<void> removeShellPrefixAllowlistEntry(String ws, String p) =>
      persistShellPrefixAllowlistUpdate(_folio, ws, p);

  Future<void> clearShellPrefixAllowlist() =>
      persistShellPrefixAllowlistUpdate(_folio);

  List<String> get activeWorkspaceRoots {
    final out = <String>[];
    void addUnique(String raw) {
      final clean = raw.trim();
      if (clean.isNotEmpty && !out.contains(clean)) out.add(clean);
    }

    addUnique(_folio.workspaceRootPath);
    for (final folder in _ts.workspaceFolders) {
      addUnique(folder);
    }
    return out;
  }

  List<(String, bool)> get workspaceEntries =>
      _ts.workspaceEntriesRoot == activeWorkspaceRoots.join('\n')
      ? _ts.workspaceEntries
      : const <(String, bool)>[];

  int get workspaceEntryLoads => _ts.workspaceEntryLoads;

  Future<void> loadWorkspaceEntries() => loadWorkspaceEntriesIntoStore(
    _folio,
    roots: activeWorkspaceRoots,
    maxEntries: kMaxWorkspaceEntries,
  );

  Future<void> setWorkspaceRootPath(String path) =>
      setActiveWorkspaceFolder(path);

  List<String> get workspaceFolders => _ts.workspaceFolders;
  String get activeGitBranch => _ts.activeGitBranch;
  EngineWorkspaceHooksStatus? get workspaceHooks => _ts.workspaceHooks;
  EngineRenderProjection get renderProjection => _ts.renderProjection;
  String get builtInTitlePrompt => _gw.defaultTitlePrompt();
  List<EngineGroundingSource> get threadGrounding => _ts.threadGrounding;

  List<EngineGroundingSource> groundingFor(String nodeId) =>
      _ts.groundingByNode[nodeId] ?? const <EngineGroundingSource>[];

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

  List<EngineTodoItemRecord> get activeTodos => _ts.activeTodos;

  int _todoRefreshSeq = 0;
  bool _todoRefreshInFlight = false;

  bool get hasInFlightTodoRefresh => _todoRefreshInFlight;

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

  Future<void> refreshWorkspaceHooks() async {
    final root = _ts.workspaceRootPath;
    if (root.isEmpty) {
      if (_ts.workspaceHooks == null) return;
      _ts.workspaceHooks = null;
      _folio.notify(StoreMask.thread | StoreMask.catalog);
      return;
    }
    _ts.workspaceHooks = await _folio.guardNullable(
      () => _gw.workspaceHooksStatus(root),
    );
    _folio.notify(StoreMask.thread | StoreMask.catalog);
  }

  Future<void> approveWorkspaceHooks() async {
    final status = _ts.workspaceHooks;
    final root = _ts.workspaceRootPath;
    if (status == null || root.isEmpty) return;
    await _folio.guardVoid(() async {
      await _gw.approveWorkspaceHooks(root, status.digest);
      _folio.showToast(L10nKey.toastSettingsSaved);
    });
    await refreshWorkspaceHooks();
  }

  Future<void> _applyWorkspaceFolders(
    List<String> next,
    String activeRoot,
  ) async {
    final cleanRoot = activeRoot.trim();
    _ts.workspaceFolders = next;
    _ts.workspaceRootPath = cleanRoot;
    _ts.workspaceEntriesRoot = null;
    _ts.workspaceEntries = const <(String, bool)>[];
    final (persistedFolders, persistedRoot) = await (
      persistControllerKv(_folio, 'agent.workspace_folders', jsonEncode(next)),
      persistControllerKv(_folio, 'agent.workspace_root', cleanRoot),
    ).wait;
    if (_ses.disposed || (!persistedFolders && !persistedRoot)) return;
    _folio.notify(StoreMask.thread | StoreMask.catalog);
    await (
      refreshGitBranch(),
      refreshWorkspaceHooks(),
      refreshAgentWorkspace(_folio),
    ).wait;
  }

  void _clearActiveGitBranch() {
    if (_ts.activeGitBranch.isEmpty) return;
    _ts.activeGitBranch = '';
    _folio.notify(StoreMask.thread);
  }

  Future<void> setActiveWorkspaceFolder(String path) {
    final clean = path.trim();
    final cur = _ts.workspaceFolders;
    final next = clean.isEmpty || cur.contains(clean)
        ? cur
        : <String>[...cur, clean];
    return _applyWorkspaceFolders(next, clean);
  }

  Future<void> addAndActivateWorkspaceFolder(String path) async {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final cur = _ts.workspaceFolders;
    await _applyWorkspaceFolders(
      cur.contains(clean) ? cur : <String>[...cur, clean],
      clean,
    );
  }

  Future<void> addWorkspaceFolder(String path) =>
      addAndActivateWorkspaceFolder(path);

  Future<void> removeWorkspaceFolder(String path) {
    final clean = path.trim();
    final next = _ts.workspaceFolders.where((f) => f != clean).toList();
    final active = _ts.workspaceRootPath.trim();
    final nextRoot = active == clean || !next.contains(active)
        ? (next.firstOrNull ?? '')
        : active;
    return _applyWorkspaceFolders(next, nextRoot);
  }

  Future<void> clearWorkspaceFolders() =>
      _applyWorkspaceFolders(const <String>[], '');

  Future<void> refreshGitBranch() async {
    final root = _folio.workspaceRootPath.trim();
    _ts.branchRoot = root;
    if (root.isEmpty || !BistreDesktopHost.isSafeLocalFolder(root)) {
      _clearActiveGitBranch();
      return;
    }
    try {
      final head = File('$root/.git/HEAD');
      final raw = (await readFileStringCapped(head, kMaxGitHeadBytes)).trim();
      if (_ses.disposed || _ts.branchRoot != root) return;
      const prefix = 'ref: refs/heads/';
      _ts.activeGitBranch = raw.startsWith(prefix)
          ? raw.substring(prefix.length).trim()
          : (raw.length > 8 ? raw.substring(0, 8) : raw);
      _folio.notify(StoreMask.thread);
    } on FileSystemException {
      if (_ses.disposed || _ts.branchRoot != root) return;
      _clearActiveGitBranch();
    }
  }

  Future<EngineRenderProjection> loadThreadRenderProjection(String threadId) =>
      _folio.runNonFatal(
        'split_preview_projection',
        () => _gw.getThreadRenderProjection(
          EngineRenderProjectionRequest(
            threadId: threadId,
            showThinkingCards: _prefs.uiPrefs.showThinkingCards,
            showToolCards: _prefs.uiPrefs.showToolCards,
          ),
        ),
        EngineRenderProjection.empty,
      );

  Map<String, EngineNode> get unfoldedNodesById => _ts.unfoldedNodesById;

  bool isUnfoldingBranch(String rowKey) =>
      _ts.unfoldingBranchKeys.contains(rowKey);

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
    if (active == null || _folio.isThreadStreaming(active.id)) return false;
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
        _folio.notify(StoreMask.threadCtx | StoreMask.session | StoreMask.feed);
        return true;
      }
      if (!result.reachedTarget && summary.isNotEmpty) {
        return await _startContinuationThread(active, summary);
      }
      return false;
    } on Object catch (err) {
      _folio.noteNonFatal('compact_active_thread', err);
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

  // --- Branch Focus, Checkpoints & Rewind ---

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

  Future<String?> loadCheckpointDiff(String checkpointId) {
    final root = _folio.workspaceRootPath.trim();
    if (root.isEmpty) return Future<String?>.value();
    return _gw.getCheckpointDiff(
      workspaceRoot: root,
      checkpointId: checkpointId,
    );
  }

  Future<void> rewindCheckpoint(String checkpointId) async {
    final active = _ts.activeThread;
    final root = _folio.workspaceRootPath;
    if (active == null || root.isEmpty) return;
    await _folio.guardVoid(() async {
      await _gw.rewindCheckpoint(
        workspaceRoot: root,
        checkpointId: checkpointId,
      );
      _ts.checkpoints = await _gw.listCheckpoints(active.id);
      _folio.showToast(L10nKey.toolRewoundToast);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> applyRewindResult(EngineRewindResult res) async {
    final active = _ts.activeThread;
    if (active == null || _ses.disposed) return;
    _ts.checkpoints = await _gw.listCheckpoints(active.id);
    if (res.conversationRewound) {
      _ts.selectedChildIndex.clear();
      _ts.branchSelectionVersion++;
      _ts.transitions.invalidateBranch();
      await _folio.reloadActiveNodes(active.id);
    }
    await refreshTodos(notifyOnComplete: false);
    if (_ses.disposed) return;
    _prefs.rewindMenuOpen = false;
    _prefs.rewindCheckpointId = null;
    _folio.showToast(L10nKey.rewindToastDone);
    _folio.notify(StoreMask.thread | StoreMask.prefs);
  }

  Future<void> revealNode(String threadId, String nodeId) async {
    if (_ts.activeThread?.id != threadId) await selectThread(threadId);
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

  // --- Prompt Inspector ---

  EngineInspectedRequest? get inspectedRequest => _ts.inspectedRequest;
  String? get inspectedRequestError => _ts.inspectedRequestError;

  Future<void> refreshPromptInspector() async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _folio.guardVoid(() async {
      try {
        final req = await _gw.inspectNextRequest(threadId: tid, draft: '');
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _ts.inspectedRequest = req;
        _ts.inspectedRequestError = null;
      } catch (e) {
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _ts.inspectedRequest = null;
        _ts.inspectedRequestError = FolioControllerBase.extractDiagKey(e);
      }
      _folio.notify(StoreMask.thread);
    });
  }

  // --- Search & Inline Find ---

  bool get globalSearchOpen => _prefs.globalSearchOpen;
  String get searchQuery => _ts.search.query;
  List<EngineSearchHit> get searchHits => _ts.search.hits;
  List<InlineFindMatch> get searchMatches => _ts.search.matches;
  int get activeSearchMatchIndex => _ts.search.activeMatchIndex;

  (List<InlineFindMatch>, int) _publishInlineMatches(
    String query, {
    required List<EngineSearchHit> ftsHits,
    bool updateHits = false,
    String? preferredNodeId,
  }) {
    final prev = _folio.search.activeMatch;
    final matches = buildInlineFindMatches(
      query: query,
      visibleNodes: _folio.visibleBranchNodes,
      ftsHits: ftsHits,
    );
    final idx = resolveInlineFindIndex(
      matches: matches,
      preferredNodeId: preferredNodeId ?? prev?.nodeId,
      preferredOccurrence: preferredNodeId != null
          ? 0
          : (prev?.occurrenceInNode ?? 0),
    );
    _folio.search.update(
      query: query,
      hits: updateHits ? ftsHits : null,
      matches: matches,
      activeMatchIndex: idx,
    );
    return (matches, idx);
  }

  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) async {
    final seq = ++_ts.searchSeq;
    final trimmed = query.trim();
    final tid = _ts.activeThread?.id;
    if (trimmed.isEmpty) {
      _folio.search.clear();
      return;
    }
    bool stale() =>
        seq != _ts.searchSeq || _ses.disposed || _ts.activeThread?.id != tid;
    if (preferredNodeId == null) {
      await Future<void>.delayed(_kInlineScanDebounce);
      if (stale()) return;
    }
    final (immediate, immediateIdx) = _publishInlineMatches(
      trimmed,
      ftsHits: const [],
      preferredNodeId: preferredNodeId,
    );
    if (revealMatch && tid != null && immediateIdx >= 0) {
      unawaited(revealNode(tid, immediate[immediateIdx].nodeId));
    }
    if (tid == null) return;
    final ftsDelay = preferredNodeId == null
        ? ThreadStore.searchDebounce - _kInlineScanDebounce
        : ThreadStore.searchDebounce;
    await Future<void>.delayed(ftsDelay);
    if (stale()) return;
    await _folio.guardVoid(() async {
      final hits = await _gw.searchNodes(trimmed, threadId: tid, limit: 200);
      if (stale()) return;
      final visibleIds = <String>{
        for (final n in _folio.visibleBranchNodes) n.id,
      };
      if (!hits.any((h) => !visibleIds.contains(h.nodeId))) return;
      final (merged, nextIdx) = _publishInlineMatches(
        trimmed,
        ftsHits: hits,
        updateHits: true,
        preferredNodeId: preferredNodeId,
      );
      if (revealMatch &&
          nextIdx >= 0 &&
          (preferredNodeId != null || immediate.isEmpty)) {
        await revealNode(tid, merged[nextIdx].nodeId);
        if (seq == _ts.searchSeq && !_ses.disposed) {
          refreshInlineFindMatches(preferredNodeId: merged[nextIdx].nodeId);
        }
      }
    });
  }

  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) {
    final trimmed = _folio.search.query.trim();
    if (trimmed.isEmpty) return;
    _publishInlineMatches(
      trimmed,
      ftsHits: hits ?? _folio.search.hits,
      updateHits: hits != null,
      preferredNodeId: preferredNodeId,
    );
  }

  Future<void> stepInlineFind(int delta) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final target = _folio.search.step(delta);
    if (target == null) return;
    await revealNode(tid, target.nodeId);
    if (!_ses.disposed && !target.isLoaded) {
      refreshInlineFindMatches(preferredNodeId: target.nodeId);
    }
  }

  Future<void> seedInlineFindFromGlobalHit({
    required String query,
    required String threadId,
    required String nodeId,
  }) async {
    final trimmed = query.trim();
    _prefs.globalSearchOpen = false;
    if (trimmed.isNotEmpty) _prefs.searchPanelOpen = true;
    _folio.notify(
      StoreMask.prefs | _folio.settingsController.dismissSettingsForChatMask(),
    );
    await revealNode(threadId, nodeId);
    if (_ses.disposed || trimmed.isEmpty) return;
    await updateSearch(trimmed, preferredNodeId: nodeId);
  }

  Future<List<EngineSearchHit>> searchGlobalMessages(
    String query, {
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
    int limit = 50,
  }) async {
    final q = query.trim();
    return q.isEmpty
        ? const []
        : _gw.searchNodes(
            q,
            limit: limit,
            workspaceId: workspaceId,
            role: role,
            createdAfterMs: createdAfterMs,
            createdBeforeMs: createdBeforeMs,
          );
  }

  // --- Export, Import, Attachments & Media Viewers ---

  String sentAttachmentPath(EngineNodeAttachment attachment) =>
      resolveSentAttachmentPath(_folio, attachment);

  void openSentAttachment(EngineNodeAttachment attachment) =>
      openAttachmentPreview(buildSentAttachmentPreview(_folio, attachment));

  void _setMedia(void Function() fn) {
    fn();
    _folio.notify(StoreMask.media);
  }

  void openAttachmentPreview(ComposerAttachment a) =>
      _setMedia(() => _med.previewingAttachment = a);

  void closeAttachmentPreview() => _med.previewingAttachment != null
      ? _setMedia(() => _med.previewingAttachment = null)
      : null;

  void openTurnDetails(EngineNode node) =>
      _setMedia(() => _med.inspectingTurnNode = node);

  void closeTurnDetails() => _med.inspectingTurnNode != null
      ? _setMedia(() => _med.inspectingTurnNode = null)
      : null;

  bool canOpenFolderOf(ComposerAttachment attachment) =>
      attachment.path.isNotEmpty && (Platform.isWindows || Platform.isLinux);

  Future<void> openFolderOf(ComposerAttachment attachment) =>
      BistreDesktopHost.openFolder(File(attachment.path).parent.path);

  bool canOpenInAppOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canOpenFiles &&
      attachment.path.isNotEmpty &&
      !BistreDesktopHost.blockedOpenExtensions.contains(
        _extensionOf(attachment.name),
      );

  Future<void> openInAppOf(ComposerAttachment attachment) async {
    if (!await BistreDesktopHost.openFile(attachment.path)) {
      _folio.showToast(L10nKey.viewerOpenFailed, tone: ToastTone.error);
    }
  }

  bool canSaveCopyOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canSaveFiles && attachment.path.isNotEmpty;

  bool canCopyPictureOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canCopyPictures &&
      attachment.path.isNotEmpty &&
      attachment.mimeType.startsWith('image/') &&
      attachment.mimeType != 'image/svg+xml';

  Future<void> saveCopyOf(ComposerAttachment attachment, String title) async {
    final ext = _extensionOf(attachment.name);
    await saveFileWithOutcome(
      title: title,
      defaultName: attachment.name,
      filterLabel: ext.isEmpty ? attachment.name : ext.toUpperCase(),
      filterSpec: ext.isEmpty ? '*.*' : '*.$ext',
      op: 'save_copy',
      write: (dest) => File(attachment.path).copy(dest),
      okKey: L10nKey.viewerSaved,
      okTone: ToastTone.ok,
    );
  }

  Future<void> copyPictureOf(ComposerAttachment attachment) async {
    final ok = await _folio.runNonFatal(
      'copy_picture',
      () => BistreDesktopHost.copyPicture(attachment.path),
      false,
    );
    _folio.showToast(
      ok ? L10nKey.toastCopied : L10nKey.viewerCopyFailed,
      tone: ok ? ToastTone.ok : ToastTone.error,
    );
  }

  bool canPlayOf(ComposerAttachment attachment) =>
      (Platform.isWindows || Platform.isAndroid || Platform.isLinux) &&
      attachment.path.isNotEmpty &&
      (attachment.mimeType.startsWith('audio/') ||
          attachment.mimeType.startsWith('video/'));

  Future<void> playOf(ComposerAttachment attachment) async {
    _med.playingAttachment = attachment;
    final started = await BistreDesktopHost.playMediaFile(
      path: attachment.path,
      title: attachment.name,
      video: attachment.mimeType.startsWith('video/'),
    );
    if (!started) await openInAppOf(attachment);
  }

  void onMediaPlaybackFailed() {
    final attachment = _med.playingAttachment;
    _med.playingAttachment = null;
    if (attachment != null) unawaited(openInAppOf(attachment));
  }

  Future<void> stopPlayback() => BistreDesktopHost.stopAudioPlayback();

  Future<void> saveFileWithOutcome({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    String? op,
    Future<void> Function(String path)? write,
    Future<bool> Function(String path)? writeToPath,
    required L10nKey okKey,
    ToastTone okTone = ToastTone.info,
    String? failDiag,
  }) async {
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: title,
      defaultName: defaultName,
      filterLabel: filterLabel,
      filterSpec: filterSpec,
      writeToPath:
          writeToPath ??
          (path) => _folio.runNonFatal(op!, () async {
            await write!(path);
            return true;
          }, false),
    );
    if (outcome == SaveFileResult.saved) {
      _folio.showToast(okKey, tone: okTone);
    } else if (outcome == SaveFileResult.commitFailed ||
        (outcome == SaveFileResult.writeFailed && writeToPath == null)) {
      if (failDiag != null) _ses.lastDiagnosticKey = failDiag;
      _folio.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
      if (failDiag != null) _folio.notify(StoreMask.session);
    }
  }

  Future<void> saveCodeBlock(
    String code,
    String language, {
    required String saveTitle,
  }) async {
    final lang = language.trim().toLowerCase();
    final ext = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(lang) ? lang : 'txt';
    if (!BistreDesktopHost.canSaveFiles) return _folio.copyText(code);
    await saveFileWithOutcome(
      title: saveTitle,
      defaultName: 'snippet.$ext',
      filterLabel: saveTitle,
      filterSpec: '*.$ext',
      op: 'save_code_block',
      write: (path) => File(path).writeAsString(code, flush: true),
      okKey: L10nKey.toastSettingsSaved,
    );
  }

  Future<String?> exportActiveThread(
    String format, {
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) async {
    final tid = _ts.activeThread?.id;
    return tid == null
        ? null
        : _folio.guardNullable(
            () async => sanitizePortableExport(
              await _gw.exportThread(
                threadId: tid,
                format: format,
                branchScope: branchScope,
                includeThinking: includeThinking,
                includeTools: includeTools,
              ),
              format,
            ),
          );
  }

  Future<void> copyExportedThreadToClipboard(
    String content,
    String format,
  ) async {
    await Clipboard.setData(
      ClipboardData(text: sanitizePortableExport(content, format)),
    );
    _folio.showToast(L10nKey.toastExported);
  }

  Future<void> exportActiveThreadToFileOrClipboard(
    String format, {
    required String saveTitle,
    String? filterLabel,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) async {
    final content = await exportActiveThread(
      format,
      branchScope: branchScope,
      includeThinking: includeThinking,
      includeTools: includeTools,
    );
    if (content == null) return;
    final ext = exportFileExtension(format);
    if (!BistreDesktopHost.canSaveFiles) {
      return copyExportedThreadToClipboard(content, format);
    }
    await saveFileWithOutcome(
      title: saveTitle,
      defaultName: defaultExportFileName(_ts.activeThread?.title, format),
      filterLabel: filterLabel ?? ext.toUpperCase(),
      filterSpec: '*.$ext',
      op: 'export_active_thread',
      write: (chosen) => File(chosen).writeAsString(content),
      okKey: L10nKey.toastExported,
      failDiag: 'diag.export.failed',
    );
  }

  Future<bool> exportChatsZip(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.exportChatsZip(destPath),
        notifySuccess ? L10nKey.toastExported : null,
      );

  Future<void> importChatsZip(String srcPath) =>
      guardControllerBoolToast(_folio, () async {
        await _gw.importChatsZip(srcPath);
        _ts.threads = await _gw.listThreads();
        _cat.storageStats = await _gw.getStorageStats();
        _folio.notify(StoreMask.thread | StoreMask.catalog);
      }, L10nKey.toastImported);

  Future<int> importThreadsFromFile(String filePath) =>
      guardControllerToastOr<int>(_folio, 0, () async {
        final raw = await readFileStringCapped(
          File(filePath),
          kMaxImportJsonBytes,
        );
        final count = await _gw.importThreadsJson(raw);
        _ts.threads = await _gw.listThreads();
        await refreshStorageHealth(_folio);
        _folio.showToast(L10nKey.toastImported);
        _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
        return count;
      });

  Future<void> openDataFolder() async {
    final dir = _cat.storageStats?.dataDir ?? '';
    if (dir.isNotEmpty) await BistreDesktopHost.openFolder(dir);
  }

  Future<bool> backupDatabaseTo(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.backupDatabase(destPath),
        notifySuccess ? L10nKey.toastBackupSaved : null,
      );
}

String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
}

/// Forwarding facade on [FolioController] delegating to [ThreadController].
extension ThreadControllerFacade on FolioController {
  void scheduleDraftSave(String text) =>
      threadController.scheduleDraftSave(text);
  Future<bool> editUserMessageAndResend(String nodeId, String newText) =>
      threadController.editUserMessageAndResend(nodeId, newText);
  Future<void> regenerateThreadTitle(
    String threadId, {
    bool quiet = false,
    bool respectManualRename = false,
  }) => threadController.regenerateThreadTitle(
    threadId,
    quiet: quiet,
    respectManualRename: respectManualRename,
  );
  Future<void> translateMessage(EngineNode node, {String? targetLanguage}) =>
      threadController.translateMessage(node, targetLanguage: targetLanguage);
  Future<void> branchIntoNewChat(String nodeId) =>
      threadController.branchIntoNewChat(nodeId);
  Future<void> clearActiveMessages() => threadController.clearActiveMessages();
  Future<void> deleteMessageNode(String nodeId) =>
      threadController.deleteMessageNode(nodeId);
  Future<void> continueTurn(EngineNode assistantNode) =>
      threadController.continueTurn(assistantNode);
  Future<void> regenerateFromUserNode(EngineNode userNode) =>
      threadController.regenerateFromUserNode(userNode);
  Future<void> allowUnpricedOnceAndRetry() =>
      threadController.allowUnpricedOnceAndRetry();
  Future<void> cancelStreamingFor(String threadId) =>
      threadController.cancelStreamingFor(threadId);
  Future<void> cancelStreaming() => threadController.cancelStreaming();
  Future<String?> draftNextMessage(String note) =>
      threadController.draftNextMessage(note);
  Future<void> guideLastReply(String direction) =>
      threadController.guideLastReply(direction);
  Future<void> deleteThread(String threadId) =>
      threadController.deleteThread(threadId);
  Future<void> clearAllThreads() => threadController.clearAllThreads();
  Future<void> renameThread(String threadId, String newTitle) =>
      threadController.renameThread(threadId, newTitle);
  Future<void> togglePinThread(String threadId) =>
      threadController.togglePinThread(threadId);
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
  }) => threadController.updateActiveThreadOverrides(
    threadId: threadId,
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
  Future<void> setActiveThreadMode(String mode) =>
      threadController.setActiveThreadMode(mode);
  Future<void> toggleNodeExcluded(String nodeId) =>
      threadController.toggleNodeExcluded(nodeId);
  Future<bool> editReplyAsNewVersion(String nodeId, String content) =>
      threadController.editReplyAsNewVersion(nodeId, content);
  Future<void> askSideQuestion(String question) =>
      threadController.askSideQuestion(question);
  void dismissSideQuestion() => threadController.dismissSideQuestion();
  Future<void> summarizeIntoNewChat() =>
      threadController.summarizeIntoNewChat();
  Future<void> setThreadGoal(String objective, {int? maxChecks}) =>
      threadController.setThreadGoal(objective, maxChecks: maxChecks);
  Future<EngineRawExchange?> rawExchangeFor(EngineNode node) =>
      threadController.rawExchangeFor(node);
  ({int epoch, String text})? get draftInsert => threadController.draftInsert;
  void replyToPassage(String content) =>
      threadController.replyToPassage(content);
  void quoteSelectedText(String content) =>
      threadController.quoteSelectedText(content);
  void clearQuote() => threadController.clearQuote();
  Future<void> togglePinNode(String nodeId) =>
      threadController.togglePinNode(nodeId);
  void setReplyPrefill(String text) => threadController.setReplyPrefill(text);
  Future<void> setActiveChatSpendLimitMicros(int? micros) =>
      threadController.setActiveChatSpendLimitMicros(micros);
  Future<void> toggleContextStartPin(String nodeId) =>
      threadController.toggleContextStartPin(nodeId);
  String toolPermissionFor(String toolId) =>
      threadController.toolPermissionFor(toolId);
  Future<void> setToolPermission(String toolId, String mode) =>
      threadController.setToolPermission(toolId, mode);
  Map<String, List<String>> get shellPrefixAllowlist =>
      threadController.shellPrefixAllowlist;
  Future<void> refreshShellPrefixAllowlist() =>
      threadController.refreshShellPrefixAllowlist();
  Future<void> removeShellPrefixAllowlistEntry(String ws, String p) =>
      threadController.removeShellPrefixAllowlistEntry(ws, p);
  Future<void> clearShellPrefixAllowlist() =>
      threadController.clearShellPrefixAllowlist();
  List<(String, bool)> get workspaceEntries =>
      threadController.workspaceEntries;
  int get workspaceEntryLoads => threadController.workspaceEntryLoads;
  Future<void> loadWorkspaceEntries() =>
      threadController.loadWorkspaceEntries();
  List<String> get workspaceFolders => threadController.workspaceFolders;
  String get activeGitBranch => threadController.activeGitBranch;
  EngineWorkspaceHooksStatus? get workspaceHooks =>
      threadController.workspaceHooks;
  EngineRenderProjection get renderProjection =>
      threadController.renderProjection;
  String get builtInTitlePrompt => threadController.builtInTitlePrompt;
  List<EngineGroundingSource> get threadGrounding =>
      threadController.threadGrounding;
  List<EngineGroundingSource> groundingFor(String nodeId) =>
      threadController.groundingFor(nodeId);
  Future<void> approveWorkspaceHooks() =>
      threadController.approveWorkspaceHooks();
  Future<void> setActiveWorkspaceFolder(String path) =>
      threadController.setActiveWorkspaceFolder(path);
  Future<void> addAndActivateWorkspaceFolder(String path) =>
      threadController.addAndActivateWorkspaceFolder(path);
  Future<void> addWorkspaceFolder(String path) =>
      threadController.addWorkspaceFolder(path);
  Future<void> removeWorkspaceFolder(String path) =>
      threadController.removeWorkspaceFolder(path);
  Future<void> clearWorkspaceFolders() =>
      threadController.clearWorkspaceFolders();
  Future<void> refreshGitBranch() => threadController.refreshGitBranch();
  Future<EngineRenderProjection> loadThreadRenderProjection(String threadId) =>
      threadController.loadThreadRenderProjection(threadId);
  Map<String, EngineNode> get unfoldedNodesById =>
      threadController.unfoldedNodesById;
  bool isUnfoldingBranch(String rowKey) =>
      threadController.isUnfoldingBranch(rowKey);
  Future<bool> unfoldBranch({
    required String rowKey,
    required String foldedBranchHead,
    String? foldNodeId,
  }) => threadController.unfoldBranch(
    rowKey: rowKey,
    foldedBranchHead: foldedBranchHead,
    foldNodeId: foldNodeId,
  );
  Future<EngineContextBreakdown> contextBreakdownWithDraft(String draft) =>
      threadController.contextBreakdownWithDraft(draft);
  Future<bool> compactActiveThread({
    int keepRecentTurns = 4,
    int? targetTokens,
  }) => threadController.compactActiveThread(
    keepRecentTurns: keepRecentTurns,
    targetTokens: targetTokens,
  );
  Future<String?> loadCheckpointDiff(String checkpointId) =>
      threadController.loadCheckpointDiff(checkpointId);
  Future<void> rewindCheckpoint(String checkpointId) =>
      threadController.rewindCheckpoint(checkpointId);
  Future<void> applyRewindResult(EngineRewindResult res) =>
      threadController.applyRewindResult(res);
  EngineInspectedRequest? get inspectedRequest =>
      threadController.inspectedRequest;
  String? get inspectedRequestError => threadController.inspectedRequestError;
  Future<void> refreshPromptInspector() =>
      threadController.refreshPromptInspector();
  bool get globalSearchOpen => threadController.globalSearchOpen;
  String get searchQuery => threadController.searchQuery;
  List<EngineSearchHit> get searchHits => threadController.searchHits;
  List<InlineFindMatch> get searchMatches => threadController.searchMatches;
  int get activeSearchMatchIndex => threadController.activeSearchMatchIndex;
  Future<void> stepInlineFind(int delta) =>
      threadController.stepInlineFind(delta);
  Future<void> seedInlineFindFromGlobalHit({
    required String query,
    required String threadId,
    required String nodeId,
  }) => threadController.seedInlineFindFromGlobalHit(
    query: query,
    threadId: threadId,
    nodeId: nodeId,
  );
  Future<List<EngineSearchHit>> searchGlobalMessages(
    String query, {
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
    int limit = 50,
  }) => threadController.searchGlobalMessages(
    query,
    workspaceId: workspaceId,
    role: role,
    createdAfterMs: createdAfterMs,
    createdBeforeMs: createdBeforeMs,
    limit: limit,
  );
  String sentAttachmentPath(EngineNodeAttachment attachment) =>
      threadController.sentAttachmentPath(attachment);
  void openSentAttachment(EngineNodeAttachment attachment) =>
      threadController.openSentAttachment(attachment);
  void openAttachmentPreview(ComposerAttachment a) =>
      threadController.openAttachmentPreview(a);
  void openTurnDetails(EngineNode node) =>
      threadController.openTurnDetails(node);
  bool canOpenFolderOf(ComposerAttachment attachment) =>
      threadController.canOpenFolderOf(attachment);
  Future<void> openFolderOf(ComposerAttachment attachment) =>
      threadController.openFolderOf(attachment);
  bool canOpenInAppOf(ComposerAttachment attachment) =>
      threadController.canOpenInAppOf(attachment);
  Future<void> openInAppOf(ComposerAttachment attachment) =>
      threadController.openInAppOf(attachment);
  bool canSaveCopyOf(ComposerAttachment attachment) =>
      threadController.canSaveCopyOf(attachment);
  bool canCopyPictureOf(ComposerAttachment attachment) =>
      threadController.canCopyPictureOf(attachment);
  Future<void> saveCopyOf(ComposerAttachment attachment, String title) =>
      threadController.saveCopyOf(attachment, title);
  Future<void> copyPictureOf(ComposerAttachment attachment) =>
      threadController.copyPictureOf(attachment);
  bool canPlayOf(ComposerAttachment attachment) =>
      threadController.canPlayOf(attachment);
  Future<void> playOf(ComposerAttachment attachment) =>
      threadController.playOf(attachment);
  void onMediaPlaybackFailed() => threadController.onMediaPlaybackFailed();
  Future<void> stopPlayback() => threadController.stopPlayback();
  Future<void> saveFileWithOutcome({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    String? op,
    Future<void> Function(String path)? write,
    Future<bool> Function(String path)? writeToPath,
    required L10nKey okKey,
    ToastTone okTone = ToastTone.info,
    String? failDiag,
  }) => threadController.saveFileWithOutcome(
    title: title,
    defaultName: defaultName,
    filterLabel: filterLabel,
    filterSpec: filterSpec,
    op: op,
    write: write,
    writeToPath: writeToPath,
    okKey: okKey,
    okTone: okTone,
    failDiag: failDiag,
  );
  Future<void> saveCodeBlock(
    String code,
    String language, {
    required String saveTitle,
  }) => threadController.saveCodeBlock(code, language, saveTitle: saveTitle);
  Future<String?> exportActiveThread(
    String format, {
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => threadController.exportActiveThread(
    format,
    branchScope: branchScope,
    includeThinking: includeThinking,
    includeTools: includeTools,
  );
  Future<void> copyExportedThreadToClipboard(String content, String format) =>
      threadController.copyExportedThreadToClipboard(content, format);
  Future<void> exportActiveThreadToFileOrClipboard(
    String format, {
    required String saveTitle,
    String? filterLabel,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => threadController.exportActiveThreadToFileOrClipboard(
    format,
    saveTitle: saveTitle,
    filterLabel: filterLabel,
    branchScope: branchScope,
    includeThinking: includeThinking,
    includeTools: includeTools,
  );
  Future<bool> exportChatsZip(String destPath, {bool notifySuccess = true}) =>
      threadController.exportChatsZip(destPath, notifySuccess: notifySuccess);
  Future<void> importChatsZip(String srcPath) =>
      threadController.importChatsZip(srcPath);
  Future<int> importThreadsFromFile(String filePath) =>
      threadController.importThreadsFromFile(filePath);
  Future<void> openDataFolder() => threadController.openDataFolder();
  Future<bool> backupDatabaseTo(String destPath, {bool notifySuccess = true}) =>
      threadController.backupDatabaseTo(destPath, notifySuccess: notifySuccess);
}
