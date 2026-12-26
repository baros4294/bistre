import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../shell/controller/folio_controller.dart';
import '../overlays/message_nav_rail.dart';
import 'folio_feed_scroll_coordinator.dart';

/// Tracks the 5 s inactivity cooldown for `MessageNavRail` in `while_scrolling`
/// mode, pausing while hovered or focused without recreating timers per delta.
class FolioNavRailCooldown {
  FolioNavRailCooldown({
    required FolioController controller,
    required bool Function() isMounted,
  }) : _controller = controller,
       _isMounted = isMounted;

  static const Duration _kScrollCooldown = Duration(seconds: 5);
  static const Duration _kCooldownTick = Duration(milliseconds: 500);

  final FolioController _controller;
  final bool Function() _isMounted;
  final ValueNotifier<bool> scrollActive = ValueNotifier<bool>(false);

  bool _hovering = false;
  bool _focused = false;
  Timer? _hideTimer;
  Duration _remaining = Duration.zero;

  void dispose() {
    cancelTimer();
    scrollActive.dispose();
  }

  void reset() {
    scrollActive.value = false;
    cancelTimer();
  }

  void cancelTimer() {
    _hideTimer?.cancel();
    _hideTimer = null;
    _remaining = Duration.zero;
  }

  /// Shows the nav rail in `while_scrolling` mode and extends its 5 s deadline
  /// in O(1) without cancelling/recreating timers on every scroll delta.
  void bump() {
    if (_controller.messageNavVisibility != 'while_scrolling') return;
    scrollActive.value = true;
    if (_hovering || _focused) {
      cancelTimer();
      return;
    }
    _remaining = _kScrollCooldown;
    _hideTimer ??= Timer.periodic(_kCooldownTick, _onCooldownTick);
  }

  void handleHoverChanged(bool hovering) => _setHeld(hovering: hovering);

  void handleFocusChanged(bool focused) => _setHeld(focused: focused);

  void _onCooldownTick(Timer timer) {
    if (!_isMounted() || _hovering || _focused) {
      cancelTimer();
      return;
    }
    _remaining -= _kCooldownTick;
    if (_remaining <= Duration.zero) {
      cancelTimer();
      scrollActive.value = false;
    }
  }

  void _setHeld({bool? hovering, bool? focused}) {
    if (hovering != null) _hovering = hovering;
    if (focused != null) _focused = focused;
    if (_hovering || _focused) {
      cancelTimer();
    } else if (scrollActive.value) {
      bump();
    }
  }
}

/// Positioned message navigation rail overlay for `FolioMessageFeed`.
class FolioFeedNavRail extends StatelessWidget {
  const FolioFeedNavRail({
    super.key,
    required this.controller,
    required this.coordinator,
    required this.visibleNodes,
  });

  final FolioController controller;
  final FolioFeedScrollCoordinator coordinator;
  final List<EngineNode> visibleNodes;

  void _jumpTop() {
    coordinator.navRailCooldown.bump();
    coordinator.scrollToOffset(0, autoFollow: false);
  }

  void _stepPage(double sign, {bool disableAutoFollow = false}) {
    coordinator.navRailCooldown.bump();
    final sc = coordinator.scrollController;
    if (!sc.hasClients) return;
    final pos = sc.position;
    coordinator.scrollToOffset(
      pos.pixels + sign * pos.viewportDimension * 0.75,
      autoFollow: disableAutoFollow ? false : null,
    );
  }

  void _jumpPrev() => _stepPage(-1, disableAutoFollow: true);

  void _jumpNext() => _stepPage(1);

  void _jumpLatest() {
    coordinator.navRailCooldown.bump();
    coordinator.jumpToLatest();
  }

  void _jumpToTurnIndex(int index) {
    coordinator.navRailCooldown.bump();
    final total = controller.visibleBranchNodes.length;
    final sc = coordinator.scrollController;
    if (total <= 1 || !sc.hasClients) return;
    final frac = (index / (total - 1)).clamp(0.0, 1.0);
    coordinator.scrollToOffset(
      frac * sc.position.maxScrollExtent,
      autoFollow: index >= total - 1,
    );
  }

  @override
  Widget build(BuildContext context) {
    final showNavRail =
        controller.messageNavVisibility == 'always' ||
        ViewportLayoutScope.canShowNavRailOf(context);
    if (!showNavRail) return const SizedBox.shrink();

    final cooldown = coordinator.navRailCooldown;
    final rail = ValueListenableBuilder<bool>(
      valueListenable: cooldown.scrollActive,
      builder: (context, railScrollActive, _) {
        final whileScrolling =
            controller.messageNavVisibility == 'while_scrolling';
        return MessageNavRail(
          nodes: visibleNodes,
          renderRows: coordinator.matchingProjection.rows,
          visible:
              controller.messageNavVisibility == 'always' ||
              (whileScrolling && railScrollActive),
          revealOnFocus: whileScrolling,
          reduceMotionOverride: controller.reduceMotionOverride,
          onHoverChanged: cooldown.handleHoverChanged,
          onFocusChanged: cooldown.handleFocusChanged,
          onJumpTop: _jumpTop,
          onJumpPrev: _jumpPrev,
          onJumpNext: _jumpNext,
          onJumpLatest: _jumpLatest,
          onJumpToIndex: _jumpToTurnIndex,
        );
      },
    );
    return BistreSpacing.only(e: 10)
        .pad(rail)
        .align(AlignmentDirectional.centerEnd);
  }
}
