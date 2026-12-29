import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'subagent_live_drawer_parts.dart' show SubagentInlineErrorBanner;
import 'subagent_models.dart';

/// Maps a subagent [EngineRunStatus] to its geometric [BistreStatusShape].
BistreStatusShape subagentRunStatusShape(EngineRunStatus status) =>
    switch (status) {
      EngineRunStatus.completed => BistreStatusShape.filledCheck,
      EngineRunStatus.failed ||
      EngineRunStatus.indeterminateHalt ||
      EngineRunStatus.conflictPreserved => BistreStatusShape.triangle,
      EngineRunStatus.waitingApproval ||
      EngineRunStatus.waitingForTasks ||
      EngineRunStatus.reviewPending ||
      EngineRunStatus.backoffWait => BistreStatusShape.dot,
      EngineRunStatus.stopped ||
      EngineRunStatus.interrupted ||
      EngineRunStatus.cancelled ||
      EngineRunStatus.incomplete ||
      EngineRunStatus.sleepPaused => BistreStatusShape.dash,
      EngineRunStatus.running => BistreStatusShape.ring,
    };

BistreStatusShape _subagentStepStatusShape(
  String status, {
  bool errorFlag = false,
}) {
  if (errorFlag) return BistreStatusShape.triangle;
  final normalized = status.trim().toLowerCase();
  if (normalized == 'ok') return BistreStatusShape.filledCheck;
  if (normalized == 'error' || normalized == 'timed_out') {
    return BistreStatusShape.triangle;
  }
  return switch (EngineRunStatus.tryParse(normalized)) {
    final parsed? => subagentRunStatusShape(parsed),
    null => BistreStatusShape.ring,
  };
}

/// Shared pulsing live-status dot for active subagent headers and transcript rows.
Widget buildSubagentLivePulse(
  Color color, {
  required bool reduceMotionOverride,
  double size = 7,
}) => StreamingPulseDot(
  color: color,
  size: size,
  reduceMotionOverride: reduceMotionOverride,
);

