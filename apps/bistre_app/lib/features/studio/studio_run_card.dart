import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'studio_telemetry_widgets.dart';

export 'studio_telemetry_widgets.dart' show formatStudioDurationMs;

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

/// Flat editorial row representing one agent run inside `RunsDockPanel`.
///
/// Aligns every run's status mark, directional `2.5 px` semantic rubric rail, and
/// LTR tabular telemetry on a crisp editorial axis while reserving the leading slot
/// for [SlidingRubricSelectionRail].
Widget buildStudioRunCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller, {
  Key? itemKey,
  bool railGliding = false,
  VoidCallback? onCompare,
}) {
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
  final elapsed = run.updatedAtMs > run.createdAtMs && run.createdAtMs > 0
      ? formatStudioDurationMs(run.updatedAtMs - run.createdAtMs)
      : '';
  final costText = formatLocalizedUsd(l10n, run.costMicros);
  final isActiveThread =
      run.threadId.isNotEmpty && controller.activeThread?.id == run.threadId;
  final showStaticSelection = isActiveThread && !railGliding;
  final activeFill = theme.reducedEffects
      ? theme.bgElevated
      : BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
          theme.bgSurface,
        );
  final rubricColor = showStaticSelection
      ? theme.accentWax
      : statusColor.withValues(alpha: theme.reducedEffects ? 0.90 : 0.68);

  Widget buildRowBody(
    BuildContext context, {
    bool hovered = false,
    bool hasFocusWithin = false,
  }) {
    final clockText = formatStudioClockTime(context, l10n, run.updatedAtMs);
    final isDesktop = isStudioDesktopWidth(context);
    final showActions = !isDesktop || hovered || hasFocusWithin;
    final stepLabel = l10n.joinMeta(<String>[
      if (modeKey != null) l10n.t(modeKey),
      l10n.t(L10nKey.studioRunStep, {'step': run.stepIndex + 1}),
    ]);

    return bistrePanel(
      showStaticSelection ? activeFill : (hovered ? theme.hoverTint : null),
      radius: BistreRadius.control,
      border: showStaticSelection && theme.reducedEffects
          ? theme.borderControl
          : (hasFocusWithin ? theme.accentBrass : null),
      padding: BistreSpacing.steb(8, 8, 6, 8),
      child: StudioRubricRow(
        rubricKey: ValueKey<String>('studio_run_rubric_${run.id}'),
        rubricColor: rubricColor,
        rubricVisible: !railGliding || !isActiveThread,
        rubricInset: 3.0,
        padding: const EdgeInsetsDirectional.fromSTEB(10, 1, 2, 1),
        child: bistreColumn(
          [
            bistreRow(
              [
                BistreStatusMark(
                  shape: statusShape,
                  color: statusColor,
                  size: 9,
                ),
                OwnDirection(
                  text: runTitle,
                  child: InkText(
                    runTitle,
                    role: InkTextRole.labelStrong,
                    fontWeight: isActiveThread
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: theme.inkPrimary,
                    singleLine: true,
                  ),
                ).exp,
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 100),
                  child: InkText.caption(
                    statusText,
                    color: statusColor,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ),
                ),
              ],
              spacing: 8,
              max: true,
            ),
            BistreSpacing.only(s: 17).pad(
              bistreRow(
                [
                  bistreWrap(
                    [
                      InkText.caption(
                        stepLabel,
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                      if (elapsed.isNotEmpty)
                        StudioLtrMetricText(
                          elapsed,
                          color: theme.inkSecondary,
                          textAlign: TextAlign.end,
                        ),
                      StudioLtrMetricText(
                        costText,
                        color: theme.inkMuted,
                        textAlign: TextAlign.end,
                      ),
                      if (clockText.isNotEmpty)
                        StudioLtrMetricText(
                          clockText,
                          color: theme.inkMuted,
                          textAlign: TextAlign.end,
                        ),
                    ],
                    spacing: 8,
                    runSpacing: 2,
                    center: true,
                  ).exp,
                  if (onCompare != null)
                    RestAccessibleActions(
                      visible: showActions,
                      collapseWhenHidden: false,
                      reduceMotionOverride: controller.reduceMotionOverride,
                      child: BistreIconButton(
                        key: ValueKey<String>('studio_run_compare_${run.id}'),
                        icon: BistreUiIcon.branchTree,
                        size: 12,
                        dimension: isDesktop ? 24 : 32,
                        semanticsLabel: l10n.t(L10nKey.studioCompareRuns),
                        tooltip: l10n.t(L10nKey.studioCompareRuns),
                        onPressed: onCompare,
                      ),
                    ),
                ],
                spacing: 6,
                max: true,
              ),
            ),
            if (run.status == 'running')
              BistreSpacing.only(s: 17, t: 3).pad(
                StudioLiveHairlineRule(
                  color: theme.accentBrass,
                  reduceMotionOverride: controller.reduceMotionOverride,
                ),
              ),
          ],
          spacing: 3,
          start: true,
        ),
      ),
    );
  }

  final interactiveRow = run.threadId.isEmpty
      ? Builder(builder: buildRowBody)
      : BistreActionRow(
          selected: isActiveThread,
          builder: (ctx, hovered, hasFocusWithin) => BistreInteractive(
            key: ValueKey<String>('studio_run_card_${run.id}'),
            semanticsLabel: '$runTitle, $statusText',
            selected: isActiveThread,
            onTap: () => unawaited(controller.selectThread(run.threadId)),
            builder: (innerCtx, innerHover, _) => buildRowBody(
              innerCtx,
              hovered: hovered || innerHover,
              hasFocusWithin: hasFocusWithin,
            ),
          ),
        );

  final keyedRow = itemKey == null
      ? interactiveRow
      : KeyedSubtree(key: itemKey, child: interactiveRow);

  if (run.status != 'indeterminate_halt') return keyedRow;
  return bistreColumn([
    keyedRow,
    _buildIndeterminateHaltStrip(theme, l10n, run, controller),
  ], max: true);
}

