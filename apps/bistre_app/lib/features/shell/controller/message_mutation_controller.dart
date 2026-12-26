import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';

/// Manages message-level mutations and turn actions: editing, regenerating,
/// continuing, translating, deleting, excluding, side questions, and goals.
class MessageMutationController {
  MessageMutationController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  CatalogStore get _cat => _folio.catalog;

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
      await _folio.threadBranchController.refreshTodos(
        notifyOnComplete: false,
        generation: branch.epoch,
      );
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
            unawaited(_folio.composerDraftController.cancelStreamingFor(tid));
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

  Future<void> guideLastReply(String direction) async {
    final last = _folio.visibleBranchNodes.lastOrNull;
    if (last == null || last.role != 'assistant' || _folio.isStreaming) return;
    await regenerateFromAssistantNode(last, guidance: direction.trim());
  }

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
}
