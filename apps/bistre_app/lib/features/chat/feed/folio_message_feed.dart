import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_scrollbar.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/folio_surfaces.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart' show CodeHighlightGate;
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../subagents/subagent_overlay_coordinator.dart'
    show SubagentActionsScope;
import '../markdown/code_wrap_scope.dart';
import '../overlays/floating_voice_pill.dart';
import 'anchored_feed_viewport.dart';
import 'earlier_messages_button.dart';
import 'feed_welcome_desk.dart';
import 'folio_feed_nav_rail.dart';
import 'folio_feed_row_builder.dart';
import 'folio_feed_scroll_coordinator.dart';
import 'scroll_to_latest_pill.dart';

export 'folio_message_cards.dart' show attachmentIconFor, middleEllipsis;
export 'folio_passage_item.dart'
    show kCollapsedMessageHeight, kLongMessageChars;

/// Calm Studio Atelier reading canvas:
/// - Unconfigured Welcome Desk: ONE calm setup card without promotional brand-icon clutter
///   and a SINGLE primary CTA (zero duplicate Add API Key buttons anywhere else in the app).
/// - Ready Welcome Desk: Active assistant and workspace colophon above the composer.
/// - Conversation Feed: respects user-configured reading width & fonts, supports inline user
///   message editing & branching, single-node deletion, branch switcher, and subtle token/cost footer.
class FolioMessageFeed extends StatefulWidget {
  const FolioMessageFeed({
    super.key,
    required this.controller,
    required this.onReplyToPassage,
    this.onFocusComposer,
    this.onQuoteSelection,
  });

  final FolioController controller;
  final ValueChanged<String> onReplyToPassage;
  final VoidCallback? onFocusComposer;
  final ValueChanged<String>? onQuoteSelection;

  @override
  State<FolioMessageFeed> createState() => _FolioMessageFeedState();
}

class _FolioMessageFeedState extends State<FolioMessageFeed> {
  final _codeWrapOverrides = CodeWrapOverrides();
  late final FolioFeedScrollCoordinator _coordinator;
  late final Listenable _bottomOverlayListenable;

  void _onHighlightGateReady() {
    if (!CodeHighlightGate.isReady) return;
    CodeHighlightGate.ready.removeListener(_onHighlightGateReady);
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (!CodeHighlightGate.isReady) {
      CodeHighlightGate.ready.addListener(_onHighlightGateReady);
    }
    _coordinator = FolioFeedScrollCoordinator(
      controller: widget.controller,
      codeWrapOverrides: _codeWrapOverrides,
      isMounted: _isMounted,
      panelDuration: _panelDuration,
      onRevealTargetChanged: _onRevealTargetChanged,
    );
    _bottomOverlayListenable = Listenable.merge([
      widget.controller.voiceControlsState,
      _coordinator.showJumpToLatest,
      _coordinator.navRailCooldown.scrollActive,
    ]);
  }

  @override
  void dispose() {
    CodeHighlightGate.ready.removeListener(_onHighlightGateReady);
    _coordinator.dispose();
    _codeWrapOverrides.dispose();
    super.dispose();
  }

  bool _isMounted() => mounted;

  Duration _panelDuration() => BistreMotion.panelDuration(
    context,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
  );

  void _onRevealTargetChanged() {
    if (mounted) setState(() {});
  }

  void _rewindCheckpoint(String checkpointId) =>
      widget.controller.openRewindMenu(checkpointId: checkpointId);

