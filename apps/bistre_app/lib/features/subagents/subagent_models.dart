import 'package:flutter/widgets.dart' show BuildContext, Color, TextDirection;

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
    run.status == EngineRunStatus.waitingApproval ||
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

/// Metadata displayed in the 3-Way Diff & Conflict Preview Sheet.
class SubagentConflictDetails {
  const SubagentConflictDetails({
    required this.subRunId,
    required this.unifiedDiff,
    required this.filesChanged,
    required this.testStatus,
    this.worktreePath,
    this.isReviewPending = false,
    this.previewErrorKey,
  });

  final String subRunId, unifiedDiff, testStatus;
  final List<String> filesChanged;
  final String? worktreePath;
  final L10nKey? previewErrorKey;
  final bool isReviewPending;
}

/// Maps a subagent's mode / isolation fields to its plain-word profile label.
L10nKey subagentProfileKey(EngineAgentRun run) {
  final m = run.mode.toLowerCase();
  if (m.contains('verif')) return L10nKey.subagentProfileVerifier;
  final hasWt =
      (run.worktreePath?.isNotEmpty ?? false) ||
      (run.worktreeOwner?.isNotEmpty ?? false);
  return !m.contains('explor') && m != 'plan' && (m.contains('work') || hasWt)
      ? L10nKey.subagentProfileWorker
      : L10nKey.subagentProfileExplore;
}

/// Maps all [EngineRunStatus] lifecycle states to localized labels.
L10nKey subagentStatusKey(EngineRunStatus status) => switch (status) {
  EngineRunStatus.running ||
  EngineRunStatus.waitingForTasks ||
  EngineRunStatus.backoffWait ||
  EngineRunStatus.sleepPaused => L10nKey.subagentStatusRunning,
  EngineRunStatus.waitingApproval => L10nKey.subagentStatusAwaitingApproval,
  EngineRunStatus.stopped => L10nKey.subagentStatusStopped,
  EngineRunStatus.interrupted ||
  EngineRunStatus.cancelled ||
  EngineRunStatus.incomplete ||
  EngineRunStatus.indeterminateHalt => L10nKey.subagentStatusInterrupted,
  EngineRunStatus.completed => L10nKey.subagentStatusCompleted,
  EngineRunStatus.reviewPending => L10nKey.subagentStatusReviewPending,
  EngineRunStatus.conflictPreserved => L10nKey.subagentStatusConflictPreserved,
  EngineRunStatus.failed => L10nKey.subagentStatusFailed,
};

Color subagentStatusColor(BistreThemeData theme, EngineRunStatus status) =>
    switch (status) {
      EngineRunStatus.running ||
      EngineRunStatus.waitingForTasks ||
      EngineRunStatus.backoffWait ||
      EngineRunStatus.sleepPaused ||
      EngineRunStatus.reviewPending => theme.accentBrass,
      EngineRunStatus.waitingApproval ||
      EngineRunStatus.conflictPreserved => theme.statusWarn,
      EngineRunStatus.completed => theme.statusOk,
      EngineRunStatus.stopped ||
      EngineRunStatus.interrupted ||
      EngineRunStatus.cancelled ||
      EngineRunStatus.incomplete => theme.inkSecondary,
      EngineRunStatus.indeterminateHalt ||
      EngineRunStatus.failed => theme.statusErr,
    };

/// Maps a transcript step row's error flag and status to a localized label.
L10nKey subagentStepStatusKey(bool errorFlag, String status) => errorFlag
    ? L10nKey.subagentStatusFailed
    : switch (status.trim().toLowerCase()) {
        'ok' => L10nKey.subagentStatusCompleted,
        'tool_use' => L10nKey.subagentStatusRunning,
        final raw => switch (EngineRunStatus.tryParse(raw)) {
          final parsed? => subagentStatusKey(parsed),
          null => L10nKey.subagentStatusFailed,
        },
      };

/// Maps a transcript step row's error flag and status to a semantic color.
Color subagentStepStatusColor(BistreThemeData t, bool err, String status) => err
    ? t.statusErr
    : switch (status.trim().toLowerCase()) {
        'ok' => t.statusOk,
        'tool_use' => t.accentBrass,
        final raw => switch (EngineRunStatus.tryParse(raw)) {
          final parsed? => subagentStatusColor(t, parsed),
          null => t.statusErr,
        },
      };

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
  final n =>
    _tryControlKey(n) ??
        switch (EngineRunStatus.tryParse(n)) {
          final parsed? => subagentStatusKey(parsed),
          null => null,
        },
};

/// Maps a subagent stop reason or status to a localized [L10nKey].
L10nKey subagentStopReasonKey(String? raw) =>
    _tryStopReasonKey(raw) ?? L10nKey.subagentStopReasonUnknown;

