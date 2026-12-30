import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Fixed 3-mode presentation enum for `BranchCompareCanvas`.
enum BranchCompareViewMode { diffHighlight, sideBySide, stacked }

/// Manages DAG sibling branch navigation, full-bleed branch comparison,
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
    _ts.compareBaseIndex[parentKey] = clamped;
    if (_ts.compareSiblingIndex[parentKey] == clamped) {
      _ts.compareSiblingIndex[parentKey] = clamped > 0 ? clamped - 1 : 1;
    }
    _ts.compareFramesByParent.remove(parentKey);
    _ts.branchSelectionVersion++;
    _ts.transitions.invalidateBranch();
    _folio.notify(StoreMask.thread);
  }

  int _compareFrameSig(
    String parentKey,
    int baseIdx,
    int? siblingIdx,
    List<EngineNode> siblings,
  ) => Object.hash(
    parentKey,
    baseIdx,
    siblingIdx,
    siblings.length,
    Object.hashAll([
      for (final s in siblings)
        Object.hash(s.id, s.content.length, descendantCountFor(s.id)),
    ]),
  );

  BranchCompareFrame _computeCompareFrame(
    String parentKey, {
    required int baseIdx,
    required int? siblingIdx,
    required List<EngineNode> siblings,
  }) => projectBranchCompare(
    parentKey: parentKey,
    activeIndex: baseIdx,
    compareIndex: siblingIdx,
    siblings: <BranchSiblingInput>[
      for (final node in siblings)
        BranchSiblingInput(
          id: node.id,
          role: node.role,
          modelId: node.usageMeta?.modelId ?? '',
          content: node.content,
          createdAtMs: node.createdAtMs,
          descendantCount: descendantCountFor(node.id),
          inputTokens: node.usageMeta?.inputTokens ?? 0,
          outputTokens: node.usageMeta?.outputTokens ?? 0,
        ),
    ],
  );

  void _primeCompareFrame(String parentKey, {int? activeIndex}) {
    final siblings = _ts.compareSiblingsByParent[parentKey];
    if (siblings == null || siblings.length <= 1) {
      _ts.compareFramesByParent.remove(parentKey);
      return;
    }
    final pagerIdx = _ts.branchPagerForParent(parentKey)?.index ?? 0;
    final baseIdx = (_ts.compareBaseIndex[parentKey] ?? activeIndex ?? pagerIdx)
        .clamp(0, siblings.length - 1);
    final siblingIdx = _ts.compareSiblingIndex[parentKey];
    final sig = _compareFrameSig(parentKey, baseIdx, siblingIdx, siblings);
    if (_ts.compareFramesByParent[parentKey] case (final cachedSig, _)
        when cachedSig == sig) {
      return;
    }
    _ts.compareFramesByParent[parentKey] = (
      sig,
      _computeCompareFrame(
        parentKey,
        baseIdx: baseIdx,
        siblingIdx: siblingIdx,
        siblings: siblings,
      ),
    );
  }

  /// Returns a memoized [BranchCompareFrame] for [parentKey] so widget
  /// `build()` never runs FFI diffing repeatedly across frames.
  BranchCompareFrame? branchCompareFrameFor(
    String parentKey, {
    required int activeIndex,
  }) {
    final siblings = siblingNodesFor(parentKey);
    if (siblings.length <= 1) return null;
    final baseIdx = (_ts.compareBaseIndex[parentKey] ?? activeIndex).clamp(
      0,
      siblings.length - 1,
    );
    final siblingIdx = _ts.compareSiblingIndex[parentKey];
    final sig = _compareFrameSig(parentKey, baseIdx, siblingIdx, siblings);
    if (_ts.compareFramesByParent[parentKey] case (final cachedSig, final frame)
        when cachedSig == sig) {
      return frame;
    }
    final computed = _computeCompareFrame(
      parentKey,
      baseIdx: baseIdx,
      siblingIdx: siblingIdx,
      siblings: siblings,
    );
    _ts.compareFramesByParent[parentKey] = (sig, computed);
    return computed;
  }

  List<EngineNode> siblingNodesFor(String parentKey) {
    final cached = _ts.compareSiblingsByParent[parentKey];
    if (cached != null) return cached;
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.siblingIds.length <= 1) {
      return const <EngineNode>[];
    }
    if (!_ts.compareHydrationError.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    }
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

  String? compareHydrationErrorFor(String parentKey) =>
      _ts.compareHydrationError[parentKey];

  void retryCompareHydration(String parentKey) {
    _ts.compareHydrationError.remove(parentKey);
    _ts.compareSiblingsByParent.remove(parentKey);
    _ts.compareFramesByParent.remove(parentKey);
    _folio.notify(StoreMask.thread);
    unawaited(_hydrateCompareSiblings(parentKey));
  }

  Future<void> _hydrateCompareSiblings(String parentKey) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final List<EngineNode> all;
    try {
      all = await _gw.listNodes(tid);
    } on Object catch (err) {
      if (_ses.disposed || _ts.activeThread?.id != tid) return;
      debugPrint(
        'BranchCompareController._hydrateCompareSiblings failed: $err',
      );
      _ts.compareHydrationError[parentKey] = err.toString();
      _folio.notify(StoreMask.thread);
      return;
    }
    if (_ses.disposed || _ts.activeThread?.id != tid) return;
    _ts.compareHydrationError.remove(parentKey);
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
    _primeCompareFrame(parentKey);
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

  int? compareBaseIndexFor(String parentKey) => _ts.compareBaseIndex[parentKey];

  int? compareSiblingIndexFor(String parentKey) =>
      _ts.compareSiblingIndex[parentKey];

  BranchCompareViewMode compareViewModeFor(String parentKey) =>
      switch (_ts.compareViewMode[parentKey]) {
        'sideBySide' => BranchCompareViewMode.sideBySide,
        'stacked' => BranchCompareViewMode.stacked,
        _ => BranchCompareViewMode.diffHighlight,
      };

  void setCompareViewMode(String parentKey, BranchCompareViewMode mode) {
    if (compareViewModeFor(parentKey) == mode) return;
    _ts.compareViewMode[parentKey] = mode.name;
    _folio.notify(StoreMask.thread);
  }

  void toggleBranchCompare(String parentKey) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final opened = !_ts.comparingBranchParents.remove(parentKey);
    if (!opened) {
      _ts.compareSiblingsByParent.remove(parentKey);
      _ts.compareFramesByParent.remove(parentKey);
      _ts.compareHydrationError.remove(parentKey);
      if (_ts.comparingBranchParents.isEmpty) {
        _ts.compareDescendantsById.clear();
      }
    } else {
      _ts.comparingBranchParents.add(parentKey);
      _ts.compareHydrationError.remove(parentKey);
      _primeCompareFrame(parentKey);
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    _folio.notify(StoreMask.thread);
    if (opened) _requestCompareReveal(parentKey);
  }

  void setCompareBaseBranchIndex(String parentKey, int index) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final clamped = index.clamp(0, pager.total - 1);
    final prevBase = _ts.compareBaseIndex[parentKey] ?? pager.index;
    _ts.compareBaseIndex[parentKey] = clamped;
    if (_ts.compareSiblingIndex[parentKey] == clamped) {
      _ts.compareSiblingIndex[parentKey] = prevBase != clamped
          ? prevBase
          : (clamped > 0 ? clamped - 1 : 1);
    }
    _ts.comparingBranchParents.add(parentKey);
    if (!_ts.compareSiblingsByParent.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    } else {
      _primeCompareFrame(parentKey);
    }
    _folio.notify(StoreMask.thread);
  }

  void setCompareBranchIndex(String parentKey, int index) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final clamped = index.clamp(0, pager.total - 1);
    final prevCompare = _ts.compareSiblingIndex[parentKey];
    _ts.compareSiblingIndex[parentKey] = clamped;
    final curBase = _ts.compareBaseIndex[parentKey] ?? pager.index;
    if (curBase == clamped) {
      _ts.compareBaseIndex[parentKey] =
          prevCompare != null && prevCompare != clamped
          ? prevCompare
          : (clamped > 0 ? clamped - 1 : 1);
    }
    _ts.comparingBranchParents.add(parentKey);
    if (!_ts.compareSiblingsByParent.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    } else {
      _primeCompareFrame(parentKey);
    }
    _folio.notify(StoreMask.thread);
  }

  void swapCompareBranches(String parentKey, {required int activeIndex}) {
    final pager = _ts.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final base = (_ts.compareBaseIndex[parentKey] ?? activeIndex).clamp(
      0,
      pager.total - 1,
    );
    final compared =
        (_ts.compareSiblingIndex[parentKey] ?? (base > 0 ? base - 1 : 1)).clamp(
          0,
          pager.total - 1,
        );
    if (base == compared) return;
    _ts.compareBaseIndex[parentKey] = compared;
    _ts.compareSiblingIndex[parentKey] = base;
    _primeCompareFrame(parentKey, activeIndex: compared);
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
  BranchCompareFrame? branchCompareFrameFor(
    String parentKey, {
    required int activeIndex,
  }) => branchCompareController.branchCompareFrameFor(
    parentKey,
    activeIndex: activeIndex,
  );
  int descendantCountFor(String rootNodeId) =>
      branchCompareController.descendantCountFor(rootNodeId);
  String? compareHydrationErrorFor(String parentKey) =>
      branchCompareController.compareHydrationErrorFor(parentKey);
  void retryCompareHydration(String parentKey) =>
      branchCompareController.retryCompareHydration(parentKey);
  bool isComparingBranch(String parentKey) =>
      branchCompareController.isComparingBranch(parentKey);
  int? compareBaseIndexFor(String parentKey) =>
      branchCompareController.compareBaseIndexFor(parentKey);
  int? compareSiblingIndexFor(String parentKey) =>
      branchCompareController.compareSiblingIndexFor(parentKey);
  BranchCompareViewMode compareViewModeFor(String parentKey) =>
      branchCompareController.compareViewModeFor(parentKey);
  void setCompareViewMode(String parentKey, BranchCompareViewMode mode) =>
      branchCompareController.setCompareViewMode(parentKey, mode);
  void toggleBranchCompare(String parentKey) =>
      branchCompareController.toggleBranchCompare(parentKey);
  void setCompareBaseBranchIndex(String parentKey, int index) =>
      branchCompareController.setCompareBaseBranchIndex(parentKey, index);
  void setCompareBranchIndex(String parentKey, int index) =>
      branchCompareController.setCompareBranchIndex(parentKey, index);
  void swapCompareBranches(String parentKey, {required int activeIndex}) =>
      branchCompareController.swapCompareBranches(
        parentKey,
        activeIndex: activeIndex,
      );
  void toggleLatestForkCompare() =>
      branchCompareController.toggleLatestForkCompare();
  void jumpToPreviousUserPrompt() =>
      branchCompareController.jumpToPreviousUserPrompt();
  void selectSiblingNodeById(String parentKey, String nodeId) =>
      branchCompareController.selectSiblingNodeById(parentKey, nodeId);
  void focusBranchNode(String targetNodeId) =>
      threadBranchController.focusBranchNode(targetNodeId);
}
