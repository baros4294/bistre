import 'dart:ui' show Color;

import '../../bridge/bistre_engine.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/l10n_keys.g.dart';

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
    this.isReviewPending = false,
  });

  final String subRunId;
  final String unifiedDiff;
  final List<String> filesChanged;
  final String testStatus;
  final String? worktreePath;
  final bool isReviewPending;
}

/// Builds a forest of subagent runs keyed by `parentRunId`, preserving chronological order.
List<SubagentTreeNode> buildSubagentTree(List<EngineAgentRun> subagents) {
  if (subagents.isEmpty) return const <SubagentTreeNode>[];
  final sorted = List<EngineAgentRun>.of(subagents)
    ..sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
  final byId = <String, EngineAgentRun>{for (final r in sorted) r.id: r};
  final childrenMap = <String, List<EngineAgentRun>>{};
  final roots = <EngineAgentRun>[];
  for (final r in sorted) {
    final parent = r.parentRunId;
    if (parent != null && byId.containsKey(parent)) {
      childrenMap.putIfAbsent(parent, () => <EngineAgentRun>[]).add(r);
    } else {
      roots.add(r);
    }
  }
  final visited = <String>{};
  SubagentTreeNode buildNode(EngineAgentRun run, int depth) {
    visited.add(run.id);
    final kids = childrenMap[run.id] ?? const <EngineAgentRun>[];
    return SubagentTreeNode(
      run: run,
      depth: depth,
      children: <SubagentTreeNode>[
        for (final k in kids)
          if (!visited.contains(k.id)) buildNode(k, depth + 1),
      ],
    );
  }

  return <SubagentTreeNode>[
    for (final root in roots)
      if (!visited.contains(root.id)) buildNode(root, 0),
  ];
}

/// Maps a subagent's mode / isolation fields to its plain-word profile label.
L10nKey subagentProfileKey(EngineAgentRun run) {
  final lower = run.mode.toLowerCase();
  if (lower.contains('verif')) return L10nKey.subagentProfileVerifier;
  if (lower.contains('explor') || lower == 'plan') {
    return L10nKey.subagentProfileExplore;
  }
  if (lower.contains('work') ||
      (run.worktreePath?.isNotEmpty ?? false) ||
      (run.worktreeOwner?.isNotEmpty ?? false)) {
    return L10nKey.subagentProfileWorker;
  }
  return L10nKey.subagentProfileExplore;
}

/// Maps all 7 subagent lifecycle states to localized labels.
L10nKey subagentStatusKey(String status) => switch (status.toLowerCase()) {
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
  _ => L10nKey.subagentStatusFailed,
};

Color subagentStatusColor(BistreThemeData theme, String status) =>
    switch (status.toLowerCase()) {
      'running' ||
      'waiting_for_tasks' ||
      'backoff_wait' ||
      'sleep_paused' ||
      'review_pending' => theme.accentBrass,
      'waiting_approval' ||
      'awaiting_approval' ||
      'conflict_preserved' => theme.statusWarn,
      'completed' => theme.statusOk,
      'stopped' || 'interrupted' || 'cancelled' => theme.inkSecondary,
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

L10nKey? subagentHeldByKey(String? heldBy) {
  final lower = heldBy?.trim().toLowerCase() ?? '';
  if (lower == 'user' || lower == 'you') return L10nKey.subagentHeldByUser;
  if (lower == 'orchestrator' || lower == 'parent') {
    return L10nKey.subagentHeldByOrchestrator;
  }
  return null;
}

String formatSubagentElapsed(EngineAgentRun run, DateTime now) {
  final endMs = run.isActive ? now.millisecondsSinceEpoch : run.updatedAtMs;
  final secs = ((endMs - run.createdAtMs) / 1000).floor();
  if (secs < 1) return '<1s';
  if (secs < 60) return '${secs}s';
  final mins = secs ~/ 60;
  final rem = secs % 60;
  return rem == 0 ? '${mins}m' : '${mins}m ${rem}s';
}

String? _diffLinePath(String line) {
  if (line.startsWith('+++ b/')) return line.substring(6).trim();
  if (!line.startsWith('diff --git ')) return null;
  final parts = line.split(' ');
  return parts.length >= 4 && parts[3].startsWith('b/')
      ? parts[3].substring(2).trim()
      : null;
}

/// Extracts unique changed file paths from a unified diff string.
List<String> parseChangedFilesFromDiff(String diff) {
  final out = <String>[];
  final seen = <String>{};
  for (final line in diff.split('\n')) {
    final path = _diffLinePath(line);
    if (path != null && path.isNotEmpty && seen.add(path)) out.add(path);
  }
  return out;
}
