import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/controls/branch_dag_stem.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/plain_preview.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_models.dart'
    show BranchSlotInfo;
import '../../shell/controller/thread_dag_projection.dart';

part 'message_nav_map_popover.dart';

/// Pure projection of navigable turns from [nodes] and optional [renderRows].
List<NavTurnEntry> navigableMessageTurns(
  List<EngineNode> nodes,
  List<EngineRenderRow>? renderRows,
) {
  Set<String>? navigableIds;
  if (renderRows != null && renderRows.isNotEmpty) {
    navigableIds = {
      for (final r in renderRows)
        if (r.isNavigableTurn && r.nodeId != null) r.nodeId!,
    };
  }
  var n = 0;
  return [
    for (var i = 0; i < nodes.length; i++)
      if (navigableIds != null
          ? navigableIds.contains(nodes[i].id)
          : nodes[i].role != 'tool')
        (i, ++n, nodes[i]),
  ];
}

/// Calm 3-control hairline navigation rail (`Top`, `Thread DAG Map`, `Latest`)
/// hosting the searchable [MessageNavMapPopover].
class MessageNavRail extends StatefulWidget {
  const MessageNavRail({
    super.key,
    required this.nodes,
    this.renderRows,
    this.dagProjection = ThreadDagProjection.empty,
    required this.visible,
    required this.onJumpTop,
    required this.onJumpLatest,
    required this.onJumpToNode,
    this.onFocusBranch,
    this.onHoverChanged,
    this.onFocusChanged,
    this.branchSlotForNode,
    this.revealOnFocus = false,
    this.reduceMotionOverride = false,
  });

  final List<EngineNode> nodes;
  final List<EngineRenderRow>? renderRows;
  final ThreadDagProjection dagProjection;
  final bool visible, revealOnFocus, reduceMotionOverride;
  final VoidCallback onJumpTop, onJumpLatest;
  final ValueChanged<String> onJumpToNode;
  final ValueChanged<String>? onFocusBranch;
  final ValueChanged<bool>? onHoverChanged, onFocusChanged;
  final BranchSlotInfo? Function(String nodeId)? branchSlotForNode;

  @override
  State<MessageNavRail> createState() => _MessageNavRailState();
}

