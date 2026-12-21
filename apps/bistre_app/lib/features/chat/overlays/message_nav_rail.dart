import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/committed_tool_steps.dart';

/// Floating vertical message navigation rail and filterable `Message Map (N/N)` popover.
class MessageNavRail extends StatefulWidget {
  const MessageNavRail({
    super.key,
    required this.nodes,
    required this.visible,
    required this.onJumpTop,
    required this.onJumpPrev,
    required this.onJumpNext,
    required this.onJumpLatest,
    required this.onJumpToIndex,
    this.onHoverChanged,
    this.reduceMotionOverride = false,
  });

  final List<EngineNode> nodes;
  final bool visible;
  final VoidCallback onJumpTop;
  final VoidCallback onJumpPrev;
  final VoidCallback onJumpNext;
  final VoidCallback onJumpLatest;
  final ValueChanged<int> onJumpToIndex;
  final ValueChanged<bool>? onHoverChanged;
  final bool reduceMotionOverride;

  @override
  State<MessageNavRail> createState() => _MessageNavRailState();
}

class _MessageNavRailState extends State<MessageNavRail> {
  static const double _preferredMaxWidth = 340,
      _minBesideRailWidth = 200,
      _preferredMaxHeight = 420,
      _railGap = 10;

  final FolioOverlayController _mapOverlay = FolioOverlayController();
  final LayerLink _mapLink = LayerLink();
  final GlobalKey _railKey = GlobalKey();
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  final ScrollController _mapScroll = ScrollController();
  bool _promptsOnly = false;
  int _selectedRow = 0;

