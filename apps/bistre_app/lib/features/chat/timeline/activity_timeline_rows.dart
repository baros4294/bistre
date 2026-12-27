import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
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
        : (hasDiff ||
              cleanOutput.isNotEmpty ||
              fullShellCmd.isNotEmpty ||
              args.isNotEmpty);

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

    final hideRowDiffMeta = awaiting && hasDiff;
    final showRowHeader = !(awaiting && widget.suppressApprovalHeader);
    final showRail = _expanded || running || failed || awaiting;
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : (failed
              ? theme.statusErr
              : (awaiting ? theme.accentWax : theme.accentBrass));
    final headerPad = BistreSpacing.steb(
      showRail ? 6 : 0,
      awaiting ? 4 : 2,
      0,
      awaiting ? 4 : 2,
    );
    return bistreColumn([
      if (showRowHeader)
        Semantics(
          container: true,
          child: Stack(
            children: [
              headerPad.pad(
                bistreRow(
                  [
                    ActivityRowTap(
                      semanticsLabel: target.isEmpty ? label : '$label $target',
                      expanded: !awaiting && canExpand ? _expanded : null,
                      onPressed: awaiting ? null : rowTap,
                      child: bistreRow(
                        [
                          if (running)
                            StreamingPulseDot(
                              color: theme.accentBrass,
                              size: 7,
                              reduceMotionOverride:
                                  widget.reduceMotionOverride ||
                                  theme.reducedEffects,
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
                              (diffCounts.added > 0 || diffCounts.removed > 0))
                            _diffBadges(l10n, theme, diffCounts),
                          if (e.durationMs > 0)
                            InkText.caption(
                              l10n.formatDuration(
                                e.durationMs,
                                subSecondDecimals: true,
                              ),
                              color: theme.inkMuted,
                              singleLine: true,
                              tabularFigures: true,
                              textDirection: TextDirection.ltr,
                            ),
                          if (!awaiting &&
                              canExpand &&
                              (!running || fullShellCmd.isNotEmpty))
                            VSyncDisclosureChevron(
                              open: _expanded,
                              size: 11,
                              color: _expanded
                                  ? theme.inkSecondary
                                  : theme.inkMuted,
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
                ),
              ),
              if (showRail)
                PositionedDirectional(
                  start: 0,
                  top: 2,
                  bottom: 2,
                  width: 2,
                  child: DecoratedBox(
                    key: const Key('tool_timeline_active_rail'),
                    decoration: BoxDecoration(color: railColor),
                  ),
                ),
            ],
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
              ToolApprovalPreview(
                entry: e,
                frameless: true,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
              BistreSpacing.only(t: 10).pad(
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
          childBuilder: (_) => _buildExpandedLedger(
            theme,
            l10n,
            isWebSearch: isWebSearch,
            searchHits: searchHits,
            fullShellCmd: fullShellCmd,
            hasDiff: hasDiff,
            effectiveDiff: effectiveDiff,
            args: args,
            cleanOutput: cleanOutput,
            failed: failed,
          ),
        ),
    ]);
  }

  Widget _buildExpandedLedger(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isWebSearch,
    required List<ParsedWebSearchHit> searchHits,
    required String fullShellCmd,
    required bool hasDiff,
    required String? effectiveDiff,
    required Map<String, Object?> args,
    required String cleanOutput,
    required bool failed,
  }) {
    if (isWebSearch && searchHits.isNotEmpty) {
      return BistreSpacing.only(t: 4)
          .pad(_buildWebSearchDropdown(theme, l10n, searchHits));
    }
    final prettyArgs = !hasDiff && fullShellCmd.isEmpty && args.isNotEmpty
        ? clipText(const JsonEncoder.withIndent('  ').convert(args), 1600)
        : '';
    final clippedOut = !hasDiff && cleanOutput.isNotEmpty
        ? clipText(cleanOutput, 2400)
        : '';
    return BistreSpacing.only(t: 4).pad(
      bistreColumn([
        if (fullShellCmd.isNotEmpty)
          toolShellCommandBox(
            theme,
            l10n,
            fullShellCmd,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        if (prettyArgs.isNotEmpty)
          toolMonoScrollBox(
            theme,
            prettyArgs,
            maxHeight: 132,
            headerLabel: l10n.t(L10nKey.studioTelemetryPayload),
            copySemanticsLabel: l10n.t(L10nKey.chatCodeCopy),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            reduceMotionOverride: widget.reduceMotionOverride,
            startRailColor: theme.accentBrass,
            onCopy: () {
              BistreHaptics.confirm();
              unawaited(Clipboard.setData(ClipboardData(text: prettyArgs)));
            },
          ),
        if (hasDiff)
          ToolDiffViewer(
            diffText: effectiveDiff!,
            callId: widget.entry.id,
            maxHeight: 220,
            frameless: true,
          )
        else if (clippedOut.isNotEmpty)
          toolMonoScrollBox(
            theme,
            clippedOut,
            headerLabel: l10n.t(L10nKey.subagentEventToolResult),
            copySemanticsLabel: l10n.t(L10nKey.chatCodeCopy),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            reduceMotionOverride: widget.reduceMotionOverride,
            startRailColor: failed ? theme.statusErr : theme.borderControl,
            onCopy: () {
              BistreHaptics.confirm();
              unawaited(Clipboard.setData(ClipboardData(text: cleanOutput)));
            },
          ),
      ], spacing: 6),
    );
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
            borderless: true,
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
