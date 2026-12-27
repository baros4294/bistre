import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'studio_section_header.dart';

/// Live and completed background shell tasks rendered as hairline-separated editorial rows
/// with smooth disclosure for command and output tail plus inline Stop action.
class StudioBackgroundTasksSection extends StatefulWidget {
  const StudioBackgroundTasksSection({
    super.key,
    required this.tasks,
    required this.onKillTask,
    this.reduceMotionOverride = false,
  });

  final List<EngineBackgroundTask> tasks;
  final Future<void> Function(String taskId) onKillTask;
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
      spacing: 4,
      max: true,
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
    final meta = l10n.joinMeta(<String>[
      statusText,
      if (task.isDaemon) l10n.t(L10nKey.studioBgTasksDaemonBadge),
    ]);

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
              padding: BistreSpacing.xy(4, 9),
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
                        size: 11,
                        color: theme.inkMuted,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                    ],
                    spacing: 8,
                    max: true,
                  ),
                  BistreSpacing.only(s: 17).pad(
                    InkText.caption(
                      meta,
                      color: task.isRunning ? statusColor : theme.inkMuted,
                      singleLine: true,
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
        child: BistreSpacing.steb(17, 0, 4, 10).pad(
          bistreColumn(
            [
              InkText(
                task.command,
                role: InkTextRole.codeBlock,
                color: theme.inkMuted,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              if (task.outputTail.trim().isNotEmpty)
                bistrePanel(
                  theme.codeCardSurface,
                  radius: BistreRadius.control,
                  border: theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline,
                  child: const EdgeInsetsDirectional.all(8).pad(
                    InkText(
                      task.outputTail.trim(),
                      role: InkTextRole.codeBlock,
                      color: theme.inkSecondary,
                      maxLines: 10,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
            ],
            spacing: 6,
            start: true,
          ),
        ),
      ),
    ], max: true);
  }
}