  void _hideMap() => _mapOverlay.hide();

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    _mapScroll.dispose();
    super.dispose();
  }

  bool _hasAtLeastTwoTurns() {
    var c = 0;
    for (final n in widget.nodes) {
      if (!isToolStepNode(n) && ++c >= 2) return true;
    }
    return false;
  }

  List<(int, int, EngineNode)> _visibleTurns() {
    var n = 0;
    return [
      for (var i = 0; i < widget.nodes.length; i++)
        if (!isToolStepNode(widget.nodes[i])) (i, ++n, widget.nodes[i]),
    ];
  }

  List<(int, int, EngineNode)> _filteredEntries(
    List<(int, int, EngineNode)> visible,
  ) {
    final q = _filterCtrl.text.trim().toLowerCase();
    return [
      for (final e in visible)
        if ((!_promptsOnly || e.$3.role == 'user') &&
            (q.isEmpty || e.$3.content.toLowerCase().contains(q)))
          e,
    ];
  }

  ({double width, double maxHeight, Offset offset}) _popoverGeometry(
    BuildContext context,
    TextDirection dir,
  ) => PopoverPlacement.sidePlacementFor(
    context,
    anchorContext: _railKey.currentContext,
    dir: dir,
    preferredWidth: _preferredMaxWidth,
    minBesideWidth: _minBesideRailWidth,
    preferredMaxHeight: _preferredMaxHeight,
    gap: _railGap,
  );

  @override
  Widget build(BuildContext context) {
    if (!_hasAtLeastTwoTurns()) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showRail = widget.visible || _mapOverlay.isShowing;

    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return IgnorePointer(
      ignoring: !showRail,
      child: excludeInertSubtree(
        excluding: !showRail,
        child: AnimatedSlide(
          offset: showRail ? Offset.zero : Offset(isRtl ? -1.4 : 1.4, 0),
          duration: BistreMotion.overlayDuration(
            context,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
          curve: BistreMotion.easeOut,
          child: FolioOverlay(
            controller: _mapOverlay,
            overlayBuilder: _buildMapPopover,
            child: MouseRegion(
              onEnter: (_) => widget.onHoverChanged?.call(true),
              onExit: (_) => widget.onHoverChanged?.call(false),
              child: CompositedTransformTarget(
                key: _railKey,
                link: _mapLink,
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 3,
                    vertical: 4,
                  ),
                  borderRadius: 12,
                  boxShadow: theme.cardShadow,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _railBtn(
                        BistreUiIcon.chevronUp,
                        l10n,
                        L10nKey.chatNavTop,
                        widget.onJumpTop,
                      ),
                      _railBtn(
                        BistreUiIcon.chevronStart,
                        l10n,
                        L10nKey.chatNavPrev,
                        widget.onJumpPrev,
                        size: 12,
                      ),
                      ValueListenableBuilder<bool>(
                        valueListenable: _mapOverlay.openListenable,
                        builder: (_, mapOpen, _) => _railBtn(
                          BistreUiIcon.branchTree,
                          l10n,
                          L10nKey.chatNavMap,
                          _toggleMap,
                          active: mapOpen,
                          expanded: mapOpen,
                        ),
                      ),
                      _railBtn(
                        BistreUiIcon.chevronEnd,
                        l10n,
                        L10nKey.chatNavNext,
                        widget.onJumpNext,
                        size: 12,
                      ),
                      _railBtn(
                        BistreUiIcon.chevronDown,
                        l10n,
                        L10nKey.chatJumpToLatest,
                        widget.onJumpLatest,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggleMap() {
    _selectedRow = 0;
    if (_mapOverlay.isShowing) return _hideMap();
    _mapOverlay.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _filterFocus.requestFocus();
    });
  }

  Widget _railBtn(
    BistreUiIcon icon,
    BistreLocalizationController l10n,
    L10nKey key,
    VoidCallback onPressed, {
    double size = 13,
    bool active = false,
    bool? expanded,
  }) => BistreIconButton(
    icon: icon,
    size: size,
    dimension: 28,
    active: active,
    expanded: expanded,
    semanticsLabel: l10n.t(key),
    onPressed: onPressed,
  );

  void _jumpAndHide(int nodeIdx) {
    _hideMap();
    widget.onJumpToIndex(nodeIdx);
  }

  KeyEventResult _handleMapKey(
    List<(int, int, EngineNode)> entries,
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

  Widget _buildMapPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final visible = _visibleTurns();
    final entries = _filteredEntries(visible);
    _selectedRow = entries.isEmpty
        ? 0
        : _selectedRow.clamp(0, entries.length - 1);
    final geom = _popoverGeometry(context, dir);

    final s = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final rowExtent =
        (MediaQuery.textScalerOf(context).scale(s.fontSize!) * s.height!)
            .ceilToDouble() +
        14;
    final mapTitle =
        '${l10n.t(L10nKey.chatNavMap)} (${entries.length}/${visible.length})';
    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(context, onDismiss: _hideMap),
          ),
          CompositedTransformFollower(
            link: _mapLink,
            showWhenUnlinked: false,
            targetAnchor: AlignmentDirectional.centerStart.resolve(dir),
            followerAnchor: AlignmentDirectional.centerEnd.resolve(dir),
            offset: geom.offset,
            child: BistreOverlayFocusTrap(
              debugLabel: 'message_nav_map',
              onDismiss: _hideMap,
              registerInPopoverRegistry: true,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, e) => _handleMapKey(entries, e, rowExtent),
                child: FolioFadeSlide(
                  beginOffset: const Offset(0.04, 0),
                  fade: false,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minWidth: geom.width,
                      maxWidth: geom.width,
                      maxHeight: geom.maxHeight,
                    ),
                    child: FolioSurface(
                      tone: FolioTone.elevated,
                      boxShadow: theme.floatingShadow,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: InkText(
                                  mapTitle,
                                  role: InkTextRole.labelStrong,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              InkChip(
                                label: l10n.t(L10nKey.chatNavPromptsOnly),
                                tooltip: l10n.t(L10nKey.chatNavPromptsOnlyHint),
                                selected: _promptsOnly,
                                onSelected: () => setState(() {
                                  _promptsOnly = !_promptsOnly;
                                  _selectedRow = 0;
                                }),
                              ),
                              const SizedBox(width: 4),
                              BistreIconButton(
                                icon: BistreUiIcon.close,
                                size: 12,
                                dimension: 24,
                                semanticsLabel: l10n.t(L10nKey.shellClose),
                                onPressed: _hideMap,
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          QuillInput(
                            controller: _filterCtrl,
                            focusNode: _filterFocus,
                            placeholder: l10n.t(
                              L10nKey.chatNavFilterPlaceholder,
                            ),
                            semanticsLabel: l10n.t(
                              L10nKey.chatNavFilterPlaceholder,
                            ),
                            maxLines: 1,
                            compact: true,
                            submitOnEnter: false,
                            onChanged: (_) => setState(() => _selectedRow = 0),
                            onSubmitted: () {
                              if (entries.isNotEmpty) {
                                _jumpAndHide(entries[_selectedRow].$1);
                              }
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
                          Flexible(
                            child: entries.isEmpty
                                ? BistreLiveStatus.text(
                                    l10n.t(L10nKey.sidebarEmptyFiltered),
                                    color: theme.inkMuted,
                                    padding: const EdgeInsetsDirectional.all(
                                      14,
                                    ),
                                    debounce: BistreLiveStatus.defaultDebounce,
                                  )
                                : ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxHeight: entries.length * rowExtent,
                                    ),
                                    child: ScrollEdgeFade(
                                      fadeColor: theme.bgElevated,
                                      child: ListView.builder(
                                        controller: _mapScroll,
                                        itemExtent: rowExtent,
                                        itemCount: entries.length,
                                        itemBuilder: (context, rowIdx) =>
                                            _buildMapRow(
                                              theme,
                                              l10n,
                                              entries[rowIdx],
                                              rowIdx,
                                            ),
                                      ),
                                    ),
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMapRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (int, int, EngineNode) entry,
    int rowIdx,
  ) {
    final (nodeIdx, visibleNum, node) = entry;
    final isUser = node.role == 'user';
    final turnNum = '#$visibleNum';
    final preview = _turnPreview(l10n, node);
    return BistreInteractive(
      semanticsLabel: '$turnNum $preview',
      selected: rowIdx == _selectedRow,
      onHoverChanged: (inside) {
        if (inside && _selectedRow != rowIdx)
          setState(() => _selectedRow = rowIdx);
      },
      onTap: () => _jumpAndHide(nodeIdx),
      builder: (_, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: hovered || focused || rowIdx == _selectedRow
              ? theme.hoverTint
              : null,
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
          child: Row(
            children: [
              InkText(
                turnNum,
                role: InkTextRole.captionMeta,
                color: isUser ? theme.accentBrass : theme.inkMuted,
              ),
              const SizedBox(width: 6),
              InkText(
                l10n.t(
                  isUser ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
                ),
                role: InkTextRole.labelStrong,
                color: isUser ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkText(
                  preview,
                  role: InkTextRole.captionMeta,
                  color: theme.inkPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
