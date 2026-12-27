import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart'
    show StreamingPulseDot;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../subagents/subagent_overlay_coordinator.dart'
    show SubagentActionsScope, SubagentRowActions, buildSubagentInspectButtons;
import '../feed/content_direction.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart';
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_approval_controls.dart';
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
  bool _expanded = false, _showAllSearchHits = false;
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
        failed = e.status == 'failed',
        running = e.status == 'running';
    final preview = resolveToolPreviewData(e, l10n, synthesizeDiff: awaiting);
    final args = preview.args, effectiveDiff = preview.diff;
    final hasDiff = effectiveDiff != null && effectiveDiff.isNotEmpty;
    final label = humanToolName(e.toolName, l10n, args: args);
    final mcpNs = mcpServerNamespace(e.toolName);
    final target = extractToolTarget(e, args),
        cleanOutput = e.outputText.trim();
    final diffCounts = hasDiff
        ? memoizedDiffLineCounts(e.id, effectiveDiff)
        : null;
    final fullShellCmd = preview.shellCmd;
    final isSearchList = isSearchOrListTool(lower),
        isWebSearch = lower == 'web_search',
        isWebFetch = lower == 'web_fetch';
    final matchCount = isSearchList && !failed && !running
        ? countMatchLines(e.toolName, cleanOutput)
        : null;
    final searchHits = isWebSearch
        ? memoizedToolOutput(e.id, cleanOutput, parseWebSearchResults)
        : const <ParsedWebSearchHit>[];
    final fetchUrl = isWebFetch ? (args['url'] as String? ?? '').trim() : '';

    // Glob/Grep/List stay clean non-expandable rows with match pills (unless failed).
    // Fetch web is a direct clickable URL row (unless failed).
    final canExpand = (isSearchList || isWebFetch) && !failed
        ? false
        : isWebSearch
        ? (searchHits.isNotEmpty || cleanOutput.isNotEmpty)
        : (hasDiff || cleanOutput.isNotEmpty || fullShellCmd.isNotEmpty);

    final iconColor = switch (e.status) {
      'failed' => theme.statusErr,
      'awaiting_approval' => theme.accentWax,
      'running' => theme.accentBrass,
      _ => theme.inkMuted,
    };

    final VoidCallback? rowTap =
        isWebFetch &&
            !failed &&
            fetchUrl.isNotEmpty &&
            widget.onOpenLink != null
        ? () => widget.onOpenLink!(fetchUrl)
        : (canExpand ? () => setState(() => _expanded = !_expanded) : null);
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
        : isWebSearch && searchHits.isNotEmpty
        ? l10n.t(L10nKey.chatActivityResultsCount, {'count': searchHits.length})
        : null;

    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final hideRowDiffMeta = awaiting && hasDiff;
    final showRowHeader = !(awaiting && widget.suppressApprovalHeader);
    return bistreColumn([
      if (showRowHeader)
        Semantics(
          container: true,
          child:
              (awaiting
                      ? BistreSpacing.steb(16, 4, 16, 4)
                      : BistreSpacing.symV(2))
                  .pad(
                    bistreRow(
                      [
                        ActivityRowTap(
                          semanticsLabel: target.isEmpty
                              ? label
                              : '$label $target',
                          expanded: !awaiting && canExpand ? _expanded : null,
                          onPressed: awaiting ? null : rowTap,
                          child: bistreRow(
                            [
                              if (running)
                                StreamingPulseDot(
                                  color: theme.accentBrass,
                                  size: 7,
                                  reduceMotionOverride: theme.reducedEffects,
                                )
                              else
                                rowIcon.glyph(12, iconColor),
                              if (mcpNs != null) _pill(theme, mcpNs),
                              bistreRow(
                                [
                                  InkText.caption(
                                    label,
                                    color: failed
                                        ? theme.statusErr
                                        : theme.inkPrimary,
                                    singleLine: true,
                                  ).flexible,
                                  if (target.isNotEmpty && !hideRowDiffMeta)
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
                              if (!hideRowDiffMeta &&
                                  diffCounts != null &&
                                  (diffCounts.added > 0 ||
                                      diffCounts.removed > 0))
                                _diffBadges(l10n, theme, diffCounts),
                              if (e.durationMs > 0)
                                InkText.caption(
                                  l10n.formatDuration(
                                    e.durationMs,
                                    subSecondDecimals: true,
                                  ),
                                  color: theme.inkMuted,
                                  tabularFigures: true,
                                ),
                              if (!awaiting &&
                                  canExpand &&
                                  (!running || fullShellCmd.isNotEmpty))
                                RepaintBoundary(
                                  child: AnimatedRotation(
                                    turns: _expanded
                                        ? (isRtl ? -0.25 : 0.25)
                                        : 0.0,
                                    curve: BistreMotion.easeOut,
                                    duration: BistreMotion.overlayDuration(
                                      context,
                                    ),
                                    child: BistreUiIcon.chevronEnd.glyph(
                                      11,
                                      theme.inkMuted,
                                    ),
                                  ),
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
                            onPressed: () => widget.onRewindCheckpoint!(cpId),
                          ),
                      ],
                      spacing: 6,
                      max: true,
                    ),
                  ),
        ),
      if (awaiting || _hadApproval)
        DisclosureReveal(
          open: awaiting,
          reduceMotionOverride: widget.reduceMotionOverride,
          childBuilder: (_) => BistreLiveStatus(
            announcement:
                '${l10n.t(L10nKey.subagentStatusAwaitingApproval)}: $label',
            excludeSemantics: false,
            child: bistreColumn([
              ToolApprovalPreview(entry: e, frameless: true),
              BistreSpacing.steb(16, 10, 16, 12).pad(
                ToolApprovalControls(
                  entry: e,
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
        ),
      if (!awaiting && canExpand)
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          childBuilder: (_) => BistreSpacing.only(t: 4).pad(
            isWebSearch && searchHits.isNotEmpty
                ? _buildWebSearchDropdown(theme, l10n, searchHits)
                : bistreColumn([
                    if (fullShellCmd.isNotEmpty) ...[
                      toolShellCommandBox(theme, l10n, fullShellCmd),
                      if (hasDiff || cleanOutput.isNotEmpty)
                        const SizedBox(height: 6),
                    ],
                    if (hasDiff)
                      ToolDiffViewer(
                        diffText: effectiveDiff,
                        callId: e.id,
                        maxHeight: 220,
                      )
                    else if (cleanOutput.isNotEmpty)
                      toolMonoScrollBox(theme, clipText(cleanOutput, 2400)),
                  ]),
          ),
        ),
    ]);
  }

  Widget _buildWebSearchDropdown(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<ParsedWebSearchHit> hits,
  ) {
    final shown = _showAllSearchHits || hits.length <= 10
        ? hits
        : hits.sublist(0, 10);
    final remaining = hits.length - shown.length;
    return BistreSpacing.only(s: 16, t: 2, b: 2).pad(
      bistreColumn([
        for (final hit in shown)
          PressableArea(
            label: joinSemanticsLabel(hit.title, hit.host),
            onPressed: () => widget.onOpenLink?.call(hit.url),
            child: BistreSpacing.xy(6, 3).pad(
              bistreRow(
                [
                  BistreUiIcon.globe.glyph(11, theme.inkMuted),
                  OwnDirection(
                    text: hit.title,
                    child: InkText.caption(
                      hit.title,
                      color: theme.inkPrimary,
                      singleLine: true,
                    ),
                  ).exp,
                  InkText.caption(
                    hit.host,
                    singleLine: true,
                    textDirection: TextDirection.ltr,
                  ),
                ],
                spacing: 6,
                max: true,
              ),
            ),
          ),
        if (remaining > 0)
          EngravedButton(
            label: l10n.t(L10nKey.chatActivityShowMore, {'count': remaining}),
            compact: true,
            onPressed: () => setState(() => _showAllSearchHits = true),
          ).align(AlignmentDirectional.centerStart),
      ], spacing: 4),
    );
  }

  Widget _diffBadges(
    BistreLocalizationController l,
    BistreThemeData t,
    ({int added, int removed}) d,
  ) {
    Widget b(int n, L10nKey k, Color c) =>
        InkText.caption(l.t(k, {'count': n}), color: c, singleLine: true);
    return bistreRow([
      if (d.added > 0) b(d.added, L10nKey.toolDiffAdded, t.statusOk),
      if (d.removed > 0) b(d.removed, L10nKey.toolDiffRemoved, t.statusErr),
    ], spacing: 4);
  }

  Widget _pill(BistreThemeData theme, String text) => Container(
    padding: BistreSpacing.xy(6, 1),
    decoration: bistreBox(color: theme.bgSurface, radius: BistreRadius.full),
    child: InkText.caption(text, color: theme.inkMuted),
  );
}
