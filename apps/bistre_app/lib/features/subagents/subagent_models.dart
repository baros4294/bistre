import 'dart:ui' show Color;

import '../../bridge/bistre_engine.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller_base.dart';

/// Canonical subagent run identifier, falling back to `run.id`.
String resolveSubRunId(EngineAgentRun run) =>
    (run.subRunId != null && run.subRunId!.isNotEmpty) ? run.subRunId! : run.id;

/// Tree node representing one subagent run and any nested child subagents.
class SubagentTreeNode {
  const SubagentTreeNode({
    required this.run,
    required this.depth,
    this.children = const <SubagentTreeNode>[],
  });

  final EngineAgentRun run;
  final int depth;
  final List<SubagentTreeNode> children;

  String get effectiveSubRunId => resolveSubRunId(run);
}

/// Metadata displayed in the 3-Way Diff & Conflict Preview Sheet.
class SubagentConflictDetails {
  const SubagentConflictDetails({
    required this.subRunId,
    required this.unifiedDiff,
    required this.filesChanged,
    required this.testStatus,
    this.worktreePath,
  });

  final String subRunId, unifiedDiff, testStatus;
  final List<String> filesChanged;
  final String? worktreePath;
}

/// Builds a forest of subagent runs keyed by `parentRunId`, preserving chronological order.
List<SubagentTreeNode> buildSubagentTree(List<EngineAgentRun> subagents) {
  if (subagents.isEmpty) return const [];
  final sorted = List.of(subagents)
    ..sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
  final byId = {for (final r in sorted) r.id: r};
  final childrenMap = <String, List<EngineAgentRun>>{};
  final roots = <EngineAgentRun>[];
  for (final r in sorted) {
    final parent = r.parentRunId;
    if (parent != null && byId.containsKey(parent)) {
      childrenMap.putIfAbsent(parent, () => []).add(r);
    } else {
      roots.add(r);
    }
  }
  final visited = <String>{};
  SubagentTreeNode buildNode(EngineAgentRun run, int depth) {
    visited.add(run.id);
    return SubagentTreeNode(
      run: run,
      depth: depth,
      children: [
        for (final k in childrenMap[run.id] ?? const <EngineAgentRun>[])
          if (!visited.contains(k.id)) buildNode(k, depth + 1),
      ],
    );
  }

  return [
    for (final root in roots)
      if (!visited.contains(root.id)) buildNode(root, 0),
  ];
}

/// Maps a subagent's mode / isolation fields to its plain-word profile label.
L10nKey subagentProfileKey(EngineAgentRun run) {
  final m = run.mode.toLowerCase();
  if (m.contains('verif')) return L10nKey.subagentProfileVerifier;
  if (m.contains('explor') || m == 'plan')
    return L10nKey.subagentProfileExplore;
  if (m.contains('work') ||
      (run.worktreePath?.isNotEmpty ?? false) ||
      (run.worktreeOwner?.isNotEmpty ?? false)) {
    return L10nKey.subagentProfileWorker;
  }
  return L10nKey.subagentProfileExplore;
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
  'conflict_preserved' => L10nKey.subagentStatusConflictPreserved,
  'failed' => L10nKey.subagentStatusFailed,
  _ => null,
};

/// Maps all 7 subagent lifecycle states to localized labels.
L10nKey subagentStatusKey(String status) =>
    _tryStatusKey(status.toLowerCase()) ?? L10nKey.subagentStatusFailed;

Color subagentStatusColor(BistreThemeData theme, String status) =>
    switch (subagentStatusKey(status)) {
      L10nKey.subagentStatusRunning => theme.accentBrass,
      L10nKey.subagentStatusAwaitingApproval ||
      L10nKey.subagentStatusConflictPreserved => theme.statusWarn,
      L10nKey.subagentStatusCompleted => theme.statusOk,
      L10nKey.subagentStatusStopped ||
      L10nKey.subagentStatusInterrupted => theme.inkSecondary,
      _ => theme.statusErr,
    };

/// Maps a transcript step row's error flag and status to a localized label.
L10nKey subagentStepStatusKey(bool errorFlag, String status) {
  if (errorFlag) return L10nKey.subagentStatusFailed;
  return switch (status.toLowerCase()) {
    'ok' => L10nKey.subagentStatusCompleted,
    'tool_use' => L10nKey.subagentStatusRunning,
    _ => subagentStatusKey(status),
  };
}

/// Maps a transcript step row's error flag and status to a semantic color.
Color subagentStepStatusColor(
  BistreThemeData theme,
  bool errorFlag,
  String status,
) {
  if (errorFlag) return theme.statusErr;
  return switch (status.toLowerCase()) {
    'ok' => theme.statusOk,
    'tool_use' => theme.accentBrass,
    _ => subagentStatusColor(theme, status),
  };
}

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
L10nKey subagentConflictApplyFailureKey(String raw) {
  final t = raw.trim();
  return L10nKey.byKey[t] ??
      _tryStopReasonKey(t) ??
      L10nKey.subagentConflictApplyFailed;
}

/// Resolves a conflict sheet check status string to localized copy.
String localizeSubagentCheckStatus(
  BistreLocalizationController l10n,
  String raw,
) {
  final t = raw.trim();
  if (_tryStopReasonKey(t) ?? L10nKey.byKey[t] case final k?) {
    return l10n.tRawKey(k.key);
  }
  return (t.isEmpty || t.startsWith('diag.') || t.contains('_'))
      ? l10n.t(L10nKey.subagentStopReasonUnknown)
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
List<String> parseChangedFilesFromDiff(String diff) {
  final seen = <String>{};
  for (final line in diff.split('\n')) {
    final path = line.startsWith('+++ b/')
        ? line.substring(6).trim()
        : line.startsWith('diff --git ')
        ? switch (line.split(' ')) {
            [_, _, _, final b, ...] when b.startsWith('b/') =>
              b.substring(2).trim(),
            _ => '',
          }
        : '';
    if (path.isNotEmpty) seen.add(path);
  }
  return seen.toList(growable: false);
}
