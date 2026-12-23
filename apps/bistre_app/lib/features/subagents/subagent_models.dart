import 'dart:ui' show Color;

import '../../bridge/bistre_engine.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import '../shell/controller/folio_controller_base.dart';

/// Canonical subagent run identifier (`subRunId` when present, otherwise `id`).
String effectiveSubRunId(EngineAgentRun run) =>
    (run.subRunId?.isNotEmpty ?? false) ? run.subRunId! : run.id;

bool _matchesRunId(EngineAgentRun r, String id) =>
    r.id == id || effectiveSubRunId(r) == id;

bool _textMentionsRun(String text, EngineAgentRun r) =>
    text.contains(r.id) || text.contains(effectiveSubRunId(r));

/// Pending Tier-2 approval entries currently awaiting user input for [run].
List<ToolActivityEntry> pendingSubagentApprovalsFor(
  FolioController ctrl,
  EngineAgentRun run,
) => [
  if (ctrl.session.toolActivitiesByThread[run.threadId] case final list?)
    for (final e in list)
      if (e.status == 'awaiting_approval' && _matchesRunId(run, e.runId)) e,
];

bool _needsAttention(FolioController ctrl, EngineAgentRun run) =>
    run.hasPendingWorktreeReview ||
    run.status == 'waiting_approval' ||
    run.status == 'awaiting_approval' ||
    pendingSubagentApprovalsFor(ctrl, run).isNotEmpty;

/// Whether [run] is active, awaiting approval, or holding a preserved conflict.
bool isInlineStripSubagent(FolioController ctrl, EngineAgentRun run) =>
    run.isSubagent && (run.isActive || _needsAttention(ctrl, run));

/// Active-thread subagents eligible for the inline chat helper strip.
List<EngineAgentRun> inlineStripSubagents(FolioController ctrl) => [
  if (ctrl.activeThread?.id case final tid?)
    for (final r in ctrl.agentRuns)
      if (r.threadId == tid && isInlineStripSubagent(ctrl, r)) r,
];

/// Active/attention subagent badge summary for the Studio header button and overflow menu.
({int count, bool attention}) subagentStudioBadgeSummary(FolioController ctrl) {
  var count = 0, attention = false;
  for (final r in ctrl.agentRuns) {
    if (!isInlineStripSubagent(ctrl, r)) continue;
    count++;
    attention = attention || _needsAttention(ctrl, r);
  }
  return (count: count, attention: attention);
}

/// Whether [s] names a subagent delegation or control tool.
bool isSubagentToolRef(String s) =>
    s.contains('agent_delegate') || s.contains('subagent_control');

/// Whether the active thread on [ctrl] has delegated subagent activity.
bool hasActiveThreadSubagentActivity(FolioControllerBase ctrl) {
  final tid = ctrl.threadStore.activeThread?.id;
  if (tid == null) return false;
  final tools = ctrl.session.toolActivitiesByThread[tid] ?? const [];
  return ctrl.session.agentRuns.any((r) => r.threadId == tid && r.isSubagent) ||
      tools.any(
        (e) =>
            isSubagentToolRef(e.toolName.toLowerCase()) ||
            ctrl.session.isSubagentRun(e.runId),
      ) ||
      ctrl.visibleBranchNodes.any(
        (n) =>
            (n.usageMeta?.bgTaskWakeup ?? false) ||
            isSubagentToolRef(n.providerMetaJson ?? '') ||
            (n.role == 'tool' && isSubagentToolRef(n.content)),
      );
}

EngineAgentRun? _pickPreferred(
  FolioController ctrl,
  Iterable<EngineAgentRun> runs,
) => runs.fold<EngineAgentRun?>(null, (best, r) {
  int rank(EngineAgentRun x) =>
      _needsAttention(ctrl, x) ? 3 : (x.isActive ? 2 : 1);
  return best == null || rank(r) > rank(best) ? r : best;
});

/// Resolves the matching subagent run for a `ToolTimelineRow`.
EngineAgentRun? resolveSubagentRunForTool(
  FolioController ctrl,
  ToolActivityEntry entry,
) {
  final tid = entry.threadId.isNotEmpty
      ? entry.threadId
      : ctrl.activeThread?.id;
  final subs = ctrl.agentRuns.where(
    (r) => r.isSubagent && (tid == null || r.threadId == tid),
  );
  if (entry.runId.isNotEmpty) {
    final direct = subs.where((r) => _matchesRunId(r, entry.runId)).firstOrNull;
    if (direct != null) return direct;
  }
  if (!isSubagentToolRef(entry.toolName.toLowerCase())) return null;
  final hay = '${entry.outputText}\n${entry.argumentsJson}';
  EngineAgentRun? pick(bool Function(EngineAgentRun) test) =>
      _pickPreferred(ctrl, subs.where(test));
  return pick((r) => _textMentionsRun(hay, r)) ??
      (entry.runId.isEmpty
          ? null
          : pick((r) => r.parentRunId == entry.runId)) ??
      _pickPreferred(ctrl, subs);
}

