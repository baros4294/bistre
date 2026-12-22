import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import '../feed/plain_preview.dart';

int _debugRewindPrecomputeCount = 0, _debugRewindPreviewCount = 0;

@visibleForTesting
int get debugRewindPrecomputeCount => _debugRewindPrecomputeCount;

@visibleForTesting
int get debugRewindPreviewCount => _debugRewindPreviewCount;

typedef RewindTurnEntry = ({EngineNode turn, String summary, int fileCount});

enum RewindBodySlot { turnsHeading, emptyTurns, divider, loading, noFiles }

sealed class RewindBodyItem {
  const RewindBodyItem();
}

final class RewindSlotItem extends RewindBodyItem {
  const RewindSlotItem(this.slot);
  final RewindBodySlot slot;
}

final class RewindTurnItem extends RewindBodyItem {
  const RewindTurnItem(this.entry);
  final RewindTurnEntry entry;
}

final class RewindFileItem extends RewindBodyItem {
  const RewindFileItem(this.file);
  final EngineRewindFilePreview file;
}

String _preview(String content) {
  _debugRewindPreviewCount++;
  return plainPreview(content);
}

/// Builds cached newest-first user turn entries with precomputed counts and previews.
List<RewindTurnEntry> buildRewindTurnEntries(
  List<EngineNode> allNodes,
  List<EngineNode> visibleNodes,
  List<EngineCheckpoint> checkpoints,
) {
  final counts = precomputeTurnFileCounts(
    allThreadNodes: allNodes,
    visibleBranchNodes: visibleNodes,
    checkpoints: checkpoints,
  );
  return [
    for (final n in visibleNodes.reversed)
      if (n.role == 'user')
        (turn: n, summary: _preview(n.content), fileCount: counts[n.id] ?? 0),
  ];
}

/// Builds the flat virtualized item list for `TurnRewindOverlay`.
List<RewindBodyItem> buildRewindBodyItems(
  bool checkpointMode,
  List<RewindTurnEntry> turns,
  bool loading,
  List<EngineRewindFilePreview> files,
) => [
  if (!checkpointMode) ...[
    if (turns.isEmpty)
      const RewindSlotItem(RewindBodySlot.emptyTurns)
    else ...[
      const RewindSlotItem(RewindBodySlot.turnsHeading),
      for (final e in turns) RewindTurnItem(e),
    ],
    const RewindSlotItem(RewindBodySlot.divider),
  ],
  if (loading)
    const RewindSlotItem(RewindBodySlot.loading)
  else if (files.isEmpty)
    const RewindSlotItem(RewindBodySlot.noFiles)
  else
    for (final f in files) RewindFileItem(f),
];

/// Precomputes unique affected file counts for each visible user turn in `O(N + C)`.
Map<String, int> precomputeTurnFileCounts({
  required List<EngineNode> allThreadNodes,
  required List<EngineNode> visibleBranchNodes,
  required List<EngineCheckpoint> checkpoints,
}) {
  _debugRewindPrecomputeCount++;
  final turns = [
    for (final n in visibleBranchNodes)
      if (n.role == 'user') n,
  ];
  if (turns.isEmpty || checkpoints.isEmpty) {
    return {for (final t in turns) t.id: 0};
  }
  final userIds = {for (final t in turns) t.id};
  final byId = {for (final n in allThreadNodes) n.id: n};
  final memo = <String, String?>{};
  String? ownerOf(String start) {
    if (memo.containsKey(start)) return memo[start];
    final path = <String>[], seen = <String>{};
    String? cur = start, found;
    while (cur != null) {
      if (userIds.contains(cur) || memo.containsKey(cur)) {
        found = userIds.contains(cur) ? cur : memo[cur];
        break;
      }
      if (!seen.add(cur)) break;
      path.add(cur);
      cur = byId[cur]?.parentId;
    }
    for (final id in path) {
      memo[id] = found;
    }
    return found;
  }

  final byTurn = <String, List<String>>{}, legacy = <EngineCheckpoint>[];
  for (final cp in checkpoints) {
    if (cp.nodeId case final nid?) {
      if (ownerOf(nid) case final o?) (byTurn[o] ??= []).add(cp.filePath);
    } else {
      legacy.add(cp);
    }
  }
  return _foldTurnCounts(turns, byTurn, legacy, byId);
}

Map<String, int> _foldTurnCounts(
  List<EngineNode> turns,
  Map<String, List<String>> byTurn,
  List<EngineCheckpoint> legacy,
  Map<String, EngineNode> byId,
) {
  final counts = <String, int>{}, active = <String>{};
  var monotonic = true, idx = 0;
  if (legacy.isNotEmpty) {
    legacy.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    int? prev;
    for (final t in turns) {
      final ms = byId[t.id]?.createdAtMs;
      if (ms == null || (prev != null && ms < prev)) {
        monotonic = false;
        break;
      }
      prev = ms;
    }
  }
  for (var i = turns.length - 1; i >= 0; i--) {
    final id = turns[i].id, targetMs = byId[id]?.createdAtMs;
    if (byTurn[id] case final added?) active.addAll(added);
    if (monotonic) {
      while (idx < legacy.length && legacy[idx].createdAtMs >= targetMs!) {
        active.add(legacy[idx++].filePath);
      }
      counts[id] = active.length;
    } else if (targetMs == null) {
      counts[id] = active.length;
    } else {
      counts[id] = {
        ...active,
        for (final cp in legacy)
          if (cp.createdAtMs >= targetMs) cp.filePath,
      }.length;
    }
  }
  return counts;
}
