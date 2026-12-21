import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/layout/formatters.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';

/// Shared status label key and badge tone for thread goals.
(L10nKey, WaxSealStatus) studioGoalStatusMeta(String status) =>
    switch (status) {
      'checking' => (L10nKey.studioGoalStatusVerifying, WaxSealStatus.warn),
      'waiting_tasks' => (
        L10nKey.studioGoalStatusWaitingForTasks,
        WaxSealStatus.warn,
      ),
      'completed' => (L10nKey.studioGoalStatusCompleted, WaxSealStatus.ok),
      'stopped' => (L10nKey.studioGoalStatusStopped, WaxSealStatus.error),
      _ => (L10nKey.studioGoalStatusActive, WaxSealStatus.neutral),
    };

/// Section header with title and compact count badge for Studio Overview groups.
Widget _studioSectionHeader(BistreThemeData theme, String title, int count) =>
    Row(
      children: [
        InkText(title, role: InkTextRole.captionMeta, color: theme.inkMuted),
        const SizedBox(width: 6),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgCanvas,
            borderRadius: BistreRadius.full,
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 6,
              vertical: 1,
            ),
            child: InkText(
              '$count',
              role: InkTextRole.captionMeta,
              color: theme.inkSecondary,
            ),
          ),
        ),
      ],
    );

/// First-class `/goal` card shown in Studio Overview with inline objective and check-cap editing.
class StudioGoalSection extends StatefulWidget {
  const StudioGoalSection({
    super.key,
    required this.goal,
    required this.onClear,
    this.onSave,
  });

  final EngineThreadGoal goal;
  final VoidCallback onClear;
  final void Function(String objective, int maxChecks)? onSave;

  @override
  State<StudioGoalSection> createState() => _StudioGoalSectionState();
}

class _StudioGoalSectionState extends State<StudioGoalSection> {
  bool _expanded = false;
  bool _editing = false;
  late int _editMaxChecks = widget.goal.maxChecks.clamp(1, 10);
  final TextEditingController _objCtrl = TextEditingController();
  final FocusNode _objFocus = FocusNode();

  @override
  void dispose() {
    _objCtrl.dispose();
    _objFocus.dispose();
    super.dispose();
  }

  void _startEdit() {
    _objCtrl.text = widget.goal.objective;
    _editMaxChecks = widget.goal.maxChecks.clamp(1, 10);
    setState(() => _editing = true);
    restoreFocusNextFrame(_objFocus);
  }

