import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_primitives.dart';

/// Visual cadence for [FolioSkeletonRows] so placeholder geometry matches settled rows.
enum FolioSkeletonStyle {
  /// Borderless setting rows separated by hairline [FolioDivider]s (e.g. Spend breakdown).
  listRows,

  /// Elevated parchment cards separated by vertical spacing (e.g. Studio files, search hits).
  cards,
}

/// Calm parchment skeleton placeholder rows that pulse gently during initial async loads
/// and stop shimmer motion immediately when Reduce motion is active.
class FolioSkeletonRows extends StatefulWidget {
  const FolioSkeletonRows({
    super.key,
    this.rowCount = 3,
    this.style = FolioSkeletonStyle.listRows,
    this.reduceMotionOverride = false,
  });

  final int rowCount;
  final FolioSkeletonStyle style;
  final bool reduceMotionOverride;

  @override
  State<FolioSkeletonRows> createState() => _FolioSkeletonRowsState();
}

class _FolioSkeletonRowsState extends State<FolioSkeletonRows>
    with SingleTickerProviderStateMixin {
  static const Duration _kPulseDuration = Duration(milliseconds: 900);
  static const List<({double primary, double secondary, double trailing})>
  _kRowSpecs = <({double primary, double secondary, double trailing})>[
    (primary: 0.44, secondary: 0.28, trailing: 56),
    (primary: 0.36, secondary: 0.24, trailing: 48),
    (primary: 0.48, secondary: 0.32, trailing: 56),
  ];

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _kPulseDuration,
    value: 0,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant FolioSkeletonRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  void _syncMotion() {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (_reduceMotion) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0;
    } else if (!_controller.isAnimating) {
      unawaited(_controller.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _bar(Color color, {required double height, double? width}) =>
      DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(6),
        ),
        child: SizedBox(width: width, height: height),
      );

  Widget _buildRow(BistreThemeData theme, int index, double pulseOpacity) {
    final spec = _kRowSpecs[index % _kRowSpecs.length];
    final primaryColor = BistreHsv.lerpColor(
      theme.bgSurface,
      theme.borderControl,
      0.42,
    ).withValues(alpha: pulseOpacity);
    final secondaryColor = theme.bgSurface.withValues(alpha: pulseOpacity);
    final trailingBar = widget.style == FolioSkeletonStyle.listRows
        ? Padding(
            padding: const EdgeInsetsDirectional.only(start: BistreSpacing.s16),
            child: _bar(primaryColor, height: 14, width: spec.trailing),
          )
        : null;

    final inner = Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              FractionallySizedBox(
                widthFactor: spec.primary,
                alignment: AlignmentDirectional.centerStart,
                child: _bar(primaryColor, height: 14),
              ),
              const SizedBox(height: BistreSpacing.s8),
              FractionallySizedBox(
                widthFactor: spec.secondary,
                alignment: AlignmentDirectional.centerStart,
                child: _bar(secondaryColor, height: 10),
              ),
            ],
          ),
        ),
        ?trailingBar,
      ],
    );

    if (widget.style == FolioSkeletonStyle.cards) {
      return FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: 8,
        child: inner,
      );
    }
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: BistreSpacing.s16,
        vertical: 14,
      ),
      child: inner,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final count = widget.rowCount.clamp(1, 8);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final opacity = _reduceMotion
            ? 1.0
            : 1.0 - (0.45 * Curves.easeInOut.transform(_controller.value));
        return ExcludeSemantics(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < count; i++) ...[
                if (i > 0)
                  widget.style == FolioSkeletonStyle.cards
                      ? const SizedBox(height: BistreSpacing.s8)
                      : const FolioDivider(),
                _buildRow(theme, i, opacity),
              ],
            ],
          ),
        );
      },
    );
  }
}
