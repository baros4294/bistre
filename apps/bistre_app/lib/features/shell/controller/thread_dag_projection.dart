import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart';

/// One selectable branch leaf or diverging arm in a thread's DAG.
@immutable
class ThreadDagBranch {
  const ThreadDagBranch({
    required this.nodeId,
    required this.parentKey,
    required this.forkIndex,
    required this.forkTotal,
    required this.branchNumber,
    required this.label,
    required this.role,
    required this.turnCount,
    required this.createdAtMs,
    required this.depth,
    required this.isActive,
    required this.isCompared,
  });

  final String nodeId, parentKey, label, role;
  final int forkIndex, forkTotal, branchNumber, turnCount, createdAtMs, depth;
  final bool isActive, isCompared;
}

/// One fork junction inside a thread's DAG where a parent has `>= 2` children.
@immutable
class ThreadDagForkPoint {
  const ThreadDagForkPoint({
    required this.parentKey,
    required this.anchorNodeId,
    required this.activeIndex,
    required this.total,
    required this.siblingIds,
    required this.depth,
    required this.preview,
    required this.onActivePath,
  });

  final String parentKey, anchorNodeId, preview;
  final int activeIndex, total, depth;
  final List<String> siblingIds;
  final bool onActivePath;
}

/// Pure immutable DAG lineage projection shared across Sidebar, Titlebar,
/// Fork Junctions, and Thread DAG Map.
@immutable
class ThreadDagProjection {
  const ThreadDagProjection({
    required this.branches,
    required this.forkPoints,
    required this.activePathNodeIds,
    required this.activeBranchIndex,
  });

  static const ThreadDagProjection empty = ThreadDagProjection(
    branches: <ThreadDagBranch>[],
    forkPoints: <ThreadDagForkPoint>[],
    activePathNodeIds: <String>{},
    activeBranchIndex: 0,
  );

  final List<ThreadDagBranch> branches;
  final List<ThreadDagForkPoint> forkPoints;
  final Set<String> activePathNodeIds;
  final int activeBranchIndex;

  int get totalBranches => branches.length;
  bool get hasMultipleBranches => forkPoints.isNotEmpty || branches.length > 1;

  ThreadDagBranch? get activeBranch => branches.isEmpty
      ? null
      : branches[activeBranchIndex.clamp(0, branches.length - 1)];

  String? get latestActiveForkParentKey {
    for (var i = forkPoints.length - 1; i >= 0; i--) {
      if (forkPoints[i].onActivePath) return forkPoints[i].parentKey;
    }
    return forkPoints.lastOrNull?.parentKey;
  }

  /// Projects branch lineage from Rust's [outline] and active [projection],
  /// falling back to [projection]'s inline `branchPager`s when [outline] is
  /// empty (for example before async outline hydration completes).
  factory ThreadDagProjection.build({
    required List<EngineTreeOutlineNode> outline,
    required EngineRenderProjection projection,
    Set<String> comparingParents = const <String>{},
  }) {
    final activeIds = <String>{
      for (final r in projection.rows) ...[
        if (r.nodeId case final id? when id.isNotEmpty) id,
        ...r.coveredNodeIds,
      ],
    };
    if (outline.isNotEmpty) {
      return _fromOutline(outline, activeIds, comparingParents);
    }
    return _fromRenderPagers(projection, activeIds, comparingParents);
  }

  static String _cleanLabel(String raw) {
    final clean = plainPreview(raw).replaceAll('\n', ' ').trim();
    return clean.length > 96 ? '${clean.substring(0, 95)}\u2026' : clean;
  }

