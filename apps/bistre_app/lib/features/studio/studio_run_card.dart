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

/// Localized status label and badge tone for an agent run status code.
(L10nKey, WaxSealStatus) runStatusPresentation(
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
  'sleep_paused' => (L10nKey.studioRunStatusSleepPaused, WaxSealStatus.neutral),
  'indeterminate_halt' => (
    L10nKey.studioRunStatusIndeterminateHalt,
    WaxSealStatus.error,
  ),
  'completed' => (L10nKey.studioRunStatusCompleted, WaxSealStatus.ok),
  'cancelled' => (L10nKey.studioRunStatusCancelled, WaxSealStatus.neutral),
  _ => (L10nKey.studioRunStatusFailed, WaxSealStatus.error),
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
    final (statusKey, statusBadge) = runStatusPresentation(run.status);

    final thread = controller.threads
        .where((t) => t.id == run.threadId)
        .firstOrNull;
    final runTitle = thread == null || thread.title.trim().isEmpty
        ? l10n.t(L10nKey.shellThreadDefaultTitle)
        : thread.title;
    final modeKey = runModeKey(run.mode);
    final meta = l10n.joinMeta(<String>[
      if (modeKey != null) l10n.t(modeKey),
      l10n.t(L10nKey.studioRunStep, {'step': run.stepIndex + 1}),
      formatLocalizedUsd(l10n, run.costMicros),
    ]);
    return FolioSurface(
      tone: FolioTone.elevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Row(
            children: [
              InkText.label(
                runTitle,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              WaxSealBadge(label: l10n.t(statusKey), status: statusBadge),
            ],
          ),
          InkText.caption(meta, color: theme.inkMuted),
          if (run.status == 'indeterminate_halt')
            _buildIndeterminateActions(theme, l10n),
        ],
      ),
    );
  }

  Widget _buildIndeterminateActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    Widget btn(L10nKey k, bool confirm) => EngravedButton(
      label: l10n.t(k),
      primary: !confirm,
      compact: true,
      onPressed: () => unawaited(
        controller.resolveIndeterminateRun(run.id, confirmCompleted: confirm),
      ),
    ).exp;
    return BistreSpacing.only(t: 4).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          InkText.caption(
            l10n.t(L10nKey.diagRunIndeterminateHalt),
            color: theme.statusErr,
          ),
          Row(
            spacing: 6,
            children: [
              btn(L10nKey.studioConfirmCompleted, true),
              btn(L10nKey.studioRetryStep, false),
            ],
          ),
        ],
      ),
    );
  }
}
