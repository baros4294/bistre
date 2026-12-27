import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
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

/// Localized status label, geometric mark shape, and semantic color for an agent run status.
(L10nKey, BistreStatusShape, Color) runStatusPresentation(
  BistreThemeData theme,
  String status,
) => switch (status) {
  'running' => (
    L10nKey.studioRunStatusRunning,
    BistreStatusShape.ring,
    theme.accentBrass,
  ),
  'waiting_approval' => (
    L10nKey.studioRunStatusWaitingApproval,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  'waiting_for_tasks' => (
    L10nKey.studioRunStatusWaitingForTasks,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  'backoff_wait' => (
    L10nKey.studioRunStatusBackoffWait,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  'sleep_paused' => (
    L10nKey.studioRunStatusSleepPaused,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  'indeterminate_halt' => (
    L10nKey.studioRunStatusIndeterminateHalt,
    BistreStatusShape.triangle,
    theme.statusErr,
  ),
  'completed' => (
    L10nKey.studioRunStatusCompleted,
    BistreStatusShape.filledCheck,
    theme.statusOk,
  ),
  'cancelled' => (
    L10nKey.studioRunStatusCancelled,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  _ => (
    L10nKey.studioRunStatusFailed,
    BistreStatusShape.triangle,
    theme.statusErr,
  ),
};

/// Editorial row representing one agent run inside `RunsDockPanel`, with inline resolve/retry
/// controls when a run halted indeterminately.
Widget buildStudioRunCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller,
) {
  final (statusKey, statusShape, statusColor) = runStatusPresentation(
    theme,
    run.status,
  );
  final statusText = l10n.t(statusKey);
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
  final isActiveThread =
      run.threadId.isNotEmpty && controller.activeThread?.id == run.threadId;

  Widget resolveBtn(L10nKey k, bool confirm) => EngravedButton(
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

  Widget buildRowBody({bool hovered = false}) => bistrePanel(
    isActiveThread
        ? (theme.reducedEffects
              ? theme.bgElevated
              : BistreHsv.blendOver(
                  theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
                  theme.bgSurface,
                ))
        : (hovered ? theme.hoverTint : null),
    radius: BistreRadius.control,
    border: isActiveThread
        ? (theme.reducedEffects ? theme.borderControl : theme.borderHairline)
        : null,
    padding: BistreSpacing.xy(6, 9),
    child: bistreColumn(
      [
        bistreRow(
          [
            if (isActiveThread) const RubricMark.bar(height: 14),
            BistreStatusMark(shape: statusShape, color: statusColor, size: 9),
            OwnDirection(
              text: runTitle,
              child: InkText.label(
                runTitle,
                color: theme.inkPrimary,
                singleLine: true,
              ),
            ).exp,
            InkText.caption(
              statusText,
              color: statusColor,
              fontWeight: FontWeight.w500,
              singleLine: true,
            ),
          ],
          spacing: 8,
          max: true,
        ),
        BistreSpacing.only(s: isActiveThread ? 28 : 17).pad(
          InkText.caption(meta, color: theme.inkMuted, tabularFigures: true),
        ),
      ],
      spacing: 3,
      start: true,
    ),
  );

  final interactiveRow = run.threadId.isEmpty
      ? buildRowBody()
      : BistreInteractive(
          key: ValueKey<String>('studio_run_card_${run.id}'),
          semanticsLabel: '$runTitle, $statusText',
          selected: isActiveThread,
          onTap: () => unawaited(controller.selectThread(run.threadId)),
          builder: (_, hovered, _) => buildRowBody(hovered: hovered),
        );

  if (run.status != 'indeterminate_halt') return interactiveRow;
  return bistreColumn([
    interactiveRow,
    BistreSpacing.steb(17, 2, 4, 10).pad(
      DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(
              color: theme.statusErr.withValues(
                alpha: theme.reducedEffects ? 0.85 : 0.45,
              ),
              width: 1.5,
            ),
          ),
        ),
        child: BistreSpacing.only(s: 10).pad(
          bistreColumn(
            [
              InkText.caption(
                l10n.t(L10nKey.diagRunIndeterminateHalt),
                color: theme.statusErr,
              ),
              bistreRow(
                [
                  resolveBtn(L10nKey.studioConfirmCompleted, true),
                  resolveBtn(L10nKey.studioRetryStep, false),
                ],
                spacing: 6,
                max: true,
              ),
            ],
            spacing: 8,
            start: true,
          ),
        ),
      ),
    ),
  ], max: true);
}

/// Editorial grounding source row: `[index]`, title, host, optional `Turn N`, cited excerpt,
/// Open, and Copy link.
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
  Widget actionBtn(BistreUiIcon icon, L10nKey k, VoidCallback fn) =>
      BistreIconButton(
        icon: icon,
        size: 13,
        dimension: 28,
        semanticsLabel: l10n.t(k),
        onPressed: fn,
      );
  return BistreActionRow(
    builder: (_, hovered, hasFocusWithin) => bistrePanel(
      hovered ? theme.hoverTint : null,
      radius: BistreRadius.control,
      border: hasFocusWithin ? theme.accentBrass : null,
      padding: BistreSpacing.steb(4, 9, 2, 9),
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
          bistreColumn(
            [
              OwnDirection(
                text: title,
                child: InkText.label(
                  title,
                  color: theme.inkPrimary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              bistreRow(
                [
                  InkText.caption(
                    source.host,
                    color: theme.inkMuted,
                    singleLine: true,
                    textDirection: TextDirection.ltr,
                  ).flexible,
                  if (turnNumber != null)
                    InkText.caption(
                      l10n.t(L10nKey.chatSourcesTurnLabel, {
                        'turn': turnNumber,
                      }),
                      color: theme.inkMuted,
                      tabularFigures: true,
                    ),
                ],
                spacing: 6,
                max: true,
              ),
              if (cited != null && cited.isNotEmpty)
                BistreSpacing.only(t: 5).pad(
                  DecoratedBox(
                    decoration: BoxDecoration(
                      border: BorderDirectional(
                        start: BorderSide(
                          color: theme.reducedEffects
                              ? theme.borderControl
                              : theme.borderHairline,
                          width: 1.5,
                        ),
                      ),
                    ),
                    child: BistreSpacing.only(s: 8).pad(
                      InkText.compact(
                        cited,
                        color: theme.inkSecondary,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
            ],
            spacing: 2,
            start: true,
          ).exp,
          actionBtn(BistreUiIcon.globe, L10nKey.chatSourceOpen, onOpenLink),
          actionBtn(BistreUiIcon.copy, L10nKey.chatSourcesCopyUrl, onCopyLink),
        ],
        max: true,
        crossAxisAlignment: CrossAxisAlignment.start,
      ),
    ),
  );
}
