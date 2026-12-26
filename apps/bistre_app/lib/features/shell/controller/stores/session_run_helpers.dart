import '../../../../bridge/bistre_engine.dart';
import '../../../chat/timeline/tool_timeline_view.dart';
import '../folio_controller_models.dart';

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
  final decoded = tryDecodeJsonMap(argumentsJson);
  if (decoded == null) return toolName;
  for (final key in _approvalTargetKeys) {
    final value = decoded[key];
    if (value is String && value.trim().isNotEmpty) {
      return '$toolName ${value.trim().split('\n').first}';
    }
  }
  return toolName;
}

/// Merges active runs (`onlyActive: true`) with the bounded recent runs page.
List<EngineAgentRun> mergeAgentRuns(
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

/// Selects the primary active run for [threadId], preferring non-subagent runs.
EngineAgentRun? selectActiveRunForThread(
  List<EngineAgentRun> runs,
  String threadId,
) {
  EngineAgentRun? best;
  for (final r in runs) {
    if (r.threadId != threadId || !r.isActive) continue;
    if (best == null ||
        (best.isSubagent && !r.isSubagent) ||
        (best.isSubagent == r.isSubagent && r.updatedAtMs > best.updatedAtMs)) {
      best = r;
    }
  }
  return best;
}

bool isSubagentRunId(String runId, List<EngineAgentRun> agentRuns) =>
    runId.isNotEmpty &&
    agentRuns.any(
      (r) =>
          (r.id == runId || r.subRunId == runId) &&
          ((r.parentRunId?.isNotEmpty ?? false) || r.spawnDepth > 0),
    );

/// Returns the subset of [candidateIds] with an active/pending run or running background task.
List<String> findActiveThreadIdsIn(
  Iterable<String> candidateIds,
  Iterable<String> pendingStarts,
  List<EngineAgentRun> agentRuns,
  List<EngineBackgroundTask> backgroundTasks,
) {
  final c = candidateIds is Set<String> ? candidateIds : candidateIds.toSet();
  if (c.isEmpty) return const <String>[];
  return <String>{
    for (final id in pendingStarts)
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
) =>
    rows?.any(
      (r) =>
          r.id == callId &&
          (runId.isEmpty || r.runId == runId) &&
          r.status != 'awaiting_approval',
    ) ??
    false;
