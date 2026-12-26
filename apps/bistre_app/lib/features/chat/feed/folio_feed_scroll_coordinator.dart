import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/code_wrap_scope.dart';
import 'folio_feed_nav_rail.dart';

/// Height of the cleared bottom slot below feed rows so floating controls and
/// the composer dock never clip expanded cards or timelines.
const double kFeedBottomOverlaySlot = 68.0;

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
    _syncPosition(proj.rows, _liveSize());
    _lastThreadId = controller.activeThread?.id;
    controller.stores.feedUpdates.addListener(_onControllerUpdated);
    controller.liveTurn.addListener(_onLiveTurnGrew);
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
  final ScrollController scrollController = ScrollController();
  final ValueNotifier<bool> showJumpToLatest = ValueNotifier<bool>(false);
  final ValueNotifier<bool> completionNotice = ValueNotifier<bool>(false);

  bool _autoFollow = true;
  bool _liveScrollScheduled = false;
  bool _autoFollowOnlyIfBelowMax = true;
  bool _programmaticScroll = false;
  bool _jumpingToLatest = false;
  bool _pendingBottomAnchor = false;
  bool _anchoringThread = false;
  bool _wasStreaming = false;

  Timer? _wheelIdleTimer;
  double? _lastViewport;
  double? _lastMaxExtent;
  late int _lastRowCount;
  late int _lastStreamLen;
  String? _lastHeadKey;
  String? _lastTailKey;
  String? _lastThreadId;
  String? _appendedRowKey;

  /// The message being revealed carries this key so it can be scrolled into
  /// view once the lazy list has built it.
  GlobalKey _revealKey = GlobalKey();
  String? _revealNodeId;
  bool _revealCompare = false;

  GlobalKey get revealKey => _revealKey;
  String? get revealNodeId => _revealNodeId;
  bool get revealCompare => _revealCompare;
  String? get appendedRowKey => _appendedRowKey;

  EngineRenderProjection get matchingProjection {
    final tid = controller.activeThread?.id;
    final proj = controller.renderProjection;
    return tid != null && proj.threadId == tid
        ? proj
        : EngineRenderProjection.empty;
  }

  void dispose() {
    _wheelIdleTimer?.cancel();
    navRailCooldown.dispose();
    controller.liveTurn.setUserScrolling(false);
    controller.stores.feedUpdates.removeListener(_onControllerUpdated);
    controller.liveTurn.removeListener(_onLiveTurnGrew);
    controller.revealRequest.removeListener(_onRevealRequested);
    scrollController.removeListener(_onScrollPositionChanged);
    scrollController.dispose();
    showJumpToLatest.dispose();
    completionNotice.dispose();
  }

  void _syncPosition(List<EngineRenderRow> rows, int streamLen) {
    _lastRowCount = rows.length;
    _lastHeadKey = rows.firstOrNull?.key;
    _lastTailKey = rows.lastOrNull?.key;
    _lastStreamLen = streamLen;
  }

  void _jumpProgrammatically(double offset) {
    _programmaticScroll = true;
    try {
      scrollController.jumpTo(offset);
    } finally {
      _programmaticScroll = false;
    }
  }

  void _interruptAutoFollow() {
    _autoFollow = false;
    _jumpingToLatest = false;
    _programmaticScroll = false;
    _pendingBottomAnchor = false;
    _anchoringThread = false;
  }

  void onScrollFrame(void Function(ScrollPosition pos) fn) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isMounted() && scrollController.hasClients) {
        fn(scrollController.position);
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
      if (!_isMounted() ||
          !_autoFollow ||
          _jumpingToLatest ||
          !scrollController.hasClients) {
        return;
      }
      final pos = scrollController.position;
      if (!requireBelowMax || pos.maxScrollExtent - pos.pixels > 0.5) {
        _jumpProgrammatically(pos.maxScrollExtent);
      }
    });
  }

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

  int _liveSize() {
    final turn = controller.liveTurn.value;
    var size = (turn?.textLength ?? 0) + (turn?.thinkingLength ?? 0);
    for (final row in controller.toolApprovalController.toolActivities) {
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
    if (!grew ||
        !controller.uiPrefs.followWhileStreaming ||
        !_autoFollow ||
        _jumpingToLatest) {
      return;
    }
    _scheduleAutoFollowJump(onlyIfBelowMax: true);
  }

  void _handleThreadChanged(
    String? threadId,
    List<EngineRenderRow> rows,
    int streamLen,
  ) {
    _lastThreadId = threadId;
    _appendedRowKey = null;
    _syncPosition(rows, streamLen);
    _autoFollow = true;
    completionNotice.value = false;
    navRailCooldown.reset();
    _codeWrapOverrides.clear();
    if (threadId != null && rows.isNotEmpty) {
      _pendingBottomAnchor = false;
      _anchorAtBottom();
    } else {
      _pendingBottomAnchor = threadId != null;
    }
  }

  void _preservePrependAnchor() {
    // Preserve viewport anchor delta when history prepends above the reader.
    _autoFollow = false;
    _pendingBottomAnchor = false;
    _anchoringThread = false;
    if (!scrollController.hasClients) return;
    final pos0 = scrollController.position;
    final prevMax = pos0.maxScrollExtent;
    final prevPixels = pos0.pixels;
    onScrollFrame((pos) {
      final delta = pos.maxScrollExtent - prevMax;
      if (delta > 0) {
        _jumpProgrammatically(
          (prevPixels + delta).clamp(0.0, pos.maxScrollExtent),
        );
      }
    });
  }

  void _onControllerUpdated() {
    final threadId = controller.activeThread?.id;
    final rows = matchingProjection.rows;
    final rowCount = rows.length;
    final headKey = rows.firstOrNull?.key;
    final tailKey = rows.lastOrNull?.key;
    final streamLen = _liveSize();

    final streaming = controller.isStreaming;
    if (_wasStreaming != streaming) completionNotice.value = !streaming;
    _wasStreaming = streaming;

    if (threadId != _lastThreadId) {
      _handleThreadChanged(threadId, rows, streamLen);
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
    if (rowCount > _lastRowCount &&
        tailKey != null &&
        tailKey != _lastTailKey &&
        !prepended) {
      _appendedRowKey = tailKey;
    }
    final grew =
        (rowCount > _lastRowCount && tailKey != _lastTailKey) ||
        (streamLen > _lastStreamLen && controller.uiPrefs.followWhileStreaming);
    _syncPosition(rows, streamLen);
    if (prepended) {
      _preservePrependAnchor();
      return;
    }
    if (grew && _autoFollow) _scheduleAutoFollowJump();
  }

  void _onScrollPositionChanged() {
    if (!scrollController.hasClients) return;
    final pos = scrollController.position;
    showJumpToLatest.value = pos.maxScrollExtent - pos.pixels > 120;
    // Following resumes only when a scroll ends near the bottom (idle, below) or on
    // Jump to latest, never mid-drag, so a slow upward drag is not pulled back down.
  }

  /// A notice or a taller composer shortens the chat from below; a reader at the bottom
  /// stays there, so the last reply's usage line is never hidden under the change.
  bool handleMetrics(ScrollMetricsNotification notification) {
    final m = notification.metrics;
    final shrank =
        _lastViewport != null && m.viewportDimension < _lastViewport!;
    final grew =
        !_programmaticScroll &&
        _lastMaxExtent != null &&
        m.maxScrollExtent > _lastMaxExtent! + 0.5 &&
        (_anchoringThread ||
            (controller.isStreaming &&
                controller.uiPrefs.followWhileStreaming));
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
      scrollController.hasClients &&
      scrollController.position.maxScrollExtent -
              scrollController.position.pixels <
          28;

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

  bool _handleUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    final dir = notification.direction;
    if (dir != ScrollDirection.idle) {
      navRailCooldown.bump();
      controller.liveTurn.setUserScrolling(true);
      if (dir == ScrollDirection.forward || _jumpingToLatest) {
        _interruptAutoFollow();
      }
    } else {
      controller.liveTurn.setUserScrolling(false);
      if (_nearBottom()) _autoFollow = true;
    }
    return false;
  }

  bool _handleScrollUpdate(ScrollUpdateNotification notification) {
    if (notification.depth != 0) return false;
    final delta = notification.scrollDelta ?? 0.0;
    if (notification.dragDetails != null) {
      navRailCooldown.bump();
      controller.liveTurn.setUserScrolling(true);
      if (delta < -0.5 || _jumpingToLatest) _interruptAutoFollow();
      return false;
    }
    if (_programmaticScroll) return false;
    if (delta < -0.5 &&
        notification.metrics.maxScrollExtent - notification.metrics.pixels >=
            2) {
      _interruptAutoFollow();
    }
    if (delta.abs() > 0) navRailCooldown.bump();
    return false;
  }

  void jumpToLatest() {
    showJumpToLatest.value = false;
    if (!scrollController.hasClients) {
      _autoFollow = true;
      return;
    }
    final dur = _panelDuration();
    final target = scrollController.position.maxScrollExtent;
    if (dur == Duration.zero) {
      _autoFollow = true;
      _jumpProgrammatically(target);
      return;
    }
    _jumpingToLatest = true;
    _programmaticScroll = true;
    unawaited(
      scrollController
          .animateTo(target, duration: dur, curve: BistreMotion.easeOut)
          .whenComplete(() {
            _programmaticScroll = false;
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
          }),
    );
  }

  void scrollToOffset(double target, {bool? autoFollow}) {
    if (autoFollow != null) _autoFollow = autoFollow;
    if (!scrollController.hasClients) return;
    final clamped = target.clamp(
      0.0,
      scrollController.position.maxScrollExtent,
    );
    final dur = _panelDuration();
    if (dur == Duration.zero) {
      scrollController.jumpTo(clamped);
    } else {
      unawaited(
        scrollController.animateTo(
          clamped,
          duration: dur,
          curve: BistreMotion.easeOut,
        ),
      );
    }
  }

  void _onRevealRequested() {
    final raw = controller.revealRequest.value;
    if (raw == null) return;
    final isCompare = raw.startsWith(
      BranchCompareController.compareRevealPrefix,
    );
    final nodeId = isCompare
        ? raw.substring(BranchCompareController.compareRevealPrefix.length)
        : raw;
    final rows = matchingProjection.rows;
    final rowIdx = rows.indexWhere((r) => r.matchesNodeId(nodeId));
    if (rowIdx < 0) return;
    if (_revealNodeId != nodeId || _revealCompare != isCompare) {
      _revealKey = GlobalKey();
      _revealNodeId = nodeId;
      _revealCompare = isCompare;
      _onRevealTargetChanged();
    }
    _autoFollow = false;
    _revealIndex(rowIdx, 6);
  }

  /// Jumps near the message by its share of projected rows, then scrolls it into view
  /// once built (avoids overshooting when tool/thinking nodes fold into one row).
  void _revealIndex(int rowIndex, int attempts) => onScrollFrame((pos) {
    final target = _revealKey.currentContext;
    if (target != null) {
      if (_revealCompare) {
        _revealCompareTarget(target, pos);
      } else {
        unawaited(Scrollable.ensureVisible(target, alignment: 0.1));
      }
      return;
    }
    final total = matchingProjection.rows.length;
    final frac = total <= 1 ? 0.0 : (rowIndex / (total - 1)).clamp(0.0, 1.0);
    _jumpProgrammatically(frac * pos.maxScrollExtent);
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
    final top = viewport
        .getOffsetToReveal(ro, 0.0)
        .offset
        .clamp(0.0, pos.maxScrollExtent);
    final bottom =
        (viewport.getOffsetToReveal(ro, 1.0).offset + kFeedBottomOverlaySlot)
            .clamp(0.0, pos.maxScrollExtent);
    final desired = bottom > top
        ? top
        : pos.pixels < bottom
        ? bottom
        : pos.pixels > top
        ? top
        : null;
    if (desired != null) scrollToOffset(desired);
  }

  void _clampIfPastBottom() {
    // Smooth programmatic glide when switching sibling branch (DESIGN §6).
    onScrollFrame((pos) {
      if (pos.pixels > pos.maxScrollExtent) jumpToLatest();
    });
  }

  void selectBranchAndClamp(String parentKey, int delta) {
    controller.selectSiblingBranch(parentKey, delta);
    _clampIfPastBottom();
  }

  void selectBranchIndexAndClamp(String parentKey, int index) {
    controller.selectSiblingBranchIndex(parentKey, index);
    _clampIfPastBottom();
  }
}
