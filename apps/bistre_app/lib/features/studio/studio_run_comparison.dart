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
import '../chat/feed/content_direction.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'studio_run_card.dart' show runModeKey, runStatusPresentation;
import 'studio_telemetry_widgets.dart';

/// Width threshold where Baseline and Candidate comparison panes sit side by side.
const double kStudioComparisonSideBySideWidth = 480.0;

typedef _RunTelemetrySnapshot = ({
  EngineAgentRun run,
  String title,
  String statusLabel,
  BistreStatusShape statusShape,
  Color statusColor,
  int durationMs,
  int toolCount,
  int avgToolLatencyMs,
});

/// Responsive editorial Baseline vs Candidate run comparison ledger.
///
/// Uses compact vertical searchable dropdowns (`FuzzySearchIndex`), GPU-rotated swap
/// control, `2.5 px` directional start-edge semantic rubric rails, and right-aligned
/// LTR tabular telemetry with signed deltas. Expands side-by-side on desktop widths
/// (`>= 480 px`) and stacks cleanly on narrow docked/tablet/mobile (`320 dp` safe).
class StudioRunComparisonLedger extends StatefulWidget {
  const StudioRunComparisonLedger({
    super.key,
    required this.runs,
    required this.controller,
    this.initialBaselineId,
    this.initialCandidateId,
    this.reduceMotionOverride = false,
  });

  final List<EngineAgentRun> runs;
  final FolioController controller;
  final String? initialBaselineId;
  final String? initialCandidateId;
  final bool reduceMotionOverride;

  @override
  State<StudioRunComparisonLedger> createState() =>
      _StudioRunComparisonLedgerState();
}

