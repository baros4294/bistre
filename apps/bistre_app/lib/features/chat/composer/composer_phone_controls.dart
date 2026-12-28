import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';

/// Compact mobile composer dock used by [FolioComposer].
/// Anchored by a constant 1 px hairline (`borderHairline` at rest, `borderControl`
/// in High Contrast, `accentBrass` on focus) with zero width jump, zero nested
/// box borders, zero drop shadows, and 0 ms instant snap under reduced motion.
Widget bistreComposerSheet(
  BistreThemeData theme, {
  Key? key,
  required bool focused,
  bool reduceMotionOverride = false,
  required Widget child,
}) {
  const outerRadius = BistreRadius.modal;
  final idleBorder = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final decoration = BoxDecoration(
    color: theme.bgSurface,
    borderRadius: outerRadius,
    border: Border.all(color: focused ? theme.accentBrass : idleBorder),
    boxShadow: const <BoxShadow>[],
  );
  final Widget sheet = (theme.reducedEffects || reduceMotionOverride)
      ? DecoratedBox(key: key, decoration: decoration, child: child)
      : EaseDecoration(key: key, decoration: decoration, child: child);
  return RepaintBoundary(child: sheet);
}

/// Below this window width the composer is the phone form: one row (+, ring, field, action).

Widget _composerHitTarget(String tip, Widget child) => AdaptiveTapTarget(
  child: HoverHint(message: tip, child: child),
);

/// Circular icon-only action button (Send, Queue, Stop) following `DESIGN.md` §1.2
/// ("show, don't tell"): a 36x36 circle inside a full `minTapTarget` hit area with
/// `HoverHint` (mouse hover on desktop, long-press tooltip on mobile) and keyboard focus ring.
class ComposerCircleAction extends StatefulWidget {
  const ComposerCircleAction({
    super.key,
    required this.icon,
    required this.semanticsLabel,
    required this.onPressed,
    this.primary = false,
    this.muted = false,
    this.danger = false,
    this.reduceMotionOverride = false,
    this.size = 36,
    this.iconSize = 16,
  });

  final BistreUiIcon icon;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final bool primary, muted, danger, reduceMotionOverride;
  final double size, iconSize;

  @override
  State<ComposerCircleAction> createState() => _ComposerCircleActionState();
}

class _ComposerCircleActionState extends State<ComposerCircleAction> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = widget.onPressed != null;
    final isPrimary = widget.primary && enabled;
    final isDanger = widget.danger && enabled;
    final isMuted = widget.muted || !enabled;
    final fg = isPrimary
        ? theme.onAccentWax
        : isDanger
        ? theme.statusErr
        : isMuted
        ? theme.inkMuted
        : theme.inkPrimary;
    return _composerHitTarget(
      widget.semanticsLabel,
      BistreInteractive(
        onTap: widget.onPressed,
        enabled: enabled,
        semanticsLabel: widget.semanticsLabel,
        pressScale: 0.96,
        hoverScale: 1.012,
        showDefaultFocusRing: false,
        builder: (_, hovered, focused) {
          final bg = isPrimary
              ? (_pressed || hovered
                    ? opaqueStateFill(
                        theme.accentWax,
                        onFill: theme.onAccentWax,
                        amount: _pressed ? 0.14 : 0.07,
                      )
                    : theme.accentWax)
              : isDanger
              ? theme.statusErr.withValues(
                  alpha: _pressed ? 0.28 : (hovered ? 0.22 : 0.13),
                )
              : isMuted
              ? (hovered && enabled
                    ? theme.hoverTint
                    : theme.reducedEffects
                    ? theme.bgSurface
                    : theme.bgSurface.withValues(
                        alpha: theme.isDark ? 0.55 : 0.65,
                      ))
              : (_pressed || hovered
                    ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                    : theme.bgSurface);
          final outline = theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline;
          final reduce = BistreMotion.shouldReduceMotion(
            context,
            reduceMotionOverride: widget.reduceMotionOverride,
          );
          final decoration = BoxDecoration(
            color: bg,
            borderRadius: BistreRadius.control,
            border: isDanger
                ? Border.all(
                    color: theme.statusErr.withValues(
                      alpha: theme.reducedEffects ? 1.0 : 0.45,
                    ),
                  )
                : !isPrimary
                ? Border.all(color: outline)
                : null,
            boxShadow: enabled && focused
                ? dualFocusRingShadows(
                    theme,
                    baseShadows: isPrimary
                        ? theme.cardShadow
                        : const <BoxShadow>[],
                  )
                : (isPrimary ? theme.cardShadow : null),
          );
          final glyph = BistreMorphIcon(
            widget.icon,
            size: widget.iconSize,
            color: fg,
            reduceMotionOverride: widget.reduceMotionOverride,
          ).centered;
          return Listener(
            onPointerDown: enabled ? (_) => _setPressed(true) : null,
            onPointerUp: (_) => _setPressed(false),
            onPointerCancel: (_) => _setPressed(false),
            child: SizedBox.square(
              dimension: widget.size * iconScaleOf(context),
              child: reduce
                  ? DecoratedBox(decoration: decoration, child: glyph)
                  : EaseDecoration(decoration: decoration, child: glyph),
            ),
          );
        },
      ),
    );
  }
}

