import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/smooth_scroll.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/live_turn_notifier.dart';
import '../markdown/code_wrap_scope.dart';
import '../markdown/markdown_folio_view.dart';
import '../overlays/floating_voice_pill.dart';
import '../overlays/message_nav_rail.dart';
import '../timeline/committed_tool_steps.dart';
import '../timeline/inline_sources_drawer.dart';
import '../timeline/live_run_status_bar.dart';
import '../timeline/tool_timeline_view.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'cost_unavailable_button.dart';
import 'earlier_messages_button.dart';
import 'plain_preview.dart';
import 'sent_picture_thumb.dart';
import 'usage_details_pill.dart';

part 'folio_message_cards.dart';
part 'folio_passage_item.dart';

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

  final ScrollController _scrollController = SmoothScrollController();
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
  bool _navRailHovering = false;
  Timer? _navRailHideTimer;
  double? _lastViewport;
  late int _lastNodeCount;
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
    _lastStreamLen = _liveSize();
    _lastThreadId = widget.controller.activeThread?.id;
    widget.controller.addListener(_onControllerUpdated);
    widget.controller.liveTurn.addListener(_onLiveTurnGrew);
    widget.controller.revealRequest.addListener(_onRevealRequested);
    _scrollController.addListener(_onScrollPositionChanged);
    if (widget.controller.visibleBranchNodes.isNotEmpty) {
      _anchorAtBottom();
    }
  }

  @override
  void dispose() {
    _navRailHideTimer?.cancel();
    _navRailHideTimer = null;
    widget.controller.removeListener(_onControllerUpdated);
    widget.controller.liveTurn.removeListener(_onLiveTurnGrew);
    widget.controller.revealRequest.removeListener(_onRevealRequested);
    _scrollController.removeListener(_onScrollPositionChanged);
    _scrollController.dispose();
    _codeWrapOverrides.dispose();
    _showJumpToLatest.dispose();
    _navRailScrollActive.dispose();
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
    if (!_navRailScrollActive.value) {
      _navRailScrollActive.value = true;
    }
    _navRailHideTimer?.cancel();
    if (_navRailHovering) return;
    _navRailHideTimer = Timer(_kNavRailScrollCooldown, () {
      _navRailHideTimer = null;
      if (!mounted || _navRailHovering) return;
      if (_navRailScrollActive.value) {
        _navRailScrollActive.value = false;
      }
    });
  }

  void _resetNavRailScrollCooldown() {
    _navRailHideTimer?.cancel();
    _navRailHideTimer = null;
    _navRailScrollActive.value = false;
  }

  /// Opens a chat at its newest message. Lazily built slivers only estimate their extent, so
  /// the jump repeats on the next frame until the true end is reached.
  void _anchorAtBottom([int attempts = 3]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final pos = _scrollController.position;
      _jumpProgrammatically(pos.maxScrollExtent);
      if (attempts > 1) _anchorAtBottom(attempts - 1);
    });
  }

  /// How much the live reply shows: its text, its thinking, and its tool rows with
  /// their output, so growth of any of them keeps the reader at the bottom.
  int _liveSize() {
    final ctrl = widget.controller;
    final turn = ctrl.liveTurn.value;
    var size = (turn?.text.length ?? 0) + (turn?.thinking.length ?? 0);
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
        !_autoFollow ||
        !follows ||
        _liveScrollScheduled ||
        _jumpingToLatest) {
      return;
    }
    _liveScrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _liveScrollScheduled = false;
      if (!mounted || !_scrollController.hasClients) return;
      final pos = _scrollController.position;
      if (pos.pixels < pos.maxScrollExtent) {
        _jumpProgrammatically(pos.maxScrollExtent);
      }
    });
  }

  void _onControllerUpdated() {
    final ctrl = widget.controller;
    final threadId = ctrl.activeThread?.id;
    final visibleCount = ctrl.visibleBranchNodes.length;
    final streamLen = _liveSize();

    if (threadId != _lastThreadId) {
      _lastThreadId = threadId;
      _lastNodeCount = visibleCount;
      _lastStreamLen = streamLen;
      _autoFollow = true;
      _resetNavRailScrollCooldown();
      _codeWrapOverrides.clear();
      _anchorAtBottom();
      return;
    }

    // A new message always scrolls into view; a reply growing only when it is followed.
    final grew =
        visibleCount > _lastNodeCount ||
        (streamLen > _lastStreamLen && ctrl.uiPrefs.followWhileStreaming);
    _lastNodeCount = visibleCount;
    _lastStreamLen = streamLen;

    if (grew && _autoFollow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _jumpProgrammatically(_scrollController.position.maxScrollExtent);
      });
    }
  }

  void _onScrollPositionChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final distFromBottom = pos.maxScrollExtent - pos.pixels;
    final shouldShow = distFromBottom > 120;
    if (shouldShow != _showJumpToLatest.value) {
      _showJumpToLatest.value = shouldShow;
    }
    // Following resumes only when a scroll ends near the bottom (idle, below) or on
    // Jump to latest, never mid-drag, so a slow upward drag is not pulled back down.
  }

  /// A notice or a taller composer shortens the chat from below; a reader at the bottom
  /// stays there, so the last reply's usage line is never hidden under the change.
  bool _handleMetrics(ScrollMetricsNotification notification) {
    final viewport = notification.metrics.viewportDimension;
    final shrank = _lastViewport != null && viewport < _lastViewport!;
    _lastViewport = viewport;
    if (shrank && _autoFollow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _jumpProgrammatically(_scrollController.position.maxScrollExtent);
      });
    }
    return false;
  }

  bool _handleUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification.direction != ScrollDirection.idle) {
      _bumpNavRailScrollCooldown();
    }
    if (notification.direction == ScrollDirection.forward) {
      _autoFollow = false;
      _jumpingToLatest = false;
    } else if (notification.direction == ScrollDirection.idle &&
        _scrollController.hasClients) {
      final dist =
          _scrollController.position.maxScrollExtent -
          _scrollController.position.pixels;
      if (dist < 28) {
        _autoFollow = true;
      }
    }
    return false;
  }

  bool _handleScrollUpdate(ScrollUpdateNotification notification) {
    if (notification.depth != 0 || _programmaticScroll) return false;
    if ((notification.scrollDelta ?? 0).abs() > 0) {
      _bumpNavRailScrollCooldown();
    }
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
      _jumpingToLatest = true;
      _programmaticScroll = true;
      unawaited(
        _scrollController
            .animateTo(
              _scrollController.position.maxScrollExtent,
              duration: dur,
              curve: BistreMotion.easeOut,
            )
            .whenComplete(() {
              if (!mounted || !_jumpingToLatest) {
                _programmaticScroll = false;
                return;
              }
              _jumpingToLatest = false;
              _programmaticScroll = false;
              _autoFollow = true;
              if (_scrollController.hasClients) {
                final pos = _scrollController.position;
                if (pos.pixels < pos.maxScrollExtent) {
                  _jumpProgrammatically(pos.maxScrollExtent);
                }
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

  void _onRevealRequested() {
    final nodeId = widget.controller.revealRequest.value;
    if (nodeId == null) return;
    final index = widget.controller.visibleBranchNodes.indexWhere(
      (n) => n.id == nodeId,
    );
    if (index < 0) return;
    setState(() => _revealNodeId = nodeId);
    _autoFollow = false;
    _revealIndex(index, 6);
  }

  /// Jumps near the message by its share of the list, then, once it is built, scrolls it into
  /// view exactly (lazily built items only estimate their extent, so this repeats).
  void _revealIndex(int index, int attempts) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final target = _revealKey.currentContext;
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target, alignment: 0.1));
        return;
      }
      final total = widget.controller.visibleBranchNodes.length;
      final frac = total <= 1 ? 0.0 : (index / (total - 1)).clamp(0.0, 1.0);
      _jumpProgrammatically(frac * _scrollController.position.maxScrollExtent);
      if (attempts > 1) _revealIndex(index, attempts - 1);
    });
  }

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
                      onJumpTop: () {
                        _bumpNavRailScrollCooldown();
                        _autoFollow = false;
                        _scrollToOffset(0);
                      },
                      onJumpPrev: () {
                        _bumpNavRailScrollCooldown();
                        if (!_scrollController.hasClients) return;
                        _autoFollow = false;
                        _scrollToOffset(
                          _scrollController.position.pixels -
                              _scrollController.position.viewportDimension *
                                  0.75,
                        );
                      },
                      onJumpNext: () {
                        _bumpNavRailScrollCooldown();
                        if (!_scrollController.hasClients) return;
                        _scrollToOffset(
                          _scrollController.position.pixels +
                              _scrollController.position.viewportDimension *
                                  0.75,
                        );
                      },
                      onJumpLatest: () {
                        _bumpNavRailScrollCooldown();
                        _jumpToLatest();
                      },
                      onJumpToIndex: (index) {
                        _bumpNavRailScrollCooldown();
                        _jumpToTurnIndex(index);
                      },
                    ),
                  ),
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
      return _buildSearchResults(theme, l10n, ctrl);
    }

    final visibleNodes = ctrl.visibleBranchNodes;
    if (visibleNodes.isEmpty && !ctrl.isStreaming) {
      // Only messages are selectable; clicks on the empty page select nothing.
      return SelectionContainer.disabled(
        child: _buildWelcomeDesk(context, theme, l10n, ctrl),
      );
    }

    final activeProv = ctrl.activeProvider;
    final streaming = ctrl.isStreaming;
    final showThinking = ctrl.uiPrefs.showThinkingCards;
    final showTools = ctrl.uiPrefs.showToolCards;
    final GroupedVisibleFeed grouped;
    if (_cachedGroupedFeed != null &&
        identical(_groupedForNodes, visibleNodes) &&
        _groupedStreaming == streaming &&
        _groupedThinking == showThinking &&
        _groupedTools == showTools) {
      grouped = _cachedGroupedFeed!;
    } else {
      _groupedForNodes = visibleNodes;
      _groupedStreaming = streaming;
      _groupedThinking = showThinking;
      _groupedTools = showTools;
      grouped = _cachedGroupedFeed = groupVisibleNodes(
        visibleNodes,
        isStreaming: streaming,
        showThinkingCards: showThinking,
        showToolCards: showTools,
      );
    }
    final entries = grouped.entries;
    final itemCount = entries.length + (ctrl.isStreaming ? 1 : 0);
    return CustomScrollView(
      controller: _scrollController,
      // Pre-lay out upcoming Markdown cards offscreen so fast wheel scrolling never stalls.
      scrollCacheExtent: const ScrollCacheExtent.pixels(640),
      slivers: [
        SliverToBoxAdapter(
          child: ctrl.hasEarlierNodes
              ? EarlierMessagesButton(controller: ctrl)
              : const SizedBox(height: 12),
        ),
        SliverList.builder(
          itemCount: itemCount,
          itemBuilder: (context, index) {
            if (index >= entries.length) {
              // Finished rows already sit in trailingLiveSteps; live rows stay uncommitted.
              final liveToolRows = uncommittedToolRows(
                ctrl.toolActivities,
                visibleNodes,
              );
              // Leaf-isolated live reply: only this subtree rebuilds per 16 ms delta batch.
              return _ReadingColumn(
                child: RepaintBoundary(
                  child: ValueListenableBuilder<LiveTurn?>(
                    valueListenable: ctrl.liveTurn,
                    builder: (context, turn, _) => _StreamingPassageCard(
                      controller: ctrl,
                      assistantName:
                          ctrl.activeAssistant?.name ??
                          l10n.t(L10nKey.shellRoleAssistant),
                      provider: activeProv,
                      modelId: ctrl.activeModelId,
                      buffer: turn?.text ?? '',
                      thinkingBuffer: turn?.thinking ?? '',
                      thinkingStartedAtMs: turn?.thinkingStartedAtMs,
                      runStartedAtMs: turn?.runStartedAtMs,
                      committedSteps: grouped.trailingLiveSteps,
                      committedDurationMs: grouped.trailingDurationMs,
                      hasSignature: grouped.trailingHasSignature,
                      toolActivities: liveToolRows,
                      layoutMode: ctrl.layoutMode,
                      prefs: ctrl.uiPrefs,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onCopyCode: (code) => unawaited(ctrl.copyText(code)),
                      onQuoteThinking: widget.onReplyToPassage,
                      onApproveToolOnce: (callId) => unawaited(
                        ctrl.respondToolApproval(callId, 'approve_once'),
                      ),
                      onApproveToolChat: (callId) => unawaited(
                        ctrl.respondToolApproval(callId, 'approve_for_thread'),
                      ),
                      onDenyTool: (callId) =>
                          unawaited(ctrl.respondToolApproval(callId, 'deny')),
                      onStopTool: (callId) =>
                          unawaited(ctrl.respondToolApproval(callId, 'stop')),
                      onRewindCheckpoint: (cpId) =>
                          unawaited(ctrl.rewindCheckpoint(cpId)),
                    ),
                  ),
                ),
              );
            }

            final entry = entries[index];
            final TurnGroup? turnGroup;
            final EngineNode node;
            final int nodeIndex;
            switch (entry) {
              case SingleNodeFeedEntry():
                turnGroup = null;
                node = entry.node;
                nodeIndex = entry.nodeIndex;
              case AssistantTurnFeedEntry(:final group):
                turnGroup = group;
                node = group.anchorNode;
                nodeIndex = group.anchorIndex;
            }
            final asked = askUserQuestionOf(visibleNodes, nodeIndex);
            if (asked != null) {
              final open =
                  nodeIndex + 1 == visibleNodes.length && !ctrl.isStreaming;
              return _ReadingColumn(
                child: AskUserCard(
                  question: asked,
                  onAnswer: open
                      ? (option) => unawaited(ctrl.submitPassage(option))
                      : null,
                ),
              );
            }
            if (isToolStepNode(node) && turnGroup != null) {
              return _ReadingColumn(
                child: RepaintBoundary(
                  child: UnifiedThinkingToolDrawer(
                    steps: turnGroup.steps,
                    totalDurationMs: turnGroup.totalDurationMs,
                    hasSignature: turnGroup.hasSignature,
                    renderMath: ctrl.uiPrefs.renderMathFormulas,
                    foldCodeBlocks: ctrl.uiPrefs.autoCollapseCodeBlocks,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onCopyCode: (code) => unawaited(ctrl.copyText(code)),
                    onQuoteThinking: widget.onReplyToPassage,
                    onRewindCheckpoint: (cpId) =>
                        unawaited(ctrl.rewindCheckpoint(cpId)),
                    onOpenLink: (url) => unawaited(ctrl.openWebLink(url)),
                    onOpenAttachment: ctrl.openSentAttachment,
                    attachmentPathResolver: ctrl.sentAttachmentPath,
                  ),
                ),
              );
            }
            if (node.role == 'compaction_summary') {
              return _ReadingColumn(
                child: RepaintBoundary(
                  child: _CompactionSummaryCard(node: node, ctrl: ctrl),
                ),
              );
            }

            if (node.role == 'user' && (node.usageMeta?.goalCheck ?? false)) {
              return const _ReadingColumn(child: _GoalCheckNote());
            }
            if (node.role == 'user' &&
                (node.usageMeta?.bgTaskWakeup ?? false)) {
              return const _ReadingColumn(child: _BackgroundTaskWakeupNote());
            }
            final branchInfo = ctrl.branchInfoFor(node);
            final isLast = index + 1 == itemCount;
            final isPinnedStart = ctrl.pinnedContextNodeId == node.id;
            final nodeSources = node.role == 'assistant'
                ? ctrl.groundingFor(node.id)
                : const <EngineGroundingSource>[];
            final matchesReveal = entry is AssistantTurnFeedEntry
                ? node.id == _revealNodeId ||
                      entry.group.steps.any(
                        (s) => switch (s) {
                          ThoughtTimelineStep(:final id) => id == _revealNodeId,
                          ToolTimelineStep(:final entry) =>
                            entry.id == _revealNodeId,
                        },
                      )
                : node.id == _revealNodeId;
            return _ReadingColumn(
              key: matchesReveal ? _revealKey : null,
              child: RepaintBoundary(
                key: ValueKey<String>(node.id),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (isPinnedStart)
                      _PinnedContextBanner(
                        onClear: () =>
                            unawaited(ctrl.toggleContextStartPin(node.id)),
                      ),
                    _PassageItem(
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
                      showBottomDivider: !isLast && node.role == 'assistant',
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      showActionsAtRest:
                          // No hover on touch: the newest turns show their actions.
                          isTouchPlatform && index + 2 >= itemCount,
                      onCopy: () => unawaited(ctrl.copyText(node.content)),
                      onCopyPlain: node.content.trim().isEmpty
                          ? null
                          : () => unawaited(
                              ctrl.copyText(markdownToPlainText(node.content)),
                            ),
                      onBranchNewChat: !ctrl.isStreaming
                          ? () => unawaited(ctrl.branchIntoNewChat(node.id))
                          : null,
                      onSaveAsSkill:
                          node.role == 'assistant' &&
                              node.content.trim().isNotEmpty
                          ? () => unawaited(ctrl.saveReplyAsSkill(node))
                          : null,
                      onCopyCode: (code) => unawaited(ctrl.copyText(code)),
                      onSaveCode: (code, language) => ctrl.saveCodeBlock(
                        code,
                        language,
                        saveTitle: l10n.t(L10nKey.chatCodeSave),
                      ),
                      onReply: () => widget.onReplyToPassage(node.content),
                      onQuoteThinking: widget.onReplyToPassage,
                      onToggleContextPin: !ctrl.isStreaming
                          ? () => unawaited(ctrl.toggleContextStartPin(node.id))
                          : null,
                      isPinnedReply: ctrl.isNodePinned(node.id),
                      onTogglePinReply: () =>
                          unawaited(ctrl.togglePinNode(node.id)),
                      onInspectTurnDetails: () => ctrl.openTurnDetails(node),
                      onTranslate:
                          !ctrl.isStreaming && node.content.trim().isNotEmpty
                          ? () => unawaited(ctrl.translateMessage(node))
                          : null,
                      sources: nodeSources,
                      onOpenLink: (url) => unawaited(ctrl.openWebLink(url)),
                      turnGroup: turnGroup,
                      onRewindCheckpoint: (cpId) =>
                          unawaited(ctrl.rewindCheckpoint(cpId)),
                      isSpeaking: ctrl.speakingNodeId == node.id,
                      onSpeak: node.role == 'assistant'
                          ? () => unawaited(
                              ctrl.speakAssistantMessage(node.id, node.content),
                            )
                          : null,
                      onEditResend: node.role == 'user' && !ctrl.isStreaming
                          ? (edited) =>
                                ctrl.editUserMessageAndResend(node.id, edited)
                          : null,
                      onEditReply: node.role == 'assistant' && !ctrl.isStreaming
                          ? (edited) =>
                                ctrl.editReplyAsNewVersion(node.id, edited)
                          : null,
                      isExcluded: ctrl.isExcluded(node.id),
                      onToggleExcluded: !ctrl.isStreaming
                          ? () => unawaited(ctrl.toggleNodeExcluded(node.id))
                          : null,
                      onRegenerate: !ctrl.isStreaming
                          ? () => unawaited(
                              node.role == 'assistant'
                                  ? ctrl.regenerateFromAssistantNode(node)
                                  : ctrl.regenerateFromUserNode(node),
                            )
                          : null,
                      onContinue:
                          !ctrl.isStreaming &&
                              node.role == 'assistant' &&
                              node.isIncomplete
                          ? () => unawaited(ctrl.continueTurn(node))
                          : null,
                      onDelete: !ctrl.isStreaming
                          ? () => unawaited(ctrl.deleteMessageNode(node.id))
                          : null,
                      onBranchDelta: branchInfo != null
                          ? (delta) {
                              ctrl.selectSiblingBranch(
                                branchInfo.parentKey,
                                delta,
                              );
                              // Smooth programmatic glide when switching sibling branch (DESIGN §6).
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (!mounted || !_scrollController.hasClients) {
                                  return;
                                }
                                final pos = _scrollController.position;
                                if (pos.pixels > pos.maxScrollExtent) {
                                  _jumpToLatest();
                                }
                              });
                            }
                          : null,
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

  Widget _buildSearchResults(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return CustomScrollView(
      controller: _scrollController,
      // Pre-lay out upcoming Markdown cards offscreen so fast wheel scrolling never stalls.
      scrollCacheExtent: const ScrollCacheExtent.pixels(640),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s12)),
        SliverList.builder(
          itemCount: ctrl.searchHits.length,
          itemBuilder: (context, index) {
            final hit = ctrl.searchHits[index];
            final roleLabel = hit.role == 'assistant'
                ? l10n.t(L10nKey.shellRoleAssistant)
                : l10n.t(L10nKey.shellRoleUser);
            return _ReadingColumn(
              child: Padding(
                padding: const EdgeInsetsDirectional.only(
                  bottom: BistreSpacing.s8,
                ),
                child: PressFeedback(
                  pressScale: kRowPressScale,
                  hoverScale: 1,
                  child: PressableArea(
                    label: '$roleLabel: ${hit.snippet}',
                    onPressed: () => widget.onSelectSearchHit(hit),
                    child: FolioSurface(
                      tone: FolioTone.elevated,
                      boxShadow: theme.cardShadow,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              BistreIcon(
                                BistreUiIcon.search,
                                size: 13,
                                color: theme.accentBrass,
                              ),
                              const SizedBox(width: 6),
                              InkText(
                                roleLabel,
                                role: InkTextRole.captionMeta,
                                color: theme.accentBrass,
                              ),
                            ],
                          ),
                          const SizedBox(height: BistreSpacing.s4),
                          InkText(hit.snippet, role: InkTextRole.bodyCompact),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildWelcomeDesk(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final isPhone = isPhoneWidth(context);
    // Quiet empty chat: one rubric-marked line resting gently above the centered composer.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        controller: _scrollController,
        padding: EdgeInsetsDirectional.fromSTEB(
          0,
          isPhone ? BistreSpacing.s16 : BistreSpacing.s24,
          0,
          BistreSpacing.s16,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: (constraints.maxHeight - BistreSpacing.s32).clamp(
              0.0,
              double.infinity,
            ),
          ),
          child: Align(
            alignment: AlignmentDirectional.bottomCenter,
            child: _ReadingColumn(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DecoratedBox(
                    decoration: rubricMark(theme),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        BistreSpacing.s12,
                        BistreSpacing.s4,
                        BistreSpacing.s8,
                        BistreSpacing.s4,
                      ),
                      child: InkText(
                        l10n.t(L10nKey.chatEmptyIntro),
                        role: InkTextRole.titleMedium,
                      ),
                    ),
                  ),
                  if (!ctrl.hasConfiguredProvider) ...[
                    const SizedBox(height: BistreSpacing.s16),
                    _ProviderSetupBanner(
                      onOpenProviders: () =>
                          ctrl.openSettings(SettingsTab.providers),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
