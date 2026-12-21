import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart';
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_args_cache.dart' show ScopedToolApprovalCallback;
import 'tool_timeline_view.dart';

export 'disclosure_activity_rows.dart'
    show
        CollapsibleThoughtRow,
        CollapsibleThoughtRowState,
        GroupedActionRow,
        GroupedActionRowState;
export 'inline_sources_drawer.dart' show ActivityRowTap;
export 'tool_args_cache.dart' show ScopedToolApprovalCallback;

/// One borderless tool row along the guide rail.
class ToolTimelineRow extends StatefulWidget {
  const ToolTimelineRow({
    super.key,
    required this.entry,
    this.onApproveScoped,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
    this.onOpenLink,
  });

  final ToolActivityEntry entry;
  final ScopedToolApprovalCallback? onApproveScoped;
  final FutureOr<void> Function(String)? onApproveOnce;
  final FutureOr<void> Function(String)? onApproveChat;
  final FutureOr<void> Function(String)? onDeny;
  final FutureOr<void> Function(String)? onStop;
  final ValueChanged<String>? onRewindCheckpoint;
  final ValueChanged<String>? onOpenLink;

  @override
  State<ToolTimelineRow> createState() => ToolTimelineRowState();
}

class ToolTimelineRowState extends State<ToolTimelineRow> {
  bool _expanded = false;
  bool _showAllSearchHits = false;
  bool _submittingDecision = false;

