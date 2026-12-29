import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/bistre_live_status.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Pure-Widgets keyboard navigation stepper for roving-focus menus and
/// input-driven combobox listboxes, respecting active IME composition.
abstract final class BistreListboxStep {
  static int? nextIndex(
    KeyEvent event, {
    required int currentIndex,
    required int itemCount,
    bool allowHomeEnd = false,
    bool allowRepeat = false,
    int pageSize = 8,
    TextEditingValue? composingValue,
  }) {
    if (itemCount <= 0 ||
        (event is! KeyDownEvent && !(allowRepeat && event is KeyRepeatEvent)) ||
        (composingValue != null && isImeComposing(composingValue))) {
      return null;
    }
    final clamped = currentIndex.clamp(0, itemCount - 1);
    return switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => (clamped + 1) % itemCount,
      LogicalKeyboardKey.arrowUp => (clamped - 1 + itemCount) % itemCount,
      LogicalKeyboardKey.pageDown => (clamped + pageSize).clamp(
        0,
        itemCount - 1,
      ),
      LogicalKeyboardKey.pageUp => (clamped - pageSize).clamp(0, itemCount - 1),
      LogicalKeyboardKey.home when allowHomeEnd => 0,
      LogicalKeyboardKey.end when allowHomeEnd => itemCount - 1,
      _ => null,
    };
  }
}

/// Programmatic scroll-into-view utilities for `SingleChildScrollView` and lazy
/// `ListView.builder` lists, honoring [BistreMotion.shouldReduceMotion].
abstract final class BistreListboxScroll {
  static Duration _scrollDuration(BuildContext ctx, bool reduceOverride) =>
      BistreMotion.shouldReduceMotion(ctx, reduceMotionOverride: reduceOverride)
      ? Duration.zero
      : BistreMotion.leaving;

  static void revealKeyedItem(
    BuildContext context,
    GlobalKey? itemKey, {
    double alignment = 0.0,
    ScrollPositionAlignmentPolicy? alignmentPolicy,
    bool reduceMotionOverride = false,
  }) {
    if (itemKey == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (itemKey.currentContext case final itemCtx?
          when context.mounted && itemCtx.mounted) {
        ensureContextVisible(
          itemCtx,
          duration: _scrollDuration(context, reduceMotionOverride),
          alignment: alignment,
          alignmentPolicy: alignmentPolicy,
        );
      }
    });
  }

  /// Scrolls [ctx] into view inside its enclosing [Scrollable] if obscured.
  static void ensureContextVisible(
    BuildContext ctx, {
    bool backward = false,
    Duration duration = Duration.zero,
    double alignment = 0.0,
    ScrollPositionAlignmentPolicy? alignmentPolicy,
  }) {
    final scrollable = Scrollable.maybeOf(ctx);
    if (scrollable == null || !scrollable.position.hasPixels) return;
    final policy = alignmentPolicy ?? _policyForItem(ctx, scrollable, backward);
    if (policy == null) return;
    unawaited(
      Scrollable.ensureVisible(
        ctx,
        duration: duration,
        curve: BistreMotion.easeOut,
        alignment: alignment,
        alignmentPolicy: policy,
      ),
    );
  }

  static ScrollPositionAlignmentPolicy? _policyForItem(
    BuildContext ctx,
    ScrollableState scrollable,
    bool backward,
  ) {
    final ro = ctx.findRenderObject();
    final vp = ro != null && ro.attached
        ? RenderAbstractViewport.maybeOf(ro)
        : null;
    if (vp != null) {
      final px = scrollable.position.pixels;
      final above = vp.getOffsetToReveal(ro!, 0.0).offset < px;
      final below = vp.getOffsetToReveal(ro, 1.0).offset > px;
      if (!above && !below) return null;
      backward = backward ? above : !below;
    }
    return backward
        ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
        : ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
  }

  static void revealScrollIndex(
    BuildContext context,
    ScrollController controller, {
    required int index,
    required int itemCount,
    double? itemExtent,
    bool reduceMotionOverride = false,
  }) {
    if (itemCount <= 0) return;
    final clampedIndex = index.clamp(0, itemCount - 1);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted || !controller.hasClients) return;
      final pos = controller.position;
      final extent =
          itemExtent ??
          (pos.maxScrollExtent + pos.viewportDimension) / itemCount;
      if (extent <= 0) return;
      final top = clampedIndex * extent;
      final next = top < pos.pixels
          ? top
          : top + extent > pos.pixels + pos.viewportDimension
          ? top + extent - pos.viewportDimension
          : null;
      if (next == null) return;
      final target = next.clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if ((target - pos.pixels).abs() < 0.5) return;
      final dur = _scrollDuration(context, reduceMotionOverride);
      if (dur == Duration.zero) {
        controller.jumpTo(target);
      } else {
        unawaited(
          controller.animateTo(
            target,
            duration: dur,
            curve: BistreMotion.easeOut,
          ),
        );
      }
    });
  }
}

