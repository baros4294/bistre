import 'package:flutter/widgets.dart';

/// Shared pure-Widgets container for interactive rows that pair a primary activation control
/// with trailing action buttons as semantic and focus siblings (never nesting buttons).
///
/// Tracks full-row pointer hover and descendant keyboard focus-within so unified row chrome
/// and trailing action visibility respond across both siblings.
class BistreActionRow extends StatefulWidget {
  const BistreActionRow({
    super.key,
    required this.builder,
    this.selected,
    this.repaintBoundary = false,
  });

  final Widget Function(BuildContext context, bool hovered, bool hasFocusWithin)
  builder;
  final bool? selected;
  final bool repaintBoundary;

  @override
  State<BistreActionRow> createState() => _BistreActionRowState();
}

class _BistreActionRowState extends State<BistreActionRow> {
  bool _hovered = false;
  bool _hasFocusWithin = false;

  void _setHovered(bool value) {
    if (_hovered != value) setState(() => _hovered = value);
  }

  void _setFocusWithin(bool value) {
    if (_hasFocusWithin != value) setState(() => _hasFocusWithin = value);
  }

  @override
  Widget build(BuildContext context) {
    final content = Semantics(
      container: true,
      selected: widget.selected,
      child: Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onFocusChange: _setFocusWithin,
        child: MouseRegion(
          onEnter: (_) => _setHovered(true),
          onExit: (_) => _setHovered(false),
          child: widget.builder(context, _hovered, _hasFocusWithin),
        ),
      ),
    );
    return widget.repaintBoundary ? RepaintBoundary(child: content) : content;
  }
}

/// Keeps trailing row actions mounted in the semantics tree and Tab order at rest while
/// collapsing their visual footprint until [visible] becomes true (on hover or focus-within).
///
/// Uses `Visibility(..., maintainSemantics: true)` (zero `saveLayer`) paired with
/// `IgnorePointer(ignoring: !visible)` so hidden actions never steal accidental pointer taps.
class RestAccessibleActions extends StatelessWidget {
  const RestAccessibleActions({
    super.key,
    required this.visible,
    required this.child,
    this.collapseWhenHidden = true,
    this.onFocusWithinChanged,
  });

  final bool visible;
  final Widget child;
  final bool collapseWhenHidden;
  final ValueChanged<bool>? onFocusWithinChanged;

  @override
  Widget build(BuildContext context) {
    Widget body = Visibility(
      visible: visible,
      maintainSize: true,
      maintainAnimation: true,
      maintainState: true,
      maintainSemantics: true,
      maintainFocusability: true,
      child: child,
    );
    if (collapseWhenHidden) {
      body = Align(
        alignment: AlignmentDirectional.centerEnd,
        widthFactor: visible ? 1.0 : 0.0,
        heightFactor: visible ? 1.0 : 0.0,
        child: body,
      );
    }
    body = IgnorePointer(ignoring: !visible, child: body);
    if (onFocusWithinChanged case final onFocus?) {
      body = Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onFocusChange: onFocus,
        child: body,
      );
    }
    return body;
  }
}