  @override
  void didUpdateWidget(covariant ToolTimelineRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id ||
        oldWidget.entry.status != widget.entry.status)
      _submittingDecision = false;
  }

  Future<void> _submitDecision(
    FutureOr<void> Function(String) handler,
    String id, {
    bool boundary = false,
  }) async {
    if (_submittingDecision) return;
    setState(() => _submittingDecision = true);
    boundary ? BistreHaptics.boundary() : BistreHaptics.confirm();
    try {
      await handler(id);
    } catch (e, st) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          stack: st,
          library: 'activity_timeline_rows',
        ),
      );
    } finally {
      if (mounted && _submittingDecision)
        setState(() => _submittingDecision = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final w = widget;
    final e = w.entry;
    final lower = e.toolName.toLowerCase();
    final awaiting = e.status == 'awaiting_approval';
    final failed = e.status == 'failed';
    final running = e.status == 'running';
    final args = memoizedDecodeToolArgs(
      e.id,
      e.argumentsJson.trim().isNotEmpty
          ? e.argumentsJson
          : (awaiting ? e.outputText : ''),
    );
    final label = humanToolName(e.toolName, l10n, args: args);
    final mcpNs = mcpServerNamespace(e.toolName);
    final target = extractToolTarget(e, args);
    final cleanOutput = e.outputText.trim();

    final rawDiff = e.diffText?.trim() ?? '';
    final effectiveDiff = rawDiff.isNotEmpty
        ? rawDiff
        : (awaiting ? synthesizePendingEditDiff(e.toolName, args) : null);
    final hasDiff = effectiveDiff != null && effectiveDiff.isNotEmpty;
    final diffCounts = hasDiff
        ? memoizedDiffLineCounts(e.id, effectiveDiff)
        : null;

    final fullShellCmd = isShellTool(lower)
        ? (args['command'] as String? ?? '').trim()
        : '';

    final isSearchList = isSearchOrListTool(lower);
    final matchCount = isSearchList && !failed && !running
        ? countMatchLines(e.toolName, cleanOutput)
        : null;

    final isWebSearch = lower == 'web_search';
    final searchHits = isWebSearch
        ? memoizedToolOutput(e.id, cleanOutput, parseWebSearchResults)
        : const <ParsedWebSearchHit>[];

    final isWebFetch = lower == 'web_fetch';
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
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: ActivityRowTap(
                    semanticsLabel: target.isEmpty ? label : '$label $target',
                    expanded: canExpand ? _expanded : null,
                    onPressed: rowTap,
                    child: Row(
                      children: [
                        BistreIcon(
                          failed
                              ? BistreUiIcon.info
                              : awaiting
                              ? BistreUiIcon.shield
                              : toolIconFor(e.toolName),
                          size: 12,
                          color: iconColor,
                        ),
                        const SizedBox(width: 6),
                        if (mcpNs != null) ...[
                          _compactPill(theme, mcpNs),
                          const SizedBox(width: 5),
                        ],
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: InkText(
                                  label,
                                  role: InkTextRole.captionMeta,
                                  color: failed
                                      ? theme.statusErr
                                      : theme.inkPrimary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (target.isNotEmpty) ...[
                                const SizedBox(width: 6),
                                Expanded(
                                  flex: 3,
                                  child: InkText(
                                    target,
                                    role: InkTextRole.captionMeta,
                                    color: isWebFetch && !failed
                                        ? theme.accentBrass
                                        : theme.inkMuted,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (matchCount != null) ...[
                          const SizedBox(width: 6),
                          _compactPill(
                            theme,
                            l10n.t(
                              lower == 'grep'
                                  ? L10nKey.chatActivityMatchesCount
                                  : L10nKey.chatActivityFilesCount,
                              {'count': matchCount},
                            ),
                          ),
                        ],
                        if (isWebSearch && searchHits.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          _compactPill(
                            theme,
                            l10n.t(L10nKey.chatActivityResultsCount, {
                              'count': searchHits.length,
                            }),
                          ),
                        ],
                        if (diffCounts != null &&
                            (diffCounts.added > 0 ||
                                diffCounts.removed > 0)) ...[
                          const SizedBox(width: 6),
                          _diffCountBadges(theme, l10n, diffCounts),
                        ],
                        if (e.durationMs > 0) ...[
                          const SizedBox(width: 6),
                          InkText(
                            l10n.formatDuration(
                              e.durationMs,
                              subSecondDecimals: true,
                            ),
                            role: InkTextRole.captionMeta,
                            color: theme.inkMuted,
                          ),
                        ],
                        if (canExpand &&
                            (!running || fullShellCmd.isNotEmpty)) ...[
                          const SizedBox(width: 4),
                          BistreIcon(
                            _expanded
                                ? BistreUiIcon.chevronDown
                                : BistreUiIcon.chevronEnd,
                            size: 11,
                            color: theme.inkMuted,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (e.checkpointId case final cpId?
                    when widget.onRewindCheckpoint != null) ...[
                  const SizedBox(width: 6),
                  EngravedButton(
                    label: l10n.t(L10nKey.toolRewind),
                    compact: true,
                    onPressed: () => widget.onRewindCheckpoint!(cpId),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (awaiting) ...[
          const SizedBox(height: 6),
          if (hasDiff)
            ToolDiffViewer(
              diffText: effectiveDiff,
              callId: e.id,
              maxHeight: 210,
            )
          else if (fullShellCmd.isNotEmpty)
            _shellCommandBox(theme, l10n, fullShellCmd)
          else if (cleanOutput.isNotEmpty)
            _monoScrollBox(theme, clipText(cleanOutput, 1200)),
          if (hasDiff || fullShellCmd.isNotEmpty || cleanOutput.isNotEmpty)
            const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (k, dec, cb, pri, dest, bnd) in [
                (
                  L10nKey.toolApproveOnce,
                  'approve_once',
                  w.onApproveOnce,
                  true,
                  false,
                  false,
                ),
                (
                  L10nKey.toolApproveChat,
                  'approve_for_thread',
                  w.onApproveChat,
                  false,
                  false,
                  false,
                ),
                (L10nKey.toolDeny, 'deny', w.onDeny, false, false, true),
                (L10nKey.toolStop, 'stop', w.onStop, false, true, true),
              ])
                if (w.onApproveScoped != null || cb != null)
                  EngravedButton(
                    label: l10n.t(k),
                    primary: pri,
                    destructive: dest,
                    compact: true,
                    onPressed: _submittingDecision
                        ? null
                        : () => unawaited(
                            _submitDecision(
                              (id) =>
                                  w.onApproveScoped?.call(
                                    e.threadId,
                                    e.runId,
                                    id,
                                    dec,
                                  ) ??
                                  cb!(id),
                              e.id,
                              boundary: bnd,
                            ),
                          ),
                  ),
            ],
          ),
        ] else if (_expanded && canExpand) ...[
          const SizedBox(height: 4),
          if (isWebSearch && searchHits.isNotEmpty)
            _buildWebSearchDropdown(theme, l10n, searchHits)
          else ...[
            if (fullShellCmd.isNotEmpty) ...[
              _shellCommandBox(theme, l10n, fullShellCmd),
              if (hasDiff || cleanOutput.isNotEmpty) const SizedBox(height: 6),
            ],
            if (hasDiff)
              ToolDiffViewer(
                diffText: effectiveDiff,
                callId: e.id,
                maxHeight: 220,
              )
            else if (cleanOutput.isNotEmpty)
              _monoScrollBox(theme, clipText(cleanOutput, 2400)),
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
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 16, top: 2, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < shown.length; i++) ...[
            if (i > 0) const SizedBox(height: 4),
            PressableArea(
              label: shown[i].title,
              onPressed: () => widget.onOpenLink?.call(shown[i].url),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 6,
                  vertical: 3,
                ),
                child: Row(
                  children: [
                    BistreIcon(
                      BistreUiIcon.globe,
                      size: 11,
                      color: theme.inkMuted,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: InkText(
                        shown[i].title,
                        role: InkTextRole.captionMeta,
                        color: theme.inkPrimary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkText(
                      shown[i].host,
                      role: InkTextRole.captionMeta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (remaining > 0)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(top: 4),
                child: EngravedButton(
                  label: l10n.t(L10nKey.chatActivityShowMore, {
                    'count': remaining,
                  }),
                  compact: true,
                  onPressed: () => setState(() => _showAllSearchHits = true),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _compactPill(BistreThemeData theme, String text) => Container(
    padding: const EdgeInsetsDirectional.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: theme.bgSurface,
      borderRadius: BistreRadius.full,
    ),
    child: InkText(text, role: InkTextRole.captionMeta, color: theme.inkMuted),
  );

  Widget _diffCountBadges(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ({int added, int removed}) counts,
  ) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (counts.added > 0)
        InkText(
          l10n.t(L10nKey.toolDiffAdded, {'count': counts.added}),
          role: InkTextRole.captionMeta,
          color: theme.statusOk,
        ),
      if (counts.added > 0 && counts.removed > 0) const SizedBox(width: 4),
      if (counts.removed > 0)
        InkText(
          l10n.t(L10nKey.toolDiffRemoved, {'count': counts.removed}),
          role: InkTextRole.captionMeta,
          color: theme.statusErr,
        ),
    ],
  );

  Widget _shellCommandBox(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String command,
  ) => _monoScrollBox(
    theme,
    command,
    maxHeight: 110,
    color: theme.inkPrimary,
    padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 4, 6),
    trailing: BistreIconButton(
      icon: BistreUiIcon.copy,
      size: 12,
      dimension: 26,
      semanticsLabel: l10n.t(L10nKey.chatCodeCopy),
      onPressed: () {
        BistreHaptics.confirm();
        unawaited(Clipboard.setData(ClipboardData(text: command)));
      },
    ),
  );

  Widget _monoScrollBox(
    BistreThemeData theme,
    String text, {
    double maxHeight = 132,
    Color? color,
    EdgeInsetsDirectional padding = const EdgeInsetsDirectional.all(8),
    Widget? trailing,
  }) {
    final content = ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: ScrollEdgeFade.singleChild(
        fadeColor: theme.bgCanvas,
        child: InkText(
          text,
          role: InkTextRole.codeBlock,
          color: color ?? theme.inkSecondary,
        ),
      ),
    );
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BistreRadius.chip,
      ),
      child: trailing == null
          ? content
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: content),
                trailing,
              ],
            ),
    );
  }
}
