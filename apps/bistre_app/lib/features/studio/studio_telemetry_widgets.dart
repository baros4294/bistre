import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';

/// Standard width for directional start-edge semantic rubric rails in Studio ledgers.
const double kStudioRubricWidth = 2.5;

/// Viewport width threshold at which Studio row actions reveal quietly on hover/focus.
const double kStudioDesktopActionBreakpoint = 720.0;

/// Returns whether [context] is on a desktop-width surface where secondary row actions
/// should reveal quietly on hover or focus-within without layout jump.
bool isStudioDesktopWidth(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= kStudioDesktopActionBreakpoint;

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
) {
  final key = switch (status) {
    EngineRunStatus.running => L10nKey.studioRunStatusRunning,
    EngineRunStatus.waitingApproval => L10nKey.studioRunStatusWaitingApproval,
    EngineRunStatus.waitingForTasks => L10nKey.studioRunStatusWaitingForTasks,
    EngineRunStatus.backoffWait => L10nKey.studioRunStatusBackoffWait,
    EngineRunStatus.sleepPaused => L10nKey.studioRunStatusSleepPaused,
    EngineRunStatus.indeterminateHalt =>
      L10nKey.studioRunStatusIndeterminateHalt,
    EngineRunStatus.completed => L10nKey.studioRunStatusCompleted,
    EngineRunStatus.incomplete ||
    EngineRunStatus.interrupted => L10nKey.subagentStatusInterrupted,
    EngineRunStatus.cancelled => L10nKey.studioRunStatusCancelled,
    EngineRunStatus.stopped => L10nKey.subagentStatusStopped,
    EngineRunStatus.reviewPending => L10nKey.subagentStatusReviewPending,
    EngineRunStatus.conflictPreserved =>
      L10nKey.subagentStatusConflictPreserved,
    EngineRunStatus.failed => L10nKey.studioRunStatusFailed,
  };
  final (shape, color) = switch (status) {
    EngineRunStatus.running => (BistreStatusShape.ring, theme.accentBrass),
    EngineRunStatus.reviewPending => (BistreStatusShape.dot, theme.accentBrass),
    EngineRunStatus.waitingApproval ||
    EngineRunStatus.waitingForTasks ||
    EngineRunStatus.backoffWait => (BistreStatusShape.dot, theme.statusWarn),
    EngineRunStatus.incomplete => (BistreStatusShape.dash, theme.statusWarn),
    EngineRunStatus.conflictPreserved => (
      BistreStatusShape.triangle,
      theme.statusWarn,
    ),
    EngineRunStatus.completed => (
      BistreStatusShape.filledCheck,
      theme.statusOk,
    ),
    EngineRunStatus.indeterminateHalt ||
    EngineRunStatus.failed => (BistreStatusShape.triangle, theme.statusErr),
    EngineRunStatus.sleepPaused ||
    EngineRunStatus.cancelled ||
    EngineRunStatus.stopped ||
    EngineRunStatus.interrupted => (BistreStatusShape.dash, theme.inkMuted),
  };
  return (key, shape, color);
}

/// Resolves the localized display title for an agent run's thread.
String resolveStudioRunTitle(
  FolioController controller,
  BistreLocalizationController l10n,
  String threadId,
) {
  final thread = controller.threads.where((t) => t.id == threadId).firstOrNull;
  return thread == null || thread.title.trim().isEmpty
      ? l10n.t(L10nKey.shellThreadDefaultTitle)
      : thread.title;
}

/// Computes non-negative elapsed milliseconds for [run].
int studioRunDurationMs(EngineAgentRun run) =>
    run.updatedAtMs > run.createdAtMs && run.createdAtMs > 0
    ? run.updatedAtMs - run.createdAtMs
    : 0;

/// Tonal selection fill shared by Studio run rows and the sliding rubric rail.
Color studioActiveSelectionFill(BistreThemeData theme) => theme.reducedEffects
    ? theme.bgElevated
    : BistreHsv.blendOver(
        theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
        theme.bgSurface,
      );

/// Formats a non-negative duration in milliseconds into localized compact telemetry.
String formatStudioDurationMs(BistreLocalizationController l10n, int ms) =>
    ms <= 0 ? '' : l10n.formatDuration(ms, showMilliseconds: true);

