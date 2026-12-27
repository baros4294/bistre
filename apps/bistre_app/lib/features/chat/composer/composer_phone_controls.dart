import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Sculpted floating editorial composer dock used by [FolioComposer].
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
        width: focused ? (theme.reducedEffects ? 2.0 : 1.5) : 1.0,
      ),
      boxShadow: folioFloatingShadows(theme, focused: focused),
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
                  border: focused && !isPrimary
                      ? Border.all(color: theme.accentBrass, width: 2)
                      : isDanger
                      ? Border.all(
                          color: theme.statusErr.withValues(
                            alpha: theme.reducedEffects ? 1.0 : 0.45,
                          ),
                        )
                      : !isPrimary
                      ? Border.all(color: outline)
                      : null,
                  boxShadow: !isPrimary
                      ? null
                      : focused
                      ? dualFocusRingShadows(
                          theme,
                          baseShadows: theme.cardShadow,
                        )
                      : theme.cardShadow,
                ),
                child: BistreIcon(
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

/// Marks a phone composer tray so descendant [ComposerGhostChip]s render as crisp
/// elevated tonal pills (`bgElevated` + hairline border) atop the tray surface.
class ComposerTrayPillScope extends InheritedWidget {
  const ComposerTrayPillScope({super.key, required super.child});

  static bool isTonal(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ComposerTrayPillScope>() !=
      null;

  @override
  bool updateShouldNotify(covariant ComposerTrayPillScope oldWidget) => false;
}

/// Marks the expanded mobile composer dock so descendant [ComposerModelPill] and
/// [ComposerGhostChip] controls render as calm, borderless ghost triggers at rest
/// (eliminating nested pill clutter while preserving active/focus/High-Contrast borders).
class ComposerQuietControlsScope extends InheritedWidget {
  const ComposerQuietControlsScope({super.key, required super.child});

  static bool isQuiet(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ComposerQuietControlsScope>() !=
      null;

  @override
  bool updateShouldNotify(covariant ComposerQuietControlsScope oldWidget) =>
      false;
}

/// Borderless tonal ghost pill for secondary composer controls (`Tools`, `Thinking`) so the
/// elevated composer frame carries no redundant nested button borders.
class ComposerGhostChip extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasText = label.isNotEmpty;
    final tonal = ComposerTrayPillScope.isTonal(context);
    final quiet = ComposerQuietControlsScope.isQuiet(context);
    final quietResting = quiet && !theme.reducedEffects;
    return _composerHitTarget(
      tooltip ?? semanticsLabel,
      BistreInteractive(
        onTap: onPressed,
        semanticsLabel: semanticsLabel,
        expanded: expanded,
        pressScale: 0.96,
        hoverScale: 1.012,
        showDefaultFocusRing: false,
        builder: (_, hovered, focused) {
          final restingFill = quietResting
              ? const Color(0x00000000)
              : tonal
              ? theme.bgElevated
              : theme.reducedEffects
              ? theme.bgSurface
              : theme.bgSurface.withValues(alpha: theme.isDark ? 0.62 : 0.72);
          final activeFill = theme.reducedEffects
              ? theme.hoverTint
              : BistreHsv.blendOver(
                  theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.18 : 0.11,
                  ),
                  theme.bgElevated,
                );
          final Border? border = focused
              ? Border.all(color: theme.accentBrass, width: 2)
              : active
              ? Border.all(
                  color: quietResting
                      ? theme.accentBrass.withValues(alpha: 0.45)
                      : theme.accentBrass,
                )
              : quietResting
              ? null
              : Border.all(
                  color: (tonal || theme.reducedEffects)
                      ? theme.borderControl
                      : theme.borderHairline.withValues(
                          alpha: theme.borderHairline.a * 0.85,
                        ),
                );
          return EaseDecoration(
            decoration: BoxDecoration(
              color: active
                  ? activeFill
                  : hovered
                  ? (quietResting
                        ? theme.hoverTint
                        : BistreHsv.blendOver(theme.hoverTint, restingFill))
                  : restingFill,
              borderRadius: BorderRadius.all(
                Radius.circular(quietResting ? 8 : 10),
              ),
              border: border,
            ),
            child:
                BistreSpacing.xy(
                  hasText
                      ? (quietResting ? 7 : (tonal ? 8 : 9))
                      : (quietResting ? 6 : 8),
                  quietResting ? 3 : 4,
                ).pad(
                  bistreRow([
                    leading,
                    if (hasText)
                      InkText.label(
                        label,
                        softWrap: false,
                        color: active ? theme.inkPrimary : theme.inkSecondary,
                        singleLine: true,
                      ).flexible,
                  ], spacing: 5),
                ),
          ).constrain(minHeight: quietResting ? 28 : 30);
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
  VoidCallback onPressed,
) => BistreIconButton(
  icon: icon,
  size: 15,
  dimension: 32,
  active: active,
  color: active
      ? BistreTheme.of(context).accentWax
      : BistreTheme.of(context).inkSecondary,
  semanticsLabel: BistreLocalizations.of(context).t(labelKey),
  onPressed: onPressed,
);

/// Desktop composer trailing actions: icon-only Mic, icon-only Live voice, and circular
/// Send button (`accentWax` circle when ready, quiet circle when empty); while streaming,
/// shows circular Stop alone until follow-up text or attachments are entered.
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
    this.reduceMotionOverride = false,
  });

  final TextEditingController textController;
  final bool hasAttachments,
      streaming,
      dictating,
      canDictate,
      canCaptureMic,
      liveVoiceActive,
      reduceMotionOverride;
  final VoidCallback onSend, onSteerNow, onStop, onDictate, onToggleLive;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return ValueListenableBuilder(
      valueListenable: textController,
      builder: (context, value, _) {
        final ready = value.text.trim().isNotEmpty || hasAttachments;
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
              FolioFadeSlide(
                key: const ValueKey('composer_stop_motion'),
                beginOffset: Offset.zero,
                beginScale: 0.88,
                fade: true,
                duration: BistreMotion.arriving,
                reduceMotionOverride: reduceMotionOverride,
                child: ComposerCircleAction(
                  key: const ValueKey('composer_stop'),
                  icon: BistreUiIcon.stop,
                  danger: true,
                  size: 34,
                  iconSize: 13,
                  semanticsLabel: l10n.t(L10nKey.chatActionStop),
                  onPressed: onStop,
                ),
              ),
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
            ),
          if (canCaptureMic)
            composerVoiceIconButton(
              context,
              BistreUiIcon.audioLines,
              liveVoiceActive,
              L10nKey.composerLiveVoicePill,
              onToggleLive,
            ),
          FolioFadeSlide(
            key: ValueKey('composer_send_motion_$ready'),
            beginOffset: Offset.zero,
            beginScale: 0.88,
            fade: true,
            duration: BistreMotion.arriving,
            reduceMotionOverride: reduceMotionOverride,
            child: ComposerCircleAction(
              icon: BistreUiIcon.send,
              primary: ready,
              muted: !ready,
              size: 34,
              iconSize: 15,
              semanticsLabel: l10n.t(L10nKey.shellComposerSend),
              onPressed: onSend,
            ),
          ),
        ], spacing: 4);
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
