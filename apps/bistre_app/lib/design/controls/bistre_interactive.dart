import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'press_feedback.dart';

/// Joins non-empty accessibility label segments with `", "`.
String joinSemanticsLabel(String a, [String? b, String? c, String? d]) =>
    [a, b, c, d].where((s) => s != null && s.isNotEmpty).join(', ');

/// Single keyboard-, hover-, focus-, and press-accessible interactive surface.
/// Replaces hand-rolled `FocusableActionDetector` + `ActivateIntent` + `_hovered`/`_focused` widgets.
class BistreInteractive extends StatefulWidget {
  const BistreInteractive({
    super.key,
    required this.onTap,
    this.builder,
    this.stateBuilder,
    this.semanticsLabel,
    this.semanticsValue,
    this.semanticsHint,
    this.selected,
    this.checked,
    this.toggled,
    this.expanded,
    this.inMutuallyExclusiveGroup,
    this.link = false,
    this.excludeSemantics,
    this.enabled = true,
    this.autofocus = false,
    this.focusNode,
    this.onHoverChanged,
    this.shortcuts,
    this.pressScale = kRowPressScale,
    this.hoverScale = 1.0,
    this.cursor = SystemMouseCursors.click,
    this.showDefaultFocusRing = true,
    this.insetFocusRing = false,
    this.focusBorderRadius = 8,
  }) : assert(builder != null || stateBuilder != null);

  static const Map<ShortcutActivator, Intent> defaultShortcuts = {
    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
  };

  final VoidCallback? onTap;
  final Widget Function(BuildContext, bool, bool)? builder;
  final Widget Function(
    BuildContext context,
    bool hovered,
    bool focused,
    bool pressed,
  )?
  stateBuilder;
  final String? semanticsLabel, semanticsValue, semanticsHint;
  final bool? selected,
      checked,
      toggled,
      expanded,
      inMutuallyExclusiveGroup,
      excludeSemantics;
  final bool link, enabled, autofocus, showDefaultFocusRing, insetFocusRing;
  final FocusNode? focusNode;
  final ValueChanged<bool>? onHoverChanged;
  final Map<ShortcutActivator, Intent>? shortcuts;
  final double pressScale, hoverScale, focusBorderRadius;
  final MouseCursor cursor;

  @override
  State<BistreInteractive> createState() => _BistreInteractiveState();
}

class _BistreInteractiveState extends State<BistreInteractive> {
  bool _hovered = false, _focused = false, _pressed = false;
  late final Map<Type, Action<Intent>> _actions = <Type, Action<Intent>>{
    ActivateIntent: CallbackAction<ActivateIntent>(
      onInvoke: (_) => _activate(),
    ),
  };

  @override
  void initState() {
    super.initState();
    _focused = widget.focusNode?.hasFocus ?? false;
    BistreFocusModality.ensureInitialized();
    BistreFocusModality.pointerSuppressed.addListener(_onModalityChanged);
  }

  @override
  void didUpdateWidget(covariant BistreInteractive oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      _focused = widget.focusNode?.hasFocus ?? false;
    }
    if ((!widget.enabled || widget.onTap == null) && _pressed) {
      _pressed = false;
    }
  }

  @override
  void dispose() {
    BistreFocusModality.pointerSuppressed.removeListener(_onModalityChanged);
    super.dispose();
  }

  void _onModalityChanged() {
    if (_focused && mounted) setState(() {});
  }

  Null _activate() {
    if (widget.enabled) widget.onTap?.call();
    return null;
  }

  void _onHover(bool value) {
    if (_hovered != value) setState(() => _hovered = value);
    widget.onHoverChanged?.call(value);
  }

  void _onFocus(bool value) {
    if (_focused != value) {
      setState(() => _focused = value);
    }
  }

  void _setPressed(bool value) {
    if (_pressed != value && mounted) {
      setState(() => _pressed = value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;
    final hovered = _hovered && active;
    final pressed = _pressed && active;
    final focused = _focused && active && !BistreFocusModality.isSuppressed;
    Widget content = widget.stateBuilder != null
        ? widget.stateBuilder!(context, hovered, focused, pressed)
        : widget.builder!(context, hovered, focused);
    if (widget.showDefaultFocusRing) {
      content = BistreFocusRing(
        focused: focused,
        inset: widget.insetFocusRing,
        borderRadius: BistreRadius.circular(widget.focusBorderRadius),
        child: content,
      );
    }
    if (widget.pressScale != 1.0 || widget.hoverScale != 1.0) {
      content = PressFeedback(
        enabled: active,
        pressScale: widget.pressScale,
        hoverScale: widget.hoverScale,
        hovered: hovered,
        pressed: pressed,
        child: content,
      );
    }
    Widget child = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        BistreFocusModality.markPointer();
        if (active) _setPressed(true);
      },
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: active ? _activate : null,
        child: content,
      ),
    );
    if (SelectionContainer.maybeOf(context) != null) {
      child = DefaultSelectionStyle.merge(
        mouseCursor: MouseCursor.defer,
        child: child,
      );
    }
    final exclude = widget.excludeSemantics ?? (widget.semanticsLabel != null);
    return FocusableActionDetector(
      enabled: active,
      autofocus: widget.autofocus,
      focusNode: widget.focusNode,
      mouseCursor: active ? widget.cursor : SystemMouseCursors.basic,
      onShowHoverHighlight: _onHover,
      onFocusChange: _onFocus,
      shortcuts: widget.shortcuts ?? BistreInteractive.defaultShortcuts,
      actions: _actions,
      child: Semantics(
        button: !widget.link,
        link: widget.link,
        enabled: active,
        selected: widget.selected,
        checked: widget.checked,
        toggled: widget.toggled,
        expanded: widget.expanded,
        inMutuallyExclusiveGroup: widget.inMutuallyExclusiveGroup,
        excludeSemantics: exclude,
        onTap: exclude && active ? _activate : null,
        label: widget.semanticsLabel,
        value: widget.semanticsValue,
        hint: widget.semanticsHint,
        child: child,
      ),
    );
  }
}

/// Tappable, keyboard-focusable area (Enter/Space) with a keyboard-only WCAG 2.2 AA focus ring.
class PressableArea extends StatelessWidget {
  const PressableArea({
    super.key,
    this.label,
    required this.onPressed,
    required this.child,
    this.borderRadius = BistreRadius.control,
    this.expanded,
    this.selected,
    this.link = false,
    this.excludeSemantics,
    this.focusNode,
  });

  final String? label;
  final VoidCallback onPressed;
  final Widget child;
  final BorderRadius borderRadius;
  final bool? expanded, selected, excludeSemantics;
  final bool link;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => BistreInteractive(
    link: link,
    focusNode: focusNode,
    onTap: onPressed,
    semanticsLabel: label,
    expanded: expanded,
    selected: selected,
    excludeSemantics: excludeSemantics,
    showDefaultFocusRing: false,
    pressScale: 1.0,
    builder: (_, _, focused) => BistreFocusRing(
      focused: focused,
      borderRadius: borderRadius,
      child: child,
    ),
  );
}
