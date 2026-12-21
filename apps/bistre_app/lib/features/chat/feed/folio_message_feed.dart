import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/code_wrap_scope.dart';
import '../overlays/floating_voice_pill.dart';
import '../overlays/message_nav_rail.dart';
import '../timeline/committed_tool_steps.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'earlier_messages_button.dart';
import 'feed_search_results.dart';
import 'feed_welcome_desk.dart';
import 'folio_message_cards.dart';
import 'folio_passage_item.dart';
import 'plain_preview.dart';

export 'folio_message_cards.dart' show attachmentIconFor, middleEllipsis;
export 'folio_passage_item.dart'
    show kCollapsedMessageHeight, kLongMessageChars;

/// Calm Studio Atelier reading canvas:
/// - Unconfigured Welcome Desk: ONE calm setup card without promotional brand-icon clutter
///   and a SINGLE primary CTA (zero duplicate Add API Key buttons anywhere else in the app).
/// - Ready Welcome Desk: Active assistant & color lab badge + clean vertical starter list.
/// - Conversation Feed: respects user-configured reading width & fonts, supports inline user
///   message editing & branching, single-node deletion, branch switcher, and subtle token/cost footer.
class FolioMessageFeed extends StatefulWidget {
  const FolioMessageFeed({
    super.key,
    required this.controller,
    required this.onReplyToPassage,
    required this.onSelectSearchHit,
  });

  final FolioController controller;
  final ValueChanged<String> onReplyToPassage;
  final ValueChanged<EngineSearchHit> onSelectSearchHit;

  @override
  State<FolioMessageFeed> createState() => _FolioMessageFeedState();
}

class _FolioMessageFeedState extends State<FolioMessageFeed> {
  static const Duration _kNavRailScrollCooldown = Duration(seconds: 5);

  final ScrollController _scrollController = ScrollController();
  final CodeWrapOverrides _codeWrapOverrides = CodeWrapOverrides();
  final BistreSelectionControls _selectionControls = BistreSelectionControls();
  late final Listenable _bottomOverlayListenable = Listenable.merge(
    <Listenable>[widget.controller.voiceState, _showJumpToLatest],
  );
  bool _autoFollow = true;
  final ValueNotifier<bool> _showJumpToLatest = ValueNotifier<bool>(false);
  bool _liveScrollScheduled = false;
  bool _programmaticScroll = false;
  bool _jumpingToLatest = false;
  final ValueNotifier<bool> _navRailScrollActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _completionNotice = ValueNotifier<bool>(false);
  bool _navRailHovering = false;
  bool _wasStreaming = false;
  Timer? _navRailHideTimer;
  Timer? _wheelIdleTimer;
  double? _lastViewport;
  double? _lastMaxExtent;
  late int _lastNodeCount;
  String? _lastHeadId;
  String? _lastTailId;
  late int _lastStreamLen;
  String? _lastThreadId;
  List<EngineNode>? _groupedForNodes;
  bool _groupedStreaming = false;
  bool _groupedThinking = false;
  bool _groupedTools = false;
  GroupedVisibleFeed? _cachedGroupedFeed;

  @override
  void initState() {
    super.initState();
    _lastNodeCount = widget.controller.visibleBranchNodes.length;
    _lastHeadId = widget.controller.visibleBranchNodes.firstOrNull?.id;
    _lastTailId = widget.controller.visibleBranchNodes.lastOrNull?.id;
    _lastStreamLen = _liveSize();
    _lastThreadId = widget.controller.activeThread?.id;
    widget.controller.stores.feedUpdates.addListener(_onControllerUpdated);
    widget.controller.liveTurn.addListener(_onLiveTurnGrew);
    widget.controller.revealRequest.addListener(_onRevealRequested);
    _scrollController.addListener(_onScrollPositionChanged);
    if (widget.controller.visibleBranchNodes.isNotEmpty) _anchorAtBottom();
  }

