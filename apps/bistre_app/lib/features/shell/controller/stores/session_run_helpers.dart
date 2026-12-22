import 'dart:convert';

import '../../../../bridge/bistre_engine.dart';
import '../../../chat/timeline/tool_timeline_view.dart';

typedef LiveRunRecord = ({String threadId, String nodeId, String? parentRunId});

/// Argument names that say what a tool acts on, in the order they are tried.
const List<String> _approvalTargetKeys = <String>[
  'path',
  'file',
  'file_path',
  'url',
  'command',
  'query',
  'pattern',
  'name',
];

/// One-line title of a tool waiting for approval: the tool and what it acts on
/// (`edit crates/a.rs`), as the engine words finished tools; the tool alone when its
/// arguments name no target or are not a JSON object.
String approvalSummary(String toolName, String argumentsJson) {
  Object? decoded;
  try {
    decoded = jsonDecode(argumentsJson);
  } on FormatException {
    return toolName;
  }
  if (decoded is! Map<String, Object?>) return toolName;
  for (final key in _approvalTargetKeys) {
    final value = decoded[key];
    if (value is String && value.trim().isNotEmpty) {
      return '$toolName ${value.trim().split('\n').first}';
    }
  }
  return toolName;
}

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

/// Returns the subset of [candidateIds] with an active/starting run, active
/// agent run, or running background task.
List<String> findActiveThreadIdsIn(
  Iterable<String> candidateIds,
  Iterable<String> liveRunThreadIds,
  Iterable<String> startingRuns,
  List<EngineAgentRun> agentRuns,
  List<EngineBackgroundTask> backgroundTasks,
) {
  final c = candidateIds is Set<String> ? candidateIds : candidateIds.toSet();
  if (c.isEmpty) return const <String>[];
  return <String>{
    for (final id in liveRunThreadIds)
      if (c.contains(id)) id,
    for (final id in startingRuns)
      if (c.contains(id)) id,
    for (final r in agentRuns)
      if (r.isActive && c.contains(r.threadId)) r.threadId,
    for (final t in backgroundTasks)
      if (t.status == 'running' && c.contains(t.threadId)) t.threadId,
  }.toList(growable: false);
}

/// Returns true if [rows] already records a non-pending status for `(runId, callId)`.
bool isToolActivityEntryTerminal(
  List<ToolActivityEntry>? rows,
  String runId,
  String callId,
) {
  if (rows == null) return false;
  for (final row in rows) {
    if (row.id == callId &&
        (runId.isEmpty || row.runId == runId) &&
        row.status != 'awaiting_approval') {
      return true;
    }
  }
  return false;
}
