import 'dart:async';

import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../theme/bistre_theme.dart';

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
  bool _hovered = false, _hasFocusWithin = false;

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
/// hiding their visual footprint until [visible] becomes true (on hover or focus-within).
///
/// When [collapseWhenHidden] is false (desktop passage actions), smoothly fades via
/// GPU-composited [FadeTransition] + [RepaintBoundary] only while in flight (zero idle
/// `OpacityLayer`), snapping immediately under reduced motion.
class RestAccessibleActions extends StatelessWidget {
  const RestAccessibleActions({
    super.key,
    required this.visible,
    required this.child,
    this.collapseWhenHidden = true,
    this.reduceMotionOverride = false,
    this.revealOffset = Offset.zero,
    this.onFocusWithinChanged,
  });

  final bool visible, collapseWhenHidden, reduceMotionOverride;
  final Offset revealOffset;
  final Widget child;
  final ValueChanged<bool>? onFocusWithinChanged;

  static Widget _buildVisibility(Widget child, bool show) => Visibility(
    visible: show,
    maintainSize: true,
    maintainAnimation: true,
    maintainState: true,
    maintainSemantics: true,
    maintainFocusability: true,
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    if (!collapseWhenHidden) {
      return _FadingRestAccessibleActions(
        visible: visible,
        reduceMotionOverride: reduceMotionOverride,
        revealOffset: revealOffset,
        onFocusWithinChanged: onFocusWithinChanged,
        child: child,
      );
    }
    Widget body = IgnorePointer(
      ignoring: !visible,
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        widthFactor: visible ? 1.0 : 0.0,
        heightFactor: visible ? 1.0 : 0.0,
        child: _buildVisibility(child, visible),
      ),
    );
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
    final reduced = _isReduced(context);
    if (!animate || reduced) {
      if (_fade != null) {
        _fade!.stop();
        _fade!.value = _target;
      }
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
    if (oldWidget.visible != widget.visible) {
      _syncFade(animate: true);
    }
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
    Widget body = IgnorePointer(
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
          final show = widget.visible || v > 0.0;
          final animating = _fade?.isAnimating ?? false;
          Widget painted = RestAccessibleActions._buildVisibility(child!, show);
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
    if (widget.onFocusWithinChanged case final onFocus?) {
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

/// Subtle `1.5 px` GPU-composited inline hairline pulse communicating a saved or
/// confirmed micro-state visually without popups or filler prose.
class BistreSavedHairlinePulse extends StatefulWidget {
  const BistreSavedHairlinePulse({
    super.key,
    required this.active,
    this.color,
    this.width = 16,
    this.height = 1.5,
    this.reduceMotionOverride = false,
  });

  final bool active, reduceMotionOverride;
  final Color? color;
  final double width, height;

  @override
  State<BistreSavedHairlinePulse> createState() =>
      _BistreSavedHairlinePulseState();
}

class _BistreSavedHairlinePulseState extends State<BistreSavedHairlinePulse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    value: widget.active ? 1.0 : 0.0,
    duration: BistreMotion.micro,
    reverseDuration: BistreMotion.leaving,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );

  void _sync() {
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = widget.active ? 1.0 : 0.0;
      return;
    }
    if (widget.active) {
      _controller.forward().ignore();
    } else {
      _controller.reverse().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant BistreSavedHairlinePulse oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _sync();
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = widget.color ?? theme.statusOk;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced) {
      if (!widget.active) return const SizedBox.shrink();
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child: ColoredBox(color: accent),
      );
    }
    return AnimatedBuilder(
      animation: _curved,
      builder: (_, _) {
        final v = _curved.value;
        if (v <= 0.0) return const SizedBox.shrink();
        return SizedBox(
          width: widget.width,
          height: widget.height,
          child: Transform.scale(
            scaleX: v,
            child: ColoredBox(color: accent),
          ),
        );
      },
    );
  }
}