  @override
  void dispose() {
    _navRailHideTimer?.cancel();
    _wheelIdleTimer?.cancel();
    widget.controller.liveTurn.setUserScrolling(false);
    widget.controller.stores.feedUpdates.removeListener(_onControllerUpdated);
    widget.controller.liveTurn.removeListener(_onLiveTurnGrew);
    widget.controller.revealRequest.removeListener(_onRevealRequested);
    _scrollController.removeListener(_onScrollPositionChanged);
    _scrollController.dispose();
    _codeWrapOverrides.dispose();
    _showJumpToLatest.dispose();
    _navRailScrollActive.dispose();
    _completionNotice.dispose();
    super.dispose();
  }

  void _jumpProgrammatically(double offset) {
    _programmaticScroll = true;
    try {
      _scrollController.jumpTo(offset);
    } finally {
      _programmaticScroll = false;
    }
  }

  /// Shows the message nav rail in `while_scrolling` mode and schedules auto-hide after 5 s
  /// of scroll inactivity (paused while hovered).
  void _bumpNavRailScrollCooldown() {
    if (widget.controller.messageNavVisibility != 'while_scrolling') return;
    _navRailScrollActive.value = true;
    _navRailHideTimer?.cancel();
    if (_navRailHovering) return;
    _navRailHideTimer = Timer(_kNavRailScrollCooldown, () {
      _navRailHideTimer = null;
      if (mounted && !_navRailHovering) _navRailScrollActive.value = false;
    });
  }

  void _resetNavRailScrollCooldown() {
    _navRailHideTimer?.cancel();
    _navRailHideTimer = null;
    _navRailScrollActive.value = false;
  }

  void _interruptAutoFollow() {
    _autoFollow = _jumpingToLatest = _programmaticScroll = false;
  }

