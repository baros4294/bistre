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
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Editorial architectural composer dock used by [FolioComposer].
/// Anchored by a crisp 1 px hairline at rest (`borderControl` in High Contrast)
/// and a 2 px `accentBrass` keyboard focus frame with zero heavy drop shadows or glow.
Widget bistreComposerSheet(
  BistreThemeData theme, {
  Key? key,
  required bool focused,
  required Widget child,
}) {
  const outerRadius = BistreRadius.sheet;
  final idleBorder = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  return EaseDecoration(
    key: key,
    decoration: BoxDecoration(
      color: theme.bgElevated,
      borderRadius: outerRadius,
      border: Border.all(
        color: focused ? theme.accentBrass : idleBorder,
        width: focused ? 2.0 : 1.0,
      ),
      boxShadow: const <BoxShadow>[],
    ),
    child: child,
  );
}

/// Below this window width the composer is the phone form: one row (+, ring, field, action).

Widget _composerHitTarget(String tip, Widget child) => TapTargetExpander(
  minSize: minTapTarget,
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
    this.size = 36,
    this.iconSize = 16,
  });

  final BistreUiIcon icon;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final bool primary, muted, danger;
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
          return Listener(
            onPointerDown: enabled ? (_) => _setPressed(true) : null,
            onPointerUp: (_) => _setPressed(false),
            onPointerCancel: (_) => _setPressed(false),
            child: SizedBox.square(
              dimension: widget.size * iconScaleOf(context),
              child: EaseDecoration(
                decoration: BoxDecoration(
                  color: bg,
                  shape: BoxShape.circle,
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
                ),
                child: BistreMorphIcon(
                  widget.icon,
                  size: widget.iconSize,
                  color: fg,
                ).centered,
              ),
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
        focusBorderRadius: 10,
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
                borderRadius: const BorderRadius.all(Radius.circular(10)),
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
  });

  final Object stateToken;
  final bool reduceMotionOverride;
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
  );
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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl
        ..stop()
        ..value = 1.0;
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
      _ctrl.value = 1.0;
      return;
    }
    _ctrl.forward(from: 0.0).ignore();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return widget.child;
    }
    return ScaleTransition(scale: _scale, child: widget.child);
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
              if (ready) ...[
                ComposerCircleAction(
                  key: const ValueKey('composer_queue'),
                  icon: BistreUiIcon.queue,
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
      dictating = ctrl.voiceController.dictatingActive;
  return bistreWrap(
    [
      if (streaming && hasText)
        EngravedButton(
          label: l10n.t(L10nKey.composerSteerNowAction),
          compact: true,
          onPressed: onSteerNow,
        ),
      if (streaming)
        ComposerCircleAction(
          key: const ValueKey('composer_stop_phone'),
          icon: BistreUiIcon.stop,
          danger: true,
          iconSize: 13,
          semanticsLabel: l10n.t(L10nKey.chatActionStop),
          onPressed: () =>
              unawaited(ctrl.composerDraftController.cancelStreaming()),
        ),
      if (hasText || (!streaming && !BistreDesktopHost.canDictateOrCaptureMic))
        ComposerCircleAction(
          key: ValueKey(
            streaming ? 'composer_queue_phone' : 'composer_send_phone',
          ),
          icon: streaming ? BistreUiIcon.queue : BistreUiIcon.send,
          primary: hasText,
          semanticsLabel: l10n.t(
            streaming ? L10nKey.composerQueueAction : L10nKey.shellComposerSend,
          ),
          onPressed: hasText ? onSend : null,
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
