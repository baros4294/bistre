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
    if (itemCount <= 0 ||
        (event is! KeyDownEvent && !(allowRepeat && event is KeyRepeatEvent)) ||
        (composingValue != null && isImeComposing(composingValue))) {
      return null;
    }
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
      if (context.mounted) {
        _ensureKeyedVisibleNow(
          context,
          itemKey,
          reduceMotionOverride,
          alignment,
          alignmentPolicy,
        );
      }
    });
  }

  static void _ensureKeyedVisibleNow(
    BuildContext context,
    GlobalKey itemKey,
    bool reduceMotionOverride, [
    double alignment = 0.0,
    ScrollPositionAlignmentPolicy? alignmentPolicy,
  ]) {
    final itemCtx = itemKey.currentContext;
    if (itemCtx == null || !itemCtx.mounted) return;
    final policy = alignmentPolicy ?? _policyForItem(itemCtx);
    if (policy == null) return;
    unawaited(
      Scrollable.ensureVisible(
        itemCtx,
        duration: _scrollDuration(context, reduceMotionOverride),
        curve: BistreMotion.easeOut,
        alignment: alignment,
        alignmentPolicy: policy,
      ),
    );
  }

  static ScrollPositionAlignmentPolicy? _policyForItem(BuildContext ctx) {
    final scrollable = Scrollable.maybeOf(ctx);
    final ro = ctx.findRenderObject();
    final vp = ro != null && ro.attached
        ? RenderAbstractViewport.maybeOf(ro)
        : null;
    if (scrollable == null || vp == null) {
      return ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
    }
    final px = scrollable.position.pixels;
    if (vp.getOffsetToReveal(ro!, 0.0).offset < px) {
      return ScrollPositionAlignmentPolicy.keepVisibleAtStart;
    }
    return vp.getOffsetToReveal(ro, 1.0).offset > px
        ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
        : null;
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
      BistreListboxScroll._ensureKeyedVisibleNow(
        context,
        key,
        reduceMotionOverride,
      );
    });
  }

  void dispose() => syncCount(0);
}

/// Shared Tab / Shift+Tab / Escape handler for input-driven combobox overlays
/// paired with an overlay [FocusScopeNode] so actions stay reachable via Tab.
abstract final class BistreOverlayFocusNav {
  static List<FocusNode> _actionNodes(FocusScopeNode scope) => scope
      .traversalDescendants
      .where((n) => n.canRequestFocus && !n.skipTraversal)
      .toList(growable: false);

  static bool focusFirst(FocusScopeNode scope) {
    final first = _actionNodes(scope).firstOrNull;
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
    final nodes = _actionNodes(scope);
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
      : BistreLiveStatus(
          announcement: announcement,
          child: const SizedBox.shrink(),
        );
}
