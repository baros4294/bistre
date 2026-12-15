import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

/// Section header with title and compact count badge for Studio Overview groups.
class _StudioSectionHeader extends StatelessWidget {
  const _StudioSectionHeader({required this.title, required this.count});

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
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
  }
}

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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _objFocus.requestFocus();
    });
  }

  void _commitEdit() {
    final text = _objCtrl.text.trim();
    if (text.isEmpty) return;
    widget.onSave?.call(text, _editMaxChecks);
    setState(() => _editing = false);
  }

  static L10nKey _statusKey(String status) => switch (status) {
    'checking' => L10nKey.studioGoalStatusVerifying,
    'waiting_tasks' => L10nKey.studioGoalStatusWaitingForTasks,
    'completed' => L10nKey.studioGoalStatusCompleted,
    'stopped' => L10nKey.studioGoalStatusStopped,
    _ => L10nKey.studioGoalStatusActive,
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final g = widget.goal;
    final badgeStatus = switch (g.status) {
      'completed' => WaxSealStatus.ok,
      'checking' || 'waiting_tasks' => WaxSealStatus.warn,
      'stopped' => WaxSealStatus.error,
      _ => WaxSealStatus.neutral,
    };
    final hasDetails =
        g.summary.trim().isNotEmpty || g.verification.trim().isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _StudioSectionHeader(
          title: l10n.t(L10nKey.studioSectionGoals),
          count: 1,
        ),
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
                          semanticsLabel: l10n.t(L10nKey.studioGoalMaxChecks),
                          onPressed: _editMaxChecks > 1
                              ? () => setState(() => _editMaxChecks--)
                              : null,
                        ),
                        Padding(
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 6,
                          ),
                          child: InkText(
                            '$_editMaxChecks',
                            role: InkTextRole.labelStrong,
                          ),
                        ),
                        BistreIconButton(
                          icon: BistreUiIcon.chevronEnd,
                          size: 12,
                          dimension: 24,
                          semanticsLabel: l10n.t(L10nKey.studioGoalMaxChecks),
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
                              child: Semantics(
                                button: true,
                                toggled: _expanded,
                                label: g.objective,
                                child: FocusableActionDetector(
                                  mouseCursor: SystemMouseCursors.click,
                                  shortcuts: const <ShortcutActivator, Intent>{
                                    SingleActivator(LogicalKeyboardKey.enter):
                                        ActivateIntent(),
                                    SingleActivator(LogicalKeyboardKey.space):
                                        ActivateIntent(),
                                  },
                                  actions: <Type, Action<Intent>>{
                                    ActivateIntent:
                                        CallbackAction<ActivateIntent>(
                                          onInvoke: (_) {
                                            setState(
                                              () => _expanded = !_expanded,
                                            );
                                            return null;
                                          },
                                        ),
                                  },
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () =>
                                        setState(() => _expanded = !_expanded),
                                    child: InkText(
                                      g.objective,
                                      role: InkTextRole.bodyCompact,
                                      color: theme.inkPrimary,
                                      maxLines: _expanded ? 6 : 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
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
                  WaxSealBadge(
                    label: l10n.t(_statusKey(g.status)),
                    status: badgeStatus,
                  ),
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
                      color: theme.inkMuted,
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
                    color: theme.inkMuted,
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

class _StudioBackgroundTasksSectionState
    extends State<StudioBackgroundTasksSection> {
  static const int _collapsedVisibleLimit = 3;
  bool _showAll = false;
  final Set<String> _expandedIds = <String>{};

  static L10nKey _statusKey(String status) => switch (status) {
    'running' => L10nKey.studioBgTasksStatusRunning,
    'completed' => L10nKey.studioBgTasksStatusCompleted,
    'killed' => L10nKey.studioBgTasksStatusKilled,
    'timed_out' => L10nKey.studioBgTasksStatusTimedOut,
    _ => L10nKey.studioBgTasksStatusFailed,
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
        _StudioSectionHeader(
          title: l10n.t(L10nKey.studioSectionBgTasks),
          count: tasks.length,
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
    final badgeStatus = switch (task.status) {
      'completed' => WaxSealStatus.ok,
      'failed' || 'timed_out' => WaxSealStatus.error,
      'running' => WaxSealStatus.warn,
      _ => WaxSealStatus.neutral,
    };
    final title = task.label.trim().isNotEmpty ? task.label : task.command;

    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressableArea(
            label: title,
            onPressed: () => setState(() {
              if (!_expandedIds.remove(task.id)) _expandedIds.add(task.id);
            }),
            child: Row(
              children: [
                BistreIcon(
                  BistreUiIcon.terminal,
                  size: 13,
                  color: task.isRunning ? theme.accentBrass : theme.inkMuted,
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
                WaxSealBadge(
                  label: l10n.t(_statusKey(task.status)),
                  status: badgeStatus,
                ),
              ],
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

  static L10nKey _statusKey(String status) => switch (status) {
    'running' => L10nKey.studioRunStatusRunning,
    'waiting_approval' => L10nKey.studioRunStatusWaitingApproval,
    'waiting_for_tasks' => L10nKey.studioRunStatusWaitingForTasks,
    'backoff_wait' => L10nKey.studioRunStatusBackoffWait,
    'sleep_paused' => L10nKey.studioRunStatusSleepPaused,
    'completed' => L10nKey.studioRunStatusCompleted,
    'cancelled' => L10nKey.studioRunStatusCancelled,
    _ => L10nKey.studioRunStatusFailed,
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final subs = widget.subagents;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _StudioSectionHeader(
          title: l10n.t(L10nKey.studioSectionSubagents),
          count: subs.length,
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
    final title = run.partialThinkingBuffer.trim().isNotEmpty
        ? run.partialThinkingBuffer.trim()
        : modeLabel;
    final badgeStatus = switch (run.status) {
      'completed' => WaxSealStatus.ok,
      'failed' || 'indeterminate_halt' => WaxSealStatus.error,
      'waiting_approval' ||
      'waiting_for_tasks' ||
      'backoff_wait' => WaxSealStatus.warn,
      _ => WaxSealStatus.neutral,
    };
    final meta = l10n.joinMeta(<String>[
      l10n.t(L10nKey.studioRunStep, <String, Object?>{
        'step': run.stepIndex + 1,
      }),
      FolioController.formatMicrosUsd(run.costMicros, showSubCent: true),
    ]);

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            BistreIcon(
              BistreUiIcon.server,
              size: 12,
              color: run.isActive ? theme.accentBrass : theme.inkMuted,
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
            WaxSealBadge(
              label: l10n.t(_statusKey(run.status)),
              status: badgeStatus,
            ),
          ],
        ),
        const SizedBox(height: 4),
        InkText(meta, role: InkTextRole.captionMeta, color: theme.inkMuted),
        if (expanded && run.partialTextBuffer.trim().isNotEmpty) ...[
          const SizedBox(height: 6),
          InkText(
            run.partialTextBuffer.trim(),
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
      child: run.partialTextBuffer.trim().isNotEmpty
          ? PressableArea(
              label: title,
              onPressed: () => setState(() {
                if (!_expandedIds.remove(run.id)) _expandedIds.add(run.id);
              }),
              child: body,
            )
          : body,
    );
  }
}