class _MessageNavRailState extends State<MessageNavRail>
    with SingleTickerProviderStateMixin {
  final _mapOverlay = FolioOverlayController();
  final _mapLink = LayerLink();
  final _railKey = GlobalKey();
  late final AnimationController _controller;
  late final CurvedAnimation _curve;
  late final Animation<Offset> _slide;
  bool _hasFocus = false, _wasDismissed = true, _syncing = false;
  List<NavTurnEntry> _turns = const [];

  bool get _showRail =>
      widget.visible ||
      (widget.revealOnFocus && _hasFocus) ||
      _mapOverlay.isShowing;

  @override
  void initState() {
    super.initState();
    _turns = navigableMessageTurns(widget.nodes, widget.renderRows);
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
    if (!identical(oldWidget.nodes, widget.nodes) ||
        !identical(oldWidget.renderRows, widget.renderRows)) {
      _turns = navigableMessageTurns(widget.nodes, widget.renderRows);
    }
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
    final dur = BistreMotion.duration(
      context,
      BistreMotion.open,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    _syncing = inLifecycle;
    try {
      _controller.duration = dur;
      if (dur == Duration.zero) {
        _controller
          ..stop()
          ..value = show ? 1.0 : 0.0;
        _wasDismissed = _controller.isDismissed;
      } else if (show && !_controller.isForwardOrCompleted) {
        _controller.forward().ignore();
      } else if (!show &&
          _controller.status != AnimationStatus.reverse &&
          !_controller.isDismissed) {
        _controller.reverse().ignore();
      }
    } finally {
      _syncing = false;
    }
  }

  void _handleFocusChange(bool focused) {
    if (_hasFocus == focused) return;
    setState(() => _hasFocus = focused);
    _syncVisibility();
    widget.onFocusChanged?.call(focused);
  }

  @override
  void dispose() {
    _mapOverlay.openListenable.removeListener(_onMapOverlayChanged);
    _mapOverlay.dispose();
    _controller
      ..removeStatusListener(_handleAnimationStatus)
      ..dispose();
    _curve.dispose();
    super.dispose();
  }

  void _toggleMap() =>
      _mapOverlay.isShowing ? _mapOverlay.hide() : _mapOverlay.show();

  List<Widget> _railButtons(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final hasForks = widget.dagProjection.hasMultipleBranches;
    final dotColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return [
      BistreIconButton(
        icon: BistreUiIcon.chevronUp,
        size: 13,
        dimension: 28,
        semanticsLabel: l10n.t(L10nKey.chatNavTop),
        onPressed: widget.onJumpTop,
      ),
      ValueListenableBuilder<bool>(
        valueListenable: _mapOverlay.openListenable,
        builder: (_, open, _) => Stack(
          clipBehavior: Clip.none,
          children: [
            BistreIconButton(
              icon: BistreUiIcon.branchTree,
              size: 13,
              dimension: 28,
              active: open,
              expanded: open,
              color: hasForks && !open ? dotColor : null,
              semanticsLabel: l10n.t(L10nKey.chatNavMap),
              onPressed: _toggleMap,
            ),
            if (hasForks && !open)
              PositionedDirectional(
                top: 4,
                end: 4,
                child: IgnorePointer(child: bistreDot(dotColor, 4)),
              ),
          ],
        ),
      ),
      BistreIconButton(
        icon: BistreUiIcon.chevronDown,
        size: 13,
        dimension: 28,
        semanticsLabel: l10n.t(L10nKey.chatJumpToLatest),
        onPressed: widget.onJumpLatest,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    if (_turns.length < 2) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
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
              overlayBuilder: (_) => MessageNavMapPopover(
                turns: _turns,
                dagProjection: widget.dagProjection,
                mapLink: _mapLink,
                anchorContext: _railKey.currentContext,
                reduceMotionOverride: widget.reduceMotionOverride,
                branchSlotForNode: widget.branchSlotForNode,
                onDismiss: _mapOverlay.hide,
                onJumpToNode: widget.onJumpToNode,
                onFocusBranch: widget.onFocusBranch,
              ),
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
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: _railButtons(
                            theme,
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

Widget? _buildNavMapBranchSection(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  List<ThreadDagBranch> branches,
  ValueChanged<String> onSelectBranch,
) {
  if (branches.length < 2) return null;
  final hc = theme.reducedEffects;
  final accent = hc ? theme.borderControl : theme.accentBrass;
  final trunk = hc
      ? theme.borderControl
      : theme.inkMuted.withValues(alpha: theme.isDark ? 0.55 : 0.48);
  return bistreColumn([
    BistreSpacing.only(b: 4).pad(
      bistreRow([
        BistreUiIcon.branchTree.glyph(11, accent),
        InkText(
          l10n.t(L10nKey.chatBranchesTitle),
          role: InkTextRole.sectionEyebrow,
          color: theme.inkSecondary,
          singleLine: true,
        ),
      ], spacing: 5),
    ),
    SizedBox(
      height: (branches.length * 30.0).clamp(30.0, 112.0),
      child: ListView.builder(
        itemCount: branches.length,
        itemBuilder: (_, i) {
          final b = branches[i];
          final title = l10n.t(L10nKey.chatBranchCompareSibling, {
            'index': b.forkIndex + 1,
          });
          final turns = l10n.t(L10nKey.chatBranchCompareTurns, {
            'count': b.turnCount,
          });
          return BistreInteractive(
            semanticsLabel: '$title ${b.label}',
            selected: b.isActive,
            onTap: () => onSelectBranch(b.nodeId),
            builder: (_, hovered, focused) {
              final bg = b.isActive
                  ? theme.activeSelectionFill(theme.bgElevated)
                  : (hovered || focused ? theme.hoverTint : null);
              return bistrePanel(
                bg,
                radius: BistreRadius.chip,
                child: BranchDagStemRow(
                  isFirst: i == 0,
                  isLast: i == branches.length - 1,
                  isActive: b.isActive,
                  isCompared: b.isCompared,
                  startInset: 4,
                  stemWidth: 16,
                  contentGap: 6,
                  trunkColor: trunk,
                  activeColor: accent,
                  nodeBgColor: bg ?? theme.bgElevated,
                  child: BistreSpacing.xy(4, 4).pad(
                    bistreRow(
                      [
                        InkText(
                          title,
                          role: InkTextRole.sectionEyebrow,
                          color: b.isActive ? accent : theme.inkPrimary,
                          singleLine: true,
                        ),
                        if (b.label.isNotEmpty)
                          InkText.caption(
                            b.label,
                            color: theme.inkSecondary,
                            singleLine: true,
                          ).exp
                        else
                          const Spacer(),
                        InkText(
                          turns,
                          role: InkTextRole.sectionEyebrow,
                          color: theme.inkMuted,
                          tabularFigures: true,
                          singleLine: true,
                        ),
                      ],
                      spacing: 6,
                      max: true,
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    ),
    const SizedBox(height: 6),
    const FolioDivider(),
    const SizedBox(height: 6),
  ]);
}
