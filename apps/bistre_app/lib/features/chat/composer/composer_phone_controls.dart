import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_action_buttons.dart';

export 'composer_action_buttons.dart';

/// Inherited scope exposing the enclosing composer sheet's [GlobalKey] so
/// popovers anchor vertically above the composer's top edge.
class ComposerPopoverAnchorScope extends InheritedWidget {
  const ComposerPopoverAnchorScope({
    super.key,
    required this.sheetKey,
    required super.child,
  });

  final GlobalKey sheetKey;

  static BuildContext? maybeOf(BuildContext context) {
    final scope = context
        .getInheritedWidgetOfExactType<ComposerPopoverAnchorScope>();
    final ctx = scope?.sheetKey.currentContext;
    return ctx != null && ctx.mounted ? ctx : null;
  }

  @override
  bool updateShouldNotify(ComposerPopoverAnchorScope oldWidget) =>
      sheetKey != oldWidget.sheetKey;
}

/// Elevated composer dock surface used by [FolioComposer].
Widget bistreComposerSheet(
  BistreThemeData theme, {
  Key? key,
  required bool focused,
  bool reduceMotionOverride = false,
  required Widget child,
}) {
  final idleBorder = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final decoration = BoxDecoration(
    color: theme.bgElevated,
    borderRadius: BistreRadius.modal,
    border: Border.all(color: focused ? theme.accentBrass : idleBorder),
    boxShadow: folioFloatingShadows(theme, focused: focused),
  );
  final Widget sheet = (theme.reducedEffects || reduceMotionOverride)
      ? DecoratedBox(key: key, decoration: decoration, child: child)
      : EaseDecoration(key: key, decoration: decoration, child: child);
  return RepaintBoundary(child: sheet);
}

/// Warm tonal fill blended over `bgElevated` for active composer pills and rows.
Color bistreComposerTonalFill(
  BistreThemeData theme,
  Color accent, {
  Color? reducedFallback,
}) => theme.reducedEffects
    ? (reducedFallback ?? theme.hoverTint)
    : BistreHsv.blendOver(
        accent.withValues(alpha: theme.isDark ? 0.16 : 0.10),
        theme.bgElevated,
      );

/// Shared animated pill chrome for composer toolbar triggers and popover rows,
/// snapping in 0 ms under reduced motion.
Widget buildComposerInteractivePill(
  BistreThemeData theme, {
  required bool open,
  required bool hovered,
  required bool reducedMotion,
  required Color accent,
  Color? restFill,
  Color? restBorder,
  Color? hoverBorder,
  bool bordered = true,
  required Widget child,
}) {
  final openFill = bistreComposerTonalFill(
    theme,
    accent,
    reducedFallback: bordered ? theme.bgSurface : theme.hoverTint,
  );
  final border = !bordered
      ? null
      : open
      ? (theme.reducedEffects ? theme.borderControl : accent)
      : hovered
      ? (theme.reducedEffects
            ? theme.borderControl
            : (hoverBorder ?? theme.borderHairline))
      : restBorder;
  final dec = BoxDecoration(
    color: open ? openFill : (hovered ? theme.hoverTint : restFill),
    borderRadius: BistreRadius.chip,
    border: border == null ? null : Border.all(color: border),
  );
  return reducedMotion
      ? DecoratedBox(decoration: dec, child: child)
      : EaseDecoration(decoration: dec, child: child);
}

/// Critically damped GPU-composited VSYNC optical state morph wrapper for the
/// composer Send/Stop CTA. Resolves instantaneously under reduced motion.
class _ComposerActionMorph extends StatefulWidget {
  const _ComposerActionMorph({
    required this.stateToken,
    required this.reduceMotionOverride,
    required this.child,
    this.animateOnMount = false,
  });

  final Object stateToken;
  final bool reduceMotionOverride, animateOnMount;
  final Widget child;

  @override
  State<_ComposerActionMorph> createState() => _ComposerActionMorphState();
}

class _ComposerActionMorphState extends State<_ComposerActionMorph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    value: 1.0,
  )..addStatusListener(_onStatus);
  bool _didMountTrigger = false;
  late final Animation<double> _scale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.90,
      ).chain(CurveTween(curve: Curves.easeInCubic)),
      weight: 28,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.90,
        end: 1.0,
      ).chain(CurveTween(curve: BistreMotion.easeOut)),
      weight: 72,
    ),
  ]).animate(_ctrl);
  late final Animation<double> _fade = Tween(
    begin: 0.72,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _ctrl, curve: BistreMotion.easeOut));

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _onStatus(AnimationStatus s) {
    if (mounted &&
        (s == AnimationStatus.completed || s == AnimationStatus.dismissed)) {
      setState(() {});
    }
  }

  void _pulseOrSnap() {
    if (_reduced) {
      if (_ctrl.isAnimating || _ctrl.value != 1.0)
        _ctrl
          ..stop()
          ..value = 1.0;
    } else {
      _ctrl.forward(from: 0.0).ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced) {
      _pulseOrSnap();
      _didMountTrigger = true;
    } else if (widget.animateOnMount && !_didMountTrigger) {
      _didMountTrigger = true;
      _ctrl.forward(from: 0.0).ignore();
    }
  }

  @override
  void didUpdateWidget(covariant _ComposerActionMorph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stateToken != widget.stateToken) _pulseOrSnap();
  }

  @override
  void dispose() {
    _ctrl
      ..removeStatusListener(_onStatus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduced || !_ctrl.isAnimating) return widget.child;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _fade,
        child: ScaleTransition(scale: _scale, child: widget.child),
      ),
    );
  }
}

