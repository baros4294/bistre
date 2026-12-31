import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/content_direction.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart' show FolioProgressBar;
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_model.dart' show ToolActivityEntry;
import '../shell/controller/folio_controller.dart';
import 'studio_telemetry_widgets.dart';

export '../chat/timeline/grounding_source_row.dart'
    show buildGroundingSourceRow;
export 'studio_telemetry_widgets.dart'
    show formatStudioDurationMs, runModeKey, runStatusPresentation;

/// Flat ledger row representing one agent run inside `RunsDockPanel`.
///
/// Aligns every run's status mark, directional rubric row, LTR tabular telemetry,
/// uniform trailing disclosure chevron, and expandable `DisclosureReveal` run details
/// on one vertical axis.
Widget buildStudioRunCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  FolioController controller, {
  Key? itemKey,
  bool railGliding = false,
  VoidCallback? onSelectRun,
  VoidCallback? onCompare,
}) {
  final row = StudioRunLedgerRow(
    key: ValueKey<String>('studio_run_ledger_${run.id}'),
    run: run,
    controller: controller,
    railGliding: railGliding,
    onSelectRun: onSelectRun,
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
    this.onSelectRun,
    this.onCompare,
  });

  final EngineAgentRun run;
  final FolioController controller;
  final bool railGliding;
  final VoidCallback? onSelectRun;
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
                label: l10n.t(L10nKey.studioTelemetryUpdated),
                value: updatedIso,
              ),
            if (elapsed.isNotEmpty)
              StudioTelemetryRow(
                label: l10n.t(L10nKey.chatUsageDurationLabel),
                value: elapsed,
              ),
            StudioTelemetryRow(
              label: l10n.t(L10nKey.studioTelemetrySteps),
              value: stepSummary,
            ),
            StudioTelemetryRow(
              label: l10n.t(L10nKey.chatUsageCostLabel),
              value: costText,
            ),
            if (_expanded)
              AnimatedBuilder(
                animation: widget.controller.session,
                builder: (_, _) => _buildToolSummary(theme, l10n, run.id),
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
      child: Padding(
        key: ValueKey<String>('studio_run_rubric_${run.id}'),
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
                    onTap: () {
                      final opening = !_expanded;
                      setState(() => _expanded = opening);
                      if (opening) {
                        unawaited(
                          widget.controller.toolApprovalController
                              .hydrateRunSteps(run.id),
                        );
                      }
                    },
                    builder: (_, hov, _) => SizedBox.square(
                      dimension: 24,
                      child: VSyncDisclosureChevron(
                        open: _expanded,
                        vertical: true,
                        size: 16,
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
                FolioProgressBar(
                  progress: -1,
                  color: theme.accentBrass,
                  height: 2.0,
                  borderless: true,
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
    final runTitle = resolveStudioRunTitle(ctrl, l10n, run.threadId);
    final elapsed = formatStudioDurationMs(l10n, studioRunDurationMs(run));
    final costText = formatLocalizedUsd(l10n, run.costMicros);
    final isActiveThread =
        run.threadId.isNotEmpty && ctrl.activeThread?.id == run.threadId;
    final showStaticSelection = isActiveThread && !widget.railGliding;
    final activeFill = studioActiveSelectionFill(theme);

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
          hovered: hov,
          hasFocusWithin: foc,
        );

    final interactiveRow = RepaintBoundary(
      child: run.threadId.isEmpty
          ? Builder(builder: row)
          : BistreActionRow(
              selected: isActiveThread,
              builder: (ctx, hovered, hasFocusWithin) => BistreInteractive(
                key: ValueKey<String>('studio_run_card_${run.id}'),
                semanticsLabel: '$runTitle, $statusText',
                selected: isActiveThread,
                onTap: () {
                  widget.onSelectRun?.call();
                  if (run.threadId != ctrl.activeThread?.id) {
                    unawaited(ctrl.selectThread(run.threadId));
                  }
                },
                builder: (innerCtx, innerHover, _) => row(
                  innerCtx,
                  hov: hovered || innerHover,
                  foc: hasFocusWithin,
                ),
              ),
            ),
    );

    if (run.status != EngineRunStatus.indeterminateHalt) return interactiveRow;
    return bistreColumn([
      interactiveRow,
      _buildIndeterminateHaltStrip(theme, l10n, run, ctrl),
    ], max: true);
  }

  Widget _buildToolSummary(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String runId,
  ) {
    final steps = widget.controller.toolApprovalController.toolActivitiesForRun(
      runId,
    );
    if (steps.isEmpty) return const SizedBox.shrink();
    return bistreColumn(
      [
        StudioTelemetryRow(
          key: ValueKey<String>('studio_run_tool_count_$runId'),
          label: l10n.t(L10nKey.chatToolsTitle),
          value: '${steps.length}',
        ),
        KeyedSubtree(
          key: ValueKey<String>('studio_run_tools_$runId'),
          child: bistreColumn(
            [
              for (final step in steps)
                _buildToolStepBreakdownRow(theme, l10n, step),
            ],
            spacing: 3,
            max: true,
          ),
        ),
      ],
      spacing: 4,
      max: true,
    );
  }
}

Widget _buildToolStepBreakdownRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ToolActivityEntry step,
) {
  final (shape, color) = switch (step.status) {
    'running' || 'in_progress' => (BistreStatusShape.ring, theme.accentBrass),
    'pending' ||
    'awaiting_approval' ||
    'waiting_approval' => (BistreStatusShape.dot, theme.statusWarn),
    'completed' ||
    'confirmed_by_user' ||
    'ok' => (BistreStatusShape.filledCheck, theme.statusOk),
    'cancelled' || 'denied' => (BistreStatusShape.dash, theme.inkMuted),
    _ => (BistreStatusShape.triangle, theme.statusErr),
  };
  final dur = formatStudioDurationMs(l10n, step.durationMs);
  return bistreRow(
    [
      BistreStatusMark(shape: shape, color: color, size: 7),
      InkText.caption(
        step.toolName,
        color: theme.inkSecondary,
        singleLine: true,
        textDirection: TextDirection.ltr,
      ).exp,
      if (dur.isNotEmpty)
        StudioLtrMetricText(
          dur,
          color: theme.inkMuted,
          textAlign: TextAlign.end,
        ),
    ],
    spacing: 6,
    max: true,
  );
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
