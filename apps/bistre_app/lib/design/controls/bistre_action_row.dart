import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import '../theme/lazy_font_gate.dart' show CodeHighlightGate;

export 'bistre_copy_button.dart';

/// Shared pure-Widgets container for interactive rows that pair a primary activation control
/// with trailing action buttons as semantic and focus siblings (never nesting buttons).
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
  bool _hovered = false, _hasFocusWithin = false;

  @override
  Widget build(BuildContext context) {
    final content = Semantics(
      container: true,
      selected: widget.selected,
      child: Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onFocusChange: (v) {
          if (_hasFocusWithin != v) setState(() => _hasFocusWithin = v);
        },
        child: MouseRegion(
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: widget.builder(context, _hovered, _hasFocusWithin),
        ),
      ),
    );
    return widget.repaintBoundary ? RepaintBoundary(child: content) : content;
  }
}

/// Keeps trailing row actions mounted in the semantics tree and Tab order at rest while
/// hiding their visual footprint until [visible] becomes true (on hover or focus-within).
class RestAccessibleActions extends StatelessWidget {
  const RestAccessibleActions({
    super.key,
    required this.visible,
    this.child,
    this.childBuilder,
    this.collapseWhenHidden = true,
    this.reduceMotionOverride = false,
    this.revealOffset = Offset.zero,
    this.onFocusWithinChanged,
    this.deferredPlaceholderHeight = 28.0,
  }) : assert(child != null || childBuilder != null);

  final bool visible, collapseWhenHidden, reduceMotionOverride;
  final Offset revealOffset;
  final Widget? child;
  final WidgetBuilder? childBuilder;
  final ValueChanged<bool>? onFocusWithinChanged;
  final double deferredPlaceholderHeight;

  static Widget _buildVisibility(Widget child, bool show) => Visibility(
    visible: show,
    maintainSize: true,
    maintainAnimation: true,
    maintainState: true,
    maintainSemantics: true,
    maintainFocusability: true,
    child: child,
  );

  static Widget _wrapFocus(Widget body, ValueChanged<bool>? onFocus) =>
      onFocus == null
      ? body
      : Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onFocusChange: onFocus,
          child: body,
        );

  Widget _buildResolved(BuildContext context) {
    final resolvedChild = child ?? childBuilder!(context);
    if (!collapseWhenHidden) {
      return _FadingRestAccessibleActions(
        visible: visible,
        reduceMotionOverride: reduceMotionOverride,
        revealOffset: revealOffset,
        onFocusWithinChanged: onFocusWithinChanged,
        child: resolvedChild,
      );
    }
    final body = IgnorePointer(
      ignoring: !visible,
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        widthFactor: visible ? 1.0 : 0.0,
        heightFactor: visible ? 1.0 : 0.0,
        child: _buildVisibility(resolvedChild, visible),
      ),
    );
    return _wrapFocus(body, onFocusWithinChanged);
  }

  @override
  Widget build(BuildContext context) {
    if (!visible && !CodeHighlightGate.isReady) {
      return _DeferredRestActions(
        placeholderHeight: collapseWhenHidden ? 0.0 : deferredPlaceholderHeight,
        builder: _buildResolved,
      );
    }
    return _buildResolved(context);
  }
}

/// Defers mounting invisible rest-action button trees during the single boot
/// paint frame (`!CodeHighlightGate.isReady`) and mounts them immediately after
/// `chat_ready` paints without shifting layout.
class _DeferredRestActions extends StatefulWidget {
  const _DeferredRestActions({
    required this.placeholderHeight,
    required this.builder,
  });

  final double placeholderHeight;
  final WidgetBuilder builder;

  @override
  State<_DeferredRestActions> createState() => _DeferredRestActionsState();
}

class _DeferredRestActionsState extends State<_DeferredRestActions> {
  bool _ready = CodeHighlightGate.isReady;

  void _onGateReady() {
    if (!CodeHighlightGate.isReady) return;
    CodeHighlightGate.ready.removeListener(_onGateReady);
    if (mounted && !_ready) setState(() => _ready = true);
  }