/// Resolves a completed subagent run referenced by a reactive `bg_task_wakeup` note.
EngineAgentRun? resolveSubagentRunForWakeup(
  FolioController ctrl,
  EngineNode node,
) {
  final subs = ctrl.agentRuns.where(
    (r) => r.isSubagent && r.threadId == node.threadId,
  );
  final ids = node.usageMeta?.taskIds ?? const [];
  EngineAgentRun? pick(bool Function(EngineAgentRun) test) =>
      _pickPreferred(ctrl, subs.where(test));
  return (ids.isEmpty
          ? null
          : pick((r) => ids.any((id) => _matchesRunId(r, id)))) ??
      pick((r) => _textMentionsRun(node.content, r));
}

/// Tree node representing one subagent run and any nested child subagents.
class SubagentTreeNode {
  const SubagentTreeNode({
    required this.run,
    required this.depth,
    this.children = const [],
  });

  final EngineAgentRun run;
  final int depth;
  final List<SubagentTreeNode> children;

  String get effectiveSubRunId =>
      (run.subRunId?.isNotEmpty ?? false) ? run.subRunId! : run.id;
}

/// Metadata displayed in the 3-Way Diff & Conflict Preview Sheet.
class SubagentConflictDetails {
  const SubagentConflictDetails({
    required this.subRunId,
    required this.unifiedDiff,
    required this.filesChanged,
    required this.testStatus,
    this.worktreePath,
    this.isReviewPending = false,
  });

  final String subRunId, unifiedDiff, testStatus;
  final List<String> filesChanged;
  final String? worktreePath;
  final bool isReviewPending;
}

/// Builds a forest of subagent runs keyed by `parentRunId`, preserving chronological order.
List<SubagentTreeNode> buildSubagentTree(List<EngineAgentRun> subagents) {
  final sorted = List.of(subagents)
    ..sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
  final byId = {for (final r in sorted) r.id: r};
  final children = <String, List<EngineAgentRun>>{};
  final roots = <EngineAgentRun>[];
  for (final r in sorted) {
    final p = r.parentRunId;
    (p != null && byId.containsKey(p)
            ? children.putIfAbsent(p, () => [])
            : roots)
        .add(r);
  }
  final seen = <String>{};
  SubagentTreeNode visit(EngineAgentRun r, int d) {
    seen.add(r.id);
    return SubagentTreeNode(
      run: r,
      depth: d,
      children: [
        for (final k in children[r.id] ?? const <EngineAgentRun>[])
          if (!seen.contains(k.id)) visit(k, d + 1),
      ],
    );
  }

  return [
    for (final r in roots)
      if (!seen.contains(r.id)) visit(r, 0),
  ];
}

/// Maps a subagent's mode / isolation fields to its plain-word profile label.
L10nKey subagentProfileKey(EngineAgentRun run) {
  final m = run.mode.toLowerCase();
  if (m.contains('verif')) return L10nKey.subagentProfileVerifier;
  if (m.contains('explor') || m == 'plan')
    return L10nKey.subagentProfileExplore;
  final hasWorktree =
      (run.worktreePath?.isNotEmpty ?? false) ||
      (run.worktreeOwner?.isNotEmpty ?? false);
  return m.contains('work') || hasWorktree
      ? L10nKey.subagentProfileWorker
      : L10nKey.subagentProfileExplore;
}

L10nKey? _tryStatusKey(String lower) => switch (lower) {
  'running' ||
  'waiting_for_tasks' ||
  'backoff_wait' ||
  'sleep_paused' => L10nKey.subagentStatusRunning,
  'waiting_approval' ||
  'awaiting_approval' => L10nKey.subagentStatusAwaitingApproval,
  'stopped' => L10nKey.subagentStatusStopped,
  'interrupted' ||
  'cancelled' ||
  'indeterminate_halt' => L10nKey.subagentStatusInterrupted,
  'completed' => L10nKey.subagentStatusCompleted,
  'review_pending' => L10nKey.subagentStatusReviewPending,
  'conflict_preserved' => L10nKey.subagentStatusConflictPreserved,
  'failed' => L10nKey.subagentStatusFailed,
  _ => null,
};

/// Maps all 7 subagent lifecycle states to localized labels.
L10nKey subagentStatusKey(String status) =>
    _tryStatusKey(status.toLowerCase()) ?? L10nKey.subagentStatusFailed;

Color _statusColorForKey(BistreThemeData theme, L10nKey key) => switch (key) {
  L10nKey.subagentStatusRunning ||
  L10nKey.subagentStatusReviewPending => theme.accentBrass,
  L10nKey.subagentStatusAwaitingApproval ||
  L10nKey.subagentStatusConflictPreserved => theme.statusWarn,
  L10nKey.subagentStatusCompleted => theme.statusOk,
  L10nKey.subagentStatusStopped ||
  L10nKey.subagentStatusInterrupted => theme.inkSecondary,
  _ => theme.statusErr,
};