/// Borderless ghost trigger for secondary composer controls (`Tools`, `Thinking`, `Format`).
/// Sits directly on the composer dock surface at rest (no idle fill or box border), showing
/// soft tonal feedback only on hover, press, keyboard focus, or while its popover is open.
class ComposerGhostChip extends StatefulWidget {
  const ComposerGhostChip({
    super.key,
    required this.leading,
    required this.label,
    required this.semanticsLabel,
    required this.onPressed,
    this.tooltip,
    this.active = false,
    this.expanded,
  });

  final Widget leading;
  final String label, semanticsLabel;
  final String? tooltip;
  final VoidCallback onPressed;
  final bool active;
  final bool? expanded;

  @override
  State<ComposerGhostChip> createState() => _ComposerGhostChipState();
}

class _ComposerGhostChipState extends State<ComposerGhostChip> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasText = widget.label.isNotEmpty;
    final isOpen = widget.expanded == true;
    return _composerHitTarget(
      widget.tooltip ?? widget.semanticsLabel,
      BistreInteractive(
        onTap: widget.onPressed,
        semanticsLabel: widget.semanticsLabel,
        expanded: widget.expanded,
        pressScale: 0.96,
        hoverScale: 1.012,
        focusBorderRadius: BistreRadius.r6,
        builder: (_, hovered, _) {
          final openFill = theme.reducedEffects
              ? theme.hoverTint
              : BistreHsv.blendOver(
                  theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.16 : 0.10,
                  ),
                  theme.bgElevated,
                );
          final pressedFill = theme.reducedEffects
              ? theme.hoverTint
              : BistreHsv.blendOver(
                  theme.hoverTint,
                  theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.65),
                );
          final Color? bg = isOpen
              ? openFill
              : _pressed
              ? pressedFill
              : hovered
              ? theme.hoverTint
              : null;
          final Border? border = isOpen
              ? Border.all(color: theme.accentBrass)
              : (hovered || _pressed) && theme.reducedEffects
              ? Border.all(color: theme.borderControl)
              : null;
          return Listener(
            onPointerDown: (_) => _setPressed(true),
            onPointerUp: (_) => _setPressed(false),
            onPointerCancel: (_) => _setPressed(false),
            child: EaseDecoration(
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BistreRadius.chip,
                border: border,
              ),
              child: BistreSpacing.xy(hasText ? 7 : 6, 4).pad(
                bistreRow([
                  widget.leading,
                  if (hasText)
                    InkText.label(
                      widget.label,
                      softWrap: false,
                      color: widget.active || isOpen
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                      singleLine: true,
                    ).flexible,
                ], spacing: 5),
              ),
            ).constrain(minHeight: 30),
          );
        },
      ),
    );
  }
}

/// Phone composer: the + that opens and closes the tray of occasional controls (attach,
/// tools, thinking, live voice). [marked] puts a small dot on it while a tray setting is not
/// at its default, so that state stays visible with the tray closed.
class ComposerTrayToggle extends StatelessWidget {
  const ComposerTrayToggle({
    super.key,
    required this.open,
    required this.marked,
    required this.onToggle,
  });

  final bool open, marked;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        BistreIconButton(
          icon: open ? BistreUiIcon.close : BistreUiIcon.plus,
          size: 16,
          dimension: 36,
          active: open,
          expanded: open,
          semanticsLabel: l10n.t(
            open ? L10nKey.composerToolsHide : L10nKey.composerToolsShow,
          ),
          onPressed: onToggle,
        ),
        if (marked && !open)
          PositionedDirectional(
            top: 6,
            end: 6,
            child: IgnorePointer(child: bistreDot(theme.accentBrass, 6)),
          ),
      ],
    );
  }
}

