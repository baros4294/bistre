import 'dart:async';

import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../theme/bistre_theme.dart';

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
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _controller
        ..stop()
        ..value = widget.active ? 1.0 : 0.0;
      return;
    }
    unawaited(widget.active ? _controller.forward() : _controller.reverse());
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
    final accent = widget.color ?? BistreTheme.of(context).statusOk;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return widget.active
          ? SizedBox(
              width: widget.width,
              height: widget.height,
              child: ColoredBox(color: accent),
            )
          : const SizedBox.shrink();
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
    this.minTapSize,
    this.color,
    this.copiedColor,
    this.deferChrome = false,
  });

  final VoidCallback onCopy;
  final String semanticsLabel;
  final String? copiedSemanticsLabel;
  final ValueChanged<bool>? onCopiedChanged;
  final BistreUiIcon icon;
  final double size, dimension;
  final double? minTapSize;
  final Color? color, copiedColor;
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
      _morph
        ?..stop()
        ..value = 1.0;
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
    if (mounted && status == AnimationStatus.completed) setState(() {});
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
      minTapSize: widget.minTapSize,
      color: _copied ? okColor : widget.color,
      semanticsLabel: _copied
          ? (widget.copiedSemanticsLabel ?? widget.semanticsLabel)
          : widget.semanticsLabel,
      onPressed: _handlePress,
    );
  }
}