  void _scheduleAutoFollowJump({
    bool onlyIfBelowMax = false,
    VoidCallback? onFrame,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      onFrame?.call();
      if (!mounted ||
          !_autoFollow ||
          _jumpingToLatest ||
          !_scrollController.hasClients) {
        return;
      }
      final pos = _scrollController.position;
      if (!onlyIfBelowMax || pos.pixels < pos.maxScrollExtent) {
        _jumpProgrammatically(pos.maxScrollExtent);
      }
    });
  }

  void _anchorAtBottom([int attempts = 3]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_autoFollow || !_scrollController.hasClients) return;
      _jumpProgrammatically(_scrollController.position.maxScrollExtent);
      if (attempts > 1) _anchorAtBottom(attempts - 1);
    });
  }

  int _liveSize() {
    final ctrl = widget.controller;
    final turn = ctrl.liveTurn.value;
    var size = (turn?.textLength ?? 0) + (turn?.thinkingLength ?? 0);
    for (final row in ctrl.toolActivities) {
      size += 1 + row.outputText.length + (row.diffText?.length ?? 0);
    }
    return size;
  }

  /// Follows the live reply without rebuilding the feed (leaf notifier, no setState).
  /// Coalesced to at most one post-frame `jumpTo` per frame.
  void _onLiveTurnGrew() {
    final len = _liveSize();
    final grew = len > _lastStreamLen;
    _lastStreamLen = len;
    // Settings > Follow replies while they are written.
    final follows = widget.controller.uiPrefs.followWhileStreaming;
    if (!grew ||
        !follows ||
        !_autoFollow ||
        _liveScrollScheduled ||
        _jumpingToLatest) {
      return;
    }
    _liveScrollScheduled = true;
    _scheduleAutoFollowJump(
      onlyIfBelowMax: true,
      onFrame: () => _liveScrollScheduled = false,
    );
  }

  void _onControllerUpdated() {
    final ctrl = widget.controller;
    final threadId = ctrl.activeThread?.id;
    final visibleNodes = ctrl.visibleBranchNodes;
    final visibleCount = visibleNodes.length;
    final headId = visibleNodes.firstOrNull?.id;
    final tailId = visibleNodes.lastOrNull?.id;
    final streamLen = _liveSize();

    final streaming = ctrl.isStreaming;
    if (_wasStreaming && !streaming) {
      _completionNotice.value = true;
    } else if (streaming && _completionNotice.value) {
      _completionNotice.value = false;
    }
    _wasStreaming = streaming;

    if (threadId != _lastThreadId) {
      _lastThreadId = threadId;
      _lastNodeCount = visibleCount;
      _lastHeadId = headId;
      _lastTailId = tailId;
      _lastStreamLen = streamLen;
      _autoFollow = true;
      _completionNotice.value = false;
      _resetNavRailScrollCooldown();
      _codeWrapOverrides.clear();
      _anchorAtBottom();
      return;
    }
    final prepended =
        visibleCount > _lastNodeCount &&
        _lastNodeCount > 0 &&
        tailId == _lastTailId &&
        headId != _lastHeadId;
    final grew =
        (visibleCount > _lastNodeCount && tailId != _lastTailId) ||
        (streamLen > _lastStreamLen && ctrl.uiPrefs.followWhileStreaming);
    _lastNodeCount = visibleCount;
    _lastHeadId = headId;
    _lastTailId = tailId;
    _lastStreamLen = streamLen;
    if (prepended) {
      // Preserve viewport anchor delta when history prepends above the reader (`A-093`).
      _autoFollow = false;
      final prevMax = _scrollController.hasClients
          ? _scrollController.position.maxScrollExtent
          : null;
      final prevPixels = _scrollController.hasClients
          ? _scrollController.position.pixels
          : null;
      if (prevMax != null && prevPixels != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) return;
          final pos = _scrollController.position;
          final delta = pos.maxScrollExtent - prevMax;
          if (delta > 0) {
            _jumpProgrammatically(
              (prevPixels + delta).clamp(0.0, pos.maxScrollExtent),
            );
          }
        });
      }
      return;
    }
    if (grew && _autoFollow) _scheduleAutoFollowJump();
  }

  void _onScrollPositionChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    _showJumpToLatest.value = pos.maxScrollExtent - pos.pixels > 120;
    // Following resumes only when a scroll ends near the bottom (idle, below) or on
    // Jump to latest, never mid-drag, so a slow upward drag is not pulled back down.
  }

  /// A notice or a taller composer shortens the chat from below; a reader at the bottom
  /// stays there, so the last reply's usage line is never hidden under the change.
  bool _handleMetrics(ScrollMetricsNotification notification) {
    final m = notification.metrics;
    final shrank =
        _lastViewport != null && m.viewportDimension < _lastViewport!;
    final grew =
        _lastMaxExtent != null &&
        m.maxScrollExtent > _lastMaxExtent! + 0.5 &&
        widget.controller.isStreaming &&
        widget.controller.uiPrefs.followWhileStreaming;
    _lastViewport = m.viewportDimension;
    _lastMaxExtent = m.maxScrollExtent;
    if ((shrank || grew) && _autoFollow) _scheduleAutoFollowJump();
    return false;
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy.abs() < 0.1) return;
    _bumpNavRailScrollCooldown();
    widget.controller.liveTurn.setUserScrolling(true);
    bool nearBottom() =>
        _scrollController.hasClients &&
        _scrollController.position.maxScrollExtent -
                _scrollController.position.pixels <
            28;
    _wheelIdleTimer?.cancel();
    _wheelIdleTimer = Timer(const Duration(milliseconds: 180), () {
      _wheelIdleTimer = null;
      if (!mounted) return;
      widget.controller.liveTurn.setUserScrolling(false);
      if (dy > 0.5 && nearBottom()) _autoFollow = true;
    });
    if (dy < -0.5 || _jumpingToLatest) {
      _interruptAutoFollow();
    } else if (dy > 0.5 && nearBottom()) {
      _autoFollow = true;
    }
  }

  bool _handleUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    final dir = notification.direction;
    if (dir != ScrollDirection.idle) {
      _bumpNavRailScrollCooldown();
      widget.controller.liveTurn.setUserScrolling(true);
      if (dir == ScrollDirection.forward || _jumpingToLatest) {
        _interruptAutoFollow();
      }
    } else {
      widget.controller.liveTurn.setUserScrolling(false);
      if (_scrollController.hasClients) {
        final dist =
            _scrollController.position.maxScrollExtent -
            _scrollController.position.pixels;
        if (dist < 28) _autoFollow = true;
      }
    }
    return false;
  }

  bool _handleScrollUpdate(ScrollUpdateNotification notification) {
    if (notification.depth != 0) return false;
    final delta = notification.scrollDelta ?? 0.0;
    if (notification.dragDetails != null) {
      _bumpNavRailScrollCooldown();
      widget.controller.liveTurn.setUserScrolling(true);
      if (delta < -0.5 || _jumpingToLatest) _interruptAutoFollow();
      return false;
    }
    if (_programmaticScroll) return false;
    if (delta < -0.5 &&
        notification.metrics.maxScrollExtent - notification.metrics.pixels >=
            2) {
      _interruptAutoFollow();
    }
    if (delta.abs() > 0) _bumpNavRailScrollCooldown();
    return false;
  }

  void _jumpToLatest() {
    _showJumpToLatest.value = false;
    if (!_scrollController.hasClients) {
      _autoFollow = true;
      return;
    }
    final dur = BistreMotion.panelDuration(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (dur == Duration.zero) {
      _autoFollow = true;
      _jumpProgrammatically(_scrollController.position.maxScrollExtent);
    } else {
      final target = _scrollController.position.maxScrollExtent;
      _jumpingToLatest = true;
      _programmaticScroll = true;
      unawaited(
        _scrollController
            .animateTo(target, duration: dur, curve: BistreMotion.easeOut)
            .whenComplete(() {
              if (!mounted || !_jumpingToLatest) {
                _programmaticScroll = false;
                return;
              }
              _jumpingToLatest = false;
              _programmaticScroll = false;
              if (!_scrollController.hasClients) {
                _autoFollow = true;
                return;
              }
              final pos = _scrollController.position;
              if (pos.userScrollDirection != ScrollDirection.idle ||
                  (pos.pixels - target).abs() >= 2.0) {
                return;
              }
              _autoFollow = true;
              if (pos.pixels < pos.maxScrollExtent) {
                _jumpProgrammatically(pos.maxScrollExtent);
              }
            }),
      );
    }
  }

  void _scrollToOffset(double target) {
    if (!_scrollController.hasClients) return;
    final clamped = target.clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    final dur = BistreMotion.panelDuration(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (dur == Duration.zero) {
      _scrollController.jumpTo(clamped);
    } else {
      unawaited(
        _scrollController.animateTo(
          clamped,
          duration: dur,
          curve: BistreMotion.easeOut,
        ),
      );
    }
  }

  /// The message being revealed carries this key so it can be scrolled into view once
  /// the lazy list has built it.
  final GlobalKey _revealKey = GlobalKey();
  String? _revealNodeId;

  GroupedVisibleFeed _resolveGroupedFeed(FolioController ctrl) {
    final visibleNodes = ctrl.visibleBranchNodes;
    final streaming = ctrl.isStreaming;
    final showThinking = ctrl.uiPrefs.showThinkingCards;
    final showTools = ctrl.uiPrefs.showToolCards;
    if (_cachedGroupedFeed != null &&
        identical(_groupedForNodes, visibleNodes) &&
        _groupedStreaming == streaming &&
        _groupedThinking == showThinking &&
        _groupedTools == showTools) {
      return _cachedGroupedFeed!;
    }
    _groupedForNodes = visibleNodes;
    _groupedStreaming = streaming;
    _groupedThinking = showThinking;
    _groupedTools = showTools;
    return _cachedGroupedFeed = groupVisibleNodes(
      visibleNodes,
      isStreaming: streaming,
      showThinkingCards: showThinking,
      showToolCards: showTools,
    );
  }

  static bool _entryMatchesNodeId(FeedEntry entry, String targetId) =>
      switch (entry) {
        SingleNodeFeedEntry(:final node) => node.id == targetId,
        AssistantTurnFeedEntry(:final group) =>
          group.anchorNode.id == targetId ||
              group.steps.any(
                (s) => switch (s) {
                  ThoughtTimelineStep(:final id) => id == targetId,
                  ToolTimelineStep(:final entry) => entry.id == targetId,
                },
              ),
      };

  void _onRevealRequested() {
    final nodeId = widget.controller.revealRequest.value;
    if (nodeId == null) return;
    final entries = _resolveGroupedFeed(widget.controller).entries;
    final entryIdx = entries.indexWhere((e) => _entryMatchesNodeId(e, nodeId));
    if (entryIdx < 0) return;
    setState(() => _revealNodeId = nodeId);
    _autoFollow = false;
    _revealIndex(entryIdx, 6);
  }

  /// Jumps near the message by its share of `grouped.entries`, then scrolls it into view
  /// once built (avoids overshooting when tool/thinking nodes fold into one card; `A-093`).
  void _revealIndex(int entryIndex, int attempts) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final target = _revealKey.currentContext;
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target, alignment: 0.1));
        return;
      }
      final total = _resolveGroupedFeed(widget.controller).entries.length;
      final frac = total <= 1
          ? 0.0
          : (entryIndex / (total - 1)).clamp(0.0, 1.0);
      _jumpProgrammatically(frac * _scrollController.position.maxScrollExtent);
      if (attempts > 1) _revealIndex(entryIndex, attempts - 1);
    });
  }

  void _onNavJump(VoidCallback action) {
    _bumpNavRailScrollCooldown();
    action();
  }

  void _stepFeedPage(double sign, {bool disableAutoFollow = false}) =>
      _onNavJump(() {
        if (!_scrollController.hasClients) return;
        if (disableAutoFollow) _autoFollow = false;
        final pos = _scrollController.position;
        _scrollToOffset(pos.pixels + sign * pos.viewportDimension * 0.75);
      });

  void _jumpToTurnIndex(int index) {
    final total = widget.controller.visibleBranchNodes.length;
    if (total <= 1 || !_scrollController.hasClients) return;
    _autoFollow = index >= total - 1;
    final frac = (index / (total - 1)).clamp(0.0, 1.0);
    _scrollToOffset(frac * _scrollController.position.maxScrollExtent);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final visibleNodes = ctrl.visibleBranchNodes;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.search,
        builder: (context, _) => Stack(
          fit: StackFit.expand,
          children: [
            CodeWrapScope(
              wrapByDefault: ctrl.codeWrapFor(viewportWidth),
              overrides: _codeWrapOverrides,
              child: SelectableRegion(
                selectionControls: _selectionControls,
                contextMenuBuilder: buildBistreSelectableContextMenu,
                child: Listener(
                  onPointerDown: (_) {
                    if (_jumpingToLatest) _interruptAutoFollow();
                  },
                  onPointerSignal: _handlePointerSignal,
                  child: NotificationListener<ScrollMetricsNotification>(
                    onNotification: _handleMetrics,
                    child: NotificationListener<ScrollUpdateNotification>(
                      onNotification: _handleScrollUpdate,
                      child: NotificationListener<UserScrollNotification>(
                        onNotification: _handleUserScroll,
                        child: RawScrollbar(
                          controller: _scrollController,
                          thumbColor: theme.inkMuted.withValues(alpha: 0.22),
                          radius: const Radius.circular(999),
                          thickness: 4,
                          child: _buildFeedContent(context, theme, l10n, ctrl),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (ctrl.searchQuery.isEmpty &&
                visibleNodes.length >= 2 &&
                (ctrl.messageNavVisibility == 'always' ||
                    (!isPhoneWidth(context) &&
                        MediaQuery.sizeOf(context).width >=
                            theme.typography.readingWidthPx.clamp(
                                  BistreSpacing.readingWidthMin,
                                  BistreSpacing.readingWidthMax,
                                ) +
                                88)))
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(end: 10),
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _navRailScrollActive,
                    builder: (context, railScrollActive, _) => MessageNavRail(
                      nodes: visibleNodes,
                      visible:
                          ctrl.messageNavVisibility == 'always' ||
                          (ctrl.messageNavVisibility == 'while_scrolling' &&
                              railScrollActive),
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onHoverChanged: (hovering) {
                        _navRailHovering = hovering;
                        if (hovering) {
                          _navRailHideTimer?.cancel();
                          _navRailHideTimer = null;
                        } else if (_navRailScrollActive.value) {
                          _bumpNavRailScrollCooldown();
                        }
                      },
                      onJumpTop: () => _onNavJump(() {
                        _autoFollow = false;
                        _scrollToOffset(0);
                      }),
                      onJumpPrev: () =>
                          _stepFeedPage(-1, disableAutoFollow: true),
                      onJumpNext: () => _stepFeedPage(1),
                      onJumpLatest: () => _onNavJump(_jumpToLatest),
                      onJumpToIndex: (i) =>
                          _onNavJump(() => _jumpToTurnIndex(i)),
                    ),
                  ),
                ),
              ),
            ValueListenableBuilder<bool>(
              valueListenable: _completionNotice,
              builder: (_, done, _) => BistreLiveStatus(
                announcement: done
                    ? l10n.t(L10nKey.studioRunStatusCompleted)
                    : '',
                child: const SizedBox.square(dimension: 1),
              ),
            ),
            ListenableBuilder(
              listenable: _bottomOverlayListenable,
              builder: (context, _) {
                final voiceActive = FloatingVoicePill.shows(ctrl);
                final canJump =
                    ctrl.searchQuery.isEmpty && visibleNodes.isNotEmpty;
                final showJump = _showJumpToLatest.value && canJump;
                if (!showJump && !voiceActive) return const SizedBox.shrink();
                return Align(
                  alignment: voiceActive
                      ? AlignmentDirectional.bottomCenter
                      : AlignmentDirectional.bottomEnd,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      16,
                      0,
                      16,
                      BistreSpacing.s12,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: voiceActive
                          ? CrossAxisAlignment.center
                          : CrossAxisAlignment.end,
                      children: [
                        if (showJump)
                          JumpToLatestPill(
                            visible: showJump,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            onPressed: _jumpToLatest,
                          ),
                        if (showJump && voiceActive)
                          const SizedBox(height: BistreSpacing.s8),
                        if (voiceActive) FloatingVoicePill(controller: ctrl),
                      ],
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFeedContent(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    if (ctrl.searchQuery.isNotEmpty) {
      return FeedSearchResultsList.forController(
        controller: ctrl,
        scrollController: _scrollController,
        onSelectHit: widget.onSelectSearchHit,
      );
    }

    final visibleNodes = ctrl.visibleBranchNodes;
    if (visibleNodes.isEmpty && !ctrl.isStreaming) {
      // Only messages are selectable; clicks on the empty page select nothing.
      return SelectionContainer.disabled(
        child: FolioWelcomeDesk(
          scrollController: _scrollController,
          controller: ctrl,
        ),
      );
    }

    final activeProv = ctrl.activeProvider;
    final grouped = _resolveGroupedFeed(ctrl);
    final entries = grouped.entries;
    final itemCount = entries.length + (ctrl.isStreaming ? 1 : 0);
    void rewindCheckpoint(String cpId) =>
        unawaited(ctrl.rewindCheckpoint(cpId));
    return CustomScrollView(
      controller: _scrollController,
      // Pre-lay out upcoming Markdown cards offscreen so fast wheel scrolling never stalls.
      scrollCacheExtent: const ScrollCacheExtent.pixels(420),
      slivers: [
        SliverToBoxAdapter(
          child: ctrl.hasEarlierNodes
              ? EarlierMessagesButton(controller: ctrl)
              : const SizedBox(height: 12),
        ),
        SliverList.builder(
          addRepaintBoundaries: false,
          itemCount: itemCount,
          itemBuilder: (context, index) {
            if (index >= entries.length) {
              // Finished rows already sit in trailingLiveSteps; live rows stay uncommitted.
              final liveToolRows = uncommittedToolRows(
                ctrl.toolActivities,
                visibleNodes,
              );
              // Leaf-isolated live reply: only this subtree rebuilds per 16 ms delta batch.
              return ReadingColumn(
                child: RepaintBoundary(
                  child: StreamingPassageCard(
                    controller: ctrl,
                    assistantName:
                        ctrl.activeAssistant?.name ??
                        l10n.t(L10nKey.shellRoleAssistant),
                    provider: activeProv,
                    modelId: ctrl.activeModelId,
                    committedSteps: grouped.trailingLiveSteps,
                    committedDurationMs: grouped.trailingDurationMs,
                    hasSignature: grouped.trailingHasSignature,
                    toolActivities: liveToolRows,
                    layoutMode: ctrl.layoutMode,
                    prefs: ctrl.uiPrefs,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onCopyCode: ctrl.copyCode,
                    onOpenLink: ctrl.openLink,
                    onQuoteThinking: widget.onReplyToPassage,
                    onApproveScoped: (t, r, c, d) =>
                        ctrl.respondToolApproval(c, d, threadId: t, runId: r),
                    onApproveToolOnce: (id) =>
                        ctrl.respondToolApproval(id, 'approve_once'),
                    onApproveToolChat: (id) =>
                        ctrl.respondToolApproval(id, 'approve_for_thread'),
                    onDenyTool: (id) => ctrl.respondToolApproval(id, 'deny'),
                    onStopTool: (id) => ctrl.respondToolApproval(id, 'stop'),
                    onRewindCheckpoint: rewindCheckpoint,
                  ),
                ),
              );
            }

            final entry = entries[index];
            final (turnGroup, node, nodeIndex) = switch (entry) {
              SingleNodeFeedEntry(:final node, :final nodeIndex) => (
                null,
                node,
                nodeIndex,
              ),
              AssistantTurnFeedEntry(:final group) => (
                group,
                group.anchorNode,
                group.anchorIndex,
              ),
            };
            final revealKey =
                (_revealNodeId != null &&
                    _entryMatchesNodeId(entry, _revealNodeId!))
                ? _revealKey
                : null;
            final asked = askUserQuestionOf(visibleNodes, nodeIndex);
            if (asked != null) {
              return ReadingColumn(
                key: revealKey,
                child: AskUserCard(
                  question: asked,
                  onAnswer:
                      nodeIndex + 1 == visibleNodes.length && !ctrl.isStreaming
                      ? (option) => unawaited(ctrl.submitPassage(option))
                      : null,
                ),
              );
            }
            if (isToolStepNode(node) && turnGroup != null) {
              return ReadingColumn(
                key: revealKey,
                child: UnifiedThinkingToolDrawer(
                  steps: turnGroup.steps,
                  totalDurationMs: turnGroup.totalDurationMs,
                  hasSignature: turnGroup.hasSignature,
                  renderMath: ctrl.uiPrefs.renderMathFormulas,
                  foldCodeBlocks: ctrl.uiPrefs.autoCollapseCodeBlocks,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onCopyCode: ctrl.copyCode,
                  onQuoteThinking: widget.onReplyToPassage,
                  onRewindCheckpoint: rewindCheckpoint,
                  onOpenLink: ctrl.openLink,
                  onOpenAttachment: ctrl.openSentAttachment,
                  attachmentPathResolver: ctrl.sentAttachmentPath,
                ),
              );
            }
            if (node.role == 'compaction_summary') {
              return ReadingColumn(
                key: revealKey,
                child: CompactionSummaryCard(node: node, ctrl: ctrl),
              );
            }

            if (node.role == 'user') {
              if (node.usageMeta?.goalCheck ?? false) {
                return ReadingColumn(
                  key: revealKey,
                  child: const GoalCheckNote(),
                );
              }
              if (node.usageMeta?.bgTaskWakeup ?? false) {
                return ReadingColumn(
                  key: revealKey,
                  child: const BackgroundTaskWakeupNote(),
                );
              }
            }
            final idle = !ctrl.isStreaming;
            final isAst = node.role == 'assistant';
            final hasBody = node.content.trim().isNotEmpty;
            VoidCallback? whenIdle(Future<void> Function() fn) =>
                idle ? () => unawaited(fn()) : null;
            final branchInfo = ctrl.branchInfoFor(node);
            final isLast = index + 1 == itemCount;
            final isPinnedStart = ctrl.pinnedContextNodeId == node.id;
            final nodeSources = isAst
                ? ctrl.groundingFor(node.id)
                : const <EngineGroundingSource>[];
            return ReadingColumn(
              key: revealKey,
              child: KeyedSubtree(
                key: ValueKey<String>(node.id),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (isPinnedStart)
                      PinnedContextBanner(
                        onClear: () =>
                            unawaited(ctrl.toggleContextStartPin(node.id)),
                      ),
                    ListenableBuilder(
                      listenable: ctrl.voiceState,
                      builder: (_, _) => PassageItem(
                        node: node,
                        onOpenAttachment: ctrl.openSentAttachment,
                        attachmentPath: ctrl.sentAttachmentPath,
                        userName: ctrl.settings.userDisplayName.trim(),
                        userAvatarPath: ctrl.profileAvatarPath,
                        assistantName:
                            ctrl.activeAssistant?.name ??
                            l10n.t(L10nKey.shellRoleAssistant),
                        activeProvider: activeProv,
                        layoutMode: ctrl.layoutMode,
                        showTokenMetrics: ctrl.showTokenMetrics,
                        prefs: ctrl.uiPrefs,
                        isPinnedContextStart: isPinnedStart,
                        branchInfo: branchInfo,
                        showBottomDivider: !isLast && isAst,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        showActionsAtRest:
                            // No hover on touch: the newest turns show their actions.
                            isTouchPlatform && index + 2 >= itemCount,
                        onCopy: () => unawaited(ctrl.copyText(node.content)),
                        onCopyPlain: hasBody
                            ? () => unawaited(
                                ctrl.copyText(
                                  markdownToPlainText(node.content),
                                ),
                              )
                            : null,
                        onBranchNewChat: whenIdle(
                          () => ctrl.branchIntoNewChat(node.id),
                        ),
                        onSaveAsSkill: isAst && hasBody
                            ? () => unawaited(ctrl.saveReplyAsSkill(node))
                            : null,
                        onCopyCode: ctrl.copyCode,
                        onSaveCode: (c, l) => ctrl.saveCodeBlock(
                          c,
                          l,
                          saveTitle: l10n.t(L10nKey.chatCodeSave),
                        ),
                        onReply: () => widget.onReplyToPassage(node.content),
                        onQuoteThinking: widget.onReplyToPassage,
                        onToggleContextPin: whenIdle(
                          () => ctrl.toggleContextStartPin(node.id),
                        ),
                        isPinnedReply: ctrl.isNodePinned(node.id),
                        onTogglePinReply: () =>
                            unawaited(ctrl.togglePinNode(node.id)),
                        onInspectTurnDetails: () => ctrl.openTurnDetails(node),
                        onTranslate: hasBody
                            ? whenIdle(() => ctrl.translateMessage(node))
                            : null,
                        sources: nodeSources,
                        onOpenLink: ctrl.openLink,
                        turnGroup: turnGroup,
                        onRewindCheckpoint: rewindCheckpoint,
                        isSpeaking: ctrl.speakingNodeId == node.id,
                        onSpeak: isAst
                            ? () => unawaited(
                                ctrl.speakAssistantMessage(
                                  node.id,
                                  node.content,
                                ),
                              )
                            : null,
                        onEditResend: node.role == 'user' && idle
                            ? (e) => ctrl.editUserMessageAndResend(node.id, e)
                            : null,
                        onEditReply: isAst && idle
                            ? (e) => ctrl.editReplyAsNewVersion(node.id, e)
                            : null,
                        isExcluded: ctrl.isExcluded(node.id),
                        onToggleExcluded: whenIdle(
                          () => ctrl.toggleNodeExcluded(node.id),
                        ),
                        onRegenerate: whenIdle(
                          () => isAst
                              ? ctrl.regenerateFromAssistantNode(node)
                              : ctrl.regenerateFromUserNode(node),
                        ),
                        onContinue: isAst && node.isIncomplete
                            ? whenIdle(() => ctrl.continueTurn(node))
                            : null,
                        onDelete: whenIdle(
                          () => ctrl.deleteMessageNode(node.id),
                        ),
                        onBranchDelta: branchInfo == null
                            ? null
                            : (d) => _selectBranchAndClamp(
                                ctrl,
                                branchInfo.parentKey,
                                d,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        // Cleared bottom slot so JumpToLatestPill / FloatingVoicePill never overlap
        // expanded activity timeline text or badges (ADR-0022).
        const SliverToBoxAdapter(child: SizedBox(height: 68)),
      ],
    );
  }

  void _selectBranchAndClamp(
    FolioController ctrl,
    String parentKey,
    int delta,
  ) {
    ctrl.selectSiblingBranch(parentKey, delta);
    // Smooth programmatic glide when switching sibling branch (DESIGN §6).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _scrollController.hasClients &&
          _scrollController.position.pixels >
              _scrollController.position.maxScrollExtent) {
        _jumpToLatest();
      }
    });
  }
}