/// Manages per-option [FocusNode]s and [GlobalKey]s for roving-focus menus so
/// platform focus moves directly onto each option row (WCAG 2.2 SC 4.1.2).
class BistreRovingFocusList {
  BistreRovingFocusList({String debugLabelPrefix = 'bistre_listbox_option'})
    : _prefix = debugLabelPrefix;

  final String _prefix;
  final List<FocusNode> _nodes = <FocusNode>[];
  final List<GlobalKey> _keys = <GlobalKey>[];

  int get length => _nodes.length;
  int get focusedIndex => _nodes.indexWhere((n) => n.hasFocus);

  void syncCount(int count) {
    final target = count < 0 ? 0 : count;
    while (_nodes.length < target) {
      _nodes.add(FocusNode(debugLabel: '${_prefix}_${_nodes.length}'));
      _keys.add(GlobalKey());
    }
    while (_nodes.length > target) {
      _nodes.removeLast().dispose();
      _keys.removeLast();
    }
  }

  FocusNode focusNodeFor(int i) {
    if (i >= _nodes.length) syncCount(i + 1);
    return _nodes[i];
  }

  GlobalKey keyFor(int i) {
    if (i >= _keys.length) syncCount(i + 1);
    return _keys[i];
  }

  void focusAndReveal(
    BuildContext context,
    int index, {
    bool reduceMotionOverride = false,
  }) {
    if (index < 0 || index >= _nodes.length) return;
    final (node, key) = (_nodes[index], _keys[index]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      if (node.canRequestFocus) node.requestFocus();
      if (key.currentContext case final itemCtx? when itemCtx.mounted) {
        BistreListboxScroll.ensureContextVisible(
          itemCtx,
          duration: BistreListboxScroll._scrollDuration(
            context,
            reduceMotionOverride,
          ),
        );
      }
    });
  }

  void dispose() => syncCount(0);
}

/// Shared Tab / Shift+Tab / Escape handler for input-driven combobox overlays
/// paired with an overlay [FocusScopeNode] so actions stay reachable via Tab.
abstract final class BistreOverlayFocusNav {
  static List<FocusNode> actionNodes(FocusScopeNode scope) => scope
      .traversalDescendants
      .where((n) => n.canRequestFocus && !n.skipTraversal)
      .toList(growable: false);

  static bool focusFirst(FocusScopeNode scope) {
    final first = actionNodes(scope).firstOrNull;
    first?.requestFocus();
    return first != null;
  }

  static KeyEventResult handleOverlayKey(
    KeyEvent event, {
    required FocusScopeNode scope,
    required FocusNode anchorFocus,
    required VoidCallback onDismiss,
  }) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      onDismiss();
      return KeyEventResult.handled;
    }
    if (key != LogicalKeyboardKey.tab) return KeyEventResult.ignored;
    final nodes = actionNodes(scope);
    final cur = FocusManager.instance.primaryFocus;
    final idx = cur == null ? -1 : nodes.indexOf(cur);
    if (HardwareKeyboard.instance.isShiftPressed) {
      (idx <= 0 ? anchorFocus : nodes[idx - 1]).requestFocus();
    } else if (idx >= 0 && idx + 1 < nodes.length) {
      nodes[idx + 1].requestFocus();
    } else {
      onDismiss();
    }
    return KeyEventResult.handled;
  }
}

/// Zero-debounce [BistreLiveStatus] announcing the active combobox option.
class BistreListboxLiveAnnouncement extends StatelessWidget {
  const BistreListboxLiveAnnouncement({super.key, required this.announcement});

  final String announcement;

  @override
  Widget build(BuildContext context) => announcement.isEmpty
      ? const SizedBox.shrink()
      : BistreLiveStatus.announcer(announcement: announcement);
}
