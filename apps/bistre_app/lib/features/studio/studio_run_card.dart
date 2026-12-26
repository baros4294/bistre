import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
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
Widget buildStudioRunCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller,
) {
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
  Widget btn(L10nKey k, bool confirm) => EngravedButton(
    label: l10n.t(k),
    primary: !confirm,
    compact: true,
    onPressed: () => unawaited(
      controller.agentRunController.resolveIndeterminateRun(
        run.id,
        confirmCompleted: confirm,
      ),
    ),
  ).exp;
  final canOpen = run.threadId.isNotEmpty;
  final card = FolioSurface(
    tone: FolioTone.elevated,
    borderRadius: BistreRadius.r12,
    boxShadow: theme.cardShadow,
    child: bistreColumn(
      [
        BistrePanelHeader(
          title: runTitle,
          titleColor: theme.inkPrimary,
          singleLine: true,
          trailing: WaxSealBadge(label: l10n.t(statusKey), status: statusBadge),
        ),
        InkText.caption(meta, color: theme.inkMuted, tabularFigures: true),
        if (run.status == 'indeterminate_halt')
          BistreSpacing.only(t: 4).pad(
            bistreColumn(
              [
                InkText.caption(
                  l10n.t(L10nKey.diagRunIndeterminateHalt),
                  color: theme.statusErr,
                ),
                bistreRow(
                  [
                    btn(L10nKey.studioConfirmCompleted, true),
                    btn(L10nKey.studioRetryStep, false),
                  ],
                  spacing: 6,
                  max: true,
                ),
              ],
              spacing: 8,
              start: true,
            ),
          ),
      ],
      spacing: 4,
      start: true,
    ),
  );
  if (!canOpen) return card;
  return PressableArea(
    key: ValueKey<String>('studio_run_card_${run.id}'),
    label: '$runTitle, ${l10n.t(statusKey)}',
    onPressed: () => unawaited(controller.selectThread(run.threadId)),
    child: card,
  );
}

/// One source: `[index]`, title, site, optional `Turn X` badge, cited passage, Open, and Copy link.
Widget buildGroundingSourceRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineGroundingSource source,
  int? citationIndex,
  required VoidCallback onOpenLink,
  required VoidCallback onCopyLink,
  int? turnNumber,
}) {
  final cited = source.citedText;
  final title = source.title.isEmpty ? source.url : source.title;
  Widget btn(BistreUiIcon icon, L10nKey k, VoidCallback fn) => BistreIconButton(
    icon: icon,
    size: 13,
    dimension: 28,
    semanticsLabel: l10n.t(k),
    onPressed: fn,
  );
  return FolioSurface(
    tone: FolioTone.elevated,
    boxShadow: theme.cardShadow,
    padding: BistreSpacing.steb(10, 8, 4, 8),
    child: bistreRow(
      [
        BistreSpacing.only(t: 2).pad(
          citationIndex != null
              ? InkText.caption(
                  '[$citationIndex]',
                  color: theme.accentBrass,
                  tabularFigures: true,
                )
              : const BistreIcon.accent(BistreUiIcon.globe, size: 13),
        ),
        const SizedBox(width: 8),
        bistreColumn([
          OwnDirection(
            text: title,
            child: InkText.label(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          bistreRow(
            [
              InkText.caption(
                source.host,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).flexible,
              if (turnNumber != null)
                InkText.caption(
                  l10n.t(L10nKey.chatSourcesTurnLabel, {'turn': turnNumber}),
                  tabularFigures: true,
                ),
            ],
            spacing: 6,
            max: true,
          ),
          if (cited != null && cited.isNotEmpty)
            BistreSpacing.only(t: 4).pad(
              InkText.compact(
                cited,
                color: theme.inkSecondary,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ], start: true).exp,
        btn(BistreUiIcon.globe, L10nKey.chatSourceOpen, onOpenLink),
        btn(BistreUiIcon.copy, L10nKey.chatSourcesCopyUrl, onCopyLink),
      ],
      max: true,
      crossAxisAlignment: CrossAxisAlignment.start,
    ),
  );
}
