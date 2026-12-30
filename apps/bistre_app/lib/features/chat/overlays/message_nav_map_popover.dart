part of 'message_nav_rail.dart';

/// Indexed navigable turn entry `(nodeIndex, displayNumber, node)` for [MessageNavMapPopover].
typedef NavTurnEntry = (int nodeIndex, int displayNum, EngineNode node);

/// Filterable `Message Map (N/N)` popover anchored beside [MessageNavRail], with
/// cached fuzzy search, prompts-only filter, and keyboard listbox navigation.
class MessageNavMapPopover extends StatefulWidget {
  const MessageNavMapPopover({
    super.key,
    required this.turns,
    required this.mapLink,
    required this.anchorContext,
    required this.reduceMotionOverride,
    this.branchSlotForNode,
    required this.onDismiss,
    required this.onJumpToIndex,
  });

  final List<NavTurnEntry> turns;
  final LayerLink mapLink;
  final BuildContext? anchorContext;
  final bool reduceMotionOverride;
  final BranchSlotInfo? Function(String nodeId)? branchSlotForNode;
  final VoidCallback onDismiss;
  final ValueChanged<int> onJumpToIndex;

  @override
  State<MessageNavMapPopover> createState() => _MessageNavMapPopoverState();
}

class _MessageNavMapPopoverState extends State<MessageNavMapPopover> {
  final _filterCtrl = TextEditingController();
  final _filterFocus = FocusNode();
  final _mapScroll = ScrollController();
  bool _promptsOnly = false;
  int _selectedRow = 0;
  List<NavTurnEntry> _scopedTurns = const [];
  FuzzySearchIndex<NavTurnEntry>? _searchIndex;