  void _commitEdit() {
    final text = _objCtrl.text.trim();
    if (text.isEmpty) return;
    widget.onSave?.call(text, _editMaxChecks);
    setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final g = widget.goal;
    final (statusKey, badgeStatus) = studioGoalStatusMeta(g.status);
    final hasDetails =
        g.summary.trim().isNotEmpty || g.verification.trim().isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _studioSectionHeader(theme, l10n.t(L10nKey.studioSectionGoals), 1),
        const SizedBox(height: 6),
        FolioSurface(
          tone: FolioTone.elevated,
          padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_editing) ...[
                QuillInput(
                  controller: _objCtrl,
                  focusNode: _objFocus,
                  placeholder: l10n.t(L10nKey.studioSectionGoals),
                  semanticsLabel: l10n.t(L10nKey.studioSectionGoals),
                  minLines: 2,
                  maxLines: 4,
                  onSubmitted: _commitEdit,
                ),
                const SizedBox(height: 6),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkText(
                          l10n.t(L10nKey.studioGoalMaxChecks),
                          role: InkTextRole.captionMeta,
                          color: theme.inkSecondary,
                        ),
                        const SizedBox(width: 6),
                        BistreIconButton(
                          icon: BistreUiIcon.chevronStart,
                          size: 12,
                          dimension: 24,
                          semanticsLabel: l10n.t(
                            L10nKey.studioGoalDecreaseMaxChecks,
                          ),
                          onPressed: _editMaxChecks > 1
                              ? () => setState(() => _editMaxChecks--)
                              : null,
                        ),
                        const SizedBox(width: 6),
                        InkText(
                          '$_editMaxChecks',
                          role: InkTextRole.labelStrong,
                        ),
                        const SizedBox(width: 6),
                        BistreIconButton(
                          icon: BistreUiIcon.chevronEnd,
                          size: 12,
                          dimension: 24,
                          semanticsLabel: l10n.t(
                            L10nKey.studioGoalIncreaseMaxChecks,
                          ),
                          onPressed: _editMaxChecks < 10
                              ? () => setState(() => _editMaxChecks++)
                              : null,
                        ),
                      ],
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        EngravedButton(
                          label: l10n.t(L10nKey.threadCancel),
                          compact: true,
                          onPressed: () => setState(() => _editing = false),
                        ),
                        const SizedBox(width: 6),
                        EngravedButton(
                          label: l10n.t(L10nKey.threadSave),
                          primary: true,
                          compact: true,
                          onPressed: _commitEdit,
                        ),
                      ],
                    ),
                  ],
                ),
              ] else
                Row(
                  children: [
                    BistreIcon(
                      g.completed ? BistreUiIcon.check : BistreUiIcon.think,
                      size: 13,
                      color: g.completed ? theme.statusOk : theme.accentBrass,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: hasDetails
                          ? TapTargetExpander(
                              minSize: minTapTarget,
                              child: BistreInteractive(
                                semanticsLabel: g.objective,
                                expanded: _expanded,
                                pressScale: 1.0,
                                onTap: () =>
                                    setState(() => _expanded = !_expanded),
                                builder: (_, _, _) => InkText(
                                  g.objective,
                                  role: InkTextRole.bodyCompact,
                                  color: theme.inkPrimary,
                                  maxLines: _expanded ? 6 : 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                          : InkText(
                              g.objective,
                              role: InkTextRole.bodyCompact,
                              color: theme.inkPrimary,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                    ),
                    if (widget.onSave != null) ...[
                      const SizedBox(width: 2),
                      BistreIconButton(
                        icon: BistreUiIcon.edit,
                        size: 12,
                        dimension: 24,
                        semanticsLabel: l10n.t(L10nKey.studioGoalEditObjective),
                        onPressed: _startEdit,
                      ),
                    ],
                    const SizedBox(width: 2),
                    BistreIconButton(
                      icon: BistreUiIcon.close,
                      size: 12,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.composerGoalClear),
                      onPressed: widget.onClear,
                    ),
                  ],
                ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  WaxSealBadge(label: l10n.t(statusKey), status: badgeStatus),
                  if (g.checkCount > 0)
                    InkText(
                      l10n.t(
                        L10nKey.studioGoalChecksProgress,
                        <String, Object?>{
                          'used': g.checkCount,
                          'max': g.maxChecks,
                        },
                      ),
                      role: InkTextRole.captionMeta,
                    ),
                ],
              ),
              if (hasDetails && (_expanded || g.completed)) ...[
                const SizedBox(height: 6),
                if (g.summary.trim().isNotEmpty)
                  InkText(
                    g.summary,
                    role: InkTextRole.captionMeta,
                    color: theme.inkSecondary,
                    maxLines: _expanded ? 12 : 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (g.verification.trim().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  InkText(
                    g.verification,
                    role: InkTextRole.captionMeta,
                    maxLines: _expanded ? 12 : 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Live and completed background shell tasks with expandable output tail and Stop action.
class StudioBackgroundTasksSection extends StatefulWidget {
  const StudioBackgroundTasksSection({
    super.key,
    required this.tasks,
    required this.onKillTask,
  });

  final List<EngineBackgroundTask> tasks;
  final Future<void> Function(String taskId) onKillTask;

  @override
  State<StudioBackgroundTasksSection> createState() =>
      _StudioBackgroundTasksSectionState();
}

Widget _studioItemHeaderRow(
  BistreThemeData theme, {
  required BistreUiIcon icon,
  required bool active,
  required String title,
  required bool expanded,
  required String badgeLabel,
  required WaxSealStatus badgeStatus,
}) => Row(
  children: [
    BistreIcon(
      icon,
      size: 13,
      color: active ? theme.accentBrass : theme.inkMuted,
    ),
    const SizedBox(width: 8),
    Expanded(
      child: InkText(
        title,
        role: InkTextRole.bodyCompact,
        color: theme.inkPrimary,
        maxLines: expanded ? 3 : 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    const SizedBox(width: 6),
    WaxSealBadge(label: badgeLabel, status: badgeStatus),
  ],
);

class _StudioBackgroundTasksSectionState
    extends State<StudioBackgroundTasksSection> {
  static const int _collapsedVisibleLimit = 3;
  bool _showAll = false;
  final Set<String> _expandedIds = <String>{};

  static (L10nKey, WaxSealStatus) _taskStatusMeta(String status) =>
      switch (status) {
        'running' => (L10nKey.studioBgTasksStatusRunning, WaxSealStatus.warn),
        'completed' => (L10nKey.studioBgTasksStatusCompleted, WaxSealStatus.ok),
        'killed' => (L10nKey.studioBgTasksStatusKilled, WaxSealStatus.neutral),
        'timed_out' => (
          L10nKey.studioBgTasksStatusTimedOut,
          WaxSealStatus.error,
        ),
        'failed' => (L10nKey.studioBgTasksStatusFailed, WaxSealStatus.error),
        _ => (L10nKey.studioBgTasksStatusFailed, WaxSealStatus.neutral),
      };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tasks = widget.tasks;
    final visible = _showAll || tasks.length <= _collapsedVisibleLimit
        ? tasks
        : tasks.sublist(0, _collapsedVisibleLimit);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _studioSectionHeader(
          theme,
          l10n.t(L10nKey.studioSectionBgTasks),
          tasks.length,
        ),
        const SizedBox(height: 6),
        for (var i = 0; i < visible.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          _buildTaskRow(context, theme, l10n, visible[i]),
        ],
        if (tasks.length > _collapsedVisibleLimit) ...[
          const SizedBox(height: 6),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: EngravedButton(
              label: l10n.t(
                _showAll
                    ? L10nKey.studioBgTasksShowLess
                    : L10nKey.studioBgTasksSeeAll,
              ),
              compact: true,
              onPressed: () => setState(() => _showAll = !_showAll),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildTaskRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineBackgroundTask task,
  ) {
    final expanded = _expandedIds.contains(task.id);
    final (statusKey, badgeStatus) = _taskStatusMeta(task.status);
    final title = task.label.trim().isNotEmpty ? task.label : task.command;

    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressableArea(
            label: title,
            expanded: expanded,
            onPressed: () => setState(() {
              if (!_expandedIds.remove(task.id)) _expandedIds.add(task.id);
            }),
            child: _studioItemHeaderRow(
              theme,
              icon: BistreUiIcon.terminal,
              active: task.isRunning,
              title: title,
              expanded: expanded,
              badgeLabel: l10n.t(statusKey),
              badgeStatus: badgeStatus,
            ),
          ),
          if (task.isDaemon || task.isRunning) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                if (task.isDaemon)
                  WaxSealBadge(label: l10n.t(L10nKey.studioBgTasksDaemonBadge)),
                const Spacer(),
                if (task.isRunning)
                  EngravedButton(
                    label: l10n.t(L10nKey.studioBgTasksStop),
                    compact: true,
                    onPressed: () => unawaited(widget.onKillTask(task.id)),
                  ),
              ],
            ),
          ],
          if (expanded) ...[
            const SizedBox(height: 6),
            InkText(
              task.command,
              role: InkTextRole.codeBlock,
              color: theme.inkMuted,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
            if (task.outputTail.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.bgCanvas,
                  borderRadius: BistreRadius.chip,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.all(8),
                  child: InkText(
                    task.outputTail.trim(),
                    role: InkTextRole.codeBlock,
                    color: theme.inkSecondary,
                    maxLines: 10,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// Child helper subagents spawned via `agent_delegate`, shown separately from top-level runs.
class StudioSubagentsSection extends StatefulWidget {
  const StudioSubagentsSection({super.key, required this.subagents});

  final List<EngineAgentRun> subagents;

  @override
  State<StudioSubagentsSection> createState() => _StudioSubagentsSectionState();
}

class _StudioSubagentsSectionState extends State<StudioSubagentsSection> {
  final Set<String> _expandedIds = <String>{};

  static (L10nKey, WaxSealStatus) _runStatusMeta(
    String status,
  ) => switch (status) {
    'running' => (L10nKey.studioRunStatusRunning, WaxSealStatus.neutral),
    'waiting_approval' => (
      L10nKey.studioRunStatusWaitingApproval,
      WaxSealStatus.warn,
    ),
    'waiting_for_tasks' => (
      L10nKey.studioRunStatusWaitingForTasks,
      WaxSealStatus.warn,
    ),
    'backoff_wait' => (L10nKey.studioRunStatusBackoffWait, WaxSealStatus.warn),
    'sleep_paused' => (
      L10nKey.studioRunStatusSleepPaused,
      WaxSealStatus.neutral,
    ),
    'completed' => (L10nKey.studioRunStatusCompleted, WaxSealStatus.ok),
    'cancelled' => (L10nKey.studioRunStatusCancelled, WaxSealStatus.neutral),
    _ => (L10nKey.studioRunStatusFailed, WaxSealStatus.error),
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final subs = widget.subagents;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _studioSectionHeader(
          theme,
          l10n.t(L10nKey.studioSectionSubagents),
          subs.length,
        ),
        const SizedBox(height: 6),
        for (var i = 0; i < subs.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          _buildSubagentRow(theme, l10n, subs[i]),
        ],
      ],
    );
  }

  Widget _buildSubagentRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final expanded = _expandedIds.contains(run.id);
    final modeLabel = switch (run.mode) {
      'act' || 'chat' || 'code' || 'build' => l10n.t(L10nKey.modeAct),
      'plan' => l10n.t(L10nKey.modePlan),
      _ => l10n.t(L10nKey.studioSectionSubagents),
    };
    final thinking = run.partialThinkingBuffer.trim();
    final preview = run.partialTextBuffer.trim();
    final title = thinking.isNotEmpty ? thinking : modeLabel;
    final (statusKey, badgeStatus) = _runStatusMeta(run.status);
    final meta = l10n.joinMeta(<String>[
      l10n.t(L10nKey.studioRunStep, {'step': run.stepIndex + 1}),
      formatMicrosUsd(
        run.costMicros,
        showSubCent: true,
        isolateLtr: l10n.textDirection == TextDirection.rtl,
      ),
    ]);

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _studioItemHeaderRow(
          theme,
          icon: BistreUiIcon.server,
          active: run.isActive,
          title: title,
          expanded: expanded,
          badgeLabel: l10n.t(statusKey),
          badgeStatus: badgeStatus,
        ),
        const SizedBox(height: 4),
        InkText(meta, role: InkTextRole.captionMeta, color: theme.inkMuted),
        if (expanded && preview.isNotEmpty) ...[
          const SizedBox(height: 6),
          InkText(
            preview,
            role: InkTextRole.captionMeta,
            color: theme.inkSecondary,
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );

    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
      child: preview.isNotEmpty
          ? PressableArea(
              label: title,
              expanded: expanded,
              onPressed: () => setState(() {
                if (!_expandedIds.remove(run.id)) _expandedIds.add(run.id);
              }),
              child: body,
            )
          : body,
    );
  }
}
