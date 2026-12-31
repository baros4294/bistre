import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/bistre_modal_dialog.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'studio_section_header.dart';
import 'studio_telemetry_widgets.dart';

/// Live and completed background shell tasks rendered as hairline-separated rows
/// with smooth disclosure for command and output tail plus inline Stop action.
class StudioBackgroundTasksSection extends StatefulWidget {
  const StudioBackgroundTasksSection({
    super.key,
    required this.tasks,
    required this.onKillTask,
    this.onLoadTaskOutput,
    this.onCopyText,
    this.reduceMotionOverride = false,
  });

  final List<EngineBackgroundTask> tasks;
  final Future<void> Function(String taskId) onKillTask;
  final Future<EngineBackgroundTask?> Function(String taskId)? onLoadTaskOutput;
  final void Function(String text)? onCopyText;
  final bool reduceMotionOverride;

  @override
  State<StudioBackgroundTasksSection> createState() =>
      _StudioBackgroundTasksSectionState();
}

class _StudioBackgroundTasksSectionState
    extends State<StudioBackgroundTasksSection> {
  static const int _limit = 3;
  bool _showAll = false;
  final Set<String> _expandedIds = <String>{};

  static (L10nKey, BistreStatusShape, Color) _taskStatusMeta(
    BistreThemeData theme,
    String status,
  ) => switch (status) {
    'running' => (
      L10nKey.studioBgTasksStatusRunning,
      BistreStatusShape.ring,
      theme.accentBrass,
    ),
    'completed' => (
      L10nKey.studioBgTasksStatusCompleted,
      BistreStatusShape.filledCheck,
      theme.statusOk,
    ),
    'killed' => (
      L10nKey.studioBgTasksStatusKilled,
      BistreStatusShape.dash,
      theme.inkMuted,
    ),
    'timed_out' => (
      L10nKey.studioBgTasksStatusTimedOut,
      BistreStatusShape.triangle,
      theme.statusErr,
    ),
    'failed' => (
      L10nKey.studioBgTasksStatusFailed,
      BistreStatusShape.triangle,
      theme.statusErr,
    ),
    _ => (
      L10nKey.studioBgTasksStatusFailed,
      BistreStatusShape.dash,
      theme.inkMuted,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tasks = widget.tasks;
    final visible = _showAll || tasks.length <= _limit
        ? tasks
        : tasks.sublist(0, _limit);
    return bistreColumn(
      [
        studioSectionHeader(
          theme,
          l10n.t(L10nKey.studioSectionBgTasks),
          tasks.length,
        ),
        bistreColumn([
          for (var i = 0; i < visible.length; i++) ...[
            if (i > 0) const FolioDivider(),
            _buildTaskRow(theme, l10n, visible[i]),
          ],
        ], max: true),
        if (tasks.length > _limit)
          BistreSpacing.only(t: 4).pad(
            EngravedButton(
              label: l10n.t(
                _showAll
                    ? L10nKey.studioBgTasksShowLess
                    : L10nKey.studioBgTasksSeeAll,
              ),
              compact: true,
              expanded: _showAll,
              onPressed: () => setState(() => _showAll = !_showAll),
            ).align(AlignmentDirectional.centerStart),
          ),
      ],
      spacing: 6,
      max: true,
    );
  }

  static bool _hasFullLog(EngineBackgroundTask task) =>
      (task.outputOverflowPath?.trim().isNotEmpty ?? false) ||
      '\n'.allMatches(task.outputTail.trim()).length >= 10;

  void _openFullLog(EngineBackgroundTask task) {
    final loader = widget.onLoadTaskOutput;
    if (loader == null) return;
    unawaited(
      pushBistreModal(
        context,
        (onClose) => _BackgroundTaskLogDrawer(
          task: task,
          onLoadTaskOutput: loader,
          onCopyText: widget.onCopyText,
          onClose: onClose,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
        reduceMotionOverride: widget.reduceMotionOverride,
      ),
    );
  }

  Widget _buildTaskRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineBackgroundTask task,
  ) {
    final expanded = _expandedIds.contains(task.id);
    final (statusKey, statusShape, statusColor) = _taskStatusMeta(
      theme,
      task.status,
    );
    final statusText = l10n.t(statusKey);
    final title = task.label.trim().isNotEmpty ? task.label : task.command;
    final elapsed =
        task.finishedAtMs != null && task.finishedAtMs! > task.startedAtMs
        ? formatStudioDurationMs(l10n, task.finishedAtMs! - task.startedAtMs)
        : '';
    final statusMeta = l10n.joinMeta(<String>[
      statusText,
      if (task.isDaemon) l10n.t(L10nKey.studioBgTasksDaemonBadge),
    ]);
    final clock = formatStudioClockTime(
      context,
      l10n,
      task.finishedAtMs ?? task.startedAtMs,
    );
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return bistreColumn([
      bistreRow(
        [
          BistreInteractive(
            semanticsLabel: '$title, $statusText',
            expanded: expanded,
            selected: expanded,
            onTap: () => setState(() {
              if (!_expandedIds.remove(task.id)) _expandedIds.add(task.id);
            }),
            builder: (_, hovered, _) => bistrePanel(
              hovered ? theme.hoverTint : null,
              radius: BistreRadius.control,
              padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 4, 7),
              child: bistreColumn(
                [
                  bistreRow(
                    [
                      BistreStatusMark(
                        shape: statusShape,
                        color: statusColor,
                        size: 9,
                      ),
                      InkText.compact(
                        title,
                        color: theme.inkPrimary,
                        maxLines: expanded ? 3 : 1,
                        overflow: TextOverflow.ellipsis,
                      ).exp,
                      VSyncDisclosureChevron(
                        open: expanded,
                        size: 16,
                        color: expanded ? theme.inkSecondary : theme.inkMuted,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                    ],
                    spacing: 8,
                    max: true,
                  ),
                  BistreSpacing.only(s: 17).pad(
                    bistreWrap(
                      [
                        InkText.caption(
                          statusMeta,
                          color: task.isRunning ? statusColor : theme.inkMuted,
                          singleLine: true,
                        ),
                        if (elapsed.isNotEmpty)
                          StudioLtrMetricText(
                            elapsed,
                            color: theme.inkSecondary,
                            textAlign: TextAlign.end,
                          ),
                        if (task.exitCode != null)
                          StudioLtrMetricText(
                            'exit ${task.exitCode}',
                            color: theme.inkMuted,
                            textAlign: TextAlign.end,
                          ),
                        if (clock.isNotEmpty)
                          StudioLtrMetricText(
                            clock,
                            color: theme.inkMuted,
                            textAlign: TextAlign.end,
                          ),
                      ],
                      spacing: 8,
                      runSpacing: 2,
                      center: true,
                    ),
                  ),
                ],
                spacing: 2,
                start: true,
              ),
            ),
          ).exp,
          if (task.isRunning)
            EngravedButton(
              label: l10n.t(L10nKey.studioBgTasksStop),
              compact: true,
              destructive: true,
              onPressed: () => unawaited(widget.onKillTask(task.id)),
            ),
        ],
        spacing: 8,
        max: true,
      ),
      DisclosureReveal(
        open: expanded,
        reduceMotionOverride: widget.reduceMotionOverride,
        child: BistreSpacing.steb(17, 2, 4, 10).pad(
          bistreColumn(
            [
              InkText(
                task.command,
                role: InkTextRole.codeBlock,
                color: theme.inkMuted,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textDirection: TextDirection.ltr,
              ),
              if (task.outputTail.trim().isNotEmpty)
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.codeCardSurface,
                    borderRadius: BistreRadius.chip,
                    border: Border.all(color: hairline),
                  ),
                  child: ScrollEdgeFade.singleChild(
                    fadeColor: theme.codeCardSurface,
                    padding: const EdgeInsetsDirectional.all(8),
                    child: InkText(
                      task.outputTail.trim(),
                      role: InkTextRole.codeBlock,
                      color: theme.inkSecondary,
                      maxLines: 10,
                      overflow: TextOverflow.ellipsis,
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ).constrain(maxHeight: 160),
              if (widget.onLoadTaskOutput != null && _hasFullLog(task))
                EngravedButton(
                  key: ValueKey<String>('studio_bg_task_full_log_${task.id}'),
                  label: l10n.t(L10nKey.studioBgTasksFullLog),
                  compact: true,
                  icon: BistreUiIcon.code,
                  onPressed: () => _openFullLog(task),
                ).align(AlignmentDirectional.centerStart),
            ],
            spacing: 6,
            start: true,
          ),
        ),
      ),
    ], max: true);
  }
}

class _BackgroundTaskLogDrawer extends StatefulWidget {
  const _BackgroundTaskLogDrawer({
    required this.task,
    required this.onLoadTaskOutput,
    required this.onClose,
    this.onCopyText,
    this.reduceMotionOverride = false,
  });

  final EngineBackgroundTask task;
  final Future<EngineBackgroundTask?> Function(String taskId) onLoadTaskOutput;
  final void Function(String text)? onCopyText;
  final VoidCallback onClose;
  final bool reduceMotionOverride;

  @override
  State<_BackgroundTaskLogDrawer> createState() =>
      _BackgroundTaskLogDrawerState();
}

class _BackgroundTaskLogDrawerState extends State<_BackgroundTaskLogDrawer> {
  EngineBackgroundTask? _loaded;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    EngineBackgroundTask? result;
    try {
      result = await widget.onLoadTaskOutput(widget.task.id);
    } finally {
      if (mounted) {
        setState(() {
          _loaded = result;
          _loading = false;
        });
      }
    }
  }

  String get _logText =>
      (_loaded?.outputTail ?? widget.task.outputTail).trimRight();

  void _copy() {
    final text = _logText;
    if (text.isEmpty) return;
    if (widget.onCopyText case final copy?) {
      copy(text);
    } else {
      unawaited(Clipboard.setData(ClipboardData(text: text)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = widget.task.label.trim().isNotEmpty
        ? widget.task.label
        : l10n.t(L10nKey.studioBgTasksFullLogTitle);
    final logText = _logText;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return BistreModalDialog(
      key: const Key('studio_bg_task_log_drawer'),
      title: title,
      subtitle: widget.task.command,
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      maxWidth: 680,
      maxHeight: 560,
      showDivider: true,
      reduceMotionOverride: widget.reduceMotionOverride,
      debugLabel: 'studio_bg_task_log',
      footer: EngravedButton(
        key: const Key('studio_bg_task_log_copy_btn'),
        label: l10n.t(L10nKey.chatCodeCopy),
        compact: true,
        icon: BistreUiIcon.copy,
        onPressed: _loading || logText.isEmpty ? null : _copy,
      ).align(AlignmentDirectional.centerEnd),
      child: _loading
          ? BistreSpacing.symV(16).pad(
              InkText.caption(
                l10n.t(L10nKey.studioBgTasksFullLogLoading),
                color: theme.inkMuted,
              ),
            )
          : logText.isEmpty
          ? BistreSpacing.symV(16).pad(
              InkText.caption(
                l10n.t(L10nKey.studioBgTasksFullLogEmpty),
                color: theme.inkMuted,
              ),
            )
          : DecoratedBox(
              decoration: BoxDecoration(
                color: theme.codeCardSurface,
                borderRadius: BistreRadius.chip,
                border: Border.all(color: hairline),
              ),
              child: ScrollEdgeFade.singleChild(
                fadeColor: theme.codeCardSurface,
                padding: const EdgeInsetsDirectional.all(10),
                child: InkText(
                  logText,
                  key: const Key('studio_bg_task_log_content'),
                  role: InkTextRole.codeBlock,
                  color: theme.inkSecondary,
                  textDirection: TextDirection.ltr,
                ),
              ),
            ).constrain(maxHeight: 380),
    );
  }
}