  @override
  void initState() {
    super.initState();
    _rebuildIndex();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _filterFocus.requestFocus();
    });
  }

  @override
  void didUpdateWidget(covariant MessageNavMapPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.turns, widget.turns)) _rebuildIndex();
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    _mapScroll.dispose();
    super.dispose();
  }

  void _rebuildIndex() {
    _scopedTurns = _promptsOnly
        ? [
            for (final e in widget.turns)
              if (e.$3.role == 'user') e,
          ]
        : widget.turns;
    _searchIndex = FuzzySearchIndex<NavTurnEntry>(
      _scopedTurns,
      fieldsOf: (e) => <String>['#${e.$2}', e.$3.role, e.$3.content],
    );
  }

  List<NavTurnEntry> _filteredEntries() {
    final q = _filterCtrl.text.trim();
    if (q.isEmpty) return _scopedTurns;
    return _searchIndex?.search(q) ?? _scopedTurns;
  }

  void _jumpAndHide(int nodeIdx) {
    widget.onDismiss();
    widget.onJumpToIndex(nodeIdx);
  }

  KeyEventResult _handleMapKey(
    List<NavTurnEntry> entries,
    KeyEvent event,
    double rowExtent,
  ) {
    if (entries.isEmpty || isImeComposing(_filterCtrl.value)) {
      return KeyEventResult.ignored;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _selectedRow,
      itemCount: entries.length,
    );
    if (next != null) {
      setState(() => _selectedRow = next);
      BistreListboxScroll.revealScrollIndex(
        context,
        _mapScroll,
        index: next,
        itemCount: entries.length,
        itemExtent: rowExtent,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.enter) {
      _jumpAndHide(entries[_selectedRow].$1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _turnPreview(BistreLocalizationController l10n, EngineNode node) {
    final raw = node.content.replaceAll('\n', ' ').trim();
    return raw.isEmpty ? l10n.t(L10nKey.chatEmptyIntro) : raw;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final entries = _filteredEntries();
    _selectedRow = entries.isEmpty
        ? 0
        : _selectedRow.clamp(0, entries.length - 1);
    final geom = PopoverPlacement.sidePlacementFor(
      context,
      anchorContext: widget.anchorContext,
      dir: dir,
      preferredWidth: 340,
      minBesideWidth: 200,
      preferredMaxHeight: 420,
      gap: 10,
    );
    final s = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final scaler = MediaQuery.textScalerOf(context);
    final rowExtent =
        (scaler.scale(s.fontSize!) * s.height!).ceilToDouble() + 14;
    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(context, onDismiss: widget.onDismiss),
          ),
          CompositedTransformFollower(
            link: widget.mapLink,
            showWhenUnlinked: false,
            targetAnchor: AlignmentDirectional.centerStart.resolve(dir),
            followerAnchor: AlignmentDirectional.centerEnd.resolve(dir),
            offset: geom.offset,
            child: BistreOverlayFocusTrap(
              debugLabel: 'message_nav_map',
              onDismiss: widget.onDismiss,
              registerInPopoverRegistry: true,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, e) => _handleMapKey(entries, e, rowExtent),
                child: FolioFadeSlide(
                  beginOffset: const Offset(0.04, 0),
                  reduceMotionOverride: widget.reduceMotionOverride,
                  child: _buildSurface(
                    theme,
                    l10n,
                    dir,
                    entries,
                    geom,
                    rowExtent,
                    scaler.scale(1.0),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSurface(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    TextDirection dir,
    List<NavTurnEntry> entries,
    ({Offset offset, double width, double maxHeight}) geom,
    double rowExtent,
    double textScale,
  ) {
    final t = l10n.t, count = '(${entries.length}/${widget.turns.length})';
    final filterHint = t(L10nKey.chatNavFilterPlaceholder);
    return FolioSurface(
      tone: FolioTone.elevated,
      boxShadow: theme.floatingShadow,
      child: bistreColumn([
        BistrePanelHeader(
          title:
              '${t(L10nKey.chatNavMap)} ${dir == TextDirection.rtl ? l10n.isolateLtr(count) : count}',
          singleLine: true,
          badge: InkChip(
            label: t(L10nKey.chatNavPromptsOnly),
            tooltip: t(L10nKey.chatNavPromptsOnlyHint),
            selected: _promptsOnly,
            onSelected: () => setState(() {
              _promptsOnly = !_promptsOnly;
              _selectedRow = 0;
              _rebuildIndex();
            }),
          ),
          trailing: bistreCloseButton(
            t(L10nKey.shellClose),
            widget.onDismiss,
            size: 12,
            dimension: 24,
          ),
          trailingGap: 4,
        ),
        const SizedBox(height: 8),
        QuillInput(
          key: const ValueKey('message_nav_map_filter'),
          controller: _filterCtrl,
          focusNode: _filterFocus,
          placeholder: filterHint,
          semanticsLabel: filterHint,
          maxLines: 1,
          compact: true,
          submitOnEnter: false,
          onChanged: (_) => setState(() => _selectedRow = 0),
          onSubmitted: () {
            if (entries.isNotEmpty) _jumpAndHide(entries[_selectedRow].$1);
          },
        ),
        const SizedBox(height: 8),
        const FolioDivider(),
        const SizedBox(height: 4),
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty
              ? ''
              : '#${entries[_selectedRow].$2} ${_turnPreview(l10n, entries[_selectedRow].$3)}',
        ),
        (entries.isEmpty
                ? BistreLiveStatus.text(
                    t(L10nKey.sidebarEmptyFiltered),
                    color: theme.inkMuted,
                    padding: const EdgeInsetsDirectional.all(14),
                    debounce: BistreLiveStatus.defaultDebounce,
                  )
                : ScrollEdgeFade(
                    fadeColor: theme.bgElevated,
                    child: ListView.builder(
                      controller: _mapScroll,
                      itemExtent: rowExtent,
                      itemCount: entries.length,
                      itemBuilder: (_, i) => _buildMapRow(
                        theme,
                        l10n,
                        entries[i],
                        i,
                        showRole: geom.width >= 260 && textScale < 1.5,
                        showTime: geom.width >= 280 && textScale < 1.5,
                      ),
                    ),
                  ).constrain(maxHeight: entries.length * rowExtent))
            .flexible,
      ]),
    ).constrain(
      minWidth: geom.width,
      maxWidth: geom.width,
      maxHeight: geom.maxHeight,
    );
  }

  Widget _buildMapRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    NavTurnEntry entry,
    int rowIdx, {
    required bool showRole,
    required bool showTime,
  }) {
    final (nodeIdx, visibleNum, node) = entry;
    final isUser = node.role == 'user', selected = rowIdx == _selectedRow;
    final turnNum = '#$visibleNum', preview = _turnPreview(l10n, node);
    final roleLabel = l10n.t(
      isUser ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final hc = theme.reducedEffects;
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final timeLabel = showTime && node.createdAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(node.createdAtMs),
          )
        : '';
    final branchSlot = widget.branchSlotForNode?.call(node.id);
    final branchLabel = (branchSlot != null && branchSlot.total > 1)
        ? '${branchSlot.index + 1}/${branchSlot.total}'
        : '';
    Widget eyebrow(String text, Color color, {bool ltr = false}) => InkText(
      text,
      role: InkTextRole.sectionEyebrow,
      color: color,
      tabularFigures: ltr,
      singleLine: true,
      textDirection: ltr ? TextDirection.ltr : null,
    );

    return BistreInteractive(
      semanticsLabel: '$turnNum $roleLabel: $preview',
      selected: selected,
      onHoverChanged: (inside) {
        if (inside && _selectedRow != rowIdx) {
          setState(() => _selectedRow = rowIdx);
        }
      },
      onTap: () => _jumpAndHide(nodeIdx),
      builder: (_, hovered, focused) => ClipRRect(
        borderRadius: BistreRadius.control,
        child: Stack(
          children: [
            EaseDecoration(
              decoration: BoxDecoration(
                color: hovered || focused || selected ? theme.hoverTint : null,
                borderRadius: BistreRadius.control,
                border: rowIdx > 0 && !selected
                    ? Border(
                        top: BorderSide(
                          color: hc
                              ? theme.borderControl
                              : theme.borderHairline,
                        ),
                      )
                    : null,
              ),
              child: BistreSpacing.steb(10, 0, 8, 0).pad(
                bistreRow(
                  [
                    eyebrow(
                      turnNum,
                      isUser ? railColor : theme.inkMuted,
                      ltr: true,
                    ).constrain(minWidth: 26),
                    if (showRole)
                      eyebrow(
                        roleLabel,
                        isUser ? railColor : theme.inkSecondary,
                      ),
                    InkText.caption(
                      preview,
                      color: theme.inkPrimary,
                      fontWeight: selected ? FontWeight.w500 : null,
                      singleLine: true,
                    ).exp,
                    if (branchLabel.isNotEmpty)
                      bistreRow([
                        BistreUiIcon.branchTree.glyph(10, railColor),
                        eyebrow(branchLabel, railColor, ltr: true),
                      ], spacing: 3),
                    if (timeLabel.isNotEmpty)
                      eyebrow(timeLabel, theme.inkMuted, ltr: true),
                  ],
                  spacing: 6,
                  max: true,
                ),
              ),
            ),
            if (selected)
              PositionedDirectional(
                start: 0,
                top: 4,
                bottom: 4,
                width: 2.5,
                child: ColoredBox(color: railColor),
              ),
          ],
        ),
      ),
    );
  }
}
