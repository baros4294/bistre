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
    _cursor = _cursorFor(proj.rows);
    _lastThreadId = controller.activeThread?.id;
    controller.stores.feedUpdates.addListener(_onControllerUpdated);
    controller.revealRequest.addListener(_onRevealRequested);
    scrollController.addListener(_onScrollPositionChanged);
    if (proj.rows.isNotEmpty) {
      _anchorAtBottom();
    } else if (_lastThreadId != null) {
      _pendingBottomAnchor = true;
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

  bool _autoFollow = true,
      _pendingAppendFollow = false,
      _programmaticScroll = false,
      _jumpingToLatest = false,
      _pendingBottomAnchor = false,
      _anchoringThread = false,
      _wasStreaming = false,
      _suppressNextAppendReveal = false;

  Timer? _wheelIdleTimer;
  double? _lastViewport, _lastMaxExtent;
  late FeedRowCursor _cursor;
  String? _lastThreadId, _appendedRowKey;

  @visibleForTesting
  double? get debugLastViewport => _lastViewport;

  @visibleForTesting
  double? get debugLastMaxExtent => _lastMaxExtent;

  GlobalKey _revealKey = GlobalKey();
  String? _revealNodeId;
  bool _revealCompare = false;
  int _revealSeq = 0;
  int _lastBranchDelta = 0;

  GlobalKey get revealKey => _revealKey;
  String? get revealNodeId => _revealNodeId;
  bool get revealCompare => _revealCompare;
  int get revealSeq => _revealSeq;
  String? get appendedRowKey => _appendedRowKey;
  int get lastBranchDelta => _lastBranchDelta;

  EngineRenderProjection get matchingProjection {
    final tid = controller.activeThread?.id;
    final proj = controller.renderProjection;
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
    _programmaticScroll = true;
    try {
      scrollController.jumpTo(offset);
    } finally {
      _programmaticScroll = false;
    }
  }

  void _interruptAutoFollow() =>
      _autoFollow = _pendingAppendFollow = _jumpingToLatest =
          _programmaticScroll = _pendingBottomAnchor = _anchoringThread = false;

  void onScrollFrame(void Function(ScrollPosition pos) fn) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_isMounted() && scrollController.hasClients)
          fn(scrollController.position);
      });

  bool _shouldAnchorToBottom(ScrollMetrics oldPos, ScrollMetrics newPos) =>
      shouldAnchorFeedToBottom(
        autoFollow: _autoFollow,
        jumpingToLatest: _jumpingToLatest,
        anchorOnGrowth:
            _pendingAppendFollow ||
            _anchoringThread ||
            (controller.isStreaming && controller.uiPrefs.followWhileStreaming),
        oldViewport: oldPos.viewportDimension,
        newViewport: newPos.viewportDimension,
        oldMaxExtent: oldPos.maxScrollExtent,
        newMaxExtent: newPos.maxScrollExtent,
      );

  void _anchorAtBottom([int attempts = 3]) {
    _anchoringThread = true;
    onScrollFrame((pos) {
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

  void _handleThreadChanged(String? threadId, List<EngineRenderRow> rows) {
    _lastThreadId = threadId;
    _appendedRowKey = null;
    _lastBranchDelta = 0;
    _cursor = _cursorFor(rows);
    _autoFollow = true;
    _pendingAppendFollow = completionNotice.value = false;
    navRailCooldown.reset();
    _codeWrapOverrides.clear();
    if (threadId != null && rows.isNotEmpty) {
      _pendingBottomAnchor = false;
      _anchorAtBottom();
    } else {
      hasScrolledTop.value = false;
      _pendingBottomAnchor = threadId != null;
    }
  }

  void _preservePrependAnchor() {
    _autoFollow = _pendingAppendFollow = _pendingBottomAnchor =
        _anchoringThread = false;
    if (!scrollController.hasClients) return;
    final pos0 = scrollController.position;
    final prevMax = pos0.maxScrollExtent, prevPixels = pos0.pixels;
    onScrollFrame((pos) {
      final delta = pos.maxScrollExtent - prevMax;
      if (delta <= 0) return;
      final maxAfterFirst = pos.maxScrollExtent;
      _jumpProgrammatically((prevPixels + delta).clamp(0.0, maxAfterFirst));
      onScrollFrame((pos2) {
        final residual = pos2.maxScrollExtent - maxAfterFirst;
        if (residual.abs() > 1.0) {
          _jumpProgrammatically(
            (pos2.pixels + residual).clamp(0.0, pos2.maxScrollExtent),
          );
        }
      });
    });
  }

  void _onControllerUpdated() {
    final threadId = controller.activeThread?.id;
    final rows = matchingProjection.rows;
    final streaming = controller.isStreaming;
    if (_wasStreaming != streaming) {
      completionNotice.value = !streaming;
      _suppressNextAppendReveal = _wasStreaming && !streaming;
    }
    _wasStreaming = streaming;

    if (threadId != _lastThreadId) {
      _suppressNextAppendReveal = false;
      _handleThreadChanged(threadId, rows);
      return;
    }
    final nextCursor = _cursorFor(rows);
    if (_pendingBottomAnchor &&
        threadId != null &&
        (nextCursor.count > 0 || streaming)) {
      _pendingBottomAnchor = false;
      _cursor = nextCursor;
      if (_autoFollow) _anchorAtBottom();
      return;
    }
    final change = classifyFeedRowChange(_cursor, nextCursor);
    _cursor = nextCursor;
    switch (change) {
      case FeedRowChangeKind.prepended:
        _preservePrependAnchor();
      case FeedRowChangeKind.appended:
        if (_suppressNextAppendReveal) {
          _suppressNextAppendReveal = false;
          _appendedRowKey = null;
        } else {
          _appendedRowKey = nextCursor.tailKey;
        }
        if (_autoFollow) _pendingAppendFollow = true;
      case FeedRowChangeKind.unchanged:
        break;
    }
  }

  void _onScrollPositionChanged() {
    if (!scrollController.hasClients) return;
    final pos = scrollController.position;
    hasScrolledTop.value = pos.pixels > 1.0;
    if (_programmaticScroll && !showJumpToLatest.value) return;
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
    _lastViewport = m.viewportDimension;
    _lastMaxExtent = m.maxScrollExtent;
    hasScrolledTop.value = m.pixels > 1.0;
    if (!_programmaticScroll || !_autoFollow) {
      showJumpToLatest.value =
          m.maxScrollExtent - m.pixels > kFeedJumpToLatestThreshold;
    }
    if (_pendingAppendFollow && m.maxScrollExtent - m.pixels <= 0.5) {
      _pendingAppendFollow = false;
    }
    return false;
  }

  bool _nearBottom() =>
      scrollController.hasClients &&
      scrollController.position.maxScrollExtent -
              scrollController.position.pixels <
          kFeedNearBottomThreshold;

  void handlePointerDown(PointerDownEvent _) {
    if (_jumpingToLatest) _interruptAutoFollow();
  }

  void handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy.abs() < 0.1) return;
    navRailCooldown.bump();
    controller.liveTurn.setUserScrolling(true);
    _wheelIdleTimer?.cancel();
    _wheelIdleTimer = Timer(const Duration(milliseconds: 180), () {
      _wheelIdleTimer = null;
      if (!_isMounted()) return;
      controller.liveTurn.setUserScrolling(false);
      if (dy > 0.5 && _nearBottom()) _autoFollow = true;
    });
    if (dy < -0.5 || _jumpingToLatest) {
      _interruptAutoFollow();
    } else if (dy > 0.5 && _nearBottom()) {
      _autoFollow = true;
    }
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
      if (dir == ScrollDirection.forward || _jumpingToLatest)
        _interruptAutoFollow();
    } else {
      controller.liveTurn.setUserScrolling(false);
      if (_nearBottom()) _autoFollow = true;
    }
    return false;
  }

  bool _handleScrollUpdate(ScrollUpdateNotification n) {
    if (n.depth != 0) return false;
    final delta = n.scrollDelta ?? 0.0;
    if (n.dragDetails != null) {
      navRailCooldown.bump();
      controller.liveTurn.setUserScrolling(true);
      if (delta < -0.5 || _jumpingToLatest) _interruptAutoFollow();
      return false;
    }
    if (_programmaticScroll) return false;
    if (delta < -0.5 && n.metrics.maxScrollExtent - n.metrics.pixels >= 0.5) {
      _interruptAutoFollow();
    }
    if (delta.abs() > 0) navRailCooldown.bump();
    return false;
  }

  void _animateOrJump(double target, {VoidCallback? onComplete}) {
    final dur = _panelDuration();
    if (dur == Duration.zero) {
      _jumpProgrammatically(target);
      onComplete?.call();
      return;
    }
    _programmaticScroll = true;
    unawaited(
      scrollController
          .animateTo(target, duration: dur, curve: BistreMotion.easeOut)
          .whenComplete(() {
            _programmaticScroll = false;
            onComplete?.call();
          }),
    );
  }

  void jumpToLatest() {
    showJumpToLatest.value = false;
    if (!scrollController.hasClients) {
      _autoFollow = true;
      return;
    }
    final target = scrollController.position.maxScrollExtent;
    _jumpingToLatest = true;
    _animateOrJump(
      target,
      onComplete: () {
        if (!_isMounted() || !_jumpingToLatest) return;
        _jumpingToLatest = false;
        if (!scrollController.hasClients) {
          _autoFollow = true;
          return;
        }
        final pos = scrollController.position;
        if (pos.userScrollDirection != ScrollDirection.idle ||
            (pos.pixels - target).abs() >= 2.0) {
          return;
        }
        _autoFollow = true;
        if (pos.pixels < pos.maxScrollExtent) {
          _jumpProgrammatically(pos.maxScrollExtent);
        }
      },
    );
  }

  void scrollToOffset(double target, {bool? autoFollow}) {
    if (autoFollow != null) _autoFollow = autoFollow;
    if (!scrollController.hasClients) return;
    _animateOrJump(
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
    _autoFollow = false;
    _revealIndex(rowIdx, 6);
  }

  void _revealIndex(int rowIndex, int attempts) => onScrollFrame((pos) {
    final target = _revealKey.currentContext;
    if (target != null) {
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
    if (attempts > 1) _revealIndex(rowIndex, attempts - 1);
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

  void _clampIfPastBottom() => onScrollFrame((pos) {
    if (pos.pixels > pos.maxScrollExtent) jumpToLatest();
  });

  void selectBranchAndClamp(String parentKey, int delta) {
    _lastBranchDelta = delta.sign;
    controller.selectSiblingBranch(parentKey, delta);
    _clampIfPastBottom();
  }

  void selectBranchIndexAndClamp(String parentKey, int index) {
    final cur = controller.threadStore.branchPagerForParent(parentKey)?.index;
    _lastBranchDelta = cur == null ? 0 : (index - cur).sign;
    controller.selectSiblingBranchIndex(parentKey, index);
    _clampIfPastBottom();
  }
}
