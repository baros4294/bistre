import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'studio_section_header.dart';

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
  static const int _limit = 3;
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
        for (final t in visible) _buildTaskRow(theme, l10n, t),
        if (tasks.length > _limit)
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
      ],
      spacing: 6,
      max: true,
    );
  }

  Widget _buildTaskRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineBackgroundTask task,
  ) {
    final expanded = _expandedIds.contains(task.id);
    final (statusKey, badgeStatus) = _taskStatusMeta(task.status);
    final title = task.label.trim().isNotEmpty ? task.label : task.command;

    return FolioSurface(
      tone: FolioTone.elevated,
      boxShadow: theme.cardShadow,
      padding: BistreSpacing.steb(10, 8, 8, 8),
      child: bistreColumn(
        [
          PressableArea(
            label: '$title, ${l10n.t(statusKey)}',
            expanded: expanded,
            onPressed: () => setState(() {
              if (!_expandedIds.remove(task.id)) _expandedIds.add(task.id);
            }),
            child: bistreRow(
              [
                BistreUiIcon.terminal.glyph(
                  13,
                  task.isRunning ? theme.accentBrass : theme.inkMuted,
                ),
                InkText.compact(
                  title,
                  color: theme.inkPrimary,
                  maxLines: expanded ? 3 : 1,
                  overflow: TextOverflow.ellipsis,
                ).exp,
                WaxSealBadge(label: l10n.t(statusKey), status: badgeStatus),
              ],
              spacing: 8,
              max: true,
            ),
          ),
          if (task.isDaemon || task.isRunning)
            bistreRow([
              if (task.isDaemon)
                WaxSealBadge(label: l10n.t(L10nKey.studioBgTasksDaemonBadge)),
              const Spacer(),
              if (task.isRunning)
                EngravedButton(
                  label: l10n.t(L10nKey.studioBgTasksStop),
                  compact: true,
                  onPressed: () => unawaited(widget.onKillTask(task.id)),
                ),
            ], max: true),
          if (expanded) ...[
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
        ],
        spacing: 6,
        max: true,
      ),
    );
  }
}