/// Maps a worktree conflict apply failure message to a localized [L10nKey].
L10nKey subagentConflictApplyFailureKey(String raw) =>
    L10nKey.tryFromKey(raw.trim()) ??
    _tryStopReasonKey(raw) ??
    L10nKey.subagentConflictApplyFailed;

/// Resolves a conflict sheet check status string to localized copy.
String localizeSubagentCheckStatus(BistreLocalizationController l, String raw) {
  final t = raw.trim();
  if (_tryStopReasonKey(t) ?? L10nKey.tryFromKey(t) case final k?)
    return l.t(k);
  return (t.isEmpty || t.startsWith('diag.') || t.contains('_'))
      ? l.t(L10nKey.subagentStopReasonUnknown)
      : t;
}

/// Resolves a caught error's diagnostic key through [L10nKey.tryFromKey].
L10nKey subagentDiagKey(Object error) =>
    L10nKey.tryFromKey(FolioControllerBase.extractDiagKey(error).trim()) ??
    L10nKey.diagInternalError;

String formatSubagentElapsed(EngineAgentRun run, DateTime now) {
  final endMs = run.isActive ? now.millisecondsSinceEpoch : run.updatedAtMs;
  final secs = ((endMs - run.createdAtMs) / 1000).floor();
  if (secs < 1) return '<1s';
  if (secs < 60) return '${secs}s';
  final rem = secs % 60;
  return rem == 0 ? '${secs ~/ 60}m' : '${secs ~/ 60}m ${rem}s';
}

/// Formats an epoch millisecond timestamp using [BistreLocalizationController]'s
/// clock preference (`HH:mm` by default) and ISO date (`YYYY-MM-DD`) when
/// [epochMs] is on a different day than [now].
String formatSubagentClockTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs, {
  DateTime? now,
  bool? use24Hour,
}) {
  if (epochMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final ref = now ?? DateTime.now();
  final clock = l10n.formatClockTime(dt, use24Hour: use24Hour);
  final sameDay =
      dt.year == ref.year && dt.month == ref.month && dt.day == ref.day;
  if (sameDay) return clock;
  final isoDate =
      '${dt.year.toString().padLeft(4, '0')}-'
      '${dt.month.toString().padLeft(2, '0')}-'
      '${dt.day.toString().padLeft(2, '0')}';
  final formatted = '$isoDate $clock';
  return l10n.textDirection == TextDirection.rtl
      ? l10n.isolateLtr(formatted)
      : formatted;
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

String? _normalizeDiffPath(String raw) {
  var p = raw.trim();
  if (p.isEmpty || p == '/dev/null') return null;
  if (p.startsWith('a/') || p.startsWith('b/')) p = p.substring(2);
  return p.isEmpty ? null : p;
}

/// Splits a multi-file unified diff into per-file diff sections keyed by normalized path.
Map<String, String> parseUnifiedDiffSections(String diff) {
  final trimmed = diff.trim();
  if (trimmed.isEmpty) return const <String, String>{};
  final lines = trimmed.split('\n');
  final sections = <String, String>{};
  final buf = <String>[];
  String? curPath;

  void flush() {
    if (buf.isEmpty) return;
    final path = curPath ?? _firstDiffPath(buf);
    if (path != null && path.isNotEmpty) {
      final text = buf.join('\n');
      sections[path] = sections.containsKey(path)
          ? '${sections[path]}\n$text'
          : text;
    }
    buf.clear();
    curPath = null;
  }

  for (var i = 0; i < lines.length; i++) {
    final l = lines[i];
    final isGitStart = l.startsWith('diff --git ');
    final isMinusStart =
        l.startsWith('--- ') &&
        buf.isNotEmpty &&
        !buf.last.startsWith('diff --git ') &&
        !buf.last.startsWith('index ') &&
        !buf.last.startsWith('new file ') &&
        !buf.last.startsWith('deleted file ');
    if ((isGitStart && buf.isNotEmpty) || isMinusStart) flush();
    buf.add(l);
    if (isGitStart) {
      final parts = l.split(' ');
      if (parts.length >= 4) curPath = _normalizeDiffPath(parts[3]);
    } else if (l.startsWith('+++ ')) {
      curPath = _normalizeDiffPath(l.substring(4)) ?? curPath;
    } else if (l.startsWith('--- ') && curPath == null) {
      curPath = _normalizeDiffPath(l.substring(4));
    }
  }
  flush();
  return sections;
}

String? _firstDiffPath(List<String> lines) {
  for (final l in lines) {
    if (l.startsWith('+++ ')) {
      if (_normalizeDiffPath(l.substring(4)) case final p?) return p;
    }
    if (l.startsWith('--- ')) {
      if (_normalizeDiffPath(l.substring(4)) case final p?) return p;
    }
  }
  return null;
}
