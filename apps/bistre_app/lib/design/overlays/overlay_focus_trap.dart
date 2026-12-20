import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/ink_primitives.dart';
import 'popover_placement.dart';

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
    this.autofocus = true,
    this.restoreFocus = true,
  });

  final Widget child;
  final VoidCallback? onDismiss;
  final FocusScopeNode? focusScopeNode;
  final String? debugLabel;
  final bool autofocus;
  final bool restoreFocus;

  @override
  State<BistreOverlayFocusTrap> createState() => _BistreOverlayFocusTrapState();
}

class _BistreOverlayFocusTrapState extends State<BistreOverlayFocusTrap> {
  FocusScopeNode? _ownedScope;
  FocusNode? _returnFocus;
  bool _restored = false;

  FocusScopeNode get _scope => widget.focusScopeNode ?? _ownedScope!;

  @override
  void initState() {
    super.initState();
    if (widget.focusScopeNode == null) {
      _ownedScope = FocusScopeNode(
        debugLabel: widget.debugLabel ?? 'bistre_overlay_focus_trap',
      );
    }
    if (widget.restoreFocus) {
      _returnFocus = FocusManager.instance.primaryFocus;
    }
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _scope.hasFocus) return;
        _scope.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(covariant BistreOverlayFocusTrap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusScopeNode != widget.focusScopeNode) {
      if (widget.focusScopeNode == null && _ownedScope == null) {
        _ownedScope = FocusScopeNode(
          debugLabel: widget.debugLabel ?? 'bistre_overlay_focus_trap',
        );
      } else if (widget.focusScopeNode != null && _ownedScope != null) {
        _ownedScope!.dispose();
        _ownedScope = null;
      }
    }
  }

  void _restoreFocus() {
    if (!widget.restoreFocus || _restored) return;
    _restored = true;
    final back = _returnFocus;
    _returnFocus = null;
    restoreFocusNextFrame(back);
  }

  @override
  void dispose() {
    _restoreFocus();
    _ownedScope?.dispose();
    super.dispose();
  }

  void _cycleScopedFocus(bool backward) {
    final nodes = _scope.traversalDescendants
        .where((n) => n.canRequestFocus && !n.skipTraversal)
        .toList(growable: false);
    if (nodes.isEmpty) return;
    final cur = FocusManager.instance.primaryFocus;
    final idx = cur == null ? -1 : nodes.indexOf(cur);
    final step = backward ? -1 : 1;
    final next = idx < 0
        ? (backward ? nodes.length - 1 : 0)
        : (idx + step + nodes.length) % nodes.length;
    nodes[next].requestFocus();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (widget.onDismiss != null) {
        _restoreFocus();
        widget.onDismiss!();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.tab) {
      _cycleScopedFocus(HardwareKeyboard.instance.isShiftPressed);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return FocusScope(
      node: _scope,
      autofocus: widget.autofocus,
      onKeyEvent: _handleKey,
      child: FocusTraversalGroup(
        policy: OrderedTraversalPolicy(),
        child: widget.child,
      ),
    );
  }
}
