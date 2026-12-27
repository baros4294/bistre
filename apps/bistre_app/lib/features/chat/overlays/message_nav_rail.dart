import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Floating vertical message navigation rail and filterable `Message Map (N/N)` popover.
class MessageNavRail extends StatefulWidget {
  const MessageNavRail({
    super.key,
    required this.nodes,
    this.renderRows,
    required this.visible,
    required this.onJumpTop,
    required this.onJumpPrev,
    required this.onJumpNext,
    required this.onJumpLatest,
    required this.onJumpToIndex,
    this.onHoverChanged,
    this.onFocusChanged,
    this.revealOnFocus = false,
    this.reduceMotionOverride = false,
  });

  final List<EngineNode> nodes;
  final List<EngineRenderRow>? renderRows;
  final bool visible, revealOnFocus, reduceMotionOverride;
  final VoidCallback onJumpTop, onJumpPrev, onJumpNext, onJumpLatest;
  final ValueChanged<int> onJumpToIndex;
  final ValueChanged<bool>? onHoverChanged, onFocusChanged;

  @override
  State<MessageNavRail> createState() => _MessageNavRailState();
}

class _MessageNavRailState extends State<MessageNavRail>
    with SingleTickerProviderStateMixin {
  final FolioOverlayController _mapOverlay = FolioOverlayController();
  final LayerLink _mapLink = LayerLink();
  final GlobalKey _railKey = GlobalKey();
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  final ScrollController _mapScroll = ScrollController();
  late final AnimationController _controller;
  late final CurvedAnimation _curve;
  late final Animation<Offset> _slide;
  bool _promptsOnly = false, _hasFocus = false;
  bool _wasDismissed = true, _syncing = false;
  int _selectedRow = 0;

  bool get _showRail =>
      widget.visible ||
      (widget.revealOnFocus && _hasFocus) ||
      _mapOverlay.isShowing;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, value: _showRail ? 1.0 : 0.0)
      ..addStatusListener(_handleAnimationStatus);
    _curve = CurvedAnimation(parent: _controller, curve: BistreMotion.easeOut);
    _slide = Tween<Offset>(
      begin: const Offset(1.4, 0),
      end: Offset.zero,
    ).animate(_curve);
    _wasDismissed = _controller.isDismissed;
    _mapOverlay.openListenable.addListener(_onMapOverlayChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncVisibility(inLifecycle: true);
  }

  @override
  void didUpdateWidget(covariant MessageNavRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncVisibility(inLifecycle: true);
  }

  void _handleAnimationStatus(AnimationStatus _) {
    final dismissed = _controller.isDismissed;
    if (dismissed == _wasDismissed) return;
    _wasDismissed = dismissed;
    if (!_syncing && mounted) setState(() {});
  }

  void _onMapOverlayChanged() {
    if (!mounted) return;
    _syncVisibility();
    setState(() {});
  }

  void _syncVisibility({bool inLifecycle = false}) {
    if (!mounted) return;
    final show = _showRail;
    final dur = BistreMotion.overlayDuration(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    _syncing = inLifecycle;
    try {
      _controller.duration = dur;
      if (dur == Duration.zero) {
        if (_controller.isAnimating) _controller.stop();
        final target = show ? 1.0 : 0.0;
        if (_controller.value != target) _controller.value = target;
        _wasDismissed = _controller.isDismissed;
        return;
      }
      if (show) {
        if (_controller.status != AnimationStatus.forward &&
            _controller.status != AnimationStatus.completed) {
          _controller.forward().ignore();
        }
      } else if (_controller.status != AnimationStatus.reverse &&
          _controller.status != AnimationStatus.dismissed) {
        _controller.reverse().ignore();
      }
    } finally {
      _syncing = false;
    }
  }

  void _hideMap() => _mapOverlay.hide();

  void _handleFocusChange(bool focused) {
    if (_hasFocus == focused) return;
    setState(() => _hasFocus = focused);
    _syncVisibility();
    widget.onFocusChanged?.call(focused);
  }

  @override
  void dispose() {
    _mapOverlay.openListenable.removeListener(_onMapOverlayChanged);
    _controller.removeStatusListener(_handleAnimationStatus);
    _curve.dispose();
    _controller.dispose();
    _filterCtrl.dispose();
    _filterFocus.dispose();
    _mapScroll.dispose();
    super.dispose();
  }

  bool _isNavigable(EngineNode node) {
    if (widget.renderRows case final rows? when rows.isNotEmpty) {
      return rows.any((r) => r.isNavigableTurn && r.nodeId == node.id);
    }
    return node.role != 'tool';
  }

  bool _hasAtLeastTwoTurns() =>
      widget.nodes.where(_isNavigable).take(2).length == 2;

  List<(int, int, EngineNode)> _visibleTurns() {
    var n = 0;
    return [
      for (var i = 0; i < widget.nodes.length; i++)
        if (_isNavigable(widget.nodes[i])) (i, ++n, widget.nodes[i]),
    ];
  }

  List<(int, int, EngineNode)> _filtered(List<(int, int, EngineNode)> turns) {
    final scoped = _promptsOnly
        ? [
            for (final e in turns)
              if (e.$3.role == 'user') e,
          ]
        : turns;
    final q = _filterCtrl.text.trim();
    if (q.isEmpty) return scoped;
    final index = FuzzySearchIndex<(int, int, EngineNode)>(
      scoped,
      fieldsOf: (e) => <String>['#${e.$2}', e.$3.role, e.$3.content],
    );
    return index.search(q);
  }

  ({double width, double maxHeight, Offset offset}) _popoverGeometry(
    BuildContext context,
    TextDirection dir,
  ) => PopoverPlacement.sidePlacementFor(
    context,
    anchorContext: _railKey.currentContext,
    dir: dir,
    preferredWidth: 340,
    minBesideWidth: 200,
    preferredMaxHeight: 420,
    gap: 10,
  );

  List<Widget> _railButtons(BistreLocalizationController l10n) {
    final w = widget;
    Widget btn(
      BistreUiIcon icon,
      L10nKey key,
      VoidCallback onPressed, [
      double size = 13,
      bool? open,
    ]) => BistreIconButton(
      icon: icon,
      size: size,
      dimension: 28,
      active: open,
      expanded: open,
      semanticsLabel: l10n.t(key),
      onPressed: onPressed,
    );
    return [
      btn(BistreUiIcon.chevronUp, L10nKey.chatNavTop, w.onJumpTop),
      btn(BistreUiIcon.chevronStart, L10nKey.chatNavPrev, w.onJumpPrev, 12),
      ValueListenableBuilder<bool>(
        valueListenable: _mapOverlay.openListenable,
        builder: (_, open, _) => btn(
          BistreUiIcon.branchTree,
          L10nKey.chatNavMap,
          _toggleMap,
          13,
          open,
        ),
      ),
      btn(BistreUiIcon.chevronEnd, L10nKey.chatNavNext, w.onJumpNext, 12),
      btn(BistreUiIcon.chevronDown, L10nKey.chatJumpToLatest, w.onJumpLatest),
    ];
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasAtLeastTwoTurns()) return const SizedBox.shrink();
    final showRail = _showRail;
    final dismissed = _controller.isDismissed;
    final dir = Directionality.of(context);
    return IgnorePointer(
      ignoring: !showRail,
      child: excludeInertSubtree(
        excluding: !showRail && !widget.revealOnFocus,
        child: _RailPaintGate(
          omitPaint: dismissed,
          child: SlideTransition(
            position: _slide,
            textDirection: dir,
            child: FolioOverlay(
              controller: _mapOverlay,
              overlayBuilder: _buildMapPopover,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: _handleFocusChange,
                child: MouseRegion(
                  onEnter: (_) => widget.onHoverChanged?.call(true),
                  onExit: (_) => widget.onHoverChanged?.call(false),
                  child: CompositedTransformTarget(
                    key: _railKey,
                    link: _mapLink,
                    child: FolioSurface(
                      tone: FolioTone.elevated,
                      padding: BistreSpacing.xy(3, 4),
                      borderRadius: BistreRadius.r12,
                      boxShadow: BistreTheme.of(context).cardShadow,
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: _railButtons(
                            BistreLocalizations.of(context),
                          ),
                        ),
                      ),
                    ),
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

  void _jumpAndHide(int nodeIdx) {
    _hideMap();
    widget.onJumpToIndex(nodeIdx);
  }

  KeyEventResult _handleMapKey(
    List<(int, int, EngineNode)> entries,
    KeyEvent event,
    double rowExtent,
  ) {
    if (entries.isEmpty || isImeComposing(_filterCtrl.value))
      return KeyEventResult.ignored;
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
    final entries = _filtered(visible);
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
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final showRole = geom.width >= 260 && textScale < 1.5;
    final showTime = geom.width >= 280 && textScale < 1.5;
    final count = '(${entries.length}/${visible.length})';
    final mapTitle =
        '${l10n.t(L10nKey.chatNavMap)} ${dir == TextDirection.rtl ? l10n.isolateLtr(count) : count}';
    final t = l10n.t, filterHint = t(L10nKey.chatNavFilterPlaceholder);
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
                  reduceMotionOverride: widget.reduceMotionOverride,
                  child:
                      FolioSurface(
                        tone: FolioTone.elevated,
                        boxShadow: theme.floatingShadow,
                        child: bistreColumn([
                          BistrePanelHeader(
                            title: mapTitle,
                            singleLine: true,
                            badge: InkChip(
                              label: t(L10nKey.chatNavPromptsOnly),
                              tooltip: t(L10nKey.chatNavPromptsOnlyHint),
                              selected: _promptsOnly,
                              onSelected: () => setState(() {
                                _promptsOnly = !_promptsOnly;
                                _selectedRow = 0;
                              }),
                            ),
                            trailing: bistreCloseButton(
                              t(L10nKey.shellClose),
                              _hideMap,
                              size: 12,
                              dimension: 24,
                            ),
                            trailingGap: 4,
                          ),
                          const SizedBox(height: 8),
                          QuillInput(
                            controller: _filterCtrl,
                            focusNode: _filterFocus,
                            placeholder: filterHint,
                            semanticsLabel: filterHint,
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
                          (entries.isEmpty
                                  ? BistreLiveStatus.text(
                                      t(L10nKey.sidebarEmptyFiltered),
                                      color: theme.inkMuted,
                                      padding: const EdgeInsetsDirectional.all(
                                        14,
                                      ),
                                      debounce:
                                          BistreLiveStatus.defaultDebounce,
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
                                          showRole: showRole,
                                          showTime: showTime,
                                        ),
                                      ),
                                    ).constrain(
                                      maxHeight: entries.length * rowExtent,
                                    ))
                              .flexible,
                        ]),
                      ).constrain(
                        minWidth: geom.width,
                        maxWidth: geom.width,
                        maxHeight: geom.maxHeight,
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
    int rowIdx, {
    bool showRole = true,
    bool showTime = true,
  }) {
    final (nodeIdx, visibleNum, node) = entry;
    final isUser = node.role == 'user';
    final turnNum = '#$visibleNum', preview = _turnPreview(l10n, node);
    final roleLabel = l10n.t(
      isUser ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final selected = rowIdx == _selectedRow;
    final hc = theme.reducedEffects;
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final timeLabel = showTime && node.createdAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(node.createdAtMs),
          )
        : '';
    return BistreInteractive(
      semanticsLabel: '$turnNum $roleLabel: $preview',
      selected: selected,
      onHoverChanged: (inside) {
        if (inside && _selectedRow != rowIdx)
          setState(() => _selectedRow = rowIdx);
      },
      onTap: () => _jumpAndHide(nodeIdx),
      builder: (_, hovered, focused) => Stack(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: hovered || focused || selected ? theme.hoverTint : null,
              border: Border(
                top: rowIdx > 0
                    ? BorderSide(
                        color: hc ? theme.borderControl : theme.borderHairline,
                      )
                    : BorderSide.none,
              ),
            ),
            child: BistreSpacing.steb(10, 0, 8, 0).pad(
              bistreRow([
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: InkText(
                    turnNum,
                    role: InkTextRole.sectionEyebrow,
                    color: isUser ? railColor : theme.inkMuted,
                    tabularFigures: true,
                    singleLine: true,
                    textDirection: TextDirection.ltr,
                  ),
                ),
                if (showRole) ...[
                  const SizedBox(width: 6),
                  InkText(
                    roleLabel,
                    role: InkTextRole.sectionEyebrow,
                    color: isUser ? railColor : theme.inkSecondary,
                    singleLine: true,
                  ),
                ],
                const SizedBox(width: 8),
                InkText.caption(
                  preview,
                  color: theme.inkPrimary,
                  singleLine: true,
                ).exp,
                if (timeLabel.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: InkText(
                      timeLabel,
                      role: InkTextRole.sectionEyebrow,
                      color: theme.inkMuted,
                      tabularFigures: true,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ],
              ], max: true),
            ),
          ),
          if (selected)
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              width: 2,
              child: ColoredBox(color: railColor),
            ),
        ],
      ),
    );
  }
}

class _RailPaintGate extends SingleChildRenderObjectWidget {
  const _RailPaintGate({required this.omitPaint, super.child});
  final bool omitPaint;

  @override
  _RenderRailPaintGate createRenderObject(BuildContext context) =>
      _RenderRailPaintGate(omitPaint: omitPaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRailPaintGate renderObject,
  ) => renderObject.omitPaint = omitPaint;
}

class _RenderRailPaintGate extends RenderProxyBox {
  _RenderRailPaintGate({required bool omitPaint}) : _omitPaint = omitPaint;
  bool _omitPaint;

  set omitPaint(bool value) {
    if (_omitPaint == value) return;
    _omitPaint = value;
    markNeedsPaint();
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      !_omitPaint && super.hitTest(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_omitPaint) return;
    super.paint(context, offset);
  }
}
