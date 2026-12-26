import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/screen/folio_shell_overlays.dart' show ListenableSelector;
import '../../subagents/subagent_overlay_coordinator.dart'
    show SubagentActionsScope;
import '../markdown/code_wrap_scope.dart';
import '../overlays/floating_voice_pill.dart';
import '../overlays/message_nav_rail.dart';
import '../timeline/committed_tool_steps.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'earlier_messages_button.dart';
import 'feed_welcome_desk.dart';
import 'folio_message_cards.dart';
import 'folio_passage_item.dart';
import 'inline_branch_compare.dart';
import 'plain_preview.dart';
import 'search_highlight_spans.dart';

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
  static const Duration _kNavRailScrollCooldown = Duration(seconds: 5);
  static const Duration _kNavRailCooldownTick = Duration(milliseconds: 500);

  final _scrollController = ScrollController();
  final _codeWrapOverrides = CodeWrapOverrides();
  late final _bottomOverlayListenable = Listenable.merge([
    widget.controller.voiceControlsState,
    _showJumpToLatest,
  ]);
  bool _autoFollow = true,
      _liveScrollScheduled = false,
      _autoFollowOnlyIfBelowMax = true,
      _programmaticScroll = false,
      _jumpingToLatest = false,
      _pendingBottomAnchor = false,
      _anchoringThread = false,
      _navRailHovering = false,
      _navRailFocused = false,
      _wasStreaming = false;
  final _showJumpToLatest = ValueNotifier<bool>(false),
      _navRailScrollActive = ValueNotifier<bool>(false),
      _completionNotice = ValueNotifier<bool>(false);
  Timer? _navRailHideTimer, _wheelIdleTimer;
  Duration _navRailRemaining = Duration.zero;
  double? _lastViewport, _lastMaxExtent;
  late int _lastRowCount, _lastStreamLen;
  String? _lastHeadKey, _lastTailKey, _lastThreadId, _appendedRowKey;

  EngineRenderProjection _matchingProjection(FolioController ctrl) {
    final tid = ctrl.activeThread?.id;
    final proj = ctrl.renderProjection;
    return tid != null && proj.threadId == tid
        ? proj
        : EngineRenderProjection.empty;
  }

  void _syncPosition(List<EngineRenderRow> rows, int streamLen) {
    _lastRowCount = rows.length;
    _lastHeadKey = rows.firstOrNull?.key;
    _lastTailKey = rows.lastOrNull?.key;
    _lastStreamLen = streamLen;
  }

  @override
  void initState() {
    super.initState();
    final proj = _matchingProjection(widget.controller);
    _syncPosition(proj.rows, _liveSize());
    _lastThreadId = widget.controller.activeThread?.id;
    widget.controller.stores.feedUpdates.addListener(_onControllerUpdated);
    widget.controller.liveTurn.addListener(_onLiveTurnGrew);
    widget.controller.revealRequest.addListener(_onRevealRequested);
    _scrollController.addListener(_onScrollPositionChanged);
    if (proj.rows.isNotEmpty) {
      _anchorAtBottom();
    } else if (_lastThreadId != null) {
      _pendingBottomAnchor = true;
    }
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

  void _cancelNavRailHideTimer() {
    _navRailHideTimer?.cancel();
    _navRailHideTimer = null;
    _navRailRemaining = Duration.zero;
  }

  void _onNavRailCooldownTick(Timer timer) {
    if (!mounted || _navRailHovering || _navRailFocused) {
      _cancelNavRailHideTimer();
      return;
    }
    _navRailRemaining -= _kNavRailCooldownTick;
    if (_navRailRemaining <= Duration.zero) {
      _cancelNavRailHideTimer();
      _navRailScrollActive.value = false;
    }
  }

  /// Shows the message nav rail in `while_scrolling` mode and extends its 5 s
  /// inactivity deadline in O(1) without cancelling/recreating timers per delta.
  void _bumpNavRailScrollCooldown() {
    if (widget.controller.messageNavVisibility != 'while_scrolling') return;
    _navRailScrollActive.value = true;
    if (_navRailHovering || _navRailFocused) {
      _cancelNavRailHideTimer();
      return;
    }
    _navRailRemaining = _kNavRailScrollCooldown;
    _navRailHideTimer ??= Timer.periodic(
      _kNavRailCooldownTick,
      _onNavRailCooldownTick,
    );
  }

  void _setNavRailHeld({bool? hovering, bool? focused}) {
    if (hovering != null) _navRailHovering = hovering;
    if (focused != null) _navRailFocused = focused;
    if (_navRailHovering || _navRailFocused) {
      _cancelNavRailHideTimer();
    } else if (_navRailScrollActive.value) {
      _bumpNavRailScrollCooldown();
    }
  }

  void _interruptAutoFollow() => _autoFollow = _jumpingToLatest =
      _programmaticScroll = _pendingBottomAnchor = _anchoringThread = false;

  void _onScrollFrame(void Function(ScrollPosition pos) fn) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        fn(_scrollController.position);
      }
    });
  }

  void _scheduleAutoFollowJump({bool onlyIfBelowMax = false}) {
    if (!_autoFollow || _jumpingToLatest) return;
    if (_liveScrollScheduled) {
      _autoFollowOnlyIfBelowMax = _autoFollowOnlyIfBelowMax && onlyIfBelowMax;
      return;
    }
    _liveScrollScheduled = true;
    _autoFollowOnlyIfBelowMax = onlyIfBelowMax;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final requireBelowMax = _autoFollowOnlyIfBelowMax;
      _liveScrollScheduled = false;
      _autoFollowOnlyIfBelowMax = true;
      if (!mounted ||
          !_autoFollow ||
          _jumpingToLatest ||
          !_scrollController.hasClients) {
        return;
      }
      final pos = _scrollController.position;
      final gap = pos.maxScrollExtent - pos.pixels;
      if (!requireBelowMax || gap > 0.5) {
        _jumpProgrammatically(pos.maxScrollExtent);
      }
    });
  }

  void _anchorAtBottom([int attempts = 3]) {
    _anchoringThread = true;
    _onScrollFrame((pos) {
      if (!_autoFollow) {
        _anchoringThread = false;
        return;
      }
      _jumpProgrammatically(pos.maxScrollExtent);
      if (attempts > 1) {
        _anchorAtBottom(attempts - 1);
      } else {
        _anchoringThread = false;
      }
    });
  }

  int _liveSize() {
    final turn = widget.controller.liveTurn.value;
    var size = (turn?.textLength ?? 0) + (turn?.thinkingLength ?? 0);
    for (final row in widget.controller.toolApprovalController.toolActivities) {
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
    if (!grew ||
        !widget.controller.uiPrefs.followWhileStreaming ||
        !_autoFollow ||
        _jumpingToLatest) {
      return;
    }
    _scheduleAutoFollowJump(onlyIfBelowMax: true);
  }

  void _onControllerUpdated() {
    final ctrl = widget.controller,
        threadId = ctrl.activeThread?.id,
        proj = _matchingProjection(ctrl),
        rows = proj.rows,
        rowCount = rows.length,
        headKey = rows.firstOrNull?.key,
        tailKey = rows.lastOrNull?.key,
        streamLen = _liveSize();

    final streaming = ctrl.isStreaming;
    if (_wasStreaming != streaming) _completionNotice.value = !streaming;
    _wasStreaming = streaming;

    if (threadId != _lastThreadId) {
      _lastThreadId = threadId;
      _appendedRowKey = null;
      _syncPosition(rows, streamLen);
      _autoFollow = true;
      _completionNotice.value = _navRailScrollActive.value = false;
      _cancelNavRailHideTimer();
      _codeWrapOverrides.clear();
      if (threadId != null && rowCount > 0) {
        _pendingBottomAnchor = false;
        _anchorAtBottom();
      } else {
        _pendingBottomAnchor = threadId != null;
      }
      return;
    }
    if (_pendingBottomAnchor &&
        threadId != null &&
        (rowCount > 0 || streaming)) {
      _pendingBottomAnchor = false;
      _syncPosition(rows, streamLen);
      if (_autoFollow) _anchorAtBottom();
      return;
    }
    final prepended =
        rowCount > _lastRowCount &&
        _lastRowCount > 0 &&
        tailKey == _lastTailKey &&
        headKey != _lastHeadKey;
    final appendedTail =
        rowCount > _lastRowCount &&
        tailKey != null &&
        tailKey != _lastTailKey &&
        !prepended;
    if (appendedTail) _appendedRowKey = tailKey;
    final grew =
        (rowCount > _lastRowCount && tailKey != _lastTailKey) ||
        (streamLen > _lastStreamLen && ctrl.uiPrefs.followWhileStreaming);
    _syncPosition(rows, streamLen);
    if (prepended) {
      // Preserve viewport anchor delta when history prepends above the reader.
      _autoFollow = _pendingBottomAnchor = _anchoringThread = false;
      if (_scrollController.hasClients) {
        final pos0 = _scrollController.position,
            prevMax = pos0.maxScrollExtent,
            prevPixels = pos0.pixels;
        _onScrollFrame((pos) {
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
        !_programmaticScroll &&
        _lastMaxExtent != null &&
        m.maxScrollExtent > _lastMaxExtent! + 0.5 &&
        (_anchoringThread ||
            (widget.controller.isStreaming &&
                widget.controller.uiPrefs.followWhileStreaming));
    _lastViewport = m.viewportDimension;
    _lastMaxExtent = m.maxScrollExtent;
    if (shrank && _autoFollow) {
      _scheduleAutoFollowJump();
    } else if (grew && _autoFollow && m.maxScrollExtent - m.pixels > 0.5) {
      _scheduleAutoFollowJump(onlyIfBelowMax: true);
    }
    return false;
  }

  bool _nearBottom() =>
      _scrollController.hasClients &&
      _scrollController.position.maxScrollExtent -
              _scrollController.position.pixels <
          28;

  Duration _panelDuration() => BistreMotion.panelDuration(
    context,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
  );

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy.abs() < 0.1) return;
    _bumpNavRailScrollCooldown();
    widget.controller.liveTurn.setUserScrolling(true);
    _wheelIdleTimer?.cancel();
    _wheelIdleTimer = Timer(const Duration(milliseconds: 180), () {
      _wheelIdleTimer = null;
      if (!mounted) return;
      widget.controller.liveTurn.setUserScrolling(false);
      if (dy > 0.5 && _nearBottom()) _autoFollow = true;
    });
    if (dy < -0.5 || _jumpingToLatest) {
      _interruptAutoFollow();
    } else if (dy > 0.5 && _nearBottom()) {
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
      if (_nearBottom()) _autoFollow = true;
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
    final dur = _panelDuration();
    final target = _scrollController.position.maxScrollExtent;
    if (dur == Duration.zero) {
      _autoFollow = true;
      _jumpProgrammatically(target);
      return;
    }
    _jumpingToLatest = _programmaticScroll = true;
    unawaited(
      _scrollController
          .animateTo(target, duration: dur, curve: BistreMotion.easeOut)
          .whenComplete(() {
            _programmaticScroll = false;
            if (!mounted || !_jumpingToLatest) return;
            _jumpingToLatest = false;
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

  void _scrollToOffset(double target) {
    if (!_scrollController.hasClients) return;
    final clamped = target.clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    final dur = _panelDuration();
    dur == Duration.zero
        ? _scrollController.jumpTo(clamped)
        : unawaited(
            _scrollController.animateTo(
              clamped,
              duration: dur,
              curve: BistreMotion.easeOut,
            ),
          );
  }

  /// The message being revealed carries this key so it can be scrolled into view once
  /// the lazy list has built it.
  GlobalKey _revealKey = GlobalKey();
  String? _revealNodeId;

  void _onRevealRequested() {
    final nodeId = widget.controller.revealRequest.value;
    if (nodeId == null) return;
    final rows = _matchingProjection(widget.controller).rows;
    final rowIdx = rows.indexWhere((r) => r.matchesNodeId(nodeId));
    if (rowIdx < 0) return;
    setState(() {
      if (_revealNodeId != nodeId) {
        _revealKey = GlobalKey();
        _revealNodeId = nodeId;
      }
    });
    _autoFollow = false;
    _revealIndex(rowIdx, 6);
  }

  /// Jumps near the message by its share of projected rows, then scrolls it into view
  /// once built (avoids overshooting when tool/thinking nodes fold into one row).
  void _revealIndex(int rowIndex, int attempts) => _onScrollFrame((pos) {
    final target = _revealKey.currentContext;
    if (target != null) {
      unawaited(Scrollable.ensureVisible(target, alignment: 0.1));
      return;
    }
    final total = _matchingProjection(widget.controller).rows.length;
    final frac = total <= 1 ? 0.0 : (rowIndex / (total - 1)).clamp(0.0, 1.0);
    _jumpProgrammatically(frac * pos.maxScrollExtent);
    if (attempts > 1) _revealIndex(rowIndex, attempts - 1);
  });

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
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller,
        visibleNodes = ctrl.visibleBranchNodes;
    final wrapByDefault = switch (ctrl.settings.codeWrapMode) {
      'on' => true,
      'off' => false,
      _ => ViewportLayoutScope.isCompactCodeWrapOf(context),
    };
    final navRail = ValueListenableBuilder(
      valueListenable: _navRailScrollActive,
      builder: (context, railScrollActive, _) {
        final whileScrolling = ctrl.messageNavVisibility == 'while_scrolling';
        return MessageNavRail(
          nodes: visibleNodes,
          renderRows: _matchingProjection(ctrl).rows,
          visible:
              ctrl.messageNavVisibility == 'always' ||
              (whileScrolling && railScrollActive),
          revealOnFocus: whileScrolling,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onHoverChanged: (v) => _setNavRailHeld(hovering: v),
          onFocusChanged: (v) => _setNavRailHeld(focused: v),
          onJumpTop: () => _onNavJump(() {
            _autoFollow = false;
            _scrollToOffset(0);
          }),
          onJumpPrev: () => _stepFeedPage(-1, disableAutoFollow: true),
          onJumpNext: () => _stepFeedPage(1),
          onJumpLatest: () => _onNavJump(_jumpToLatest),
          onJumpToIndex: (i) => _onNavJump(() => _jumpToTurnIndex(i)),
        );
      },
    );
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
                onPointerDown: (_) {
                  if (_jumpingToLatest) _interruptAutoFollow();
                },
                onPointerSignal: _handlePointerSignal,
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: _handleMetrics,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (n) => switch (n) {
                      ScrollUpdateNotification() => _handleScrollUpdate(n),
                      UserScrollNotification() => _handleUserScroll(n),
                      _ => false,
                    },
                    child: RepaintBoundary(
                      child: RawScrollbar(
                        controller: _scrollController,
                        thumbColor: theme.inkMuted.withValues(alpha: 0.22),
                        radius: const Radius.circular(999),
                        thickness: 4,
                        child: SubagentActionsScope(
                          controller: ctrl,
                          child: _buildFeedContent(context, l10n, ctrl),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (visibleNodes.length >= 2)
            Builder(
              builder: (context) {
                final showNavRail =
                    ctrl.messageNavVisibility == 'always' ||
                    ViewportLayoutScope.canShowNavRailOf(context);
                if (!showNavRail) return const SizedBox.shrink();
                return BistreSpacing.only(e: 10)
                    .pad(navRail)
                    .align(AlignmentDirectional.centerEnd);
              },
            ),
          ValueListenableBuilder(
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
              final voice = FloatingVoicePill.shows(ctrl),
                  jump = _showJumpToLatest.value && visibleNodes.isNotEmpty;
              if (!jump && !voice) return const SizedBox.shrink();
              final col = Column(
                mainAxisSize: MainAxisSize.min,
                spacing: BistreSpacing.s8,
                crossAxisAlignment: voice
                    ? CrossAxisAlignment.center
                    : CrossAxisAlignment.end,
                children: [
                  if (jump)
                    JumpToLatestPill(
                      visible: true,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onPressed: _jumpToLatest,
                    ),
                  if (voice) FloatingVoicePill(controller: ctrl),
                ],
              );
              return BistreSpacing.steb(16, 0, 16, BistreSpacing.s12)
                  .pad(col)
                  .align(
                    voice
                        ? AlignmentDirectional.bottomCenter
                        : AlignmentDirectional.bottomEnd,
                  );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildFeedContent(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final proj = _matchingProjection(ctrl);
    final rows = proj.rows;
    if (rows.isEmpty && ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming) {
      // Only messages are selectable; clicks on the empty page select nothing.
      return SelectionContainer.disabled(
        child: buildFolioWelcomeDesk(
          context,
          scrollController: _scrollController,
          controller: ctrl,
        ),
      );
    }

    final hasStreamingRow = rows.any((r) => r.kind == 'streaming_turn');
    final itemCount =
        rows.length + (ctrl.isStreaming && !hasStreamingRow ? 1 : 0);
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
          itemCount: itemCount,
          itemBuilder: (ctx, i) {
            final row = i < rows.length ? rows[i] : null;
            final rowId = row?.id ?? '__streaming_turn__';
            return KeyedSubtree(
              key: ValueKey<String>(rowId),
              child: _buildRenderRow(ctx, l10n, ctrl, proj, itemCount, i),
            );
          },
        ),
        // Cleared bottom slot so JumpToLatestPill / FloatingVoicePill never overlap
        // expanded activity timeline text or badges (ADR-0022).
        const SliverToBoxAdapter(child: SizedBox(height: 68)),
      ],
    );
  }

  Widget _buildRenderRow(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineRenderProjection proj,
    int itemCount,
    int index,
  ) {
    final rows = proj.rows;
    final activeProv = ctrl.activeProvider;
    final assistantName =
        ctrl.activeAssistant?.name ?? l10n.t(L10nKey.shellRoleAssistant);
    void rewindCp(String cpId) => ctrl.openRewindMenu(checkpointId: cpId);
    final row = index < rows.length ? rows[index] : null;
    if (row == null || row.kind == 'streaming_turn') {
      final tid = ctrl.activeThread?.id ?? proj.threadId;
      // Leaf-isolated live reply: only this subtree rebuilds per 16 ms delta batch.
      return ReadingColumn(
        child: buildStreamingPassageCard(
          context,
          controller: ctrl,
          assistantName: assistantName,
          provider: activeProv,
          modelId: ctrl.activeModelId,
          committedSteps: renderStepsToTimeline(proj.trailingLiveSteps, tid),
          committedDurationMs: proj.trailingDurationMs,
          hasSignature: proj.trailingHasSignature,
          toolActivities: uncommittedToolRows(
            ctrl.toolApprovalController.toolActivities,
            proj.committedToolCallIds,
          ),
          prefs: ctrl.uiPrefs,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onCopyCode: ctrl.copyCode,
          onOpenLink: ctrl.openLink,
          onQuoteThinking: widget.onReplyToPassage,
          onToolApproval: ctrl.toolApprovalController.respondToolApproval,
          onRewindCheckpoint: rewindCp,
        ),
      );
    }

    final revealKey =
        (_revealNodeId != null && row.matchesNodeId(_revealNodeId!))
        ? _revealKey
        : null;
    Widget col(Widget child) {
      final wrapped = ReadingColumn(key: revealKey, child: child);
      if (_appendedRowKey != row.key) return wrapped;
      return FolioFadeSlide(
        key: ValueKey<String>('enter_${row.key}'),
        beginOffset: const Offset(0, 0.025),
        fade: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: wrapped,
      );
    }

    if (row.kind == 'branch_fold_banner' && row.branchFold != null) {
      final fold = row.branchFold!;
      final head = fold.foldedBranchHead;
      final canUnfold =
          row.actions.contains('unfold_branch') &&
          head != null &&
          head.isNotEmpty;
      return col(
        BranchFoldBannerCard(
          fold: fold,
          unfolding: ctrl.threadBranchController.isUnfoldingBranch(row.key),
          onUnfold: canUnfold
              ? () => unawaited(
                  ctrl.threadBranchController.unfoldBranch(
                    rowKey: row.key,
                    foldedBranchHead: head,
                    foldNodeId: row.nodeId,
                  ),
                )
              : null,
        ),
      );
    }
    if (row.kind == 'ask_user_prompt' && row.askQuestion != null) {
      return col(
        AskUserCard(
          question: (question: row.askQuestion!, options: row.askOptions),
          onAnswer: row.style.canAct
              ? (o) => unawaited(ctrl.submitPassage(o))
              : null,
        ),
      );
    }
    if (row.kind == 'plan_approval' && row.planSummary != null) {
      return col(
        PlanApprovalCard(
          plan: (title: row.planTitle, summary: row.planSummary!),
          onApprove: row.style.canAct
              ? () => unawaited(approvePlanRun(ctrl, l10n))
              : null,
          onRevise: row.style.canAct
              ? () => widget.onFocusComposer?.call()
              : null,
        ),
      );
    }
    if (row.kind == 'tool_activity_group' && row.turn != null) {
      return col(
        UnifiedThinkingToolDrawer(
          steps: renderStepsToTimeline(row.turn!.steps, proj.threadId),
          totalDurationMs: row.turn!.totalDurationMs,
          hasSignature: row.turn!.hasSignature,
          renderMath: ctrl.uiPrefs.renderMathFormulas,
          foldCodeBlocks: ctrl.uiPrefs.autoCollapseCodeBlocks,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onCopyCode: ctrl.copyCode,
          onQuoteThinking: widget.onReplyToPassage,
          onRewindCheckpoint: rewindCp,
          onOpenLink: ctrl.openLink,
          onOpenAttachment: ctrl.threadTransferController.openSentAttachment,
          attachmentPathResolver:
              ctrl.threadTransferController.sentAttachmentPath,
        ),
      );
    }
    if (row.kind == 'compaction_summary') {
      return col(CompactionSummaryCard(content: row.body));
    }
    if (row.kind == 'goal_check_note') return col(const GoalCheckNote());
    final node = row.toEngineNode(proj.threadId);
    if (row.kind == 'background_task_wakeup') {
      return col(BackgroundTaskWakeupNote(node: node));
    }
    final id = node.id,
        idle = !ctrl.isStreaming,
        isAst = row.kind == 'assistant_turn' || row.role == 'assistant',
        text = row.body,
        contextChips = !isAst ? row.contextChips : const <EngineContextChip>[],
        astIdle = isAst && idle,
        hasBody = text.trim().isNotEmpty,
        pager = row.branchPager,
        branchInfo = pager == null
            ? null
            : BranchSlotInfo(
                parentKey: pager.parentKey,
                index: pager.index,
                total: pager.total,
              ),
        isPinnedStart = row.style.isPinnedContextStart,
        saveTitle = l10n.t(L10nKey.chatCodeSave);
    VoidCallback? when(bool c, Future<void> Function() fn) =>
        c ? () => unawaited(fn()) : null;
    VoidCallback? whenIdle(Future<void> Function() fn) => when(idle, fn);
    return col(
      bistreColumn([
        if (isPinnedStart)
          buildPinnedContextBanner(
            context,
            () => unawaited(
              ctrl.threadBranchController.toggleContextStartPin(id),
            ),
          ),
        ListenableSelector<SearchHighlightSpec?>(
          listenable: ctrl.search,
          selector: () => ctrl.search.highlightForNode(id),
          builder: (_, spec, child) =>
              SearchHighlightScope.maybeWrap(spec: spec, child: child!),
          child: PassageItem(
            node: node,
            displayContent: text,
            contextChips: contextChips,
            onOpenAttachment: ctrl.threadTransferController.openSentAttachment,
            attachmentPath: ctrl.threadTransferController.sentAttachmentPath,
            userName: ctrl.settings.userDisplayName.trim(),
            userAvatarPath: ctrl.profileAvatarPath,
            assistantName: assistantName,
            activeProvider: activeProv,
            showTokenMetrics: ctrl.showTokenMetrics,
            prefs: ctrl.uiPrefs,
            isPinnedContextStart: isPinnedStart,
            branchInfo: branchInfo,
            showBottomDivider: row.style.showBottomDivider,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            // No hover on touch phones: the newest turns show their actions; desktop uses hover/focus reveal.
            showActionsAtRest:
                isTouchPlatform &&
                isPhoneWidth(context) &&
                index + 2 >= itemCount,
            onCopy: () => unawaited(ctrl.copyText(text)),
            onCopyPlain: when(
              hasBody,
              () => ctrl.copyText(markdownToPlainText(text)),
            ),
            onBranchNewChat: whenIdle(
              () => ctrl.threadController.branchIntoNewChat(id),
            ),
            onSaveAsSkill: when(
              isAst && hasBody,
              () => ctrl.libraryController.saveReplyAsSkill(node),
            ),
            onCopyCode: ctrl.copyCode,
            onSaveCode: (c, l) => ctrl.threadTransferController.saveCodeBlock(
              c,
              l,
              saveTitle: saveTitle,
            ),
            onReply: () => widget.onReplyToPassage(text),
            onQuoteThinking: widget.onReplyToPassage,
            onToggleContextPin: whenIdle(
              () => ctrl.threadBranchController.toggleContextStartPin(id),
            ),
            isPinnedReply: row.style.isPinnedReply,
            onTogglePinReply: () =>
                unawaited(ctrl.threadBranchController.togglePinNode(id)),
            onInspectTurnDetails: () =>
                ctrl.threadTransferController.openTurnDetails(node),
            onTranslate: when(
              hasBody && idle,
              () => ctrl.messageMutationController.translateMessage(node),
            ),
            sources: isAst
                ? ctrl.threadBranchController.groundingFor(id)
                : const [],
            onOpenLink: ctrl.openLink,
            renderTurn: row.turn,
            onRewindCheckpoint: rewindCp,
            speakingNodeIdListenable: ctrl.speakingNodeIdNotifier,
            onSpeak: when(
              isAst,
              () => ctrl.voiceController.speakAssistantMessage(id, text),
            ),
            onEditResend: row.role == 'user' && idle
                ? (e) => ctrl.messageMutationController
                      .editUserMessageAndResend(id, e)
                : null,
            onEditReply: astIdle
                ? (e) => ctrl.messageMutationController.editReplyAsNewVersion(
                    id,
                    e,
                  )
                : null,
            isExcluded: row.style.isExcluded,
            onToggleExcluded: whenIdle(
              () => ctrl.messageMutationController.toggleNodeExcluded(id),
            ),
            controller: ctrl,
            onRegenerate: whenIdle(
              () => isAst
                  ? ctrl.regenerateFromAssistantNode(node)
                  : ctrl.messageMutationController.regenerateFromUserNode(node),
            ),
            onRegenerateWithModel: astIdle
                ? (p, m) => ctrl.regenerateFromAssistantNode(
                    node,
                    providerId: p,
                    modelId: m,
                  )
                : null,
            onContinue: when(
              astIdle && row.style.isIncomplete,
              () => ctrl.messageMutationController.continueTurn(node),
            ),
            onDelete: whenIdle(
              () => ctrl.messageMutationController.deleteMessageNode(id),
            ),
            onBranchDelta: branchInfo == null
                ? null
                : (d) => _selectBranchAndClamp(ctrl, branchInfo.parentKey, d),
            isComparingBranch:
                branchInfo != null &&
                ctrl.isComparingBranch(branchInfo.parentKey),
            onToggleBranchCompare: branchInfo == null
                ? null
                : () => ctrl.toggleBranchCompare(branchInfo.parentKey),
          ),
        ),
        if (branchInfo != null && ctrl.isComparingBranch(branchInfo.parentKey))
          FolioFadeSlide(
            beginOffset: const Offset(0, -0.04),
            fade: true,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: InlineBranchCompareCard(
              controller: ctrl,
              parentKey: branchInfo.parentKey,
              activeIndex: branchInfo.index,
              onSelectBranch: (idx) {
                ctrl.selectSiblingBranchIndex(branchInfo.parentKey, idx);
                _onScrollFrame((pos) {
                  if (pos.pixels > pos.maxScrollExtent) _jumpToLatest();
                });
              },
              onClose: () => ctrl.toggleBranchCompare(branchInfo.parentKey),
            ),
          ),
      ]),
    );
  }

  void _selectBranchAndClamp(
    FolioController ctrl,
    String parentKey,
    int delta,
  ) {
    ctrl.selectSiblingBranch(parentKey, delta);
    // Smooth programmatic glide when switching sibling branch (DESIGN §6).
    _onScrollFrame((pos) {
      if (pos.pixels > pos.maxScrollExtent) _jumpToLatest();
    });
  }
}
