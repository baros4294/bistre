import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_keyboard_listbox.dart';
import '../primitives/ink_primitives.dart';
import 'hover_hint.dart';
import 'popover_placement.dart';

/// Wraps a modal/popover overlay subtree in `BlockSemantics` + route-scoped `Semantics`.
Widget modalRouteSemantics({required Widget child}) => BlockSemantics(
  child: Semantics(scopesRoute: true, explicitChildNodes: true, child: child),
);

/// Excludes a hidden or inert subtree from both focus traversal and semantics.
Widget excludeInertSubtree({required bool excluding, required Widget child}) =>
    ExcludeFocus(
      excluding: excluding,
      child: ExcludeSemantics(excluding: excluding, child: child),
    );

/// Manages per-item [FocusNode] instances keyed by string ID with post-frame pruning.
final class KeyedFocusNodes {
  KeyedFocusNodes(this.debugPrefix);

  final String debugPrefix;
  final Map<String, FocusNode> _nodes = {};

  FocusNode nodeFor(String id) =>
      _nodes.putIfAbsent(id, () => FocusNode(debugLabel: '${debugPrefix}_$id'));

  void prune(Set<String> liveIds) {
    _nodes.removeWhere((id, node) {
      if (liveIds.contains(id)) return false;
      WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
      return true;
    });
  }

  void dispose() {
    for (final node in _nodes.values) {
      node.dispose();
    }
    _nodes.clear();
  }
}

/// Shared pure-Widgets overlay focus trap that keeps Tab / Shift+Tab cycling
/// inside its [FocusScope], dismisses on Escape when IME composition is
/// inactive, and optionally restores focus to the saved node when closed.
class BistreOverlayFocusTrap extends StatefulWidget {
  const BistreOverlayFocusTrap({
    super.key,
    required this.child,
    this.onDismiss,
    this.focusScopeNode,
    this.debugLabel,
    this.active = true,
    this.autofocus = true,
    this.restoreFocus = true,
    this.registerInPopoverRegistry = false,
  });

  final Widget child;
  final VoidCallback? onDismiss;
  final FocusScopeNode? focusScopeNode;
  final String? debugLabel;
  final bool active, autofocus, restoreFocus, registerInPopoverRegistry;

  @override
  State<BistreOverlayFocusTrap> createState() => _BistreOverlayFocusTrapState();
}

class _BistreOverlayFocusTrapState extends State<BistreOverlayFocusTrap> {
  FocusScopeNode? _ownedScope;
  FocusNode? _returnFocus;
  bool _restored = false, _dismissTriggered = false;

  FocusScopeNode get _scope => widget.focusScopeNode ?? _ownedScope!;

  void _dismiss() {
    AnchoredPopoverRegistry.unregister(_dismiss);
    _dismissTriggered = true;
    widget.onDismiss?.call();
    _restoreFocus(keepForDispose: true);
  }

  FocusScopeNode _newScope() => FocusScopeNode(
    debugLabel: widget.debugLabel ?? 'bistre_overlay_focus_trap',
  );

