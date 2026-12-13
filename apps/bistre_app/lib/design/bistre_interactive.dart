import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'press_feedback.dart';

/// Single keyboard-, hover-, focus-, and press-accessible interactive surface.
/// Replaces hand-rolled `FocusableActionDetector` + `ActivateIntent` + `_hovered`/`_focused` widgets.
class BistreInteractive extends StatefulWidget {
  const BistreInteractive({
    super.key,
    required this.onTap,
    required this.builder,
    this.semanticsLabel,
    this.selected,
    this.enabled = true,
    this.pressScale = kRowPressScale,
    this.hoverScale = 1.0,
    this.cursor = SystemMouseCursors.click,
  });

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hovered, bool focused)
  builder;
  final String? semanticsLabel;
  final bool? selected;
  final bool enabled;
  final double pressScale;
  final double hoverScale;
  final MouseCursor cursor;

  @override
  State<BistreInteractive> createState() => _BistreInteractiveState();
}

class _BistreInteractiveState extends State<BistreInteractive> {
  bool _hovered = false;
  bool _focused = false;

  void _activate() {
    if (widget.enabled) widget.onTap?.call();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;
    Widget child = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: active ? _activate : null,
      child: widget.builder(context, _hovered && active, _focused && active),
    );
    if (widget.pressScale != 1.0 || widget.hoverScale != 1.0) {
      child = PressFeedback(
        enabled: active,
        pressScale: widget.pressScale,
        hoverScale: widget.hoverScale,
        child: child,
      );
    }
    return Semantics(
      button: true,
      enabled: active,
      selected: widget.selected,
      label: widget.semanticsLabel,
      child: FocusableActionDetector(
        enabled: active,
        mouseCursor: active ? widget.cursor : SystemMouseCursors.basic,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _activate();
              return null;
            },
          ),
        },
        child: child,
      ),
    );
  }
}
