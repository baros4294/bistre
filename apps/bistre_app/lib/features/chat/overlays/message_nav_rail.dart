import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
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
  bool _promptsOnly = false;
  int _selectedRow = 0;

  void _hideMap() {
    AnchoredPopoverRegistry.unregister(_hideMap);
    _mapOverlay.hide();
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_hideMap);
    _filterCtrl.dispose();
    _filterFocus.dispose();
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
  ) {
    final media = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final insets = MediaQuery.viewInsetsOf(context);
    final rtl = dir == TextDirection.rtl;
    const margin = PopoverPlacement.margin;
    final safeMinX = math.max(margin, pad.left + margin);
    final safeMaxX = math.max(
      safeMinX,
      media.width - math.max(margin, pad.right + margin),
    );
    final fullW = math.max(0.0, safeMaxX - safeMinX);
    final safeMinY = pad.top + margin;
    final safeMaxY = math.max(
      safeMinY,
      media.height - math.max(pad.bottom, insets.bottom) - margin,
    );
    final maxH = math.min(
      _preferredMaxHeight,
      math.max(120.0, safeMaxY - safeMinY),
    );
    final baseDx = rtl ? _railGap : -_railGap;
    final box = _railKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (
        width: math.min(_preferredMaxWidth, fullW),
        maxHeight: maxH,
        offset: Offset(baseDx, 0),
      );
    }
    final origin = box.localToGlobal(Offset.zero);
    final railEnd = origin.dx + box.size.width;
    final beside = rtl
        ? safeMaxX - (railEnd + _railGap)
        : origin.dx - _railGap - safeMinX;
    final width = math.min(
      _preferredMaxWidth,
      beside >= _minBesideRailWidth ? beside : fullW,
    );
    final placedMinX = rtl ? railEnd + _railGap : origin.dx - _railGap - width;
    final clampedMinX = placedMinX.clamp(
      safeMinX,
      math.max(safeMinX, safeMaxX - width),
    );
    final centerY = origin.dy + box.size.height / 2;
    final clampedY = safeMaxY - safeMinY >= maxH
        ? centerY.clamp(safeMinY + maxH / 2, safeMaxY - maxH / 2)
        : (safeMinY + safeMaxY) / 2;
    return (
      width: width,
      maxHeight: maxH,
      offset: Offset(baseDx + clampedMinX - placedMinX, clampedY - centerY),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasAtLeastTwoTurns()) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showRail = widget.visible || _mapOverlay.isShowing;

    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return IgnorePointer(
      ignoring: !showRail,
      child: ExcludeSemantics(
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
                      BistreIconButton(
                        icon: BistreUiIcon.chevronUp,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.chatNavTop),
                        onPressed: widget.onJumpTop,
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.chevronStart,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.chatNavPrev),
                        onPressed: widget.onJumpPrev,
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.branchTree,
                        size: 13,
                        dimension: 28,
                        active: _mapOverlay.isShowing,
                        semanticsLabel: l10n.t(L10nKey.chatNavMap),
                        onPressed: () {
                          _selectedRow = 0;
                          if (_mapOverlay.isShowing) {
                            _hideMap();
                          } else {
                            _mapOverlay.show();
                            AnchoredPopoverRegistry.register(_hideMap);
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) _filterFocus.requestFocus();
                            });
                          }
                        },
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.chevronEnd,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.chatNavNext),
                        onPressed: widget.onJumpNext,
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.chevronDown,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.chatJumpToLatest),
                        onPressed: widget.onJumpLatest,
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

  Widget _buildMapPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final visible = _visibleTurns();
    final entries = _filteredEntries(visible);
    if (_selectedRow >= entries.length) {
      _selectedRow = entries.isEmpty ? 0 : entries.length - 1;
    }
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
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _hideMap,
            child: const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _mapLink,
          showWhenUnlinked: false,
          targetAnchor: AlignmentDirectional.centerStart.resolve(dir),
          followerAnchor: AlignmentDirectional.centerEnd.resolve(dir),
          offset: geom.offset,
          child: Focus(
            onKeyEvent: (_, event) {
              if (event is! KeyDownEvent) return KeyEventResult.ignored;
              final k = event.logicalKey;
              if (k == LogicalKeyboardKey.escape) {
                _hideMap();
                return KeyEventResult.handled;
              }
              if (entries.isEmpty) return KeyEventResult.ignored;
              if (k == LogicalKeyboardKey.arrowDown ||
                  k == LogicalKeyboardKey.arrowUp) {
                final d = k == LogicalKeyboardKey.arrowDown ? 1 : -1;
                setState(
                  () => _selectedRow =
                      (_selectedRow + d + entries.length) % entries.length,
                );
                return KeyEventResult.handled;
              }
              if (k == LogicalKeyboardKey.enter &&
                  !_filterCtrl.value.composing.isValid) {
                _mapOverlay.hide();
                widget.onJumpToIndex(entries[_selectedRow].$1);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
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
                        placeholder: l10n.t(L10nKey.chatNavFilterPlaceholder),
                        maxLines: 1,
                        compact: true,
                        submitOnEnter: false,
                        onChanged: (_) => setState(() => _selectedRow = 0),
                        onSubmitted: () {
                          if (entries.isEmpty) return;
                          _mapOverlay.hide();
                          widget.onJumpToIndex(entries[_selectedRow].$1);
                        },
                      ),
                      const SizedBox(height: 8),
                      const FolioDivider(),
                      const SizedBox(height: 4),
                      Flexible(
                        child: entries.isEmpty
                            ? Padding(
                                padding: const EdgeInsetsDirectional.all(14),
                                child: InkText(
                                  l10n.t(L10nKey.sidebarEmptyFiltered),
                                  role: InkTextRole.captionMeta,
                                  color: theme.inkMuted,
                                ),
                              )
                            : ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight: entries.length * rowExtent,
                                ),
                                child: ListView.builder(
                                  itemExtent: rowExtent,
                                  itemCount: entries.length,
                                  itemBuilder: (context, rowIdx) {
                                    final (nodeIdx, visibleNum, node) =
                                        entries[rowIdx];
                                    final isUser = node.role == 'user';
                                    final turnNum = '#$visibleNum';
                                    final raw = node.content
                                        .replaceAll('\n', ' ')
                                        .trim();
                                    final preview = raw.isEmpty
                                        ? l10n.t(L10nKey.chatEmptyIntro)
                                        : raw;
                                    return MouseRegion(
                                      cursor: SystemMouseCursors.click,
                                      onEnter: (_) =>
                                          setState(() => _selectedRow = rowIdx),
                                      child: PressFeedback(
                                        pressScale: kRowPressScale,
                                        hoverScale: 1,
                                        child: PressableArea(
                                          label: '$turnNum $preview',
                                          onPressed: () {
                                            _mapOverlay.hide();
                                            widget.onJumpToIndex(nodeIdx);
                                          },
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: rowIdx == _selectedRow
                                                  ? theme.hoverTint
                                                  : null,
                                              borderRadius:
                                                  BistreRadius.control,
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsetsDirectional.symmetric(
                                                    horizontal: 8,
                                                  ),
                                              child: Row(
                                                children: [
                                                  InkText(
                                                    turnNum,
                                                    role:
                                                        InkTextRole.captionMeta,
                                                    color: isUser
                                                        ? theme.accentBrass
                                                        : theme.inkMuted,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  InkText(
                                                    l10n.t(
                                                      isUser
                                                          ? L10nKey
                                                                .shellRoleUser
                                                          : L10nKey
                                                                .shellRoleAssistant,
                                                    ),
                                                    role:
                                                        InkTextRole.labelStrong,
                                                    color: isUser
                                                        ? theme.accentBrass
                                                        : theme.inkSecondary,
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: InkText(
                                                      preview,
                                                      role: InkTextRole
                                                          .captionMeta,
                                                      color: theme.inkPrimary,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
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
      ],
    );
  }
}
