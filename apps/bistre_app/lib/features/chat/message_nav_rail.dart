import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_motion_widgets.dart';
import '../../design/bistre_theme.dart';
import '../../design/hover_hint.dart';
import '../../design/ink_primitives.dart';
import '../../design/popover_placement.dart';
import '../../design/press_feedback.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'committed_tool_steps.dart';

/// Floating vertical message navigation rail on the trailing edge of the conversation feed:
/// `Jump to top`, `Previous turn`, `Next turn`, `Jump to latest`, and `Conversation map`
/// opening a filterable, keyboard-navigable `Message Map (N/N)` popover.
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
  static const double _preferredMaxWidth = 340;
  static const double _minBesideRailWidth = 200;
  static const double _preferredMaxHeight = 420;
  static const double _railGap = 10;

  final FolioOverlayController _mapOverlay = FolioOverlayController();
  final LayerLink _mapLink = LayerLink();
  final GlobalKey _railKey = GlobalKey();
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  bool _promptsOnly = false;
  int _selectedRow = 0;

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  /// Visible conversation turns in [widget.nodes], excluding internal tool-call and tool-result
  /// nodes. Each tuple holds `(nodeIndexInWidgetNodes, visibleTurnNumber, node)`.
  List<(int, int, EngineNode)> _visibleTurns() {
    final out = <(int, int, EngineNode)>[];
    var turnNum = 0;
    for (var i = 0; i < widget.nodes.length; i++) {
      final n = widget.nodes[i];
      if (isToolStepNode(n)) continue;
      turnNum++;
      out.add((i, turnNum, n));
    }
    return out;
  }

  List<(int, int, EngineNode)> _filteredEntries(
    List<(int, int, EngineNode)> visible,
  ) {
    final q = _filterCtrl.text.trim().toLowerCase();
    final out = <(int, int, EngineNode)>[];
    for (final entry in visible) {
      final (_, _, n) = entry;
      if (_promptsOnly && n.role != 'user') continue;
      if (q.isNotEmpty && !n.content.toLowerCase().contains(q)) continue;
      out.add(entry);
    }
    return out;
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
    final availH = math.max(120.0, safeMaxY - safeMinY);
    final maxH = math.min(_preferredMaxHeight, availH);
    final baseDx = rtl ? _railGap : -_railGap;

    final anchorCtx = _railKey.currentContext;
    final box = anchorCtx?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (
        width: math.min(_preferredMaxWidth, fullW),
        maxHeight: maxH,
        offset: Offset(baseDx, 0),
      );
    }

    final origin = box.localToGlobal(Offset.zero);
    final railStart = origin.dx;
    final railEnd = railStart + box.size.width;
    final spaceBesideRail = rtl
        ? safeMaxX - (railEnd + _railGap)
        : railStart - _railGap - safeMinX;
    final width = spaceBesideRail >= _minBesideRailWidth
        ? math.min(_preferredMaxWidth, spaceBesideRail)
        : math.min(_preferredMaxWidth, fullW);

    final placedMinX = rtl ? railEnd + _railGap : railStart - _railGap - width;
    final clampedMinX = placedMinX.clamp(
      safeMinX,
      math.max(safeMinX, safeMaxX - width),
    );
    final dx = baseDx + (clampedMinX - placedMinX);

    final railCenterY = origin.dy + box.size.height / 2;
    final halfH = maxH / 2;
    final clampedCenterY = safeMaxY - safeMinY >= maxH
        ? railCenterY.clamp(safeMinY + halfH, safeMaxY - halfH)
        : (safeMinY + safeMaxY) / 2;
    final dy = clampedCenterY - railCenterY;

    return (width: width, maxHeight: maxH, offset: Offset(dx, dy));
  }

  @override
  Widget build(BuildContext context) {
    if (_visibleTurns().length < 2) return const SizedBox.shrink();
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
                      HoverHint(
                        message: l10n.t(L10nKey.chatNavTop),
                        child: BistreIconButton(
                          icon: BistreUiIcon.chevronUp,
                          size: 13,
                          dimension: 28,
                          semanticsLabel: l10n.t(L10nKey.chatNavTop),
                          onPressed: widget.onJumpTop,
                        ),
                      ),
                      HoverHint(
                        message: l10n.t(L10nKey.chatNavPrev),
                        child: BistreIconButton(
                          icon: BistreUiIcon.arrowBack,
                          size: 12,
                          dimension: 28,
                          semanticsLabel: l10n.t(L10nKey.chatNavPrev),
                          onPressed: widget.onJumpPrev,
                        ),
                      ),
                      HoverHint(
                        message: l10n.t(L10nKey.chatNavMap),
                        child: BistreIconButton(
                          icon: BistreUiIcon.branchTree,
                          size: 13,
                          dimension: 28,
                          active: _mapOverlay.isShowing,
                          semanticsLabel: l10n.t(L10nKey.chatNavMap),
                          onPressed: () {
                            _selectedRow = 0;
                            _mapOverlay.toggle();
                            if (_mapOverlay.isShowing) {
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted) _filterFocus.requestFocus();
                              });
                            }
                          },
                        ),
                      ),
                      HoverHint(
                        message: l10n.t(L10nKey.chatNavNext),
                        child: BistreIconButton(
                          icon: BistreUiIcon.chevronEnd,
                          size: 12,
                          dimension: 28,
                          semanticsLabel: l10n.t(L10nKey.chatNavNext),
                          onPressed: widget.onJumpNext,
                        ),
                      ),
                      HoverHint(
                        message: l10n.t(L10nKey.chatJumpToLatest),
                        child: BistreIconButton(
                          icon: BistreUiIcon.chevronDown,
                          size: 13,
                          dimension: 28,
                          semanticsLabel: l10n.t(L10nKey.chatJumpToLatest),
                          onPressed: widget.onJumpLatest,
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

    final mapTitle =
        '${l10n.t(L10nKey.chatNavMap)} (${entries.length}/${visible.length})';
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _mapOverlay.hide,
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
              if (event.logicalKey == LogicalKeyboardKey.escape) {
                _mapOverlay.hide();
                return KeyEventResult.handled;
              }
              if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
                  entries.isNotEmpty) {
                setState(
                  () => _selectedRow = (_selectedRow + 1) % entries.length,
                );
                return KeyEventResult.handled;
              }
              if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
                  entries.isNotEmpty) {
                setState(
                  () => _selectedRow =
                      (_selectedRow - 1 + entries.length) % entries.length,
                );
                return KeyEventResult.handled;
              }
              if (event.logicalKey == LogicalKeyboardKey.enter &&
                  entries.isNotEmpty &&
                  !_filterCtrl.value.composing.isValid) {
                final targetIdx = entries[_selectedRow].$1;
                _mapOverlay.hide();
                widget.onJumpToIndex(targetIdx);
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
                            semanticsLabel: l10n.t(L10nKey.threadCancel),
                            onPressed: _mapOverlay.hide,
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
                          if (entries.isNotEmpty) {
                            final idx = entries[_selectedRow].$1;
                            _mapOverlay.hide();
                            widget.onJumpToIndex(idx);
                          }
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
                            : SmoothScrollable(
                                builder: (_, scroll) => ListView.builder(
                                  controller: scroll,
                                  shrinkWrap: true,
                                  itemCount: entries.length,
                                  itemBuilder: (context, rowIdx) {
                                    final (nodeIdx, visibleNum, node) =
                                        entries[rowIdx];
                                    final isUser = node.role == 'user';
                                    final turnNum = '#$visibleNum';
                                    final rawPreview = node.content
                                        .replaceAll('\n', ' ')
                                        .trim();
                                    final preview = rawPreview.isEmpty
                                        ? l10n.t(L10nKey.chatEmptyIntro)
                                        : rawPreview;
                                    final selected = rowIdx == _selectedRow;
                                    return MouseRegion(
                                      cursor: SystemMouseCursors.click,
                                      onEnter: (_) =>
                                          setState(() => _selectedRow = rowIdx),
                                      child: PressFeedback(
                                        pressScale: kRowPressScale,
                                        hoverScale: 1,
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: () {
                                            _mapOverlay.hide();
                                            widget.onJumpToIndex(nodeIdx);
                                          },
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: selected
                                                  ? theme.hoverTint
                                                  : null,
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsetsDirectional.symmetric(
                                                    horizontal: 8,
                                                    vertical: 6,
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
                                                    isUser
                                                        ? l10n.t(
                                                            L10nKey
                                                                .shellRoleUser,
                                                          )
                                                        : l10n.t(
                                                            L10nKey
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
