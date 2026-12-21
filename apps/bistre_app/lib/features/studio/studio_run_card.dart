import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

/// Maps an agent run's mode string to its localized label key, or null for unknown modes.
L10nKey? runModeKey(String mode) => switch (mode) {
  'act' || 'chat' || 'code' || 'build' => L10nKey.modeAct,
  'plan' => L10nKey.modePlan,
  _ => null,
};

/// Maps an agent run's status string to its localized label key.
L10nKey runStatusKey(String status) => switch (status) {
  'running' => L10nKey.studioRunStatusRunning,
  'waiting_approval' => L10nKey.studioRunStatusWaitingApproval,
  'waiting_for_tasks' => L10nKey.studioRunStatusWaitingForTasks,
  'backoff_wait' => L10nKey.studioRunStatusBackoffWait,
  'sleep_paused' => L10nKey.studioRunStatusSleepPaused,
  'indeterminate_halt' => L10nKey.studioRunStatusIndeterminateHalt,
  'completed' => L10nKey.studioRunStatusCompleted,
  'cancelled' => L10nKey.studioRunStatusCancelled,
  _ => L10nKey.studioRunStatusFailed,
};

/// Maps an agent run's status string to its [WaxSealStatus] tone.
WaxSealStatus runStatusBadge(String status) => switch (status) {
  'waiting_approval' ||
  'waiting_for_tasks' ||
  'backoff_wait' => WaxSealStatus.warn,
  'completed' => WaxSealStatus.ok,
  'indeterminate_halt' || 'failed' => WaxSealStatus.error,
  _ => WaxSealStatus.neutral,
};

/// Card representing one agent run inside the Studio `RunsDockPanel`, with resolve/retry
/// actions when a run halted indeterminately.
class StudioRunCard extends StatelessWidget {
  const StudioRunCard({super.key, required this.run, required this.controller});

  final EngineAgentRun run;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    final thread = controller.threads
        .where((t) => t.id == run.threadId)
        .firstOrNull;
    final runTitle = thread == null || thread.title.trim().isEmpty
        ? l10n.t(L10nKey.shellThreadDefaultTitle)
        : thread.title;
    final modeKey = runModeKey(run.mode);
    final meta = l10n.joinMeta(<String>[
      if (modeKey != null) l10n.t(modeKey),
      l10n.t(L10nKey.studioRunStep, <String, Object?>{
        'step': run.stepIndex + 1,
      }),
      formatMicrosUsd(
        run.costMicros,
        showSubCent: true,
        isolateLtr: l10n.textDirection == TextDirection.rtl,
      ),
    ]);
    return FolioSurface(
      tone: FolioTone.elevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  runTitle,
                  role: InkTextRole.labelStrong,
                  color: theme.inkPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              WaxSealBadge(
                label: l10n.t(runStatusKey(run.status)),
                status: runStatusBadge(run.status),
              ),
            ],
          ),
          const SizedBox(height: 4),
          InkText(meta, role: InkTextRole.captionMeta, color: theme.inkMuted),
          if (run.status == 'indeterminate_halt')
            _buildIndeterminateActions(theme, l10n),
        ],
      ),
    );
  }

  Widget _buildIndeterminateActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 8),
      InkText(
        l10n.t(L10nKey.diagRunIndeterminateHalt),
        role: InkTextRole.captionMeta,
        color: theme.statusErr,
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: EngravedButton(
              label: l10n.t(L10nKey.studioConfirmCompleted),
              compact: true,
              onPressed: () => unawaited(
                controller.resolveIndeterminateRun(
                  run.id,
                  confirmCompleted: true,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: EngravedButton(
              label: l10n.t(L10nKey.studioRetryStep),
              primary: true,
              compact: true,
              onPressed: () => unawaited(
                controller.resolveIndeterminateRun(
                  run.id,
                  confirmCompleted: false,
                ),
              ),
            ),
          ),
        ],
      ),
    ],
  );
}