/// Desktop composer trailing actions: icon-only Mic, icon-only Live voice, and circular
/// Send/Stop CTA that morphs smoothly between idle, ready (`accentWax`), and stop (`statusErr`).
class ComposerDesktopTrailingActions extends StatelessWidget {
  const ComposerDesktopTrailingActions({
    super.key,
    required this.textController,
    this.hasTextListenable,
    required this.hasAttachments,
    this.pendingQueueCount = 0,
    required this.streaming,
    required this.dictating,
    required this.canDictate,
    required this.canCaptureMic,
    required this.liveVoiceActive,
    required this.onSend,
    required this.onSteerNow,
    required this.onStop,
    required this.onDictate,
    required this.onToggleLive,
    this.compact = false,
    this.reduceMotionOverride = false,
  });

  final TextEditingController textController;
  final ValueListenable<bool>? hasTextListenable;
  final int pendingQueueCount;
  final bool hasAttachments,
      streaming,
      dictating,
      canDictate,
      canCaptureMic,
      liveVoiceActive,
      compact,
      reduceMotionOverride;
  final VoidCallback onSend, onSteerNow, onStop, onDictate, onToggleLive;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    if (hasTextListenable case final listenable?) {
      return ValueListenableBuilder<bool>(
        valueListenable: listenable,
        builder: (context, hasText, _) => _buildActions(context, l10n, hasText),
      );
    }
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: textController,
      builder: (context, value, _) =>
          _buildActions(context, l10n, value.text.trim().isNotEmpty),
    );
  }

  Widget _buildActions(
    BuildContext context,
    BistreLocalizationController l10n,
    bool hasText,
  ) {
    final theme = BistreTheme.of(context);
    final ready = hasText || hasAttachments;
    final cta = _ComposerActionMorph(
      stateToken: streaming ? 'stop' : (ready ? 'ready' : 'idle'),
      reduceMotionOverride: reduceMotionOverride,
      child: ComposerCircleAction(
        key: ValueKey(streaming ? 'composer_stop' : 'composer_send'),
        icon: streaming ? BistreUiIcon.stop : BistreUiIcon.send,
        primary: !streaming && ready,
        muted: !streaming && !ready,
        danger: streaming,
        reduceMotionOverride: reduceMotionOverride,
        size: 32,
        iconSize: streaming ? 13 : 15,
        semanticsLabel: l10n.t(
          streaming ? L10nKey.chatActionStop : L10nKey.shellComposerSend,
        ),
        onPressed: streaming ? onStop : onSend,
      ),
    );
    if (streaming) {
      return bistreWrap(
        [
          if (pendingQueueCount > 0)
            bistrePanel(
              bistreComposerTonalFill(theme, theme.statusWarn),
              radius: BistreRadius.chip,
              padding: BistreSpacing.xy(7, 4),
              child: bistreRow([
                BistreUiIcon.queue.glyph(12, theme.statusWarn),
                InkText.caption(
                  '$pendingQueueCount',
                  key: const Key('composer_steering_queue_count'),
                  color: theme.statusWarn,
                  fontWeight: FontWeight.w600,
                  tabularFigures: true,
                  singleLine: true,
                  textDirection: TextDirection.ltr,
                ),
              ], spacing: 4),
            ),
          if (ready)
            _ComposerActionMorph(
              stateToken: 'queue_group_ready',
              animateOnMount: true,
              reduceMotionOverride: reduceMotionOverride,
              child: bistreWrap(
                [
                  ComposerCircleAction(
                    key: const ValueKey('composer_queue'),
                    icon: BistreUiIcon.queue,
                    reduceMotionOverride: reduceMotionOverride,
                    size: 32,
                    iconSize: 15,
                    semanticsLabel: l10n.t(L10nKey.composerQueueAction),
                    onPressed: onSend,
                  ),
                  EngravedButton(
                    key: const ValueKey('composer_steer_now'),
                    label: l10n.t(L10nKey.composerSteerNowAction),
                    primary: true,
                    compact: true,
                    onPressed: onSteerNow,
                  ),
                ],
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                center: true,
              ),
            ),
          cta,
        ],
        spacing: 6,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        center: true,
      );
    }
    return bistreRow([
      if (canDictate)
        composerVoiceIconButton(
          context,
          BistreUiIcon.mic,
          dictating,
          L10nKey.composerVoiceDictate,
          onDictate,
          compact: compact,
        ),
      if (canCaptureMic)
        composerVoiceIconButton(
          context,
          BistreUiIcon.audioLines,
          liveVoiceActive,
          L10nKey.composerLiveVoicePill,
          onToggleLive,
          compact: compact,
        ),
      if (compact && (canDictate || canCaptureMic)) const SizedBox(width: 4),
      cta,
    ], spacing: compact ? 2 : 4);
  }
}
