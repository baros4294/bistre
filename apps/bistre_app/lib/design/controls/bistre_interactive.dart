import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'press_feedback.dart';

/// Single keyboard-, hover-, focus-, and press-accessible interactive surface.
/// Replaces hand-rolled `FocusableActionDetector` + `ActivateIntent` + `_hovered`/`_focused` widgets.
class BistreInteractive extends StatefulWidget {
  const BistreInteractive({
    super.key,
    required this.onTap,
    required this.builder,
    this.semanticsLabel,
    this.semanticsValue,
    this.semanticsHint,
    this.selected,
    this.checked,
    this.toggled,
    this.expanded,
    this.inMutuallyExclusiveGroup,
    this.link = false,
    this.excludeSemantics = false,
    this.enabled = true,
    this.autofocus = false,
    this.focusNode,
    this.onHoverChanged,
    this.shortcuts,
    this.pressScale = kRowPressScale,
    this.hoverScale = 1.0,
    this.cursor = SystemMouseCursors.click,
    this.showDefaultFocusRing = true,
    this.focusBorderRadius = 8,
  });

  static const Map<ShortcutActivator, Intent> defaultShortcuts =
      <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
      };

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hovered, bool focused)
  builder;
  final String? semanticsLabel;
  final String? semanticsValue;
  final String? semanticsHint;
  final bool? selected;
  final bool? checked;
  final bool? toggled;
  final bool? expanded;
  final bool? inMutuallyExclusiveGroup;
  final bool link;
  final bool excludeSemantics;
  final bool enabled;
  final bool autofocus;
  final FocusNode? focusNode;
  final ValueChanged<bool>? onHoverChanged;
  final Map<ShortcutActivator, Intent>? shortcuts;
  final double pressScale;
  final double hoverScale;
  final MouseCursor cursor;
  final bool showDefaultFocusRing;
  final double focusBorderRadius;

  @override
  State<BistreInteractive> createState() => _BistreInteractiveState();
}

class _BistreInteractiveState extends State<BistreInteractive> {
  bool _hovered = false;
  bool _focused = false;

  void _activate() {
    if (widget.enabled) widget.onTap?.call();
  }

  void _onHover(bool value) {
    if (_hovered != value) setState(() => _hovered = value);
    widget.onHoverChanged?.call(value);
  }

  void _onFocus(bool value) {
    if (_focused != value) setState(() => _focused = value);
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;
    final focused = _focused && active;
    Widget content = widget.builder(context, _hovered && active, focused);
    if (focused && widget.showDefaultFocusRing) {
      final theme = BistreTheme.of(context);
      content = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.focusBorderRadius),
          border: Border.all(color: theme.accentBrass, width: 2),
        ),
        child: content,
      );
    }
    Widget child = DefaultSelectionStyle.merge(
      mouseCursor: MouseCursor.defer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: active ? _activate : null,
        child: content,
      ),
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
      button: !widget.link,
      link: widget.link,
      enabled: active,
      selected: widget.selected,
      checked: widget.checked,
      toggled: widget.toggled,
      expanded: widget.expanded,
      inMutuallyExclusiveGroup: widget.inMutuallyExclusiveGroup,
      excludeSemantics: widget.excludeSemantics,
      label: widget.semanticsLabel,
      value: widget.semanticsValue,
      hint: widget.semanticsHint,
      child: FocusableActionDetector(
        enabled: active,
        autofocus: widget.autofocus,
        focusNode: widget.focusNode,
        mouseCursor: active ? widget.cursor : SystemMouseCursors.basic,
        onShowHoverHighlight: _onHover,
        onShowFocusHighlight: _onFocus,
        shortcuts: widget.shortcuts ?? BistreInteractive.defaultShortcuts,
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

/// Tappable, keyboard-focusable area (Enter/Space) with a keyboard-only brass focus ring.
class PressableArea extends StatelessWidget {
  const PressableArea({
    super.key,
    required this.label,
    required this.onPressed,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(8)),
    this.expanded,
    this.selected,
    this.link = false,
    this.excludeSemantics = false,
    this.focusNode,
  });

  final String label;
  final VoidCallback onPressed;
  final Widget child;
  final BorderRadius borderRadius;
  final bool? expanded;
  final bool? selected;
  final bool link;
  final bool excludeSemantics;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      link: link,
      focusNode: focusNode,
      onTap: onPressed,
      semanticsLabel: label,
      expanded: expanded,
      selected: selected,
      excludeSemantics: excludeSemantics,
      showDefaultFocusRing: false,
      pressScale: 1.0,
      builder: (_, _, focused) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          border: focused
              ? Border.all(color: theme.accentBrass, width: 2)
              : null,
        ),
        child: child,
      ),
    );
  }
}