  static ThreadDagProjection _fromOutline(
    List<EngineTreeOutlineNode> outline,
    Set<String> activeIds,
    Set<String> comparingParents,
  ) {
    final byId = <String, EngineTreeOutlineNode>{
      for (final n in outline) n.id: n,
    };
    final children = <String, List<EngineTreeOutlineNode>>{};
    for (final n in outline) {
      final pk = n.parentId != null && byId.containsKey(n.parentId)
          ? n.parentId!
          : '__root__';
      (children[pk] ??= <EngineTreeOutlineNode>[]).add(n);
    }
    final subtreeCount = <String, int>{};
    int countSubtree(String id, Set<String> visiting) {
      if (subtreeCount[id] case final c?) return c;
      if (!visiting.add(id)) return 1;
      var total = 1;
      for (final child in children[id] ?? const <EngineTreeOutlineNode>[]) {
        total += countSubtree(child.id, visiting);
      }
      visiting.remove(id);
      return subtreeCount[id] = total;
    }

    for (final n in outline) {
      countSubtree(n.id, <String>{});
    }

    final forks = <ThreadDagForkPoint>[];
    final branches = <ThreadDagBranch>[];
    var branchCounter = 0;

    void walk(String parentKey, int forkDepth) {
      final kids = children[parentKey];
      if (kids == null || kids.isEmpty) return;
      final isFork = kids.length > 1;
      if (isFork) {
        final activeIdx = kids.indexWhere((k) => activeIds.contains(k.id));
        final onActive =
            parentKey == '__root__' ||
            activeIds.contains(parentKey) ||
            activeIdx >= 0;
        final anchor = activeIdx >= 0 ? kids[activeIdx] : kids.first;
        forks.add(
          ThreadDagForkPoint(
            parentKey: parentKey,
            anchorNodeId: anchor.id,
            activeIndex: activeIdx >= 0 ? activeIdx : 0,
            total: kids.length,
            siblingIds: List<String>.unmodifiable([for (final k in kids) k.id]),
            depth: forkDepth,
            preview: _cleanLabel(anchor.preview),
            onActivePath: onActive,
          ),
        );
        final isComparedParent = comparingParents.contains(parentKey);
        for (var i = 0; i < kids.length; i++) {
          final kid = kids[i];
          final branchActive = activeIds.contains(kid.id);
          branches.add(
            ThreadDagBranch(
              nodeId: kid.id,
              parentKey: parentKey,
              forkIndex: i,
              forkTotal: kids.length,
              branchNumber: ++branchCounter,
              label: _cleanLabel(kid.preview),
              role: kid.role,
              turnCount: subtreeCount[kid.id] ?? 1,
              createdAtMs: kid.createdAtMs,
              depth: forkDepth,
              isActive: branchActive,
              isCompared: isComparedParent && !branchActive,
            ),
          );
          walk(kid.id, forkDepth + 1);
        }
        return;
      }
      walk(kids.first.id, forkDepth);
    }

    walk('__root__', 0);
    if (forks.isEmpty) {
      return ThreadDagProjection(
        branches: const <ThreadDagBranch>[],
        forkPoints: const <ThreadDagForkPoint>[],
        activePathNodeIds: activeIds,
        activeBranchIndex: 0,
      );
    }
    var activeBranchIdx = branches.lastIndexWhere((b) => b.isActive);
    if (activeBranchIdx < 0) activeBranchIdx = 0;
    return ThreadDagProjection(
      branches: List<ThreadDagBranch>.unmodifiable(branches),
      forkPoints: List<ThreadDagForkPoint>.unmodifiable(forks),
      activePathNodeIds: activeIds,
      activeBranchIndex: activeBranchIdx,
    );
  }

  static ThreadDagProjection _fromRenderPagers(
    EngineRenderProjection projection,
    Set<String> activeIds,
    Set<String> comparingParents,
  ) {
    final forks = <ThreadDagForkPoint>[];
    final branches = <ThreadDagBranch>[];
    var branchCounter = 0;
    var depth = 0;
    for (final row in projection.rows) {
      final pager = row.branchPager;
      if (pager == null || pager.total <= 1) continue;
      final preview = _cleanLabel(row.body);
      final anchorId =
          row.nodeId ??
          pager.siblingIds.elementAtOrNull(pager.index) ??
          row.key;
      forks.add(
        ThreadDagForkPoint(
          parentKey: pager.parentKey,
          anchorNodeId: anchorId,
          activeIndex: pager.index.clamp(0, pager.total - 1),
          total: pager.total,
          siblingIds: List<String>.unmodifiable(pager.siblingIds),
          depth: depth,
          preview: preview,
          onActivePath: true,
        ),
      );
      final isCompared = comparingParents.contains(pager.parentKey);
      for (var i = 0; i < pager.total; i++) {
        final sid =
            pager.siblingIds.elementAtOrNull(i) ?? '${pager.parentKey}#$i';
        final isActive = i == pager.index;
        branches.add(
          ThreadDagBranch(
            nodeId: sid,
            parentKey: pager.parentKey,
            forkIndex: i,
            forkTotal: pager.total,
            branchNumber: ++branchCounter,
            label: isActive ? preview : '',
            role: row.role,
            turnCount: 1,
            createdAtMs: isActive ? row.createdAtMs : 0,
            depth: depth,
            isActive: isActive,
            isCompared: isCompared && !isActive,
          ),
        );
      }
      depth++;
    }
    if (forks.isEmpty) {
      return ThreadDagProjection(
        branches: const <ThreadDagBranch>[],
        forkPoints: const <ThreadDagForkPoint>[],
        activePathNodeIds: activeIds,
        activeBranchIndex: 0,
      );
    }
    final activeIdx = branches.lastIndexWhere((b) => b.isActive);
    return ThreadDagProjection(
      branches: List<ThreadDagBranch>.unmodifiable(branches),
      forkPoints: List<ThreadDagForkPoint>.unmodifiable(forks),
      activePathNodeIds: activeIds,
      activeBranchIndex: activeIdx >= 0 ? activeIdx : 0,
    );
  }
}
