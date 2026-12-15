part of 'unified_thinking_tool_drawer.dart';

/// Accessible keyboard + touch tap surface for borderless activity timeline disclosure rows.
class _ActivityRowTap extends StatelessWidget {
  const _ActivityRowTap({
    required this.semanticsLabel,
    required this.onPressed,
    required this.child,
    this.toggled,
  });

  final String semanticsLabel;
  final VoidCallback? onPressed;
  final Widget child;
  final bool? toggled;

  @override
  Widget build(BuildContext context) {
    if (onPressed == null) return child;
    return TapTargetExpander(
      minSize: minTapTarget,
      child: Semantics(
        button: true,
        toggled: toggled,
        label: semanticsLabel,
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.click,
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          },
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                onPressed?.call();
                return null;
              },
            ),
          },
          child: DefaultSelectionStyle.merge(
            mouseCursor: MouseCursor.defer,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onPressed,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Collapsed `Thought <duration>` disclosure row inside a tool turn (zero `#N` numbering).
class _CollapsibleThoughtRow extends StatefulWidget {
  const _CollapsibleThoughtRow({
    super.key,
    required this.text,
    required this.durationMs,
    this.initiallyOpen = false,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    this.onQuote,
  });

  final String text;
  final int durationMs;
  final bool initiallyOpen;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuote;

  @override
  State<_CollapsibleThoughtRow> createState() => _CollapsibleThoughtRowState();
}

class _CollapsibleThoughtRowState extends State<_CollapsibleThoughtRow> {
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ActivityRowTap(
          semanticsLabel: label,
          toggled: _open,
          onPressed: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
            child: Row(
              children: [
                BistreIcon(
                  _open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
                  size: 11,
                  color: theme.inkMuted,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: InkText(
                    label,
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: _open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 16, top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MarkdownFolioView(
                  markdown: widget.text,
                  onCopyCode: widget.onCopyCode,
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
          ),
        ),
      ],
    );
  }
}

/// Borderless grouped row for consecutive completed reads or skill loads.
class _GroupedActionRow extends StatefulWidget {
  const _GroupedActionRow({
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
  State<_GroupedActionRow> createState() => _GroupedActionRowState();
}

class _GroupedActionRowState extends State<_GroupedActionRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ActivityRowTap(
          semanticsLabel: widget.label,
          toggled: _open,
          onPressed: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
            child: Row(
              children: [
                BistreIcon(widget.icon, size: 12, color: theme.inkMuted),
                const SizedBox(width: 6),
                Expanded(
                  child: InkText(
                    widget.label,
                    role: InkTextRole.captionMeta,
                    color: theme.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                BistreIcon(
                  _open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
                  size: 11,
                  color: theme.inkMuted,
                ),
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: _open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 16, top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < widget.entries.length; i++) ...[
                  if (i > 0) const SizedBox(height: 4),
                  _ToolTimelineRow(
                    key: ValueKey<String>(widget.entries[i].id),
                    entry: widget.entries[i],
                    onOpenLink: widget.onOpenLink,
                    onRewindCheckpoint: widget.onRewindCheckpoint,
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// One borderless tool row along the guide rail.
class _ToolTimelineRow extends StatefulWidget {
  const _ToolTimelineRow({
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
  final ValueChanged<String>? onApproveOnce;
  final ValueChanged<String>? onApproveChat;
  final ValueChanged<String>? onDeny;
  final ValueChanged<String>? onStop;
  final ValueChanged<String>? onRewindCheckpoint;
  final ValueChanged<String>? onOpenLink;

  @override
  State<_ToolTimelineRow> createState() => _ToolTimelineRowState();
}

class _ToolTimelineRowState extends State<_ToolTimelineRow> {
  bool _expanded = false;
  bool _showAllSearchHits = false;
  bool _submittingDecision = false;

  @override
  void didUpdateWidget(covariant _ToolTimelineRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id ||
        oldWidget.entry.status != widget.entry.status) {
      _submittingDecision = false;
    }
  }

  void _submitDecision(
    ValueChanged<String> handler,
    String id, {
    bool boundary = false,
  }) {
    if (_submittingDecision) return;
    setState(() => _submittingDecision = true);
    if (boundary) {
      BistreHaptics.boundary();
    } else {
      BistreHaptics.confirm();
    }
    handler(id);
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
    final bool canExpand;
    if (isSearchList && !failed) {
      canExpand = false;
    } else if (isWebFetch && !failed) {
      canExpand = false;
    } else if (isWebSearch) {
      canExpand = searchHits.isNotEmpty || cleanOutput.isNotEmpty;
    } else {
      canExpand = hasDiff || cleanOutput.isNotEmpty || fullShellCmd.isNotEmpty;
    }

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
        _ActivityRowTap(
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
            _boundedMonoPreview(theme, clipText(cleanOutput, 1200)),
            const SizedBox(height: 8),
          ],
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (widget.onApproveOnce != null)
                EngravedButton(
                  label: l10n.t(L10nKey.toolApproveOnce),
                  primary: true,
                  compact: true,
                  onPressed: _submittingDecision
                      ? null
                      : () => _submitDecision(widget.onApproveOnce!, e.id),
                ),
              if (widget.onApproveChat != null)
                EngravedButton(
                  label: l10n.t(L10nKey.toolApproveChat),
                  compact: true,
                  onPressed: _submittingDecision
                      ? null
                      : () => _submitDecision(widget.onApproveChat!, e.id),
                ),
              if (widget.onDeny != null)
                EngravedButton(
                  label: l10n.t(L10nKey.toolDeny),
                  compact: true,
                  onPressed: _submittingDecision
                      ? null
                      : () => _submitDecision(
                          widget.onDeny!,
                          e.id,
                          boundary: true,
                        ),
                ),
              if (widget.onStop != null)
                EngravedButton(
                  label: l10n.t(L10nKey.toolStop),
                  destructive: true,
                  compact: true,
                  onPressed: _submittingDecision
                      ? null
                      : () => _submitDecision(
                          widget.onStop!,
                          e.id,
                          boundary: true,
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
              ToolDiffViewer(diffText: effectiveDiff, maxHeight: 220)
            else if (cleanOutput.isNotEmpty)
              _boundedMonoPreview(theme, clipText(cleanOutput, 2400)),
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
  ) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (counts.added > 0)
          InkText(
            l10n.t(L10nKey.toolDiffAdded, <String, Object?>{
              'count': counts.added,
            }),
            role: InkTextRole.captionMeta,
            color: theme.statusOk,
          ),
        if (counts.added > 0 && counts.removed > 0) const SizedBox(width: 4),
        if (counts.removed > 0)
          InkText(
            l10n.t(L10nKey.toolDiffRemoved, <String, Object?>{
              'count': counts.removed,
            }),
            role: InkTextRole.captionMeta,
            color: theme.statusErr,
          ),
      ],
    );
  }

  Widget _shellCommandBox(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String command,
  ) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BistreRadius.chip,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 4, 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 110),
                child: SingleChildScrollView(
                  child: InkText(
                    command,
                    role: InkTextRole.codeBlock,
                    color: theme.inkPrimary,
                  ),
                ),
              ),
            ),
            BistreIconButton(
              icon: BistreUiIcon.copy,
              size: 12,
              dimension: 26,
              semanticsLabel: l10n.t(L10nKey.chatCodeCopy),
              onPressed: () {
                BistreHaptics.confirm();
                unawaited(Clipboard.setData(ClipboardData(text: command)));
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _boundedMonoPreview(BistreThemeData theme, String text) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BistreRadius.chip,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 132),
        child: SingleChildScrollView(
          padding: const EdgeInsetsDirectional.all(8),
          child: InkText(
            text,
            role: InkTextRole.codeBlock,
            color: theme.inkSecondary,
          ),
        ),
      ),
    );
  }
}