/// GPU-composited VSYNC reveal for newly arriving subagent transcript steps.
/// Static initial steps mount settled at `1.0`; reduced motion snaps in `0 ms`.
class SubagentStepReveal extends StatelessWidget {
  const SubagentStepReveal({
    super.key,
    required this.child,
    this.animateOnMount = false,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final bool animateOnMount, reduceMotionOverride;

  @override
  Widget build(BuildContext context) => !animateOnMount
      ? child
      : FolioFadeSlide(
          beginOffset: const Offset(0, 0.06),
          fade: true,
          duration: BistreMotion.micro,
          reduceMotionOverride: reduceMotionOverride,
          child: child,
        );
}

/// Hairline-separated step row for two-stage bounded subagent transcript inspection.
class SubagentStepRow extends StatelessWidget {
  const SubagentStepRow({
    super.key,
    required this.row,
    required this.open,
    required this.entries,
    required this.onToggle,
    this.loading = false,
    this.reduceMotionOverride = false,
    this.errorMessage,
    this.onRetry,
  });

  final EngineSubagentTranscriptIndexRow row;
  final bool open, loading, reduceMotionOverride;
  final List<EngineSubagentTranscriptEntry>? entries;
  final VoidCallback onToggle;
  final VoidCallback? onRetry;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final stepTitle = l.t(L10nKey.subagentDrawerStepLabel, {'step': row.step});
    final sub = row.toolName != null && row.toolName!.isNotEmpty
        ? bidiIsolateLtr(row.toolName!)
        : l.t(subagentEventTypeKey(row.eventType));
    final rawTarget = row.targetSummary?.trim();
    final target = rawTarget != null && rawTarget.isNotEmpty
        ? bidiIsolateLtr(rawTarget)
        : null;
    final sLabel = l.t(subagentStepStatusKey(row.errorFlag, row.status));
    final sColor = subagentStepStatusColor(t, row.errorFlag, row.status);
    final sShape = _subagentStepStatusShape(
      row.status,
      errorFlag: row.errorFlag,
    );
    final isRunning = !row.errorFlag && row.status.toLowerCase() == 'running';
    final microDur = BistreMotion.microDuration(
      context,
      reduceMotionOverride: reduceMotionOverride,
    );
    final rowBg = open
        ? (t.reducedEffects ? t.bgSurface : t.bgSurface.withValues(alpha: 0.55))
        : const Color(0x00000000);

    return ColoredBox(
      color: rowBg,
      child: bistreColumn([
        PressableArea(
          label: l.joinMeta([stepTitle, sub, ?target, sLabel]),
          expanded: open,
          selected: open,
          borderRadius: BorderRadius.zero,
          onPressed: onToggle,
          child:
              BistreSpacing.steb(
                16,
                target != null ? 9 : 7,
                14,
                target != null ? 9 : 7,
              ).pad(
                bistreRow(
                  [
                    AnimatedSwitcher(
                      duration: microDur,
                      switchInCurve: BistreMotion.easeOut,
                      switchOutCurve: BistreMotion.easeIn,
                      transitionBuilder: (child, anim) => ScaleTransition(
                        scale: Tween<double>(
                          begin: 0.82,
                          end: 1.0,
                        ).animate(anim),
                        child: FadeTransition(opacity: anim, child: child),
                      ),
                      child: isRunning
                          ? KeyedSubtree(
                              key: const ValueKey<String>('running'),
                              child: buildSubagentLivePulse(
                                sColor,
                                reduceMotionOverride:
                                    reduceMotionOverride || t.reducedEffects,
                              ),
                            )
                          : BistreStatusMark(
                              key: ValueKey<BistreStatusShape>(sShape),
                              shape: sShape,
                              color: sColor,
                              size: 9,
                            ),
                    ),
                    Expanded(
                      child: bistreColumn(
                        [
                          InkText.compact(
                            l.joinMeta([stepTitle, sub]),
                            color: t.inkPrimary,
                            singleLine: true,
                            tabularFigures: true,
                          ),
                          if (target != null)
                            InkText.caption(
                              target,
                              color: t.inkMuted,
                              singleLine: true,
                            ),
                        ],
                        spacing: 2,
                        start: true,
                      ),
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: InkText.caption(
                        sLabel,
                        color: sColor,
                        fontWeight: FontWeight.w500,
                        singleLine: true,
                      ),
                    ),
                    VSyncDisclosureChevron(
                      open: open,
                      vertical: true,
                      size: 12,
                      color: t.inkMuted,
                      reduceMotionOverride: reduceMotionOverride,
                    ),
                  ],
                  spacing: 8,
                  max: true,
                ).constrain(minHeight: 32),
              ),
        ),
        DisclosureReveal(
          open: open,
          reduceMotionOverride: reduceMotionOverride,
          child: _buildDisclosureBody(t, l),
        ),
      ]),
    );
  }

  Widget _buildDisclosureBody(
    BistreThemeData t,
    BistreLocalizationController l,
  ) => BistreSpacing.steb(20, 2, 16, 12).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            color: t.reducedEffects ? t.borderControl : t.borderHairline,
          ),
        ),
      ),
      child: BistreSpacing.only(s: 12).pad(
        bistreColumn([
          if (loading)
            BistreLiveStatus(
              announcement: l.t(L10nKey.asyncPanelLoading),
              child: FolioProgressBar(
                progress: null,
                reduceMotionOverride: reduceMotionOverride,
              ),
            )
          else if (errorMessage case final err? when err.isNotEmpty)
            SubagentInlineErrorBanner(message: err, onRetry: onRetry)
          else if (entries == null)
            InkText.caption(
              l.t(L10nKey.subagentDrawerExpandStep),
              color: t.inkMuted,
            )
          else
            for (var i = 0; i < entries!.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _buildEntrySlice(t, l, entries![i]),
            ],
        ], spacing: 8),
      ),
    ),
  );

  Widget _buildEntrySlice(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineSubagentTranscriptEntry entry,
  ) {
    final role = entry.role.toLowerCase();
    final isUser = role == 'user';
    final actorLabel = switch (role) {
      'user' => l.t(L10nKey.subagentActorYou),
      'orchestrator' => l.t(L10nKey.subagentHeldByOrchestrator),
      _ => null,
    };
    final isTool = entry.toolName != null;
    final contentWidget = InkText(
      entry.content,
      role: isTool ? InkTextRole.codeBlock : InkTextRole.bodyCompact,
      color: t.inkPrimary,
    );
    final hairline = t.reducedEffects ? t.borderControl : t.borderHairline;
    return bistreColumn(
      [
        if (actorLabel != null)
          bistreRow([
            BistreStatusMark(
              shape: isUser ? BistreStatusShape.dot : BistreStatusShape.ring,
              color: isUser ? t.accentBrass : t.inkMuted,
              size: 7,
            ),
            InkText.caption(
              actorLabel,
              color: isUser ? t.accentBrass : t.inkSecondary,
              fontWeight: FontWeight.w500,
            ),
          ], spacing: 6),
        if (isTool)
          DecoratedBox(
            decoration: BoxDecoration(
              color: t.surfaceWash(
                t.codeCardSurface,
                darkAlpha: 0.45,
                lightAlpha: 0.6,
                highContrastSurface: t.bgSurface,
              ),
              border: Border.symmetric(horizontal: BorderSide(color: hairline)),
            ),
            child: BistreSpacing.xy(8, 7).pad(contentWidget),
          )
        else
          contentWidget,
        if (entry.truncated)
          InkText.caption(
            l.t(L10nKey.subagentDrawerTruncated),
            color: t.inkMuted,
          ),
      ],
      spacing: 5,
      start: true,
    );
  }
}

