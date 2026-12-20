import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_helpers.dart';
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_timeline_view.dart';

export 'inline_sources_drawer.dart' show ActivityRowTap;

/// Collapsed `Thought <duration>` disclosure row inside a tool turn (zero `#N` numbering).
class CollapsibleThoughtRow extends StatefulWidget {
  const CollapsibleThoughtRow({
    super.key,
    required this.text,
    required this.durationMs,
    this.initiallyOpen = false,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    this.onQuote,
    this.onOpenLink,
  });

  final String text;
  final int durationMs;
  final bool initiallyOpen;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuote;
  final ValueChanged<String>? onOpenLink;

  @override
  State<CollapsibleThoughtRow> createState() => CollapsibleThoughtRowState();
}

class CollapsibleThoughtRowState extends State<CollapsibleThoughtRow> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = widget.durationMs > 0
        ? l10n.t(L10nKey.chatThinkingDuration, <String, Object?>{
            'duration': l10n.formatDuration(
              widget.durationMs < 1000 ? 1000 : widget.durationMs,
            ),
          })
        : l10n.t(L10nKey.chatThinkingLabel);

    return _DisclosureActivityRow(
      label: label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkMuted,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MarkdownFolioView(
            markdown: widget.text,
            onCopyCode: widget.onCopyCode,
            onOpenLink: widget.onOpenLink,
            renderMath: widget.renderMath,
            foldCodeBlocks: widget.foldCodeBlocks,
            compact: true,
          ),
          if (widget.onQuote != null)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: BistreIconButton(
                icon: BistreUiIcon.reply,
                size: 12,
                dimension: 24,
                semanticsLabel: l10n.t(L10nKey.chatActionReply),
                onPressed: () => widget.onQuote!(widget.text),
              ),
            ),
        ],
      ),
    );
  }
}

/// Borderless grouped row for consecutive completed reads or skill loads.
class GroupedActionRow extends StatefulWidget {
  const GroupedActionRow({
    super.key,
    required this.icon,
    required this.label,
    required this.entries,
    this.onOpenLink,
    this.onRewindCheckpoint,
  });

  final BistreUiIcon icon;
  final String label;
  final List<ToolActivityEntry> entries;
  final ValueChanged<String>? onOpenLink;
  final ValueChanged<String>? onRewindCheckpoint;

  @override
  State<GroupedActionRow> createState() => GroupedActionRowState();
}

class GroupedActionRowState extends State<GroupedActionRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return _DisclosureActivityRow(
      label: widget.label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkSecondary,
      leadingIcon: widget.icon,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < widget.entries.length; i++) ...[
            if (i > 0) const SizedBox(height: 4),
            ToolTimelineRow(
              key: ValueKey<String>(widget.entries[i].id),
              entry: widget.entries[i],
              onOpenLink: widget.onOpenLink,
              onRewindCheckpoint: widget.onRewindCheckpoint,
            ),
          ],
        ],
      ),
    );
  }
}

class _DisclosureActivityRow extends StatelessWidget {
  const _DisclosureActivityRow({
    required this.label,
    required this.open,
    required this.onToggle,
    required this.color,
    required this.child,
    this.leadingIcon,
  });

  final String label;
  final bool open;
  final VoidCallback onToggle;
  final Color color;
  final Widget child;
  final BistreUiIcon? leadingIcon;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final chevron = BistreIcon(
      open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
      size: 11,
      color: theme.inkMuted,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ActivityRowTap(
          semanticsLabel: label,
          toggled: open,
          onPressed: onToggle,
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
            child: Row(
              children: [
                if (leadingIcon case final icon?)
                  BistreIcon(icon, size: 12, color: theme.inkMuted)
                else
                  chevron,
                const SizedBox(width: 6),
                Expanded(
                  child: InkText(
                    label,
                    role: InkTextRole.captionMeta,
                    color: color,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (leadingIcon != null) chevron,
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 16, top: 4),
            child: child,
          ),
        ),
      ],
    );
  }
}

/// One borderless tool row along the guide rail.
class ToolTimelineRow extends StatefulWidget {
  const ToolTimelineRow({
    super.key,
    required this.entry,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
    this.onOpenLink,
  });

