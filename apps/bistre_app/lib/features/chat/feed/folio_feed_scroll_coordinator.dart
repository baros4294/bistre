import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/code_wrap_scope.dart';
import 'anchored_feed_viewport.dart';
import 'folio_feed_nav_rail.dart';
import 'folio_feed_scroll_state.dart';

export 'folio_feed_scroll_state.dart' show kFeedBottomOverlaySlot;

/// Manages scroll anchoring, streaming auto-follow, history-prepend delta
/// preservation, reveal-node scrolling, and navigation jumps for `FolioMessageFeed`.
class FolioFeedScrollCoordinator {
  FolioFeedScrollCoordinator({
    required this.controller,
    required CodeWrapOverrides codeWrapOverrides,
    required bool Function() isMounted,
    required Duration Function() panelDuration,
    required VoidCallback onRevealTargetChanged,
  }) : _codeWrapOverrides = codeWrapOverrides,
       _isMounted = isMounted,
       _panelDuration = panelDuration,
       _onRevealTargetChanged = onRevealTargetChanged,
       navRailCooldown = FolioNavRailCooldown(
         controller: controller,
         isMounted: isMounted,
       ) {
    final proj = matchingProjection;
    _state = FeedScrollSnapshot.initial(
      threadId: controller.activeThread?.id,
      isStreaming: controller.isStreaming,
      cursor: _cursorFor(proj.rows),
    );
    controller.stores.feedUpdates.addListener(_onControllerUpdated);
    controller.revealRequest.addListener(_onRevealRequested);
    scrollController.addListener(_onScrollPositionChanged);
    if (_state.mode case AnchoringToBottom(waitingForRows: false)) {
      _anchorAtBottom(_state.epoch);
    }
  }

  final FolioController controller;
  final CodeWrapOverrides _codeWrapOverrides;
  final bool Function() _isMounted;
  final Duration Function() _panelDuration;
  final VoidCallback _onRevealTargetChanged;

  final FolioNavRailCooldown navRailCooldown;
  late final ScrollController scrollController = AnchoredFeedScrollController(
    shouldAnchorToBottom: _shouldAnchorToBottom,
  );
  final ValueNotifier<bool> showJumpToLatest = ValueNotifier<bool>(false);
  final ValueNotifier<bool> completionNotice = ValueNotifier<bool>(false);
  final ValueNotifier<bool> hasScrolledTop = ValueNotifier<bool>(false);

  late FeedScrollSnapshot _state;
  Timer? _wheelIdleTimer;
  String? _appendedRowKey;

  GlobalKey _revealKey = GlobalKey();
  String? _revealNodeId;
  bool _revealCompare = false;
  int _revealSeq = 0;

  @visibleForTesting
  FeedScrollSnapshot get state => _state;

  GlobalKey get revealKey => _revealKey;
  String? get revealNodeId => _revealNodeId;
  bool get revealCompare => _revealCompare;
  int get revealSeq => _revealSeq;
  String? get appendedRowKey => _appendedRowKey;

  EngineRenderProjection get matchingProjection {
    final tid = controller.activeThread?.id;
    final proj = controller.threadStore.renderProjection;
    return tid != null && proj.threadId == tid
        ? proj
        : EngineRenderProjection.empty;
  }

  FeedRowCursor _cursorFor(List<EngineRenderRow> rows) =>
      FeedRowCursor(rows.length, rows.firstOrNull?.key, rows.lastOrNull?.key);

  void dispose() {
    _wheelIdleTimer?.cancel();
    navRailCooldown.dispose();
    controller.liveTurn.setUserScrolling(false);
    controller.stores.feedUpdates.removeListener(_onControllerUpdated);
    controller.revealRequest.removeListener(_onRevealRequested);
    scrollController.removeListener(_onScrollPositionChanged);
    scrollController.dispose();
    showJumpToLatest.dispose();
    completionNotice.dispose();
    hasScrolledTop.dispose();
  }

  void _jumpProgrammatically(double offset) {
    final token = _state.epoch;
    final prev = _state.isProgrammaticScroll;
    _state = _state.withProgrammaticScroll(true);
    try {
      scrollController.jumpTo(offset);
    } finally {
      if (_state.epoch == token) {
        _state = _state.withProgrammaticScroll(prev);
      }
    }
  }