/// Formats a signed millisecond delta (`+1.2s`, `-340 ms`, `0 ms`) with RTL isolation.
String formatStudioDeltaMs(BistreLocalizationController l10n, int deltaMs) {
  if (deltaMs == 0) return l10n.formatDuration(0, showMilliseconds: true);
  final sign = deltaMs > 0 ? '+' : '-';
  final formatted = '$sign${formatStudioDurationMs(l10n, deltaMs.abs())}';
  return l10n.textDirection == TextDirection.rtl
      ? l10n.isolateLtr(formatted)
      : formatted;
}

/// Formats a signed micro-USD cost delta (`+$0.006`, `-$0.004`, `$0.00`).
String formatStudioDeltaUsd(
  BistreLocalizationController l10n,
  int deltaMicros,
) {
  if (deltaMicros == 0) return formatLocalizedUsd(l10n, 0);
  final sign = deltaMicros > 0 ? '+' : '-';
  return '$sign${formatLocalizedUsd(l10n, deltaMicros.abs())}';
}

/// Formats [epochMs] as an ISO date + clock time (`YYYY-MM-DD HH:mm` or
/// `YYYY-MM-DD h:mm AM/PM`), defaulting to [BistreLocalizationController.use24HourClock].
String formatStudioIsoTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs, {
  bool? use24Hour,
}) {
  if (epochMs <= 0) return '';
  return l10n.formatIsoDateTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// Formats [epochMs] as a compact clock time (`HH:mm` or `h:mm AM/PM`),
/// defaulting to [BistreLocalizationController.use24HourClock].
String formatStudioClockTime(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs, {
  bool? use24Hour,
}) {
  if (epochMs <= 0) return '';
  return l10n.formatClockTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// LTR-pinned tabular-figures metric text for latency, duration, token counts, cost,
/// diff deltas, and ISO timestamps so Arabic RTL never reverses numeric units.
class StudioLtrMetricText extends StatelessWidget {
  const StudioLtrMetricText(
    this.text, {
    super.key,
    this.color,
    this.fontWeight,
    this.role = InkTextRole.captionMeta,
    this.textAlign,
  });

  final String text;
  final Color? color;
  final FontWeight? fontWeight;
  final InkTextRole role;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: InkText(
        text,
        role: role,
        color: color ?? theme.inkSecondary,
        fontWeight: fontWeight,
        tabularFigures: true,
        singleLine: true,
        textAlign: textAlign,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// Flush hairline ledger row with clean spacing and zero vertical accent bars.
class StudioRubricRow extends StatelessWidget {
  const StudioRubricRow({
    super.key,
    required this.rubricColor,
    required this.child,
    this.rubricKey,
    this.padding = const EdgeInsetsDirectional.fromSTEB(4, 7, 4, 7),
    this.rubricInset = 5.0,
    this.rubricVisible = true,
  });

  final Color rubricColor;
  final Widget child;
  final Key? rubricKey;
  final EdgeInsetsGeometry padding;
  final double rubricInset;
  final bool rubricVisible;

  @override
  Widget build(BuildContext context) {
    final content = Padding(padding: padding, child: child);
    return rubricKey == null
        ? content
        : KeyedSubtree(key: rubricKey, child: content);
  }
}

/// Right-aligned tabular telemetry row pairing a concise label with an LTR-pinned
/// numeric/timestamp readout and consistent horizontal guttering.
class StudioTelemetryRow extends StatelessWidget {
  const StudioTelemetryRow({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
    this.valueWeight,
    this.trailing,
  });

  final String label;
  final String value;
  final Color? valueColor;
  final FontWeight? valueWeight;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      spacing: 6,
      children: [
        Flexible(
          flex: 2,
          child: InkText.caption(
            label,
            color: theme.inkMuted,
            singleLine: true,
          ),
        ),
        Flexible(
          flex: 4,
          child: bistreRow([
            Flexible(
              child: StudioLtrMetricText(
                value,
                color: valueColor ?? theme.inkPrimary,
                fontWeight: valueWeight ?? FontWeight.w500,
                textAlign: TextAlign.end,
              ),
            ),
            ?trailing,
          ], spacing: 6),
        ),
      ],
    );
  }
}

/// GPU-composited indeterminate hairline activity rule for running Studio jobs.
/// Snaps cleanly to a static hairline under reduced motion.
class StudioLiveHairlineRule extends StatelessWidget {
  const StudioLiveHairlineRule({
    super.key,
    this.color,
    this.height = 2.0,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final Color? color;
  final double height;
  final bool reduceMotionOverride;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) => FolioProgressBar(
    progress: -1,
    color: color,
    height: height,
    borderless: true,
    reduceMotionOverride: reduceMotionOverride,
    semanticsLabel: semanticsLabel,
  );
}

/// Snapshot of run telemetry displayed in Baseline vs Candidate comparison panes.
typedef StudioComparisonSnapshot = ({
  EngineAgentRun run,
  String title,
  String statusLabel,
  BistreStatusShape statusShape,
  Color statusColor,
  int durationMs,
  int toolCount,
  int avgToolLatencyMs,
});

/// Single Baseline or Candidate telemetry pane for [StudioRunComparisonLedger].
class StudioComparisonPane extends StatelessWidget {
  const StudioComparisonPane({
    super.key,
    required this.snap,
    required this.roleLabel,
    required this.rubricColor,
    required this.keyPrefix,
    this.reduceMotionOverride = false,
  });

  final StudioComparisonSnapshot snap;
  final String roleLabel, keyPrefix;
  final Color rubricColor;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final dur = snap.durationMs > 0
        ? formatStudioDurationMs(l10n, snap.durationMs)
        : l10n.formatDuration(0, showMilliseconds: true);
    final lat = snap.avgToolLatencyMs > 0
        ? formatStudioDurationMs(l10n, snap.avgToolLatencyMs)
        : '-';
    final ts = formatStudioIsoTimestamp(context, l10n, snap.run.updatedAtMs);
    return StudioRubricRow(
      rubricKey: ValueKey<String>('studio_compare_rubric_$keyPrefix'),
      rubricColor: rubricColor,
      padding: const EdgeInsetsDirectional.fromSTEB(11, 6, 4, 6),
      child: bistreColumn([
        bistreRow(
          [
            InkText.caption(
              roleLabel,
              color: rubricColor,
              fontWeight: FontWeight.w600,
              singleLine: true,
            ),
            BistreStatusMark(
              shape: snap.statusShape,
              color: snap.statusColor,
              size: 8,
            ),
            Semantics(
              label:
                  '${l10n.t(L10nKey.studioTelemetryStatus)}: ${snap.statusLabel}',
              child: InkText.caption(
                snap.statusLabel,
                color: snap.statusColor,
                singleLine: true,
              ),
            ).flexible,
          ],
          spacing: 6,
          max: true,
        ),
        OwnDirection(
          text: snap.title,
          child: InkText(
            snap.title,
            role: InkTextRole.labelStrong,
            color: theme.inkPrimary,
            singleLine: true,
          ),
        ),
        StudioTelemetryRow(
          label: l10n.t(L10nKey.studioTelemetrySteps),
          value: '${snap.run.stepIndex + 1}/${snap.run.maxSteps}',
        ),
        StudioTelemetryRow(
          label: l10n.t(L10nKey.chatUsageDurationLabel),
          value: dur,
        ),
        StudioTelemetryRow(
          label: l10n.t(L10nKey.chatUsageCostLabel),
          value: formatLocalizedUsd(l10n, snap.run.costMicros),
        ),
        if (snap.toolCount > 0)
          StudioTelemetryRow(
            label: l10n.t(L10nKey.studioTelemetryLatency),
            value: '$lat (${snap.toolCount})',
          ),
        if (ts.isNotEmpty)
          StudioTelemetryRow(
            label: l10n.t(L10nKey.studioTelemetryUpdated),
            value: ts,
            valueColor: theme.inkSecondary,
          ),
        if (snap.run.status == EngineRunStatus.running)
          Padding(
            padding: const EdgeInsetsDirectional.only(top: 2),
            child: StudioLiveHairlineRule(
              color: theme.accentBrass,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ),
      ], spacing: 4),
    );
  }
}