  final ToolActivityEntry entry;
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
        oldWidget.entry.status != widget.entry.status) {
      _submittingDecision = false;
    }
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
      if (mounted && _submittingDecision) {
        setState(() => _submittingDecision = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final e = widget.entry;
    final lower = e.toolName.toLowerCase();
    final awaiting = e.status == 'awaiting_approval';
    final failed = e.status == 'failed';
    final running = e.status == 'running';
    final args = decodeToolArgsMap(
      e.argumentsJson.trim().isNotEmpty
          ? e.argumentsJson
          : (awaiting ? e.outputText : ''),
    );
    final label = humanToolName(e.toolName, l10n, args: args);
    final mcpNs = mcpServerNamespace(e.toolName);
    final target = extractToolTarget(e, args);
    final cleanOutput = e.outputText.trim();

    final pendingDiff = awaiting && (e.diffText == null || e.diffText!.isEmpty)
        ? synthesizePendingEditDiff(e.toolName, args)
        : null;
    final effectiveDiff = (e.diffText != null && e.diffText!.trim().isNotEmpty)
        ? e.diffText!.trim()
        : pendingDiff;
    final hasDiff = effectiveDiff != null && effectiveDiff.isNotEmpty;
    final diffCounts = hasDiff ? diffLineCounts(effectiveDiff) : null;

    final fullShellCmd = isShellTool(lower)
        ? (args['command'] as String? ?? '').trim()
        : '';

    final isSearchList = isSearchOrListTool(lower);
    final matchCount = isSearchList && !failed && !running
        ? countMatchLines(e.toolName, cleanOutput)
        : null;

    final isWebSearch = lower == 'web_search';
    final searchHits = isWebSearch
        ? parseWebSearchResults(cleanOutput)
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

    VoidCallback? rowTap;
    if (isWebFetch &&
        !failed &&
        fetchUrl.isNotEmpty &&
        widget.onOpenLink != null) {
      rowTap = () => widget.onOpenLink!(fetchUrl);
    } else if (canExpand) {
      rowTap = () => setState(() => _expanded = !_expanded);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ActivityRowTap(
          semanticsLabel: target.isEmpty ? label : '$label $target',
          toggled: canExpand ? _expanded : null,
          onPressed: rowTap,
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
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
                  _compactPill(theme, mcpNs, theme.inkMuted),
                  const SizedBox(width: 5),
                ],
                InkText(
                  label,
                  role: InkTextRole.captionMeta,
                  color: failed ? theme.statusErr : theme.inkPrimary,
                ),
                if (target.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Expanded(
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
                ] else
                  const Spacer(),
                if (matchCount != null) ...[
                  const SizedBox(width: 6),
                  _compactPill(
                    theme,
                    l10n.t(
                      lower == 'grep'
                          ? L10nKey.chatActivityMatchesCount
                          : L10nKey.chatActivityFilesCount,
                      <String, Object?>{'count': matchCount},
                    ),
                    theme.inkMuted,
                  ),
                ],
                if (isWebSearch && searchHits.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  _compactPill(
                    theme,
                    l10n.t(L10nKey.chatActivityResultsCount, <String, Object?>{
                      'count': searchHits.length,
                    }),
                    theme.inkMuted,
                  ),
                ],
                if (diffCounts != null &&
                    (diffCounts.added > 0 || diffCounts.removed > 0)) ...[
                  const SizedBox(width: 6),
                  _diffCountBadges(theme, l10n, diffCounts),
                ],
                if (e.durationMs > 0) ...[
                  const SizedBox(width: 6),
                  InkText(
                    l10n.formatDuration(e.durationMs, subSecondDecimals: true),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ],
                if (e.checkpointId case final cpId?
                    when widget.onRewindCheckpoint != null) ...[
                  const SizedBox(width: 6),
                  EngravedButton(
                    label: l10n.t(L10nKey.toolRewind),
                    compact: true,
                    onPressed: () => widget.onRewindCheckpoint!(cpId),
                  ),
                ],
                if (canExpand && (!running || fullShellCmd.isNotEmpty)) ...[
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
        if (awaiting) ...[
          const SizedBox(height: 6),
          if (hasDiff) ...[
            ToolDiffViewer(diffText: effectiveDiff, maxHeight: 210),
            const SizedBox(height: 8),
          ] else if (fullShellCmd.isNotEmpty) ...[
            _shellCommandBox(theme, l10n, fullShellCmd),
            const SizedBox(height: 8),
          ] else if (cleanOutput.isNotEmpty) ...[
            _monoScrollBox(theme, clipText(cleanOutput, 1200)),
            const SizedBox(height: 8),
          ],
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (widget.onApproveOnce case final cb?)
                _approvalBtn(
                  l10n,
                  L10nKey.toolApproveOnce,
                  cb,
                  e.id,
                  primary: true,
                ),
              if (widget.onApproveChat case final cb?)
                _approvalBtn(l10n, L10nKey.toolApproveChat, cb, e.id),
              if (widget.onDeny case final cb?)
                _approvalBtn(l10n, L10nKey.toolDeny, cb, e.id, boundary: true),
              if (widget.onStop case final cb?)
                _approvalBtn(
                  l10n,
                  L10nKey.toolStop,
                  cb,
                  e.id,
                  destructive: true,
                  boundary: true,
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
              ToolDiffViewer(diffText: effectiveDiff, maxHeight: 220)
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
    final limit = _showAllSearchHits ? hits.length : 10;
    final shown = hits.length > limit ? hits.sublist(0, limit) : hits;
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
                      color: theme.inkMuted,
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
                  label: l10n.t(L10nKey.chatActivityShowMore, <String, Object?>{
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

  Widget _compactPill(BistreThemeData theme, String text, Color fg) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.full,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 6,
          vertical: 1,
        ),
        child: InkText(text, role: InkTextRole.captionMeta, color: fg),
      ),
    );
  }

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

  Widget _approvalBtn(
    BistreLocalizationController l10n,
    L10nKey key,
    FutureOr<void> Function(String) cb,
    String entryId, {
    bool primary = false,
    bool destructive = false,
    bool boundary = false,
  }) => EngravedButton(
    label: l10n.t(key),
    primary: primary,
    destructive: destructive,
    compact: true,
    onPressed: _submittingDecision
        ? null
        : () => unawaited(_submitDecision(cb, entryId, boundary: boundary)),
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
      child: ScrollEdgeFade(
        fadeColor: theme.bgCanvas,
        child: SingleChildScrollView(
          child: InkText(
            text,
            role: InkTextRole.codeBlock,
            color: color ?? theme.inkSecondary,
          ),
        ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BistreRadius.chip,
      ),
      child: Padding(
        padding: padding,
        child: trailing == null
            ? content
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: content),
                  trailing,
                ],
              ),
      ),
    );
  }
}