/// Live streaming thinking and text preview block rendered above transcript rows.
Widget buildSubagentStreamBlock(BistreThemeData t, String th, String tx) =>
    BistreSpacing.steb(16, 12, 16, 12).pad(
      bistreColumn(
        [
          if (th.isNotEmpty)
            DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(
                    color: t.reducedEffects
                        ? t.borderControl
                        : t.borderHairline,
                    width: 1.5,
                  ),
                ),
              ),
              child: BistreSpacing.only(s: 10)
                  .pad(InkText.caption(th, color: t.inkMuted)),
            ),
          if (tx.isNotEmpty) InkText.compact(tx, color: t.inkPrimary),
        ],
        spacing: 8,
        start: true,
      ),
    );

/// Scrollable step list for [SubagentLiveDrawer] with edge fades and VSYNC step reveals.
class SubagentTranscriptList extends StatelessWidget {
  const SubagentTranscriptList({
    super.key,
    required this.controller,
    required this.streamItems,
    required this.rows,
    required this.expandedSteps,
    required this.loadingSteps,
    required this.newlyArrivedSteps,
    required this.stepErrors,
    required this.loadedSlices,
    required this.reduceMotionOverride,
    required this.onToggleStep,
    required this.onRetryStep,
  });

  final ScrollController controller;
  final List<Widget> streamItems;
  final List<EngineSubagentTranscriptIndexRow> rows;
  final Set<int> expandedSteps, loadingSteps, newlyArrivedSteps;
  final Map<int, L10nKey> stepErrors;
  final Map<int, List<EngineSubagentTranscriptEntry>> loadedSlices;
  final bool reduceMotionOverride;
  final ValueChanged<int> onToggleStep, onRetryStep;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    return ScrollEdgeFade(
      fadeColor: t.bgElevated,
      child: ListView.builder(
        controller: controller,
        padding: BistreSpacing.only(b: 12),
        itemCount: streamItems.length + rows.length,
        itemBuilder: (_, i) {
          if (i < streamItems.length) return streamItems[i];
          final rowIndex = i - streamItems.length;
          final row = rows[rowIndex], err = stepErrors[row.step];
          final stepWidget = SubagentStepReveal(
            key: ValueKey<int>(row.step),
            animateOnMount: newlyArrivedSteps.contains(row.step),
            reduceMotionOverride: reduceMotionOverride,
            child: SubagentStepRow(
              row: row,
              open: expandedSteps.contains(row.step),
              loading: loadingSteps.contains(row.step),
              reduceMotionOverride: reduceMotionOverride,
              errorMessage: err == null ? null : l.t(err),
              entries: loadedSlices[row.step],
              onToggle: () => onToggleStep(row.step),
              onRetry: () => onRetryStep(row.step),
            ),
          );
          return rowIndex == 0
              ? stepWidget
              : bistreColumn([const FolioDivider(), stepWidget]);
        },
      ),
    );
  }
}
