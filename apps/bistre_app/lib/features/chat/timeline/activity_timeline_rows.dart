import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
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
  final bool isActiveApproval;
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final e = widget.entry, lower = e.toolName.toLowerCase();
    final awaiting = e.status == 'awaiting_approval',
        failed = e.status == 'failed',
        running = e.status == 'running';
    final args = memoizedDecodeToolArgs(
      e.id,
      e.argumentsJson.trim().isNotEmpty
          ? e.argumentsJson
          : (awaiting ? e.outputText : ''),
    );
    final label = humanToolName(e.toolName, l10n, args: args);
    final mcpNs = mcpServerNamespace(e.toolName);
    final target = extractToolTarget(e, args),
        cleanOutput = e.outputText.trim();
    final rawDiff = e.diffText?.trim() ?? '';
    final effectiveDiff = rawDiff.isNotEmpty
        ? rawDiff
        : (awaiting ? synthesizePendingEditDiff(e.toolName, args, l10n) : null);
    final hasDiff = effectiveDiff != null && effectiveDiff.isNotEmpty;
    final diffCounts = hasDiff
        ? memoizedDiffLineCounts(e.id, effectiveDiff)
        : null;
    final fullShellCmd = isShellTool(lower)
        ? (args['command'] as String? ?? '').trim()
        : '';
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
        : canExpand
        ? () => setState(() => _expanded = !_expanded)
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          container: true,
          child: BistreSpacing.symV(2).pad(
            Row(
              spacing: 6,
              children: [
                ActivityRowTap(
                  semanticsLabel: target.isEmpty ? label : '$label $target',
                  expanded: canExpand ? _expanded : null,
                  onPressed: rowTap,
                  child: Row(
                    spacing: 6,
                    children: [
                      (failed
                              ? BistreUiIcon.info
                              : awaiting
                              ? BistreUiIcon.shield
                              : toolIconFor(e.toolName))
                          .glyph(12, iconColor),
                      if (mcpNs != null) _pill(theme, mcpNs),
                      Row(
                        spacing: 6,
                        children: [
                          InkText.caption(
                            label,
                            color: failed ? theme.statusErr : theme.inkPrimary,
                            singleLine: true,
                          ).flexible,
                          if (target.isNotEmpty)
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
                      ).exp,
                      if (matchCount != null ||
                          (isWebSearch && searchHits.isNotEmpty))
                        _pill(
                          theme,
                          l10n.t(
                            matchCount == null
                                ? L10nKey.chatActivityResultsCount
                                : lower == 'grep'
                                ? L10nKey.chatActivityMatchesCount
                                : L10nKey.chatActivityFilesCount,
                            {'count': matchCount ?? searchHits.length},
                          ),
                        ),
                      if (diffCounts != null &&
                          (diffCounts.added > 0 || diffCounts.removed > 0))
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4,
                          children: [
                            for (final (n, k, c) in [
                              (
                                diffCounts.added,
                                L10nKey.toolDiffAdded,
                                theme.statusOk,
                              ),
                              (
                                diffCounts.removed,
                                L10nKey.toolDiffRemoved,
                                theme.statusErr,
                              ),
                            ])
                              if (n > 0)
                                InkText.caption(
                                  l10n.t(k, {'count': n}),
                                  color: c,
                                  singleLine: true,
                                ),
                          ],
                        ),
                      if (e.durationMs > 0)
                        InkText.caption(
                          l10n.formatDuration(
                            e.durationMs,
                            subSecondDecimals: true,
                          ),
                          color: theme.inkMuted,
                        ),
                      if (canExpand && (!running || fullShellCmd.isNotEmpty))
                        (_expanded
                                ? BistreUiIcon.chevronDown
                                : BistreUiIcon.chevronEnd)
                            .glyph(11, theme.inkMuted),
                    ],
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
            ),
          ),
        ),
        if (awaiting) ...[
          const SizedBox(height: 6),
          ToolApprovalPreview(entry: e),
          const SizedBox(height: 8),
          ToolApprovalControls(
            entry: e,
            isActiveApproval: widget.isActiveApproval,
            onToolApproval: widget.onToolApproval,
            onApproveOnce: widget.onApproveOnce,
            onApproveChat: widget.onApproveChat,
            onDeny: widget.onDeny,
            onStop: widget.onStop,
          ),
        ] else if (_expanded && canExpand) ...[
          const SizedBox(height: 4),
          if (isWebSearch && searchHits.isNotEmpty)
            _buildWebSearchDropdown(theme, l10n, searchHits)
          else ...[
            if (fullShellCmd.isNotEmpty) ...[
              toolShellCommandBox(theme, l10n, fullShellCmd),
              if (hasDiff || cleanOutput.isNotEmpty) const SizedBox(height: 6),
            ],
            if (hasDiff)
              ToolDiffViewer(
                diffText: effectiveDiff,
                callId: e.id,
                maxHeight: 220,
              )
            else if (cleanOutput.isNotEmpty)
              toolMonoScrollBox(theme, clipText(cleanOutput, 2400)),
          ],
        ],
      ],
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
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          for (final hit in shown)
            PressableArea(
              label: hit.title,
              onPressed: () => widget.onOpenLink?.call(hit.url),
              child: BistreSpacing.xy(6, 3).pad(
                Row(
                  spacing: 6,
                  children: [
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
                ),
              ),
            ),
          if (remaining > 0)
            EngravedButton(
              label: l10n.t(L10nKey.chatActivityShowMore, {'count': remaining}),
              compact: true,
              onPressed: () => setState(() => _showAllSearchHits = true),
            ).align(AlignmentDirectional.centerStart),
        ],
      ),
    );
  }

  Widget _pill(BistreThemeData theme, String text) => Container(
    padding: BistreSpacing.xy(6, 1),
    decoration: bistreBox(color: theme.bgSurface, radius: BistreRadius.full),
    child: InkText.caption(text, color: theme.inkMuted),
  );
}