Widget _buildIndeterminateHaltStrip(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller,
) {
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

  return BistreSpacing.steb(19, 2, 4, 10).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            color: theme.statusErr.withValues(
              alpha: theme.reducedEffects ? 0.85 : 0.65,
            ),
            width: kStudioRubricWidth,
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
  );
}

/// Editorial grounding source row: fixed-width `[index]`, title, host, optional `Turn N`,
/// cited excerpt with hairline quote rule, Open, and Copy link.
Widget buildGroundingSourceRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineGroundingSource source,
  int? citationIndex,
  required VoidCallback onOpenLink,
  required VoidCallback onCopyLink,
  int? turnNumber,
  bool quietDesktopActions = false,
  bool reduceMotionOverride = false,
}) {
  final cited = source.citedText;
  final isRawUrlTitle = source.title.isEmpty;
  final title = isRawUrlTitle ? source.url : source.title;
  final indexInk = theme.reducedEffects
      ? theme.inkPrimary
      : BistreAccentOption.readableInk(theme.accentBrass, [
          theme.bgCanvas,
        ], theme.inkPrimary);
  return BistreActionRow(
    builder: (ctx, hovered, hasFocusWithin) {
      final showQuiet =
          !quietDesktopActions ||
          !isStudioDesktopWidth(ctx) ||
          hovered ||
          hasFocusWithin;
      final reduceMotion =
          reduceMotionOverride || BistreMotion.shouldReduceMotion(ctx);
      Widget buildActions(double alphaScale) {
        final iconColor = theme.inkSecondary.withValues(
          alpha: theme.inkSecondary.a * alphaScale,
        );
        return bistreRow([
          BistreIconButton(
            icon: BistreUiIcon.globe,
            size: 13,
            dimension: 28,
            color: iconColor,
            deferChrome: true,
            semanticsLabel: l10n.t(L10nKey.chatSourceOpen),
            onPressed: onOpenLink,
          ),
          BistreCopyIconButton(
            dimension: 28,
            color: iconColor,
            copiedColor: theme.statusOk,
            deferChrome: true,
            semanticsLabel: l10n.t(L10nKey.chatSourcesCopyUrl),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            onCopy: onCopyLink,
          ),
        ]);
      }

      return bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.control,
        border: hasFocusWithin ? theme.accentBrass : null,
        padding: BistreSpacing.steb(4, 9, 2, 9),
        child: bistreRow(
          [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 22),
              child: BistreSpacing.only(t: 1).pad(
                citationIndex != null
                    ? StudioLtrMetricText(
                        '[$citationIndex]',
                        color: indexInk,
                        fontWeight: FontWeight.w500,
                      )
                    : const BistreIcon.accent(BistreUiIcon.globe, size: 13),
              ),
            ),
            const SizedBox(width: 6),
            bistreColumn(
              [
                isRawUrlTitle
                    ? InkText.label(
                        title,
                        color: theme.inkPrimary,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      )
                    : OwnDirection(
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
                      StudioLtrMetricText(
                        l10n.t(L10nKey.chatSourcesTurnLabel, {
                          'turn': turnNumber,
                        }),
                        color: theme.inkMuted,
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
                            width: kStudioRubricWidth,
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
            if (!quietDesktopActions)
              buildActions(1.0)
            else if (reduceMotion)
              buildActions(showQuiet ? 1.0 : 0.0)
            else
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: showQuiet ? 1.0 : 0.0),
                duration: BistreMotion.micro,
                curve: BistreMotion.easeOut,
                builder: (_, alphaScale, _) => buildActions(alphaScale),
              ),
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.start,
        ),
      );
    },
  );
}