class _StudioRunComparisonLedgerState extends State<StudioRunComparisonLedger>
    with SingleTickerProviderStateMixin {
  late String _baselineId;
  late String _candidateId;
  late final AnimationController _swapCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
  );
  int _swapTurns = 0;
  bool _copiedTelemetry = false;
  Timer? _copiedResetTimer;

  @override
  void initState() {
    super.initState();
    _syncIds(initial: true);
  }

  @override
  void didUpdateWidget(covariant StudioRunComparisonLedger oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncIds(initial: false);
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _swapCtrl.dispose();
    super.dispose();
  }

  void _syncIds({required bool initial}) {
    final ids = [for (final r in widget.runs) r.id];
    if (ids.isEmpty) {
      _baselineId = '';
      _candidateId = '';
      return;
    }
    if (initial || !ids.contains(_baselineId)) {
      _baselineId =
          widget.initialBaselineId != null &&
              ids.contains(widget.initialBaselineId)
          ? widget.initialBaselineId!
          : ids.first;
    }
    if (initial || !ids.contains(_candidateId)) {
      final fallback = ids.firstWhere(
        (id) => id != _baselineId,
        orElse: () => ids.first,
      );
      _candidateId =
          widget.initialCandidateId != null &&
              ids.contains(widget.initialCandidateId)
          ? widget.initialCandidateId!
          : fallback;
    }
  }

  void _swapRuns() {
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    setState(() {
      final prevBase = _baselineId;
      _baselineId = _candidateId;
      _candidateId = prevBase;
      _swapTurns++;
    });
    if (reduced) {
      _swapCtrl.value = 1.0;
    } else {
      unawaited(_swapCtrl.forward(from: 0.0));
    }
  }

  _RunTelemetrySnapshot _snapshotFor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final (statusKey, shape, color) = runStatusPresentation(theme, run.status);
    final thread = widget.controller.threads
        .where((t) => t.id == run.threadId)
        .firstOrNull;
    final title = thread == null || thread.title.trim().isEmpty
        ? l10n.t(L10nKey.shellThreadDefaultTitle)
        : thread.title;
    final durationMs = run.updatedAtMs > run.createdAtMs && run.createdAtMs > 0
        ? run.updatedAtMs - run.createdAtMs
        : 0;
    final tools =
        widget.controller.session.toolActivitiesByThread[run.threadId] ??
        const <ToolActivityEntry>[];
    var totalToolMs = 0;
    var measuredTools = 0;
    for (final t in tools) {
      if (t.durationMs > 0) {
        totalToolMs += t.durationMs;
        measuredTools++;
      }
    }
    return (
      run: run,
      title: title,
      statusLabel: l10n.t(statusKey),
      statusShape: shape,
      statusColor: color,
      durationMs: durationMs,
      toolCount: tools.length,
      avgToolLatencyMs: measuredTools > 0 ? totalToolMs ~/ measuredTools : 0,
    );
  }

  List<BistreDropdownOption<String>> _buildRunOptions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => <BistreDropdownOption<String>>[
    for (final run in widget.runs)
      _optionForRun(theme, l10n, _snapshotFor(theme, l10n, run)),
  ];

  BistreDropdownOption<String> _optionForRun(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    _RunTelemetrySnapshot snap,
  ) {
    final modeKey = runModeKey(snap.run.mode);
    final elapsed = formatStudioDurationMs(snap.durationMs);
    final label = l10n.joinMeta(<String>[
      snap.title,
      l10n.t(L10nKey.studioRunStep, {'step': snap.run.stepIndex + 1}),
      if (elapsed.isNotEmpty) elapsed,
    ]);
    return BistreDropdownOption<String>(
      value: snap.run.id,
      label: label,
      leading: BistreStatusMark(
        shape: snap.statusShape,
        color: snap.statusColor,
        size: 8,
      ),
      searchTerms: <String>[
        snap.title,
        snap.run.id,
        snap.statusLabel,
        if (modeKey != null) l10n.t(modeKey),
      ],
    );
  }

  Future<void> _copyComparisonSummary(
    BuildContext context,
    BistreLocalizationController l10n,
    _RunTelemetrySnapshot base,
    _RunTelemetrySnapshot cand,
  ) async {
    final baseTs = formatStudioIsoTimestamp(
      context,
      l10n,
      base.run.updatedAtMs,
    );
    final candTs = formatStudioIsoTimestamp(
      context,
      l10n,
      cand.run.updatedAtMs,
    );
    final deltaMs = formatStudioDeltaMs(cand.durationMs - base.durationMs);
    final deltaUsd = formatStudioDeltaUsd(
      l10n,
      cand.run.costMicros - base.run.costMicros,
    );
    final summary =
        'Baseline: ${base.title} (${base.statusLabel}, '
        '${formatStudioDurationMs(base.durationMs)}, '
        '${formatLocalizedUsd(l10n, base.run.costMicros)}, $baseTs)\n'
        'Candidate: ${cand.title} (${cand.statusLabel}, '
        '${formatStudioDurationMs(cand.durationMs)}, '
        '${formatLocalizedUsd(l10n, cand.run.costMicros)}, $candTs)\n'
        'Delta: $deltaMs | $deltaUsd';
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    await widget.controller.copyText(summary);
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copiedTelemetry = true);
    if (!reduced) {
      _copiedResetTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) setState(() => _copiedTelemetry = false);
      });
    }
  }

  Widget _buildPickerStrip(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<BistreDropdownOption<String>> options,
    bool sideBySide,
  ) {
    final searchHint = l10n.t(L10nKey.studioCompareSearchRuns);
    final basePicker = BistreDropdown<String>(
      key: const ValueKey<String>('studio_compare_baseline_picker'),
      options: options,
      selected: _baselineId,
      onSelected: (id) => setState(() => _baselineId = id),
      semanticsLabel: l10n.t(L10nKey.studioCompareBaseline),
      searchable: true,
      searchPlaceholder: searchHint,
      searchFieldKey: const ValueKey<String>('studio_compare_baseline_search'),
      minMenuWidth: 230,
      alignStart: true,
      expand: true,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final candPicker = BistreDropdown<String>(
      key: const ValueKey<String>('studio_compare_candidate_picker'),
      options: options,
      selected: _candidateId,
      onSelected: (id) => setState(() => _candidateId = id),
      semanticsLabel: l10n.t(L10nKey.studioCompareCandidate),
      searchable: true,
      searchPlaceholder: searchHint,
      searchFieldKey: const ValueKey<String>('studio_compare_candidate_search'),
      minMenuWidth: 230,
      alignStart: true,
      expand: true,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final swapButton = BistreIconButton(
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
          final angle =
              ((_swapTurns - (_swapCtrl.isAnimating ? 1 : 0)) +
                  (_swapCtrl.isAnimating ? t : 0.0)) *
              math.pi;
          return Transform.rotate(angle: angle, child: child);
        },
        child: BistreUiIcon.refresh.glyph(13, color),
      ),
    );
    if (sideBySide) {
      return bistreRow([
        basePicker.exp,
        swapButton,
        candPicker.exp,
      ], spacing: 6);
    }
    return bistreColumn(
      [
        bistreRow([basePicker.exp, swapButton], spacing: 6, max: true),
        candPicker,
      ],
      spacing: 6,
      max: true,
    );
  }

  Widget _buildPane(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    _RunTelemetrySnapshot snap, {
    required String roleLabel,
    required Color rubricColor,
    required String keyPrefix,
  }) {
    final durationText = snap.durationMs > 0
        ? formatStudioDurationMs(snap.durationMs)
        : '0 ms';
    final latencyText = snap.avgToolLatencyMs > 0
        ? formatStudioDurationMs(snap.avgToolLatencyMs)
        : '-';
    final ts = formatStudioIsoTimestamp(context, l10n, snap.run.updatedAtMs);
    return StudioRubricRow(
      rubricKey: ValueKey<String>('studio_compare_rubric_$keyPrefix'),
      rubricColor: rubricColor,
      padding: const EdgeInsetsDirectional.fromSTEB(11, 6, 4, 6),
      child: bistreColumn(
        [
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
            value: durationText,
          ),
          StudioTelemetryRow(
            label: l10n.t(L10nKey.chatUsageCostLabel),
            value: formatLocalizedUsd(l10n, snap.run.costMicros),
          ),
          if (snap.toolCount > 0)
            StudioTelemetryRow(
              label: l10n.t(L10nKey.studioTelemetryLatency),
              value: '$latencyText (${snap.toolCount})',
            ),
          if (ts.isNotEmpty)
            StudioTelemetryRow(
              label: l10n.t(L10nKey.studioTelemetryUpdated),
              value: ts,
              valueColor: theme.inkSecondary,
            ),
          if (snap.run.status == 'running')
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 2),
              child: StudioLiveHairlineRule(
                color: theme.accentBrass,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ),
        ],
        spacing: 4,
        start: true,
      ),
    );
  }

  Widget _buildDeltaBar(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    _RunTelemetrySnapshot base,
    _RunTelemetrySnapshot cand,
  ) {
    final deltaMs = cand.durationMs - base.durationMs;
    final deltaMicros = cand.run.costMicros - base.run.costMicros;
    final deltaSteps = cand.run.stepIndex - base.run.stepIndex;
    Color deltaColor(int v) =>
        v == 0 ? theme.inkMuted : (v < 0 ? theme.statusOk : theme.statusErr);
    final isDesktop = isStudioDesktopWidth(context);

    return BistreActionRow(
      builder: (ctx, hovered, hasFocusWithin) {
        final showActions = !isDesktop || hovered || hasFocusWithin;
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
        final wrappedCopy = _copiedTelemetry
            ? Semantics(
                liveRegion: true,
                label: l10n.t(L10nKey.studioCompareCopied),
                child: copyBtn,
              )
            : copyBtn;
        return BistreSpacing.symV(4).pad(
          bistreRow(
            [
              bistreWrap(
                [
                  InkText.caption(
                    l10n.t(L10nKey.studioCompareDelta),
                    color: theme.inkMuted,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                  StudioLtrMetricText(
                    formatStudioDeltaMs(deltaMs),
                    color: deltaColor(deltaMs),
                    fontWeight: FontWeight.w600,
                  ),
                  StudioLtrMetricText(
                    formatStudioDeltaUsd(l10n, deltaMicros),
                    color: deltaColor(deltaMicros),
                    fontWeight: FontWeight.w600,
                  ),
                  if (deltaSteps != 0)
                    StudioLtrMetricText(
                      '${deltaSteps > 0 ? '+' : ''}$deltaSteps',
                      color: deltaColor(deltaSteps),
                    ),
                ],
                spacing: 8,
                runSpacing: 2,
                center: true,
              ).exp,
              RestAccessibleActions(
                visible: showActions || _copiedTelemetry,
                collapseWhenHidden: false,
                reduceMotionOverride: widget.reduceMotionOverride,
                child: wrappedCopy,
              ),
            ],
            spacing: 6,
            max: true,
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.runs.length < 2) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final baseRun = widget.runs.firstWhere(
      (r) => r.id == _baselineId,
      orElse: () => widget.runs.first,
    );
    final candRun = widget.runs.firstWhere(
      (r) => r.id == _candidateId,
      orElse: () => widget.runs.last,
    );
    final baseSnap = _snapshotFor(theme, l10n, baseRun);
    final candSnap = _snapshotFor(theme, l10n, candRun);
    final options = _buildRunOptions(theme, l10n);

    return RepaintBoundary(
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final sideBySide =
              constraints.maxWidth >= kStudioComparisonSideBySideWidth;
          final basePane = _buildPane(
            ctx,
            theme,
            l10n,
            baseSnap,
            roleLabel: l10n.t(L10nKey.studioCompareBaseline),
            rubricColor: theme.accentBrass,
            keyPrefix: 'baseline',
          );
          final candPane = _buildPane(
            ctx,
            theme,
            l10n,
            candSnap,
            roleLabel: l10n.t(L10nKey.studioCompareCandidate),
            rubricColor: theme.accentWax,
            keyPrefix: 'candidate',
          );
          final panesBody = FolioFadeSlide(
            key: ValueKey<String>('cmp_${baseRun.id}_${candRun.id}'),
            reduceMotionOverride: widget.reduceMotionOverride,
            beginOffset: const Offset(0, 0.02),
            child: sideBySide
                ? IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        basePane.exp,
                        const Padding(
                          padding: EdgeInsetsDirectional.symmetric(
                            horizontal: 8,
                          ),
                          child: FolioDivider(vertical: true),
                        ),
                        candPane.exp,
                      ],
                    ),
                  )
                : bistreColumn(
                    [basePane, const FolioDivider(), candPane],
                    spacing: 4,
                    max: true,
                  ),
          );
          return bistreColumn(
            [
              _buildPickerStrip(theme, l10n, options, sideBySide),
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
