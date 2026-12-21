import '../../../../bridge/bistre_engine.dart';

typedef LiveRunRecord = ({String threadId, String nodeId, String? parentRunId});

/// Merges active runs (`onlyActive: true`) with the bounded recent runs page (`A-012`).
List<EngineAgentRun> mergeActiveAndRecentAgentRuns(
  List<EngineAgentRun> activeRuns,
  List<EngineAgentRun> recentRuns,
) {
  final byId = <String, EngineAgentRun>{
    for (final r in activeRuns) r.id: r,
    for (final r in recentRuns) r.id: r,
  };
  return byId.values.toList()
    ..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
}

/// Synchronizes run-id-keyed live state and parent-child lineage from agent runs (`A-012`).
void syncLiveRunMapsFromAgentRuns(
  List<EngineAgentRun> runs,
  Map<String, LiveRunRecord> liveRunsByRunId,
  Map<String, String> parentRunIdByRunId,
) {
  liveRunsByRunId.clear();
  parentRunIdByRunId.clear();
  for (final r in runs) {
    if (r.parentRunId case final parent? when parent.isNotEmpty) {
      parentRunIdByRunId[r.id] = parent;
    }
    if (r.isActive) {
      liveRunsByRunId[r.id] = (
        threadId: r.threadId,
        nodeId: r.rootNodeId ?? '',
        parentRunId: r.parentRunId,
      );
    }
  }
}

/// Returns true when [runId] belongs to a child subagent run.
bool isSubagentRunId(
  String runId,
  Map<String, String> parentRunIdByRunId,
  List<EngineAgentRun> agentRuns,
) =>
    runId.isNotEmpty &&
    (parentRunIdByRunId.containsKey(runId) ||
        agentRuns.any(
          (r) =>
              (r.id == runId || r.subRunId == runId) &&
              ((r.parentRunId?.isNotEmpty ?? false) || r.spawnDepth > 0),
        ));
