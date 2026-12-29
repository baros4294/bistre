import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart'
    show StreamingPulseDot;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../subagents/subagent_overlay_coordinator.dart'
    show SubagentActionsScope, SubagentRowActions, buildSubagentInspectButtons;
import 'activity_timeline_helpers.dart';
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_approval_controls.dart';
import 'tool_expanded_ledger.dart';
import 'tool_timeline_view.dart';

export 'disclosure_activity_rows.dart'
    show
        CollapsibleThoughtRow,
        CollapsibleThoughtRowState,
        GroupedActionRow,
        GroupedActionRowState;
export 'inline_sources_drawer.dart' show ActivityRowTap;
export 'tool_approval_controls.dart'
    show ToolApprovalPreview, ToolApprovalResponder, synthesizePendingEditDiff;
export 'tool_args_cache.dart' show ScopedToolApprovalCallback;

/// One borderless tool row along the guide rail.
class ToolTimelineRow extends StatefulWidget {
  const ToolTimelineRow({
    super.key,
    required this.entry,
    this.isActiveApproval = true,
    this.suppressApprovalHeader = false,
    this.reduceMotionOverride = false,
    this.onToolApproval,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
    this.onOpenLink,
    this.subagentActions,
  });

  final ToolActivityEntry entry;
  final bool isActiveApproval, suppressApprovalHeader, reduceMotionOverride;
  final ToolApprovalResponder? onToolApproval;
  final FutureOr<void> Function(String)? onApproveOnce,
      onApproveChat,
      onDeny,
      onStop;
  final ValueChanged<String>? onRewindCheckpoint, onOpenLink;
  final SubagentRowActions? subagentActions;

  @override
  State<ToolTimelineRow> createState() => ToolTimelineRowState();
}

class ToolTimelineRowState extends State<ToolTimelineRow> {
  bool _expanded = false;
  late bool _hadApproval = widget.entry.status == 'awaiting_approval';

  @override
  void didUpdateWidget(covariant ToolTimelineRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entry.status == 'awaiting_approval') _hadApproval = true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final e = widget.entry, lower = e.toolName.toLowerCase();
    final awaiting = e.status == 'awaiting_approval',
        failed = e.status == 'failed';
    final preview = resolveToolPreviewData(e, l10n, synthesizeDiff: awaiting);
    final hasDiff = preview.diff != null && preview.diff!.isNotEmpty;
    final label = humanToolName(e.toolName, l10n, args: preview.args);
    final cleanOutput = e.outputText.trim();
    final isWebSearch = lower == 'web_search';
    final searchHits = isWebSearch
        ? memoizedToolOutput(e.id, cleanOutput, parseWebSearchResults)
        : const <ParsedWebSearchHit>[];
    final canExpand =
        (isSearchOrListTool(lower) || lower == 'web_fetch') && !failed
        ? false
        : isWebSearch
        ? (searchHits.isNotEmpty || cleanOutput.isNotEmpty)
        : (hasDiff ||
              cleanOutput.isNotEmpty ||
              preview.shellCmd.isNotEmpty ||
              preview.args.isNotEmpty);

