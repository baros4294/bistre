import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart';

int _debugRewindPrecomputeCount = 0, _debugRewindPreviewCount = 0;

@visibleForTesting
int get debugRewindPrecomputeCount => _debugRewindPrecomputeCount;

@visibleForTesting
int get debugRewindPreviewCount => _debugRewindPreviewCount;

typedef RewindTurnEntry = ({EngineNode turn, String summary, int fileCount});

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

  final byTurn = <String, List<String>>{};
  for (final cp in checkpoints) {
    if (cp.nodeId case final nid?) {
      if (ownerOf(nid) case final o?) (byTurn[o] ??= []).add(cp.filePath);
    }
  }
  final counts = <String, int>{}, active = <String>{};
  for (var i = turns.length - 1; i >= 0; i--) {
    final id = turns[i].id;
    if (byTurn[id] case final added?) active.addAll(added);
    counts[id] = active.length;
  }
  return counts;
}