  void _activateTrap() {
    _restored = false;
    _dismissTriggered = false;
    if (widget.restoreFocus) {
      _returnFocus = FocusManager.instance.primaryFocus;
    }
    if (widget.registerInPopoverRegistry && widget.onDismiss != null) {
      AnchoredPopoverRegistry.register(_dismiss);
    }
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.active || _scope.hasFocus) return;
        _scope.requestFocus();
      });
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.focusScopeNode == null) _ownedScope = _newScope();
    if (widget.active) _activateTrap();
  }

  @override
  void didUpdateWidget(covariant BistreOverlayFocusTrap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusScopeNode != widget.focusScopeNode) {
      _ownedScope?.dispose();
      _ownedScope = widget.focusScopeNode == null ? _newScope() : null;
    }
    if (!oldWidget.active && widget.active) {
      _activateTrap();
    } else if (oldWidget.active && !widget.active) {
      AnchoredPopoverRegistry.unregister(_dismiss);
      _restoreFocus();
    }
  }

  void _restoreFocus({
    bool keepForDispose = false,
    bool onlyIfUnclaimed = false,
  }) {
    if (!widget.restoreFocus || _restored) return;
    final back = _returnFocus;
    if (back == null) return;
    if (!keepForDispose) {
      _restored = true;
      _returnFocus = null;
    }
    restoreFocusNextFrame(back, onlyIfUnclaimed: onlyIfUnclaimed);
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_dismiss);
    _restoreFocus(onlyIfUnclaimed: _dismissTriggered);
    _ownedScope?.dispose();
    super.dispose();
  }

  void _cycleScopedFocus(bool backward) {
    final nodes = BistreOverlayFocusNav.actionNodes(_scope);
    if (nodes.isEmpty) return;
    final cur = FocusManager.instance.primaryFocus;
    final idx = cur == null ? -1 : nodes.indexOf(cur);
    final step = backward ? -1 : 1;
    final next = idx < 0
        ? (backward ? nodes.length - 1 : 0)
        : (idx + step + nodes.length) % nodes.length;
    final target = nodes[next];
    target.requestFocus();
    if (target.context case final ctx? when ctx.mounted) {
      BistreListboxScroll.ensureContextVisible(ctx, backward: backward);
    }
  }

  bool _exitInactiveScope(bool backward) {
    final parentScope = _scope.parent?.enclosingScope;
    if (parentScope == null) return false;
    final rtl = Directionality.maybeOf(context) == TextDirection.rtl;
    final outside =
        parentScope.traversalDescendants
            .where(
              (n) =>
                  n is! FocusScopeNode &&
                  n.enclosingScope != _scope &&
                  n.canRequestFocus &&
                  !n.skipTraversal,
            )
            .toList()
          ..sort((a, b) {
            final dy = a.rect.top.compareTo(b.rect.top);
            if (dy != 0) return dy;
            return rtl
                ? b.rect.right.compareTo(a.rect.right)
                : a.rect.left.compareTo(b.rect.left);
          });
    if (outside.isEmpty) return false;
    (backward ? outside.last : outside.first).requestFocus();
    return true;
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    if (!widget.active) {
      if (event.logicalKey == LogicalKeyboardKey.tab) {
        final backward = HardwareKeyboard.instance.isShiftPressed;
        final nodes = BistreOverlayFocusNav.actionNodes(_scope);
        final cur = FocusManager.instance.primaryFocus;
        final atBoundary =
            nodes.isEmpty ||
            (backward ? cur == nodes.first : cur == nodes.last);
        if (atBoundary && _exitInactiveScope(backward)) {
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        widget.onDismiss != null) {
      if (HoverHint.dismissActive()) return KeyEventResult.handled;
      _dismiss();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.tab) {
      _cycleScopedFocus(HardwareKeyboard.instance.isShiftPressed);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => FocusScope(
    node: _scope,
    autofocus: widget.active && widget.autofocus,
    onKeyEvent: _handleKey,
    child: FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: widget.child,
    ),
  );
}

/// Shared LIFO registry of currently open anchored popovers so Android Back and Escape
/// dismiss the topmost popover before closing panels or exiting the app.
abstract final class AnchoredPopoverRegistry {
  static final List<VoidCallback> _stack = [];

  /// Registers [onDismiss] as the topmost active popover.
  static void register(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
    _stack.add(onDismiss);
  }

  /// Removes [onDismiss] when a popover closes or disposes.
  static void unregister(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
  }

  /// Whether at least one anchored popover is currently open.
  static bool get hasOpen => _stack.isNotEmpty;

  /// Dismisses any active hover hint or the topmost open popover and returns `true`.
  static bool dismissTop() {
    if (HoverHint.dismissActive()) return true;
    if (_stack.isEmpty) return false;
    final top = _stack.removeLast();
    top();
    return true;
  }
}
