import '../../../../bridge/bistre_engine.dart';
import '../../../../design/layout/plain_preview.dart';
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

/// Selects the newest active primary (non-subagent) run for [threadId].
EngineAgentRun? selectActiveRunForThread(
  List<EngineAgentRun> runs,
  String threadId,
) {
  EngineAgentRun? best;
  for (final r in runs) {
    if (r.threadId != threadId || !r.isActive || r.isSubagent) continue;
    if (best == null || r.updatedAtMs > best.updatedAtMs) {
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

String _clipToolPayload(String text, int maxChars) => text.length > maxChars
    ? text.substring(0, wholeUnits(text, maxChars))
    : text;

/// Caps arguments, output, and diff payloads on [entry] to host memory bounds.
ToolActivityEntry capToolActivityEntry(ToolActivityEntry entry) {
  final diff = entry.diffText;
  final needsCap =
      entry.outputText.length > kMaxToolActivityOutputChars ||
      entry.argumentsJson.length > kMaxToolActivityArgsChars ||
      (diff != null && diff.length > kMaxToolActivityDiffChars);
  if (!needsCap) return entry;
  return entry.copyWithPayloads(
    argumentsJson: _clipToolPayload(
      entry.argumentsJson,
      kMaxToolActivityArgsChars,
    ),
    outputText: _clipToolPayload(entry.outputText, kMaxToolActivityOutputChars),
    diffText: diff == null
        ? null
        : _clipToolPayload(diff, kMaxToolActivityDiffChars),
  );
}

String _stepSummaryText(EngineRunStep step) {
  final decoded = tryDecodeJsonMap(step.outputJson);
  if (decoded != null) {
    for (final key in const <String>['summary', 'error', 'blocked']) {
      final raw = decoded[key];
      if (raw is String && raw.trim().isNotEmpty) return raw.trim();
    }
  }
  return approvalSummary(step.toolName, step.inputJson);
}

/// Converts a persisted [EngineRunStep] into a payload-capped [ToolActivityEntry].
ToolActivityEntry toolActivityFromRunStep(
  EngineRunStep step, {
  String threadId = '',
}) {
  final trimmedOut = step.outputJson.trim();
  final outputText = (trimmedOut.isEmpty || trimmedOut == '{}')
      ? ''
      : step.outputJson;
  return capToolActivityEntry(
    ToolActivityEntry(
      id: step.callId,
      toolName: step.toolName,
      summary: _stepSummaryText(step),
      status: step.status,
      argumentsJson: step.inputJson,
      riskTier: step.riskTier,
      outputText: outputText,
      durationMs: step.durationMs > 0 ? step.durationMs : 0,
      threadId: threadId,
      runId: step.runId,
    ),
  );
}

/// Merges persisted run steps with live tool updates by call identifier.
///
/// While [runIsActive] is true, live entries override matching persisted rows;
/// once terminal, persisted SQLite rows are authoritative.
List<ToolActivityEntry> mergeRunStepActivities(
  List<ToolActivityEntry>? persisted,
  List<ToolActivityEntry>? live, {
  required bool runIsActive,
}) {
  final hasPersisted = persisted != null && persisted.isNotEmpty;
  final hasLive = live != null && live.isNotEmpty;
  if (!hasPersisted && !hasLive) return const <ToolActivityEntry>[];
  if (!hasPersisted) return List<ToolActivityEntry>.unmodifiable(live!);
  if (!hasLive) return List<ToolActivityEntry>.unmodifiable(persisted);
  final liveById = <String, ToolActivityEntry>{
    for (final entry in live) entry.id: entry,
  };
  final seen = <String>{};
  final merged = <ToolActivityEntry>[];
  for (final step in persisted) {
    seen.add(step.id);
    final liveMatch = liveById[step.id];
    merged.add(runIsActive && liveMatch != null ? liveMatch : step);
  }
  for (final entry in live) {
    if (seen.add(entry.id)) merged.add(entry);
  }
  return List<ToolActivityEntry>.unmodifiable(merged);
}