  void _interruptToIdle() {
    _state = _state.onUserInterrupted();
  }

  void onScrollFrame(int epoch, void Function(ScrollPosition pos) fn) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_state.epoch == epoch &&
            _isMounted() &&
            scrollController.hasClients) {
          fn(scrollController.position);
        }
      });

  bool _shouldAnchorToBottom(ScrollMetrics oldPos, ScrollMetrics newPos) =>
      shouldAnchorFeedToBottom(
        mode: _state.mode,
        isStreaming: controller.isStreaming,
        followWhileStreaming: controller.uiPrefs.followWhileStreaming,
        oldViewport: oldPos.viewportDimension,
        newViewport: newPos.viewportDimension,
        oldMaxExtent: oldPos.maxScrollExtent,
        newMaxExtent: newPos.maxScrollExtent,
      );

  void _anchorAtBottom(int epoch, [int attempts = 3]) {
    onScrollFrame(epoch, (pos) {
      if (_state.mode is! AnchoringToBottom) return;
      _jumpProgrammatically(pos.maxScrollExtent);
      if (attempts > 1) {
        _anchorAtBottom(epoch, attempts - 1);
      } else if (_state.epoch == epoch) {
        _state = _state.onAnchorSettled();
      }
    });
  }

  void _preservePrependAnchor(int epoch) {
    if (!scrollController.hasClients) {
      _state = _state.onPrependSettled();
      return;
    }
    final pos0 = scrollController.position;
    final prevMax = pos0.maxScrollExtent;
    final prevPixels = pos0.pixels;
    onScrollFrame(epoch, (pos) {
      final delta = pos.maxScrollExtent - prevMax;
      if (delta <= 0) {
        _state = _state.onPrependSettled();
        return;
      }
      final maxAfterFirst = pos.maxScrollExtent;
      _jumpProgrammatically((prevPixels + delta).clamp(0.0, maxAfterFirst));
      onScrollFrame(epoch, (pos2) {
        final residual = pos2.maxScrollExtent - maxAfterFirst;
        if (residual.abs() > 1.0) {
          _jumpProgrammatically(
            (pos2.pixels + residual).clamp(0.0, pos2.maxScrollExtent),
          );
        }
        if (_state.epoch == epoch) {
          _state = _state.onPrependSettled();
        }
      });
    });
  }

  void _onControllerUpdated() {
    final threadId = controller.activeThread?.id;
    final rows = matchingProjection.rows;
    final nextCursor = _cursorFor(rows);
    final update = _state.onControllerUpdate(
      threadId: threadId,
      nextCursor: nextCursor,
      isStreaming: controller.isStreaming,
    );
    _state = update.snapshot;

    switch (update.completionNotice) {
      case CompletionNoticeEffect.announce:
        completionNotice.value = true;
      case CompletionNoticeEffect.clear:
        completionNotice.value = false;
      case CompletionNoticeEffect.unchanged:
        break;
    }

    if (update.threadChanged) {
      navRailCooldown.reset();
      _codeWrapOverrides.clear();
      if (threadId == null || nextCursor.count == 0) {
        hasScrolledTop.value = false;
      }
    }

    switch (update.appendedRow) {
      case AppendedRowEffect.clear:
        _appendedRowKey = null;
      case AppendedRowEffect.setTailKey:
        _appendedRowKey = nextCursor.tailKey;
      case AppendedRowEffect.unchanged:
        break;
    }

    switch (update.scrollEffect) {
      case FeedScrollEffect.anchorAtBottom:
        _anchorAtBottom(_state.epoch);
      case FeedScrollEffect.preservePrepend:
        _preservePrependAnchor(_state.epoch);
      case FeedScrollEffect.none:
        break;
    }
  }

  void _onScrollPositionChanged() {
    if (!scrollController.hasClients) return;
    final pos = scrollController.position;
    hasScrolledTop.value = pos.pixels > 1.0;
    if (_state.isProgrammaticScroll && !showJumpToLatest.value) return;
    showJumpToLatest.value =
        pos.maxScrollExtent - pos.pixels > kFeedJumpToLatestThreshold;
  }

  /// Tracks vertical depth-0 viewport and content extents while ignoring nested
  /// horizontal scrollers.
  bool handleMetrics(ScrollMetricsNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final m = notification.metrics;
    hasScrolledTop.value = m.pixels > 1.0;
    if (!_state.isProgrammaticScroll || !_state.mode.autoFollow) {
      showJumpToLatest.value =
          m.maxScrollExtent - m.pixels > kFeedJumpToLatestThreshold;
    }
    if (m.maxScrollExtent - m.pixels <= 0.5) {
      _state = _state.onMetricsAtBottom();
    }
    return false;
  }

  bool _nearBottom() =>
      scrollController.hasClients &&
      scrollController.position.maxScrollExtent -
              scrollController.position.pixels <
          kFeedNearBottomThreshold;

  void handlePointerDown(PointerDownEvent _) {
    if (_state.mode is JumpingToLatest) _interruptToIdle();
  }

  void handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy.abs() < 0.1) return;
    navRailCooldown.bump();
    controller.liveTurn.setUserScrolling(true);
    if (dy < -0.5 || _state.mode is JumpingToLatest) {
      _interruptToIdle();
    } else if (dy > 0.5 && _nearBottom()) {
      _state = _state.onUserReachedBottom();
    }
    final wheelEpoch = _state.epoch;
    _wheelIdleTimer?.cancel();
    _wheelIdleTimer = Timer(const Duration(milliseconds: 180), () {
      _wheelIdleTimer = null;
      if (!_isMounted()) return;
      controller.liveTurn.setUserScrolling(false);
      if (_state.epoch == wheelEpoch && dy > 0.5 && _nearBottom()) {
        _state = _state.onUserReachedBottom();
      }
    });
  }

  bool handleScrollNotification(ScrollNotification notification) =>
      switch (notification) {
        ScrollUpdateNotification() => _handleScrollUpdate(notification),
        UserScrollNotification() => _handleUserScroll(notification),
        _ => false,
      };

  bool _handleUserScroll(UserScrollNotification n) {
    if (n.depth != 0) return false;
    final dir = n.direction;
    if (dir != ScrollDirection.idle) {
      navRailCooldown.bump();
      controller.liveTurn.setUserScrolling(true);
      if (dir == ScrollDirection.forward || _state.mode is JumpingToLatest) {
        _interruptToIdle();
      }
    } else {
      controller.liveTurn.setUserScrolling(false);
      if (_nearBottom()) _state = _state.onUserReachedBottom();
    }
    return false;
  }

  bool _handleScrollUpdate(ScrollUpdateNotification n) {
    if (n.depth != 0) return false;
    final delta = n.scrollDelta ?? 0.0;
    if (n.dragDetails != null) {
      navRailCooldown.bump();
      controller.liveTurn.setUserScrolling(true);
      if (delta < -0.5 || _state.mode.isActiveProgrammaticChain) {
        _interruptToIdle();
      }
      return false;
    }
    if (_state.isProgrammaticScroll) return false;
    if (delta < -0.5 && n.metrics.maxScrollExtent - n.metrics.pixels >= 0.5) {
      _interruptToIdle();
    }
    if (delta.abs() > 0) navRailCooldown.bump();
    return false;
  }

  void _animateOrJump(int epoch, double target, {VoidCallback? onComplete}) {
    final dur = _panelDuration();
    if (dur == Duration.zero) {
      _jumpProgrammatically(target);
      if (_state.epoch == epoch) onComplete?.call();
      return;
    }
    _state = _state.withProgrammaticScroll(true);
    unawaited(
      scrollController
          .animateTo(target, duration: dur, curve: BistreMotion.easeOut)
          .whenComplete(() {
            if (_state.epoch != epoch) return;
            _state = _state.withProgrammaticScroll(false);
            onComplete?.call();
          }),
    );
  }

  void jumpToLatest() {
    showJumpToLatest.value = false;
    if (!scrollController.hasClients) {
      _state = _state.onJumpToLatestImmediate();
      return;
    }
    final target = scrollController.position.maxScrollExtent;
    _state = _state.onJumpToLatestStarted();
    final epoch = _state.epoch;
    _animateOrJump(
      epoch,
      target,
      onComplete: () {
        if (!_isMounted() ||
            _state.epoch != epoch ||
            _state.mode is! JumpingToLatest) {
          return;
        }
        if (!scrollController.hasClients) {
          _state = _state.onJumpToLatestCompleted();
          return;
        }
        final pos = scrollController.position;
        if (pos.userScrollDirection != ScrollDirection.idle ||
            (pos.pixels - target).abs() >= 2.0) {
          _interruptToIdle();
          return;
        }
        _state = _state.onJumpToLatestCompleted();
        if (pos.pixels < pos.maxScrollExtent) {
          _jumpProgrammatically(pos.maxScrollExtent);
        }
      },
    );
  }

  void scrollToOffset(double target, {bool? autoFollow}) {
    _state = _state.onScrollToOffset(autoFollow: autoFollow);
    if (!scrollController.hasClients) return;
    _animateOrJump(
      _state.epoch,
      target.clamp(0.0, scrollController.position.maxScrollExtent),
    );
  }

  void _onRevealRequested() {
    final raw = controller.revealRequest.value;
    if (raw == null) return;
    const prefix = BranchCompareController.compareRevealPrefix;
    final isCompare = raw.startsWith(prefix);
    final nodeId = isCompare ? raw.substring(prefix.length) : raw;
    final rowIdx = matchingProjection.rows.indexWhere(
      (r) => r.matchesNodeId(nodeId),
    );
    if (rowIdx < 0) return;
    final changed = _revealNodeId != nodeId || _revealCompare != isCompare;
    if (changed) {
      _revealKey = GlobalKey();
      _revealNodeId = nodeId;
      _revealCompare = isCompare;
    }
    if (!isCompare) _revealSeq++;
    if (changed || !isCompare) _onRevealTargetChanged();
    _state = _state.onRevealStarted(rowIndex: rowIdx, compare: isCompare);
    _revealIndex(_state.epoch, rowIdx, 6);
  }

  void _revealIndex(int epoch, int rowIndex, int attempts) =>
      onScrollFrame(epoch, (pos) {
        if (_state.mode is! RevealingTarget) return;
        final target = _revealKey.currentContext;
        if (target != null) {
          _state = _state.onRevealSettled();
          if (_revealCompare) {
            _revealCompareTarget(target, pos);
          } else {
            unawaited(
              Scrollable.ensureVisible(
                target,
                alignment: 0.12,
                duration: _panelDuration(),
                curve: BistreMotion.easeOut,
              ),
            );
          }
          return;
        }
        _jumpProgrammatically(
          estimateRowScrollOffset(
            rowIndex,
            matchingProjection.rows.length,
            pos.maxScrollExtent,
          ),
        );
        if (attempts > 1) {
          _revealIndex(epoch, rowIndex, attempts - 1);
        } else if (_state.epoch == epoch) {
          _state = _state.onRevealSettled();
        }
      });

  void _revealCompareTarget(BuildContext target, ScrollPosition pos) {
    final ro = target.findRenderObject();
    if (ro == null || !ro.attached) return;
    final viewport = RenderAbstractViewport.maybeOf(ro);
    if (viewport == null) {
      unawaited(Scrollable.ensureVisible(target));
      return;
    }
    final desired = computeCompareRevealOffset(
      viewport.getOffsetToReveal(ro, 0.0).offset,
      viewport.getOffsetToReveal(ro, 1.0).offset,
      pos.pixels,
      pos.maxScrollExtent,
    );
    if (desired != null) scrollToOffset(desired);
  }

  void _clampIfPastBottom() {
    final epoch = _state.epoch;
    onScrollFrame(epoch, (pos) {
      if (pos.pixels > pos.maxScrollExtent) jumpToLatest();
    });
  }

  void selectBranchAndClamp(String parentKey, int delta) {
    controller.branchCompareController.selectSiblingBranch(parentKey, delta);
    _clampIfPastBottom();
  }

  void selectBranchIndexAndClamp(String parentKey, int index) {
    controller.branchCompareController.selectSiblingBranchIndex(
      parentKey,
      index,
    );
    _clampIfPastBottom();
  }
}