  Future<void> _saveCodeBlock(String code, String language) =>
      widget.controller.threadTransferController.saveCodeBlock(
        code,
        language,
        saveTitle: BistreLocalizations.of(context).t(L10nKey.chatCodeSave),
      );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final visibleNodes = ctrl.visibleBranchNodes;
    final wrapByDefault = switch (ctrl.settings.codeWrapMode) {
      'on' => true,
      'off' => false,
      _ =>
        ViewportLayoutScope.isCompactCodeWrapOf(context) &&
            textScaleOf(context) < 1.5,
    };

    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          CodeWrapScope(
            wrapByDefault: wrapByDefault,
            overrides: _codeWrapOverrides,
            child: BistreSelectableRegion(
              onQuoteSelection: widget.onQuoteSelection,
              child: Listener(
                onPointerDown: _coordinator.handlePointerDown,
                onPointerSignal: _coordinator.handlePointerSignal,
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: _coordinator.handleMetrics,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _coordinator.handleScrollNotification,
                    child: RepaintBoundary(
                      child: BistreScrollbar(
                        controller: _coordinator.scrollController,
                        child: SubagentActionsScope(
                          controller: ctrl,
                          child: FolioSwitchTransition(
                            transitionKey: ctrl.activeThread?.id ?? '__empty__',
                            beginOpacity: 0.15,
                            duration: BistreMotion.micro,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            child: _buildFeedContent(context, l10n, ctrl),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (visibleNodes.isNotEmpty)
            Align(
              alignment: AlignmentDirectional.topCenter,
              child: IgnorePointer(
                child: ValueListenableBuilder<bool>(
                  valueListenable: _coordinator.hasScrolledTop,
                  builder: (_, scrolled, _) =>
                      scrolled ? const FolioDivider() : const SizedBox.shrink(),
                ),
              ),
            ),
          if (visibleNodes.length >= 2 &&
              (CodeHighlightGate.isReady ||
                  ctrl.messageNavVisibility == 'always'))
            FolioFeedNavRail(
              controller: ctrl,
              coordinator: _coordinator,
              visibleNodes: visibleNodes,
            ),
          ValueListenableBuilder<bool>(
            valueListenable: _coordinator.completionNotice,
            child: const SizedBox.square(dimension: 1),
            builder: (_, done, child) => BistreLiveStatus(
              announcement: done
                  ? l10n.t(L10nKey.studioRunStatusCompleted)
                  : '',
              child: child!,
            ),
          ),
          _buildBottomOverlays(ctrl, visibleNodes),
        ],
      ),
    );
  }

  Widget _buildBottomOverlays(
    FolioController ctrl,
    List<EngineNode> visibleNodes,
  ) {
    return ListenableBuilder(
      listenable: _bottomOverlayListenable,
      builder: (context, _) {
        final voice = FloatingVoicePill.shows(ctrl);
        final railVisible = FolioFeedNavRail.isVisible(
          context,
          controller: ctrl,
          coordinator: _coordinator,
          visibleNodes: visibleNodes,
        );
        final jump =
            _coordinator.showJumpToLatest.value &&
            visibleNodes.isNotEmpty &&
            !railVisible;
        if (visibleNodes.isEmpty && !voice) return const SizedBox.shrink();
        final jumpWidget = visibleNodes.isNotEmpty
            ? BistreSpacing.steb(
                    kFeedTrailingOverlayInset,
                    0,
                    kFeedTrailingOverlayInset,
                    BistreSpacing.s12 + (voice ? 60.0 : 0.0),
                  )
                  .pad(
                    ScrollToLatestSlot(
                      visible: jump,
                      isStreaming: ctrl.isStreaming,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onPressed: _coordinator.jumpToLatest,
                    ),
                  )
                  .align(AlignmentDirectional.bottomEnd)
            : null;
        if (!voice) return jumpWidget ?? const SizedBox.shrink();
        final voiceWidget =
            BistreSpacing.steb(
                  kFeedTrailingOverlayInset,
                  0,
                  kFeedTrailingOverlayInset,
                  BistreSpacing.s12,
                )
                .pad(FloatingVoicePill(controller: ctrl))
                .align(AlignmentDirectional.bottomCenter);
        if (jumpWidget == null) return voiceWidget;
        return Stack(children: [jumpWidget, voiceWidget]);
      },
    );
  }

  Widget _buildFeedContent(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final proj = _coordinator.matchingProjection;
    final rawRows = proj.rows;
    var hasStreamingRow = false;
    for (var i = rawRows.length - 1; i >= 0; i--) {
      if (rawRows[i].kind == 'streaming_turn') {
        hasStreamingRow = true;
        break;
      }
    }
    final rows = (!ctrl.isStreaming && hasStreamingRow)
        ? rawRows
              .where((r) => r.kind != 'streaming_turn')
              .toList(growable: false)
        : rawRows;
    if (rows.isEmpty && ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming) {
      // Only messages are selectable; clicks on the empty page select nothing.
      return SelectionContainer.disabled(
        child: buildFolioWelcomeDesk(
          context,
          scrollController: _coordinator.scrollController,
          controller: ctrl,
        ),
      );
    }

    final itemCount =
        rows.length + (ctrl.isStreaming && !hasStreamingRow ? 1 : 0);
    final rowCtx = FolioFeedRowContext(
      controller: ctrl,
      l10n: l10n,
      projection: proj,
      rows: rows,
      itemCount: itemCount,
      activeProvider: ctrl.activeProvider,
      assistantName:
          ctrl.activeAssistant?.name ?? l10n.t(L10nKey.shellRoleAssistant),
      userName: ctrl.settings.userDisplayName.trim(),
      isPhoneTouch: isTouchPlatform && isPhoneWidth(context),
      hasMultipleBranches: ctrl.dagProjection.hasMultipleBranches,
      lastBranchDelta: _coordinator.lastBranchDelta,
      revealNodeId: _coordinator.revealNodeId,
      revealKey: _coordinator.revealKey,
      revealCompare: _coordinator.revealCompare,
      revealSeq: _coordinator.revealSeq,
      appendedRowKey: _coordinator.appendedRowKey,
      onReplyToPassage: widget.onReplyToPassage,
      onFocusComposer: widget.onFocusComposer,
      onRewindCheckpoint: _rewindCheckpoint,
      onSaveCode: _saveCodeBlock,
      onSelectBranch: _coordinator.selectBranchAndClamp,
      onSelectBranchIndex: _coordinator.selectBranchIndexAndClamp,
    );

    return AnchoredFeedScrollView(
      controller: _coordinator.scrollController,
      scrollCacheExtent: ScrollCacheExtent.pixels(
        CodeHighlightGate.isReady ? kFeedScrollCacheExtent : 0,
      ),
      // Pre-lay out upcoming Markdown cards offscreen so fast wheel scrolling never stalls
      // and streaming autoscroll deltas <= 420 px settle in a single viewport layout pass.
      slivers: [
        SliverToBoxAdapter(
          child: ctrl.hasEarlierNodes
              ? EarlierMessagesButton(controller: ctrl)
              : const SizedBox(height: 12),
        ),
        SliverList.builder(
          itemCount: itemCount,
          itemBuilder: (ctx, i) {
            final row = i < rows.length ? rows[i] : null;
            final rowId = row?.id ?? '__streaming_turn__';
            if (row == null || row.kind == 'streaming_turn') {
              return KeyedSubtree(
                key: ValueKey<String>(rowId),
                child: buildFolioFeedRow(ctx, rowCtx, i),
              );
            }
            return _MemoizedFeedRow(
              key: ValueKey<String>(rowId),
              rowCtx: rowCtx,
              row: row,
              index: i,
            );
          },
        ),
        // Cleared bottom slot so JumpToLatestPill / FloatingVoicePill never overlap
        // expanded activity timeline text or badges (ADR-0022).
        const SliverToBoxAdapter(
          child: SizedBox(height: kFeedBottomOverlaySlot),
        ),
      ],
    );
  }
}

class _MemoizedFeedRow extends StatefulWidget {
  const _MemoizedFeedRow({
    super.key,
    required this.rowCtx,
    required this.row,
    required this.index,
  });

  final FolioFeedRowContext rowCtx;
  final EngineRenderRow row;
  final int index;

  @override
  State<_MemoizedFeedRow> createState() => _MemoizedFeedRowState();
}

class _MemoizedFeedRowState extends State<_MemoizedFeedRow> {
  Object? _cacheKey;
  Widget? _cachedChild;

  Object _computeKey(BuildContext context) {
    final rowCtx = widget.rowCtx;
    final ctrl = rowCtx.controller;
    final row = widget.row;
    final pager = row.branchPager;
    final isComparing =
        pager != null && ctrl.isComparingBranch(pager.parentKey);
    final compareState = isComparing
        ? (
            ctrl.compareBaseIndexFor(pager.parentKey),
            ctrl.compareSiblingIndexFor(pager.parentKey),
            ctrl.compareViewModeFor(pager.parentKey),
            ctrl.compareHydrationErrorFor(pager.parentKey),
            ctrl.branchCompareFrameFor(
              pager.parentKey,
              activeIndex: pager.index,
            ),
          )
        : null;
    final isRevealTarget =
        rowCtx.revealNodeId != null && row.matchesNodeId(rowCtx.revealNodeId!);
    final isAst = row.kind == 'assistant_turn' || row.role == 'assistant';
    final nodeId = row.nodeId;
    final sources = isAst && nodeId != null
        ? ctrl.threadBranchController.groundingFor(nodeId)
        : const <EngineGroundingSource>[];
    return (
      row,
      rowCtx.projection.threadId,
      rowCtx.hasMultipleBranches,
      compareState,
      pager != null && nodeId != null ? ctrl.descendantCountFor(nodeId) : 0,
      row.kind == 'branch_fold_banner' &&
          ctrl.threadBranchController.isUnfoldingBranch(row.key),
      rowCtx.isPhoneTouch && widget.index + 2 >= rowCtx.itemCount,
      isRevealTarget,
      isRevealTarget ? rowCtx.revealCompare : false,
      isRevealTarget ? rowCtx.revealSeq : 0,
      rowCtx.appendedRowKey == row.key,
      ctrl.showTokenMetrics,
      ctrl.uiPrefs,
      ctrl.reduceMotionOverride,
      rowCtx.userName,
      ctrl.profileAvatarPath,
      rowCtx.assistantName,
      rowCtx.activeProvider,
      sources,
      rowCtx.l10n.currentCatalog,
      row.style.isPinnedContextStart ? BistreTheme.of(context) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final key = _computeKey(context);
    if (_cachedChild != null && _cacheKey == key) return _cachedChild!;
    _cacheKey = key;
    return _cachedChild = buildFolioFeedRow(
      context,
      widget.rowCtx,
      widget.index,
    );
  }
}
