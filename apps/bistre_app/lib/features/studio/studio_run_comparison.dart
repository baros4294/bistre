import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'studio_selection_state.dart';
import 'studio_telemetry_widgets.dart';

/// Width threshold where Baseline and Candidate comparison panes sit side by side.
const double kStudioComparisonSideBySideWidth = 480.0;

/// Responsive Baseline vs Candidate run comparison ledger.
class StudioRunComparisonLedger extends StatefulWidget {
  const StudioRunComparisonLedger({
    super.key,
    required this.runs,
    required this.controller,
    this.baselineId,
    this.candidateId,
    this.onPairChanged,
    this.reduceMotionOverride = false,
  });

  final List<EngineAgentRun> runs;
  final FolioController controller;
  final String? baselineId, candidateId;
  final void Function(String baselineId, String candidateId)? onPairChanged;
  final bool reduceMotionOverride;

  @override
  State<StudioRunComparisonLedger> createState() =>
      _StudioRunComparisonLedgerState();
}

class _StudioRunComparisonLedgerState extends State<StudioRunComparisonLedger>
    with SingleTickerProviderStateMixin {
  late final AnimationController _swapCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
  );
  int _swapTurns = 0;
  bool _copiedTelemetry = false;
  Timer? _copiedResetTimer;

  ({String baselineId, String candidateId}) get _resolvedPair =>
      resolveStudioComparePair(
        [for (final r in widget.runs) r.id],
        baselineId: widget.baselineId,
        candidateId: widget.candidateId,
      );

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  void _hydrateSelectedRuns() {
    final pair = _resolvedPair;
    final ctrl = widget.controller.toolApprovalController;
    if (pair.baselineId.isNotEmpty) {
      unawaited(ctrl.hydrateRunSteps(pair.baselineId));
    }
    if (pair.candidateId.isNotEmpty && pair.candidateId != pair.baselineId) {
      unawaited(ctrl.hydrateRunSteps(pair.candidateId));
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.session.addListener(_onSessionChanged);
    _hydrateSelectedRuns();
  }

  @override
  void didUpdateWidget(covariant StudioRunComparisonLedger oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller.session, widget.controller.session)) {
      oldWidget.controller.session.removeListener(_onSessionChanged);
      widget.controller.session.addListener(_onSessionChanged);
    }
    _hydrateSelectedRuns();
  }

  @override
  void dispose() {
    widget.controller.session.removeListener(_onSessionChanged);
    _copiedResetTimer?.cancel();
    _swapCtrl.dispose();
    super.dispose();
  }

  void _selectPair(String baselineId, String candidateId) {
    widget.onPairChanged?.call(baselineId, candidateId);
    final ctrl = widget.controller.toolApprovalController;
    if (baselineId.isNotEmpty) unawaited(ctrl.hydrateRunSteps(baselineId));
    if (candidateId.isNotEmpty && candidateId != baselineId) {
      unawaited(ctrl.hydrateRunSteps(candidateId));
    }
  }

  void _swapRuns() {
    final pair = _resolvedPair;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    setState(() => _swapTurns++);
    _selectPair(pair.candidateId, pair.baselineId);
    if (reduced) {
      _swapCtrl.value = 1.0;
    } else {
      unawaited(_swapCtrl.forward(from: 0.0));
    }
  }

  StudioComparisonSnapshot _snapshotFor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final (statusKey, shape, color) = runStatusPresentation(theme, run.status);
    final tools = widget.controller.toolApprovalController.toolActivitiesForRun(
      run.id,
    );
    var totalMs = 0, measured = 0;
    for (final t in tools) {
      if (t.durationMs > 0) {
        totalMs += t.durationMs;
        measured++;
      }
    }
    return (
      run: run,
      title: resolveStudioRunTitle(widget.controller, l10n, run.threadId),
      statusLabel: l10n.t(statusKey),
      statusShape: shape,
      statusColor: color,
      durationMs: studioRunDurationMs(run),
      toolCount: tools.length,
      avgToolLatencyMs: measured > 0 ? totalMs ~/ measured : 0,
    );
  }

  Future<void> _copyComparisonSummary(
    BuildContext context,
    BistreLocalizationController l10n,
    StudioComparisonSnapshot base,
    StudioComparisonSnapshot cand,
  ) async {
    String line(String p, StudioComparisonSnapshot s) =>
        '$p: ${s.title} (${s.statusLabel}, '
        '${formatStudioDurationMs(l10n, s.durationMs)}, '
        '${formatLocalizedUsd(l10n, s.run.costMicros)}, '
        '${formatStudioIsoTimestamp(context, l10n, s.run.updatedAtMs)})';
    final summary =
        '${line('Baseline', base)}\n${line('Candidate', cand)}\n'
        'Delta: ${formatStudioDeltaMs(l10n, cand.durationMs - base.durationMs)}'
        ' | ${formatStudioDeltaUsd(l10n, cand.run.costMicros - base.run.costMicros)}';
    await widget.controller.copyText(summary);
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copiedTelemetry = true);
    _copiedResetTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copiedTelemetry = false);
    });
  }

  Widget _buildPickerStrip(
    BistreLocalizationController l10n,
    List<BistreDropdownOption<String>> options,
    bool sideBySide,
    ({String baselineId, String candidateId}) pair,
  ) {
    Widget picker(
      String prefix,
      L10nKey label,
      String sel,
      ValueChanged<String> onSel,
    ) => BistreDropdown<String>(
      key: ValueKey<String>('studio_compare_${prefix}_picker'),
      options: options,
      selected: sel,
      onSelected: onSel,
      semanticsLabel: l10n.t(label),
      searchable: true,
      searchPlaceholder: l10n.t(L10nKey.studioCompareSearchRuns),
      searchFieldKey: ValueKey<String>('studio_compare_${prefix}_search'),
      minMenuWidth: 230,
      alignStart: true,
      expand: true,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final base = picker(
      'baseline',
      L10nKey.studioCompareBaseline,
      pair.baselineId,
      (id) => _selectPair(id, pair.candidateId),
    );
    final cand = picker(
      'candidate',
      L10nKey.studioCompareCandidate,
      pair.candidateId,
      (id) => _selectPair(pair.baselineId, id),
    );
    final swap = BistreIconButton(
      key: const ValueKey<String>('studio_compare_swap'),
      semanticsLabel: l10n.t(L10nKey.chatBranchCompareSwap),
      tooltip: l10n.t(L10nKey.chatBranchCompareSwap),
      size: 13,
      dimension: 30,
      onPressed: _swapRuns,
      iconBuilder: (color) => AnimatedBuilder(
        animation: _swapCtrl,
        builder: (_, child) {
          final t = Curves.easeOutCubic.transform(_swapCtrl.value);
          final turns =
              (_swapTurns - (_swapCtrl.isAnimating ? 1 : 0)) +
              (_swapCtrl.isAnimating ? t : 0.0);
          return Transform.rotate(angle: turns * math.pi, child: child);
        },
        child: BistreUiIcon.refresh.glyph(13, color),
      ),
    );
    return sideBySide
        ? bistreRow([base.exp, swap, cand.exp], spacing: 6)
        : bistreColumn(
            [
              bistreRow([base.exp, swap], spacing: 6, max: true),
              cand,
            ],
            spacing: 6,
            max: true,
          );
  }

  Widget _buildDeltaBar(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    StudioComparisonSnapshot base,
    StudioComparisonSnapshot cand,
  ) {
    final dMs = cand.durationMs - base.durationMs;
    final dUsd = cand.run.costMicros - base.run.costMicros;
    final dSteps = cand.run.stepIndex - base.run.stepIndex;
    Color deltaColor(int v) =>
        v == 0 ? theme.inkMuted : (v < 0 ? theme.statusOk : theme.statusWarn);
    final isDesktop = isStudioDesktopWidth(context);
    return BistreActionRow(
      builder: (ctx, hovered, hasFocusWithin) {
        final copyBtn = EngravedButton(
          key: const ValueKey<String>('studio_compare_copy_telemetry'),
          label: l10n.t(
            _copiedTelemetry
                ? L10nKey.studioCompareCopied
                : L10nKey.chatActionCopy,
          ),
          icon: _copiedTelemetry ? BistreUiIcon.check : BistreUiIcon.copy,
          iconColor: _copiedTelemetry ? theme.statusOk : theme.inkSecondary,
          compact: true,
          borderless: true,
          quiet: true,
          onPressed: () =>
              unawaited(_copyComparisonSummary(ctx, l10n, base, cand)),
        );
        return BistreSpacing.symV(4).pad(
          bistreRow([
            bistreWrap(
              [
                InkText.caption(
                  l10n.t(L10nKey.studioCompareDelta),
                  color: theme.inkMuted,
                  fontWeight: FontWeight.w600,
                  singleLine: true,
                ),
                StudioLtrMetricText(
                  formatStudioDeltaMs(l10n, dMs),
                  color: deltaColor(dMs),
                  fontWeight: FontWeight.w600,
                ),
                StudioLtrMetricText(
                  formatStudioDeltaUsd(l10n, dUsd),
                  color: deltaColor(dUsd),
                  fontWeight: FontWeight.w600,
                ),
                if (dSteps != 0)
                  StudioLtrMetricText(
                    '${dSteps > 0 ? '+' : ''}$dSteps',
                    color: deltaColor(dSteps),
                  ),
              ],
              spacing: 8,
              runSpacing: 2,
              center: true,
            ).exp,
            RestAccessibleActions(
              visible:
                  !isDesktop || hovered || hasFocusWithin || _copiedTelemetry,
              reduceMotionOverride: widget.reduceMotionOverride,
              child: BistreSpacing.only(s: 6).pad(
                _copiedTelemetry
                    ? Semantics(
                        liveRegion: true,
                        label: l10n.t(L10nKey.studioCompareCopied),
                        child: copyBtn,
                      )
                    : copyBtn,
              ),
            ),
          ], max: true).constrain(minHeight: 28),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.runs.length < 2) return const SizedBox.shrink();
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final pair = _resolvedPair;
    final snaps = [for (final r in widget.runs) _snapshotFor(theme, l10n, r)];
    final baseSnap = snaps.firstWhere(
      (s) => s.run.id == pair.baselineId,
      orElse: () => snaps.first,
    );
    final candSnap = snaps.firstWhere(
      (s) => s.run.id == pair.candidateId,
      orElse: () => snaps.last,
    );
    final options = <BistreDropdownOption<String>>[
      for (final s in snaps)
        BistreDropdownOption<String>(
          value: s.run.id,
          label: l10n.joinMeta([
            s.title,
            l10n.t(L10nKey.studioRunStep, {'step': s.run.stepIndex + 1}),
            if (s.durationMs > 0) formatStudioDurationMs(l10n, s.durationMs),
          ]),
          leading: BistreStatusMark(
            shape: s.statusShape,
            color: s.statusColor,
            size: 8,
          ),
          searchTerms: [
            s.title,
            s.run.id,
            s.statusLabel,
            if (runModeKey(s.run.mode) case final mk?) l10n.t(mk),
          ],
        ),
    ];

    return RepaintBoundary(
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final sideBySide =
              constraints.maxWidth >= kStudioComparisonSideBySideWidth;
          final basePane = StudioComparisonPane(
            snap: baseSnap,
            roleLabel: l10n.t(L10nKey.studioCompareBaseline),
            rubricColor: theme.accentBrass,
            keyPrefix: 'baseline',
            reduceMotionOverride: widget.reduceMotionOverride,
          );
          final candPane = StudioComparisonPane(
            snap: candSnap,
            roleLabel: l10n.t(L10nKey.studioCompareCandidate),
            rubricColor: theme.accentWax,
            keyPrefix: 'candidate',
            reduceMotionOverride: widget.reduceMotionOverride,
          );
          final panesBody = FolioFadeSlide(
            key: ValueKey<String>('cmp_${baseSnap.run.id}_${candSnap.run.id}'),
            reduceMotionOverride: widget.reduceMotionOverride,
            beginOffset: const Offset(0, 0.02),
            child: sideBySide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 8),
                        child: basePane,
                      ).exp,
                      DecoratedBox(
                        decoration: BoxDecoration(
                          border: BorderDirectional(
                            start: BorderSide(
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : theme.borderHairline,
                            ),
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(start: 8),
                          child: candPane,
                        ),
                      ).exp,
                    ],
                  )
                : bistreColumn(
                    [basePane, const FolioDivider(), candPane],
                    spacing: 4,
                    max: true,
                  ),
          );
          return bistreColumn(
            [
              _buildPickerStrip(l10n, options, sideBySide, pair),
              const FolioDivider(),
              panesBody,
              const FolioDivider(),
              _buildDeltaBar(ctx, theme, l10n, baseSnap, candSnap),
            ],
            spacing: 8,
            max: true,
          );
        },
      ),
    );
  }
}