    return bistreColumn([
      if (!(awaiting && widget.suppressApprovalHeader))
        _buildRowHeader(
          context,
          theme,
          l10n,
          preview,
          label,
          cleanOutput,
          searchHits,
          canExpand,
        ),
      if (awaiting || _hadApproval) _buildApprovalDisclosure(l10n, label),
      if (!awaiting && canExpand)
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          childBuilder: (_) => ToolExpandedLedger(
            entry: e,
            preview: preview,
            cleanOutput: cleanOutput,
            searchHits: searchHits,
            reduceMotionOverride: widget.reduceMotionOverride,
            onOpenLink: widget.onOpenLink,
          ),
        ),
    ]);
  }

  Widget _buildRowHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ToolPreviewRecord preview,
    String label,
    String cleanOutput,
    List<ParsedWebSearchHit> searchHits,
    bool canExpand,
  ) {
    final e = widget.entry, lower = e.toolName.toLowerCase();
    final awaiting = e.status == 'awaiting_approval',
        failed = e.status == 'failed',
        running = e.status == 'running';
    final isWebFetch = lower == 'web_fetch',
        hasDiff = preview.diff != null && preview.diff!.isNotEmpty;
    final target = extractToolTarget(e, preview.args);
    final mcpNs = mcpServerNamespace(e.toolName);
    final diffCounts = hasDiff
        ? memoizedDiffLineCounts(e.id, preview.diff!)
        : null;
    final matchCount = isSearchOrListTool(lower) && !failed && !running
        ? countMatchLines(e.toolName, cleanOutput)
        : null;
    final fetchUrl = isWebFetch
        ? (preview.args['url'] as String? ?? '').trim()
        : '';
    final rowTap =
        isWebFetch &&
            !failed &&
            fetchUrl.isNotEmpty &&
            widget.onOpenLink != null
        ? () => widget.onOpenLink!(fetchUrl)
        : (canExpand ? () => setState(() => _expanded = !_expanded) : null);
    final iconColor = switch (e.status) {
      'failed' => theme.statusErr,
      'awaiting_approval' => theme.accentWax,
      'running' => theme.accentBrass,
      _ => theme.inkMuted,
    };
    final rowIcon = failed
        ? BistreUiIcon.info
        : (awaiting ? BistreUiIcon.shield : toolIconFor(e.toolName));
    final countPill = matchCount != null
        ? l10n.t(
            lower == 'grep'
                ? L10nKey.chatActivityMatchesCount
                : L10nKey.chatActivityFilesCount,
            {'count': matchCount},
          )
        : lower == 'web_search' && searchHits.isNotEmpty
        ? l10n.t(L10nKey.chatActivityResultsCount, {'count': searchHits.length})
        : null;
    final hideDiffMeta = awaiting && hasDiff;
    final headerPad = BistreSpacing.steb(
      0,
      awaiting ? 4 : 3,
      0,
      awaiting ? 4 : 3,
    );
    final Widget nodeGlyph = SizedBox.square(
      key: const Key('timeline_row_node_slot'),
      dimension: 16,
      child: Center(
        child: running
            ? StreamingPulseDot(
                color: theme.accentBrass,
                size: 7,
                reduceMotionOverride:
                    widget.reduceMotionOverride || theme.reducedEffects,
              )
            : rowIcon.glyph(12, iconColor),
      ),
    );
    final rowContent = bistreRow(
      [
        ActivityRowTap(
          semanticsLabel: target.isEmpty ? label : '$label $target',
          expanded: !awaiting && canExpand ? _expanded : null,
          onPressed: awaiting ? null : rowTap,
          child: bistreRow(
            [
              nodeGlyph,
              if (mcpNs != null) _pill(theme, mcpNs),
              bistreRow(
                [
                  InkText.caption(
                    label,
                    color: failed ? theme.statusErr : theme.inkPrimary,
                    fontWeight: (failed || running || awaiting)
                        ? FontWeight.w500
                        : null,
                    singleLine: true,
                  ).flexible,
                  if (target.isNotEmpty && !hideDiffMeta)
                    Expanded(
                      flex: 3,
                      child: InkText.caption(
                        target,
                        color: isWebFetch && !failed
                            ? theme.accentBrass
                            : theme.inkMuted,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      ),
                    ),
                ],
                spacing: 6,
                max: true,
              ).exp,
              if (countPill != null) _pill(theme, countPill),
              if (!hideDiffMeta &&
                  diffCounts != null &&
                  (diffCounts.added > 0 || diffCounts.removed > 0))
                _diffBadges(l10n, theme, diffCounts),
              if (e.durationMs > 0)
                InkText.caption(
                  l10n.formatDuration(e.durationMs, subSecondDecimals: true),
                  color: theme.inkMuted,
                  singleLine: true,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                ),
              if (!awaiting &&
                  canExpand &&
                  (!running || preview.shellCmd.isNotEmpty))
                VSyncDisclosureChevron(
                  open: _expanded,
                  size: 11,
                  color: _expanded ? theme.inkSecondary : theme.inkMuted,
                  reduceMotionOverride: widget.reduceMotionOverride,
                ),
            ],
            spacing: 6,
            max: true,
          ),
        ).exp,
        if (widget.subagentActions ??
                SubagentActionsScope.actionsFor(context, e)
            case final actions?)
          ...buildSubagentInspectButtons(
            l10n,
            actions.onInspect,
            onReviewConflict: actions.onReviewConflict,
          ),
        if (e.checkpointId case final cpId?
            when widget.onRewindCheckpoint != null)
          EngravedButton(
            label: l10n.t(L10nKey.toolRewind),
            compact: true,
            borderless: true,
            onPressed: () => widget.onRewindCheckpoint!(cpId),
          ),
      ],
      spacing: 6,
      max: true,
    );
    return Semantics(
      container: true,
      child: failed
          ? DecoratedBox(
              decoration: BoxDecoration(
                color: theme.statusErr.withValues(
                  alpha: theme.isDark ? 0.10 : 0.06,
                ),
                borderRadius: BistreRadius.chip,
              ),
              child: BistreSpacing.xy(4, 3).pad(rowContent),
            )
          : headerPad.pad(rowContent),
    );
  }

  Widget _buildApprovalDisclosure(
    BistreLocalizationController l10n,
    String label,
  ) => DisclosureReveal(
    open: widget.entry.status == 'awaiting_approval',
    reduceMotionOverride: widget.reduceMotionOverride,
    childBuilder: (_) => BistreLiveStatus(
      announcement: '${l10n.t(L10nKey.subagentStatusAwaitingApproval)}: $label',
      excludeSemantics: false,
      child: bistreColumn([
        ToolApprovalPreview(
          entry: widget.entry,
          frameless: true,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
        BistreSpacing.only(t: 10).pad(
          ToolApprovalControls(
            entry: widget.entry,
            isActiveApproval: widget.isActiveApproval,
            reduceMotionOverride: widget.reduceMotionOverride,
            onToolApproval: widget.onToolApproval,
            onApproveOnce: widget.onApproveOnce,
            onApproveChat: widget.onApproveChat,
            onDeny: widget.onDeny,
            onStop: widget.onStop,
          ),
        ),
      ]),
    ),
  );

  Widget _diffBadges(
    BistreLocalizationController l,
    BistreThemeData t,
    ({int added, int removed}) d,
  ) {
    Widget b(int n, L10nKey k, Color c) => InkText.caption(
      l.t(k, {'count': n}),
      color: c,
      singleLine: true,
      tabularFigures: true,
    );
    return bistreRow([
      if (d.added > 0) b(d.added, L10nKey.toolDiffAdded, t.statusOk),
      if (d.removed > 0) b(d.removed, L10nKey.toolDiffRemoved, t.statusErr),
    ], spacing: 4);
  }

  Widget _pill(BistreThemeData theme, String text) => InkText.caption(
    text,
    color: theme.inkMuted,
    tabularFigures: true,
    singleLine: true,
  );
}