Color subagentStatusColor(BistreThemeData theme, String status) =>
    _statusColorForKey(theme, subagentStatusKey(status));

/// Maps a transcript step row's error flag and status to a localized label.
L10nKey subagentStepStatusKey(bool errorFlag, String status) => errorFlag
    ? L10nKey.subagentStatusFailed
    : switch (status.toLowerCase()) {
        'ok' => L10nKey.subagentStatusCompleted,
        'tool_use' => L10nKey.subagentStatusRunning,
        _ => subagentStatusKey(status),
      };

/// Maps a transcript step row's error flag and status to a semantic color.
Color subagentStepStatusColor(BistreThemeData t, bool err, String status) =>
    _statusColorForKey(t, subagentStepStatusKey(err, status));

L10nKey? subagentHeldByKey(String? heldBy) =>
    switch (heldBy?.trim().toLowerCase()) {
      'user' || 'you' => L10nKey.subagentHeldByUser,
      'orchestrator' || 'parent' => L10nKey.subagentHeldByOrchestrator,
      _ => null,
    };

L10nKey? _tryControlKey(String norm) =>
    norm == 'held_by_user' || norm.startsWith('held_by_user:')
    ? L10nKey.subagentControlHeldByUser
    : switch (norm) {
        'stopped_by_user' => L10nKey.subagentControlStoppedByUser,
        'stopped_by_parent' => L10nKey.subagentControlStoppedByParent,
        'continued' => L10nKey.subagentControlContinued,
        'queued (next_step)' => L10nKey.subagentControlQueuedNextStep,
        'queued (interrupt)' => L10nKey.subagentControlQueuedInterrupt,
        _ => null,
      };

/// Maps a Rust subagent control response message to a localized [L10nKey].
L10nKey subagentControlMessageKey(String raw) =>
    _tryControlKey(raw.trim().toLowerCase()) ?? L10nKey.subagentControlUpdated;

/// Maps a Rust transcript index `event_type` to a localized [L10nKey].
L10nKey subagentEventTypeKey(String eventType) =>
    switch (eventType.trim().toLowerCase()) {
      'tool_result' => L10nKey.subagentEventToolResult,
      'tool_call' => L10nKey.subagentEventToolCall,
      'assistant' => L10nKey.subagentEventAssistant,
      'user' => L10nKey.subagentEventUser,
      'system' => L10nKey.subagentEventSystem,
      'compaction_summary' => L10nKey.subagentEventCompactionSummary,
      _ => L10nKey.subagentEventStep,
    };

L10nKey? _tryStopReasonKey(String? raw) => switch (raw?.trim().toLowerCase()) {
  null || '' => null,
  'daemon_restart' => L10nKey.subagentStopReasonDaemonRestart,
  'worktree_discarded' => L10nKey.subagentStopReasonWorktreeDiscarded,
  final n => _tryControlKey(n) ?? _tryStatusKey(n),
};

/// Maps a subagent stop reason or status to a localized [L10nKey].
L10nKey subagentStopReasonKey(String? raw) =>
    _tryStopReasonKey(raw) ?? L10nKey.subagentStopReasonUnknown;

/// Maps a worktree conflict apply failure message to a localized [L10nKey].
L10nKey subagentConflictApplyFailureKey(String raw) =>
    L10nKey.byKey[raw.trim()] ??
    _tryStopReasonKey(raw) ??
    L10nKey.subagentConflictApplyFailed;

/// Resolves a conflict sheet check status string to localized copy.
String localizeSubagentCheckStatus(BistreLocalizationController l, String raw) {
  final t = raw.trim();
  if (_tryStopReasonKey(t) ?? L10nKey.byKey[t] case final k?) return l.t(k);
  return (t.isEmpty || t.startsWith('diag.') || t.contains('_'))
      ? l.t(L10nKey.subagentStopReasonUnknown)
      : t;
}

/// Resolves a caught error's diagnostic key through [L10nKey.byKey].
L10nKey subagentDiagKey(Object error) =>
    L10nKey.byKey[FolioControllerBase.extractDiagKey(error).trim()] ??
    L10nKey.diagInternalError;

String formatSubagentElapsed(EngineAgentRun run, DateTime now) {
  final endMs = run.isActive ? now.millisecondsSinceEpoch : run.updatedAtMs;
  final secs = ((endMs - run.createdAtMs) / 1000).floor();
  if (secs < 1) return '<1s';
  if (secs < 60) return '${secs}s';
  final rem = secs % 60;
  return rem == 0 ? '${secs ~/ 60}m' : '${secs ~/ 60}m ${rem}s';
}

/// Extracts unique changed file paths from a unified diff string.
List<String> parseChangedFilesFromDiff(String diff) => {
  for (final l in diff.split('\n'))
    if (l.startsWith('+++ b/'))
      l.substring(6).trim()
    else if (l.startsWith('diff --git '))
      if (l.split(' ') case [_, _, _, final b, ...] when b.startsWith('b/'))
        b.substring(2).trim(),
}.where((p) => p.isNotEmpty).toList();