  @override
  void initState() {
    super.initState();
    if (!_ready) CodeHighlightGate.ready.addListener(_onGateReady);
  }

  @override
  void dispose() {
    CodeHighlightGate.ready.removeListener(_onGateReady);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ready
      ? widget.builder(context)
      : (widget.placeholderHeight <= 0.0
            ? const SizedBox.shrink()
            : SizedBox(height: widget.placeholderHeight));
}

class _FadingRestAccessibleActions extends StatefulWidget {
  const _FadingRestAccessibleActions({
    required this.visible,
    required this.child,
    this.reduceMotionOverride = false,
    this.revealOffset = Offset.zero,
    this.onFocusWithinChanged,
  });

  final bool visible, reduceMotionOverride;
  final Offset revealOffset;
  final Widget child;
  final ValueChanged<bool>? onFocusWithinChanged;

  @override
  State<_FadingRestAccessibleActions> createState() =>
      _FadingRestAccessibleActionsState();
}

class _FadingRestAccessibleActionsState
    extends State<_FadingRestAccessibleActions>
    with SingleTickerProviderStateMixin {
  final GlobalKey _childKey = GlobalKey();
  AnimationController? _fade;
  CurvedAnimation? _curved;
  Animation<Offset>? _slide;

  double get _target => widget.visible ? 1.0 : 0.0;

  bool _isReduced(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _syncFade({required bool animate}) {
    if (!animate || _isReduced(context)) {
      _fade
        ?..stop()
        ..value = _target;
      return;
    }
    var ctrl = _fade;
    if (ctrl == null) {
      ctrl = _fade = AnimationController(
        vsync: this,
        value: widget.visible ? 0.0 : 1.0,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
      _slide = Tween<Offset>(
        begin: widget.revealOffset,
        end: Offset.zero,
      ).animate(_curved!);
    }
    ctrl
      ..duration = BistreMotion.micro
      ..reverseDuration = BistreMotion.leaving;
    unawaited(widget.visible ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_fade != null && _fade!.isAnimating && _isReduced(context)) {
      _fade!.value = _target;
    }
  }

  @override
  void didUpdateWidget(covariant _FadingRestAccessibleActions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revealOffset != widget.revealOffset && _curved != null) {
      _slide = Tween<Offset>(
        begin: widget.revealOffset,
        end: Offset.zero,
      ).animate(_curved!);
    }
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _fade != null &&
        _fade!.isAnimating &&
        _isReduced(context)) {
      _fade!.value = _target;
    }
    if (oldWidget.visible != widget.visible) _syncFade(animate: true);
  }

  @override
  void dispose() {
    _curved?.dispose();
    _fade?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = _isReduced(context);
    final opacityAnim =
        _curved ??
        (widget.visible ? kAlwaysCompleteAnimation : kAlwaysDismissedAnimation);
    final body = IgnorePointer(
      ignoring: !widget.visible,
      child: AnimatedBuilder(
        animation: _fade ?? kAlwaysCompleteAnimation,
        child: KeyedSubtree(key: _childKey, child: widget.child),
        builder: (_, child) {
          if (reduced) {
            return RestAccessibleActions._buildVisibility(
              child!,
              widget.visible,
            );
          }
          final v = _fade?.value ?? (widget.visible ? 1.0 : 0.0);
          final animating = _fade?.isAnimating ?? false;
          Widget painted = RestAccessibleActions._buildVisibility(
            child!,
            widget.visible || v > 0.0,
          );
          if (animating &&
              widget.revealOffset != Offset.zero &&
              _slide != null) {
            painted = SlideTransition(position: _slide!, child: painted);
          }
          painted = FadeTransition(
            opacity: opacityAnim,
            alwaysIncludeSemantics: true,
            child: painted,
          );
          return animating ? RepaintBoundary(child: painted) : painted;
        },
      ),
    );
    return RestAccessibleActions._wrapFocus(body, widget.onFocusWithinChanged);
  }
}
