import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'studio_telemetry_widgets.dart';

export '../chat/timeline/grounding_source_row.dart'
    show buildGroundingSourceRow;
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
  EngineRunStatus status,
) => switch (status) {
  EngineRunStatus.running => (
    L10nKey.studioRunStatusRunning,
    BistreStatusShape.ring,
    theme.accentBrass,
  ),
  EngineRunStatus.waitingApproval => (
    L10nKey.studioRunStatusWaitingApproval,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  EngineRunStatus.waitingForTasks => (
    L10nKey.studioRunStatusWaitingForTasks,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  EngineRunStatus.backoffWait => (
    L10nKey.studioRunStatusBackoffWait,
    BistreStatusShape.dot,
    theme.statusWarn,
  ),
  EngineRunStatus.sleepPaused => (
    L10nKey.studioRunStatusSleepPaused,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  EngineRunStatus.indeterminateHalt => (
    L10nKey.studioRunStatusIndeterminateHalt,
    BistreStatusShape.triangle,
    theme.statusErr,
  ),
  EngineRunStatus.completed => (
    L10nKey.studioRunStatusCompleted,
    BistreStatusShape.filledCheck,
    theme.statusOk,
  ),
  EngineRunStatus.incomplete => (
    L10nKey.subagentStatusInterrupted,
    BistreStatusShape.dash,
    theme.statusWarn,
  ),
  EngineRunStatus.cancelled => (
    L10nKey.studioRunStatusCancelled,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  EngineRunStatus.stopped => (
    L10nKey.subagentStatusStopped,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  EngineRunStatus.interrupted => (
    L10nKey.subagentStatusInterrupted,
    BistreStatusShape.dash,
    theme.inkMuted,
  ),
  EngineRunStatus.reviewPending => (
    L10nKey.subagentStatusReviewPending,
    BistreStatusShape.dot,
    theme.accentBrass,
  ),
  EngineRunStatus.conflictPreserved => (
    L10nKey.subagentStatusConflictPreserved,
    BistreStatusShape.triangle,
    theme.statusWarn,
  ),
  EngineRunStatus.failed => (
    L10nKey.studioRunStatusFailed,
    BistreStatusShape.triangle,
    theme.statusErr,
  ),
};

/// Flat ledger row representing one agent run inside `RunsDockPanel`.
///
/// Aligns every run's status mark, directional `2.5 px` semantic rubric rail,
/// LTR tabular telemetry, uniform trailing disclosure chevron, and expandable
/// `DisclosureReveal` run details on one vertical axis.
Widget buildStudioRunCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller, {
  Key? itemKey,
  bool railGliding = false,
  VoidCallback? onCompare,
}) {
  final row = StudioRunLedgerRow(
    key: ValueKey<String>('studio_run_ledger_${run.id}'),
    run: run,
    controller: controller,
    railGliding: railGliding,
    onCompare: onCompare,
  );
  return itemKey == null ? row : KeyedSubtree(key: itemKey, child: row);
}

/// Stateful execution ledger row with expandable [DisclosureReveal] telemetry.
class StudioRunLedgerRow extends StatefulWidget {
  const StudioRunLedgerRow({
    super.key,
    required this.run,
    required this.controller,
    this.railGliding = false,
    this.onCompare,
  });

  final EngineAgentRun run;
  final FolioController controller;
  final bool railGliding;
  final VoidCallback? onCompare;

  @override
  State<StudioRunLedgerRow> createState() => _StudioRunLedgerRowState();
}

class _StudioRunLedgerRowState extends State<StudioRunLedgerRow> {
  bool _expanded = false;

  Widget _buildDetails(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String elapsed,
    String costText,
    String stepSummary,
  ) {
    final run = widget.run;
    final updatedIso = formatStudioIsoTimestamp(context, l10n, run.updatedAtMs);
    final errorKey = run.errorKey?.trim() ?? '';
    final localizedError = errorKey.isEmpty
        ? null
        : l10n.t(L10nKey.tryFromKey(errorKey) ?? L10nKey.diagInternalError);
    final isFailure =
        run.status == EngineRunStatus.failed ||
        run.status == EngineRunStatus.indeterminateHalt;
    return DisclosureReveal(
      open: _expanded,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      child: KeyedSubtree(
        key: ValueKey<String>('studio_run_details_${run.id}'),
        child: BistreSpacing.only(s: 17, t: 6).pad(
          bistreColumn([
            const FolioDivider(),
            if (updatedIso.isNotEmpty)
              StudioTelemetryRow(
                label: l10n.t(L10nKey.studioTabRuns),
                value: updatedIso,
              ),
            if (elapsed.isNotEmpty)
              StudioTelemetryRow(
                label: l10n.t(L10nKey.chatUsageDurationLabel),
                value: elapsed,
              ),
            StudioTelemetryRow(
              label: l10n.t(L10nKey.studioRunStep, {'step': run.stepIndex + 1}),
              value: stepSummary,
            ),
            StudioTelemetryRow(
              label: l10n.t(L10nKey.chatUsageCostLabel),
              value: costText,
            ),
            if (localizedError != null)
              InkText.caption(
                localizedError,
                key: ValueKey<String>('studio_run_error_${run.id}'),
                color: isFailure ? theme.statusErr : theme.inkMuted,
              ),
            if (widget.onCompare != null)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: AdaptiveTapTarget(
                  compact: true,
                  child: EngravedButton(
                    key: ValueKey<String>('studio_run_compare_${run.id}'),
                    label: l10n.t(L10nKey.studioCompareRuns),
                    compact: true,
                    borderless: true,
                    quiet: true,
                    icon: BistreUiIcon.branchTree,
                    onPressed: widget.onCompare,
                  ),
                ),
              ),
          ], spacing: 6),
        ),
      ),
    );
  }

  Widget _buildRowBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required String runTitle,
    required String statusText,
    required BistreStatusShape statusShape,
    required Color statusColor,
    required String elapsed,
    required String costText,
    required bool isActiveThread,
    required bool showStaticSelection,
    required Color activeFill,
    required Color rubricColor,
    bool hovered = false,
    bool hasFocusWithin = false,
  }) {
    final run = widget.run;
    final clockText = formatStudioClockTime(context, l10n, run.updatedAtMs);
    final modeKey = runModeKey(run.mode);
    final stepSummary = run.maxSteps > 0
        ? '${run.stepIndex + 1} / ${run.maxSteps}'
        : '${run.stepIndex + 1}';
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
        rubricVisible: !widget.railGliding || !isActiveThread,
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
                  constraints: const BoxConstraints(maxWidth: 96),
                  child: InkText.caption(
                    statusText,
                    color: statusColor,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ),
                ),
                AdaptiveTapTarget(
                  compact: true,
                  child: BistreInteractive(
                    key: ValueKey<String>('studio_run_expand_${run.id}'),
                    expanded: _expanded,
                    semanticsLabel: '$runTitle, $statusText',
                    onTap: () => setState(() => _expanded = !_expanded),
                    builder: (_, hov, _) => SizedBox.square(
                      dimension: 24,
                      child: VSyncDisclosureChevron(
                        open: _expanded,
                        vertical: true,
                        size: 12,
                        color: hov ? theme.inkPrimary : theme.inkMuted,
                        reduceMotionOverride:
                            widget.controller.reduceMotionOverride,
                      ).centered,
                    ),
                  ),
                ),
              ],
              spacing: 6,
              max: true,
            ),
            BistreSpacing.only(s: 17).pad(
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
                      key: ValueKey<String>('studio_run_clock_${run.id}'),
                      color: theme.inkMuted,
                      textAlign: TextAlign.end,
                    ),
                ],
                spacing: 8,
                runSpacing: 2,
                center: true,
              ),
            ),
            if (run.status == EngineRunStatus.running)
              BistreSpacing.only(s: 17, t: 3).pad(
                StudioLiveHairlineRule(
                  color: theme.accentBrass,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                ),
              ),
            _buildDetails(context, theme, l10n, elapsed, costText, stepSummary),
          ],
          spacing: 3,
          start: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final run = widget.run;
    final ctrl = widget.controller;
    final (statusKey, statusShape, statusColor) = runStatusPresentation(
      theme,
      run.status,
    );
    final statusText = l10n.t(statusKey);
    final thread = ctrl.threads.where((t) => t.id == run.threadId).firstOrNull;
    final runTitle = thread == null || thread.title.trim().isEmpty
        ? l10n.t(L10nKey.shellThreadDefaultTitle)
        : thread.title;
    final elapsed = run.updatedAtMs > run.createdAtMs && run.createdAtMs > 0
        ? formatStudioDurationMs(l10n, run.updatedAtMs - run.createdAtMs)
        : '';
    final costText = formatLocalizedUsd(l10n, run.costMicros);
    final isActiveThread =
        run.threadId.isNotEmpty && ctrl.activeThread?.id == run.threadId;
    final showStaticSelection = isActiveThread && !widget.railGliding;
    final activeFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgSurface,
          );
    final rubricColor = theme.reducedEffects
        ? theme.borderControl
        : (showStaticSelection
              ? theme.accentWax
              : statusColor.withValues(alpha: 0.72));

    Widget row(BuildContext ctx, {bool hov = false, bool foc = false}) =>
        _buildRowBody(
          ctx,
          theme,
          l10n,
          runTitle: runTitle,
          statusText: statusText,
          statusShape: statusShape,
          statusColor: statusColor,
          elapsed: elapsed,
          costText: costText,
          isActiveThread: isActiveThread,
          showStaticSelection: showStaticSelection,
          activeFill: activeFill,
          rubricColor: rubricColor,
          hovered: hov,
          hasFocusWithin: foc,
        );

    final interactiveRow = run.threadId.isEmpty
        ? Builder(builder: row)
        : BistreActionRow(
            selected: isActiveThread,
            builder: (ctx, hovered, hasFocusWithin) => BistreInteractive(
              key: ValueKey<String>('studio_run_card_${run.id}'),
              semanticsLabel: '$runTitle, $statusText',
              selected: isActiveThread,
              onTap: () => unawaited(ctrl.selectThread(run.threadId)),
              builder: (innerCtx, innerHover, _) => row(
                innerCtx,
                hov: hovered || innerHover,
                foc: hasFocusWithin,
              ),
            ),
          );

    if (run.status != EngineRunStatus.indeterminateHalt) return interactiveRow;
    return bistreColumn([
      interactiveRow,
      _buildIndeterminateHaltStrip(theme, l10n, run, ctrl),
    ], max: true);
  }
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

  return BistreSpacing.steb(12, 2, 4, 10).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        color: theme.surfaceWash(
          theme.statusErr,
          darkAlpha: 0.08,
          lightAlpha: 0.045,
          blendOver: theme.bgSurface,
          highContrastSurface: theme.bgElevated,
        ),
        borderRadius: BistreRadius.chip,
        border: Border.all(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
        ),
      ),
      child: BistreSpacing.xy(10, 8).pad(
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
