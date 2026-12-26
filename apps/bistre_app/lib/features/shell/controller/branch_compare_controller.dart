import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Manages DAG sibling branch navigation, side-by-side branch comparison,
/// and user-prompt jumping on the active thread.
class BranchCompareController {
  BranchCompareController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;

  BranchSlotInfo? branchInfoFor(EngineNode node) {
    final pager = _ts.branchPagerForNode(node.id);
    if (pager == null || pager.total <= 1) return null;
    return BranchSlotInfo(
      parentKey: pager.parentKey,
      index: pager.index,
      total: pager.total,
    );
  }

  void selectSiblingBranch(String parentKey, int delta) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final cur = _ts.selectedChildIndex[parentKey] ?? pager.index;
    selectSiblingBranchIndex(parentKey, cur + delta);
  }

  void selectSiblingBranchIndex(String parentKey, int index) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final clamped = index.clamp(0, pager.total - 1);
    _ts.selectedChildIndex[parentKey] = clamped;
    if (_ts.compareSiblingIndex[parentKey] == clamped) {
      _ts.compareSiblingIndex[parentKey] = clamped > 0 ? clamped - 1 : 1;
    }
    _ts.branchSelectionVersion++;
    _ts.transitions.invalidateBranch();
    _folio.notify(StoreMask.thread);
  }

  List<EngineNode> siblingNodesFor(String parentKey) {
    final cached = _ts.compareSiblingsByParent[parentKey];
    if (cached != null) return cached;
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.siblingIds.length <= 1) {
      return const <EngineNode>[];
    }
    unawaited(_hydrateCompareSiblings(parentKey));
    final tid = _ts.activeThread?.id ?? '';
    return [
      for (final id in pager.siblingIds)
        _ts.nodeById(id) ??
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
      _ts.compareDescendantsById[rootNodeId] ?? 1;

  Future<void> _hydrateCompareSiblings(String parentKey) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final all = await _gw.listNodes(tid);
    if (_ses.disposed || _ts.activeThread?.id != tid) return;
    final loaded = <String>{for (final n in all) n.id};
    final byParent = <String, List<EngineNode>>{};
    for (final n in all) {
      final k = n.parentId != null && loaded.contains(n.parentId)
          ? n.parentId!
          : '__root__';
      (byParent[k] ??= <EngineNode>[]).add(n);
    }
    final siblings = byParent[parentKey] ?? const <EngineNode>[];
    _ts.compareSiblingsByParent[parentKey] = siblings;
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
      _ts.compareDescendantsById[s.id] = count;
    }
    _folio.notify(StoreMask.thread);
    if (_ts.comparingBranchParents.contains(parentKey)) {
      _requestCompareReveal(parentKey);
    }
  }

  static const String compareRevealPrefix = '__compare__:';

  void _requestCompareReveal(String parentKey) {
    for (final node in _folio.visibleBranchNodes) {
      if (branchInfoFor(node)?.parentKey == parentKey) {
        _folio.revealRequest
          ..value = null
          ..value = '$compareRevealPrefix${node.id}';
        return;
      }
    }
  }

  bool isComparingBranch(String parentKey) =>
      _ts.comparingBranchParents.contains(parentKey);

  int? compareSiblingIndexFor(String parentKey) =>
      _ts.compareSiblingIndex[parentKey];

  void toggleBranchCompare(String parentKey) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final opened = !_ts.comparingBranchParents.remove(parentKey);
    if (!opened) {
      _ts.compareSiblingsByParent.remove(parentKey);
      if (_ts.comparingBranchParents.isEmpty) {
        _ts.compareDescendantsById.clear();
      }
    } else {
      _ts.comparingBranchParents.add(parentKey);
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    _folio.notify(StoreMask.thread);
    if (opened) _requestCompareReveal(parentKey);
  }

  void setCompareBranchIndex(String parentKey, int index) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    _ts.compareSiblingIndex[parentKey] = index.clamp(0, pager.total - 1);
    _ts.comparingBranchParents.add(parentKey);
    if (!_ts.compareSiblingsByParent.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    _folio.notify(StoreMask.thread);
  }

  void toggleLatestForkCompare() {
    for (final node in _folio.visibleBranchNodes.reversed) {
      final info = branchInfoFor(node);
      if (info != null) {
        toggleBranchCompare(info.parentKey);
        return;
      }
    }
  }

  void jumpToPreviousUserPrompt() {
    final prompts = _folio.visibleBranchNodes
        .where((n) => n.role == 'user')
        .toList(growable: false);
    if (prompts.isEmpty) return;
    final lastId = _ts.lastJumpedPromptNodeId;
    final idx = lastId == null
        ? prompts.length - 1
        : prompts.indexWhere((n) => n.id == lastId);
    final nextIdx = idx <= 0 ? prompts.length - 1 : idx - 1;
    final target = prompts[nextIdx];
    _ts.lastJumpedPromptNodeId = target.id;
    _folio.revealRequest
      ..value = null
      ..value = target.id;
  }

  void selectSiblingNodeById(String parentKey, String nodeId) {
    final pager = _ts.branchPagerForParent(parentKey);
    final idx = pager?.siblingIds.indexOf(nodeId) ?? -1;
    if (idx < 0) return;
    _ts.selectedChildIndex[parentKey] = idx;
    _ts.branchSelectionVersion++;
    _ts.transitions.invalidateBranch();
    _folio.notify(StoreMask.threadCtx);
  }
}

/// Forwarding facade on [FolioController] delegating to [BranchCompareController].
mixin BranchCompareFacade on FolioControllerBase {
  BranchCompareController get branchCompareController;
  ThreadBranchController get threadBranchController;

  @override
  void onBranchProjectionSynced() =>
      unawaited(threadBranchController.refreshTodos());

  BranchSlotInfo? branchInfoFor(EngineNode node) =>
      branchCompareController.branchInfoFor(node);
  void selectSiblingBranch(String parentKey, int delta) =>
      branchCompareController.selectSiblingBranch(parentKey, delta);
  void selectSiblingBranchIndex(String parentKey, int index) =>
      branchCompareController.selectSiblingBranchIndex(parentKey, index);
  List<EngineNode> siblingNodesFor(String parentKey) =>
      branchCompareController.siblingNodesFor(parentKey);
  int descendantCountFor(String rootNodeId) =>
      branchCompareController.descendantCountFor(rootNodeId);
  bool isComparingBranch(String parentKey) =>
      branchCompareController.isComparingBranch(parentKey);
  int? compareSiblingIndexFor(String parentKey) =>
      branchCompareController.compareSiblingIndexFor(parentKey);
  void toggleBranchCompare(String parentKey) =>
      branchCompareController.toggleBranchCompare(parentKey);
  void setCompareBranchIndex(String parentKey, int index) =>
      branchCompareController.setCompareBranchIndex(parentKey, index);
  void toggleLatestForkCompare() =>
      branchCompareController.toggleLatestForkCompare();
  void jumpToPreviousUserPrompt() =>
      branchCompareController.jumpToPreviousUserPrompt();
  void selectSiblingNodeById(String parentKey, String nodeId) =>
      branchCompareController.selectSiblingNodeById(parentKey, nodeId);
  void focusBranchNode(String targetNodeId) =>
      threadBranchController.focusBranchNode(targetNodeId);
}
