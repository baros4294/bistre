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
    TextEditingValue? composingValue,
  }) {
    if (itemCount <= 0) return null;
    if (event is! KeyDownEvent && !(allowRepeat && event is KeyRepeatEvent)) {
      return null;
    }
    if (composingValue != null && isImeComposing(composingValue)) return null;
    final clamped = currentIndex.clamp(0, itemCount - 1);
    return switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => (clamped + 1) % itemCount,
      LogicalKeyboardKey.arrowUp => (clamped - 1 + itemCount) % itemCount,
      LogicalKeyboardKey.home when allowHomeEnd => 0,
      LogicalKeyboardKey.end when allowHomeEnd => itemCount - 1,
      _ => null,
    };
  }
}

/// Programmatic scroll-into-view utilities for `SingleChildScrollView` and lazy
/// `ListView.builder` lists, honoring [BistreMotion.shouldReduceMotion].
abstract final class BistreListboxScroll {
  static void revealKeyedItem(
    BuildContext context,
    GlobalKey? itemKey, {
    double alignment = 0.0,
    ScrollPositionAlignmentPolicy? alignmentPolicy,
    bool reduceMotionOverride = false,
  }) {
    if (itemKey == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      _ensureKeyedVisibleNow(
        context,
        itemKey,
        alignment: alignment,
        alignmentPolicy: alignmentPolicy,
        reduceMotionOverride: reduceMotionOverride,
      );
    });
  }

  static void _ensureKeyedVisibleNow(
    BuildContext context,
    GlobalKey itemKey, {
    double alignment = 0.0,
    ScrollPositionAlignmentPolicy? alignmentPolicy,
    bool reduceMotionOverride = false,
  }) {
    final itemContext = itemKey.currentContext;
    if (itemContext == null || !itemContext.mounted) return;
    final policy = alignmentPolicy ?? _policyForItem(itemContext);
    if (policy == null) return;
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: reduceMotionOverride,
    );
    unawaited(
      Scrollable.ensureVisible(
        itemContext,
        duration: reduce ? Duration.zero : BistreMotion.leaving,
        curve: BistreMotion.easeOut,
        alignment: alignment,
        alignmentPolicy: policy,
      ),
    );
  }

  static ScrollPositionAlignmentPolicy? _policyForItem(BuildContext ctx) {
    final scrollable = Scrollable.maybeOf(ctx);
    final ro = ctx.findRenderObject();
    if (scrollable == null || ro == null || !ro.attached) {
      return ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
    }
    final viewport = RenderAbstractViewport.maybeOf(ro);
    if (viewport == null) return ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
    final pixels = scrollable.position.pixels;
    if (viewport.getOffsetToReveal(ro, 0.0).offset < pixels) {
      return ScrollPositionAlignmentPolicy.keepVisibleAtStart;
    }
    if (viewport.getOffsetToReveal(ro, 1.0).offset > pixels) {
      return ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
    }
    return null;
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
      final bottom = top + extent;
      final next = top < pos.pixels
          ? top
          : bottom > pos.pixels + pos.viewportDimension
          ? bottom - pos.viewportDimension
          : null;
      if (next == null) return;
      final clamped = next.clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if ((clamped - pos.pixels).abs() < 0.5) return;
      final reduce = BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: reduceMotionOverride,
      );
      if (reduce) {
        controller.jumpTo(clamped);
      } else {
        unawaited(
          controller.animateTo(
            clamped,
            duration: BistreMotion.leaving,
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

  FocusNode focusNodeFor(int index) {
    if (index >= _nodes.length) syncCount(index + 1);
    return _nodes[index];
  }

  GlobalKey keyFor(int index) {
    if (index >= _keys.length) syncCount(index + 1);
    return _keys[index];
  }

  void focusAndReveal(
    BuildContext context,
    int index, {
    bool reduceMotionOverride = false,
  }) {
    if (index < 0 || index >= _nodes.length) return;
    final node = _nodes[index];
    final key = _keys[index];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      if (node.canRequestFocus) node.requestFocus();
      BistreListboxScroll._ensureKeyedVisibleNow(
        context,
        key,
        reduceMotionOverride: reduceMotionOverride,
      );
    });
  }

  void dispose() {
    for (final node in _nodes) {
      node.dispose();
    }
    _nodes.clear();
    _keys.clear();
  }
}

/// Shared Tab / Shift+Tab / Escape handler for input-driven combobox overlays
/// paired with an overlay [FocusScopeNode] so actions stay reachable via Tab.
abstract final class BistreOverlayFocusNav {
  static List<FocusNode> actionNodes(FocusScopeNode scope) => scope
      .traversalDescendants
      .where((n) => n.canRequestFocus && !n.skipTraversal)
      .toList(growable: false);

  static bool focusFirst(FocusScopeNode scope) {
    final nodes = actionNodes(scope);
    if (nodes.isEmpty) return false;
    nodes.first.requestFocus();
    return true;
  }

  static KeyEventResult handleOverlayKey(
    KeyEvent event, {
    required FocusScopeNode scope,
    required FocusNode anchorFocus,
    required VoidCallback onDismiss,
  }) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      onDismiss();
      return KeyEventResult.handled;
    }
    if (event.logicalKey != LogicalKeyboardKey.tab) {
      return KeyEventResult.ignored;
    }
    final nodes = actionNodes(scope);
    final idx = switch (FocusManager.instance.primaryFocus) {
      final FocusNode cur => nodes.indexOf(cur),
      null => -1,
    };
    if (HardwareKeyboard.instance.isShiftPressed) {
      (idx <= 0 ? anchorFocus : nodes[idx - 1]).requestFocus();
      return KeyEventResult.handled;
    }
    if (idx >= 0 && idx + 1 < nodes.length) {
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
      : BistreLiveStatus(
          announcement: announcement,
          child: const SizedBox.shrink(),
        );
}