/// Icon button that runs [onCopy] and flips to a check mark with a subtle
/// `statusOk` hairline pulse for [BistreMotion.copiedFeedback].
class BistreCopyIconButton extends StatefulWidget {
  const BistreCopyIconButton({
    super.key,
    required this.onCopy,
    required this.semanticsLabel,
    this.copiedSemanticsLabel,
    this.onCopiedChanged,
    this.icon = BistreUiIcon.copy,
    this.size = 13,
    this.dimension = 28,
    this.color,
    this.copiedColor,
    this.deferChrome = false,
  });

  final VoidCallback onCopy;
  final String semanticsLabel;
  final String? copiedSemanticsLabel;
  final ValueChanged<bool>? onCopiedChanged;
  final BistreUiIcon icon;
  final double size;
  final double dimension;
  final Color? color;
  final Color? copiedColor;
  final bool deferChrome;

  @override
  State<BistreCopyIconButton> createState() => _BistreCopyIconButtonState();
}

class _BistreCopyIconButtonState extends State<BistreCopyIconButton>
    with SingleTickerProviderStateMixin {
  bool _copied = false;
  Timer? _timer;
  AnimationController? _morph;
  CurvedAnimation? _curve;
  Animation<double>? _scale;

  void _triggerMorph() {
    if (BistreMotion.shouldReduceMotion(context)) {
      _morph?.stop();
      _morph?.value = 1.0;
      return;
    }
    var ctrl = _morph;
    if (ctrl == null) {
      ctrl = _morph = AnimationController(
        vsync: this,
        duration: BistreMotion.micro,
      )..addStatusListener(_onMorphStatus);
      _curve = CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut);
      _scale = Tween<double>(begin: 0.72, end: 1.0).animate(_curve!);
    }
    ctrl.duration = BistreMotion.micro;
    unawaited(ctrl.forward(from: 0.0));
  }

  void _onMorphStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_morph != null &&
        _morph!.isAnimating &&
        BistreMotion.shouldReduceMotion(context)) {
      _morph!
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _curve?.dispose();
    _morph?.dispose();
    super.dispose();
  }

  void _handlePress() {
    widget.onCopy();
    setState(() => _copied = true);
    widget.onCopiedChanged?.call(true);
    _triggerMorph();
    _timer?.cancel();
    _timer = Timer(BistreMotion.copiedFeedback, () {
      if (!mounted) return;
      setState(() => _copied = false);
      widget.onCopiedChanged?.call(false);
      _triggerMorph();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(context);
    final okColor = widget.copiedColor ?? theme.statusOk;
    final activeIcon = _copied ? BistreUiIcon.check : widget.icon;
    final animating = !reduced && (_morph?.isAnimating ?? false);
    Widget buildGlyph(Color color) {
      final Widget glyph = BistreIcon(
        activeIcon,
        key: ValueKey<bool>(_copied),
        size: widget.size,
        color: color,
      );
      final Widget animatedGlyph = animating
          ? RepaintBoundary(
              child: FadeTransition(
                opacity: _curve!,
                child: ScaleTransition(scale: _scale!, child: glyph),
              ),
            )
          : glyph;
      if (!_copied && !animating) return animatedGlyph;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          animatedGlyph,
          const SizedBox(height: 1.5),
          BistreSavedHairlinePulse(
            active: _copied,
            color: okColor,
            width: widget.size,
          ),
        ],
      );
    }

    return BistreIconButton(
      icon: _copied || animating ? null : activeIcon,
      iconBuilder: _copied || animating ? buildGlyph : null,
      size: widget.size,
      dimension: widget.dimension,
      color: _copied ? okColor : widget.color,
      semanticsLabel: _copied
          ? (widget.copiedSemanticsLabel ?? widget.semanticsLabel)
          : widget.semanticsLabel,
      deferChrome: widget.deferChrome,
      onPressed: _handlePress,
    );
  }
}