/// Icon button for composer voice controls (mic / live voice).
Widget composerVoiceIconButton(
  BuildContext context,
  BistreUiIcon icon,
  bool active,
  L10nKey labelKey,
  VoidCallback onPressed, {
  bool compact = false,
}) => BistreIconButton(
  icon: icon,
  size: 15,
  dimension: compact ? 28 : 32,
  borderRadius: BistreRadius.chip,
  active: active,
  color: active
      ? BistreTheme.of(context).accentWax
      : BistreTheme.of(context).inkSecondary,
  semanticsLabel: BistreLocalizations.of(context).t(labelKey),
  onPressed: onPressed,
);

/// Critically damped GPU-composited VSYNC optical state morph wrapper for the
/// composer Send/Stop CTA. Pulses smoothly on state transitions while keeping
/// child identity stable, and resolves instantaneously under reduced motion.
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
  late final Animation<double> _fade = Tween<double>(
    begin: 0.72,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _ctrl, curve: BistreMotion.easeOut));

  void _onStatus(AnimationStatus status) {
    if (mounted &&
        (status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed)) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      if (_ctrl.isAnimating) {
        _ctrl
          ..stop()
          ..value = 1.0;
      }
      _didMountTrigger = true;
      return;
    }
    if (widget.animateOnMount && !_didMountTrigger) {
      _didMountTrigger = true;
      _ctrl.forward(from: 0.0).ignore();
    }
  }

  @override
  void didUpdateWidget(covariant _ComposerActionMorph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stateToken == widget.stateToken) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _ctrl
        ..stop()
        ..value = 1.0;
      return;
    }
    _ctrl.forward(from: 0.0).ignore();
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
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced || !_ctrl.isAnimating) {
      return widget.child;
    }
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
    required this.hasAttachments,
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
    return ValueListenableBuilder(
      valueListenable: textController,
      builder: (context, value, _) {
        final ready = value.text.trim().isNotEmpty || hasAttachments;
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
            size: 34,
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
                        size: 34,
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
          cta,
        ], spacing: compact ? 2 : 4);
      },
    );
  }
}

/// Phone composer: the one action at the end of the row. Empty field: bare voice mic icon.
/// Text typed: circular `accentWax` send arrow. A reply running: circular stop, plus
/// circular `accentWax` queue arrow once there is text.
Widget buildComposerSendActions(
  BuildContext context,
  FolioController ctrl, {
  required bool hasText,
  required VoidCallback onSend,
  required VoidCallback onSteerNow,
  required VoidCallback onDictate,
}) {
  final theme = BistreTheme.of(context),
      l10n = BistreLocalizations.of(context),
      streaming = ctrl.isStreaming,
      dictating = ctrl.voiceController.dictatingActive,
      reduce = ctrl.reduceMotionOverride;
  return bistreWrap(
    [
      if (streaming && hasText)
        _ComposerActionMorph(
          stateToken: 'steer_phone_ready',
          animateOnMount: true,
          reduceMotionOverride: reduce,
          child: EngravedButton(
            label: l10n.t(L10nKey.composerSteerNowAction),
            compact: true,
            onPressed: onSteerNow,
          ),
        ),
      if (streaming)
        _ComposerActionMorph(
          stateToken: 'stop_phone',
          reduceMotionOverride: reduce,
          child: ComposerCircleAction(
            key: const ValueKey('composer_stop_phone'),
            icon: BistreUiIcon.stop,
            danger: true,
            reduceMotionOverride: reduce,
            iconSize: 13,
            semanticsLabel: l10n.t(L10nKey.chatActionStop),
            onPressed: () =>
                unawaited(ctrl.composerDraftController.cancelStreaming()),
          ),
        ),
      if (hasText || (!streaming && !BistreHostBridge.canDictateOrCaptureMic))
        _ComposerActionMorph(
          stateToken: streaming
              ? 'queue_phone'
              : (hasText ? 'send_phone_ready' : 'send_phone_idle'),
          reduceMotionOverride: reduce,
          child: ComposerCircleAction(
            key: ValueKey(
              streaming ? 'composer_queue_phone' : 'composer_send_phone',
            ),
            icon: streaming ? BistreUiIcon.queue : BistreUiIcon.send,
            primary: hasText,
            reduceMotionOverride: reduce,
            semanticsLabel: l10n.t(
              streaming
                  ? L10nKey.composerQueueAction
                  : L10nKey.shellComposerSend,
            ),
            onPressed: hasText ? onSend : null,
          ),
        )
      else if (!streaming)
        BistreIconButton(
          icon: BistreUiIcon.mic,
          size: 16,
          dimension: 36,
          active: dictating,
          color: dictating ? theme.accentWax : theme.inkSecondary,
          semanticsLabel: l10n.t(L10nKey.composerVoiceDictate),
          onPressed: onDictate,
        ),
    ],
    spacing: 6,
    alignment: WrapAlignment.end,
    center: true,
  );
}
