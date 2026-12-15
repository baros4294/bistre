import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Below this window width the composer is the phone form: one row (+, ring, field, action).

/// Circular icon-only action button (Send, Queue, Stop) following `design.md` §1.2
/// ("show, don't tell"): a 36x36 circle inside a full `minTapTarget` hit area with
/// `HoverHint` (mouse hover on desktop, long-press tooltip on mobile) and keyboard focus ring.
@visibleForTesting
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
  final bool primary;
  final bool muted;
  final bool danger;
  final double size;
  final double iconSize;
  @override
  State<ComposerCircleAction> createState() => _ComposerCircleActionState();
}

class _ComposerCircleActionState extends State<ComposerCircleAction> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = widget.onPressed != null;
    final bg = widget.primary && enabled
        ? theme.accentWax
        : widget.danger && enabled
        ? theme.statusErr.withValues(alpha: _hovered ? 0.22 : 0.14)
        : _hovered && enabled
        ? theme.hoverTint
        : theme.bgSurface;
    final fg = widget.primary && enabled
        ? theme.onAccentWax
        : widget.danger && enabled
        ? theme.statusErr
        : widget.muted || !enabled
        ? theme.inkMuted
        : theme.inkPrimary;
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: widget.semanticsLabel,
        child: PressFeedback(
          enabled: enabled,
          child: Semantics(
            button: true,
            enabled: enabled,
            label: widget.semanticsLabel,
            child: FocusableActionDetector(
              enabled: enabled,
              mouseCursor: enabled
                  ? SystemMouseCursors.click
                  : SystemMouseCursors.basic,
              onShowHoverHighlight: (v) => setState(() => _hovered = v),
              onShowFocusHighlight: (v) => setState(() => _focused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    widget.onPressed?.call();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onPressed,
                child: SizedBox.square(
                  dimension: widget.size,
                  child: EaseDecoration(
                    decoration: BoxDecoration(
                      color: bg,
                      shape: BoxShape.circle,
                      border: _focused
                          ? Border.all(color: theme.accentBrass, width: 2)
                          : widget.danger && enabled
                          ? Border.all(
                              color: theme.statusErr.withValues(alpha: 0.45),
                            )
                          : null,
                      boxShadow: widget.primary && enabled
                          ? theme.cardShadow
                          : null,
                    ),
                    child: Center(
                      child: BistreIcon(
                        widget.icon,
                        size: widget.iconSize,
                        color: fg,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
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

/// Borderless tonal ghost pill for secondary composer controls (`Tools`, `Thinking`) so the
/// elevated composer frame carries no redundant nested button borders.
class ComposerGhostChip extends StatefulWidget {
  const ComposerGhostChip({
    super.key,
    required this.leading,
    required this.label,
    required this.semanticsLabel,
    required this.onPressed,
    this.active = false,
  });

  final Widget leading;
  final String label;
  final String semanticsLabel;
  final VoidCallback onPressed;
  final bool active;

  @override
  State<ComposerGhostChip> createState() => _ComposerGhostChipState();
}

class _ComposerGhostChipState extends State<ComposerGhostChip> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasText = widget.label.isNotEmpty;
    final tonal = ComposerTrayPillScope.isTonal(context);
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: widget.semanticsLabel,
        child: PressFeedback(
          child: Semantics(
            button: true,
            label: widget.semanticsLabel,
            child: FocusableActionDetector(
              mouseCursor: SystemMouseCursors.click,
              onShowHoverHighlight: (v) => setState(() => _hovered = v),
              onShowFocusHighlight: (v) => setState(() => _focused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    widget.onPressed();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onPressed,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: tonal ? 30 : 32),
                  child: EaseDecoration(
                    decoration: BoxDecoration(
                      color: widget.active || _hovered
                          ? theme.hoverTint
                          : tonal
                          ? theme.bgElevated
                          : null,
                      borderRadius: BistreRadius.control,
                      border: _focused
                          ? Border.all(color: theme.accentBrass, width: 2)
                          : tonal
                          ? Border.all(
                              color: widget.active
                                  ? theme.accentBrass.withValues(alpha: 0.45)
                                  : theme.borderHairline,
                            )
                          : null,
                    ),
                    child: Padding(
                      padding: EdgeInsetsDirectional.symmetric(
                        horizontal: hasText ? (tonal ? 8 : 9) : 8,
                        vertical: tonal ? 4 : 5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          widget.leading,
                          if (hasText) ...[
                            const SizedBox(width: 6),
                            Flexible(
                              child: InkText(
                                widget.label,
                                role: InkTextRole.labelStrong,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                color: widget.active
                                    ? theme.inkPrimary
                                    : theme.inkSecondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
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

  final bool open;
  final bool marked;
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
          semanticsLabel: l10n.t(
            open ? L10nKey.composerToolsHide : L10nKey.composerToolsShow,
          ),
          onPressed: onToggle,
        ),
        if (marked && !open)
          PositionedDirectional(
            top: 6,
            end: 6,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.accentBrass,
                  shape: BoxShape.circle,
                ),
                child: const SizedBox.square(dimension: 6),
              ),
            ),
          ),
      ],
    );
  }
}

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
  });

  final TextEditingController textController;
  final bool hasAttachments;
  final bool streaming;
  final bool dictating;
  final bool canDictate;
  final bool canCaptureMic;
  final bool liveVoiceActive;
  final VoidCallback onSend;
  final VoidCallback onSteerNow;
  final VoidCallback onStop;
  final VoidCallback onDictate;
  final VoidCallback onToggleLive;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: textController,
      builder: (context, value, _) {
        final ready = value.text.trim().isNotEmpty || hasAttachments;
        if (streaming) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (ready) ...[
                ComposerCircleAction(
                  key: const ValueKey<String>('composer_queue'),
                  icon: BistreUiIcon.queue,
                  size: 34,
                  iconSize: 15,
                  semanticsLabel: l10n.t(L10nKey.composerQueueAction),
                  onPressed: onSend,
                ),
                const SizedBox(width: 6),
                EngravedButton(
                  key: const ValueKey<String>('composer_steer_now'),
                  label: l10n.t(L10nKey.composerSteerNowAction),
                  primary: true,
                  compact: true,
                  onPressed: onSteerNow,
                ),
                const SizedBox(width: 6),
              ],
              ComposerCircleAction(
                key: const ValueKey<String>('composer_stop'),
                icon: BistreUiIcon.stop,
                danger: true,
                size: 34,
                iconSize: 13,
                semanticsLabel: l10n.t(L10nKey.chatActionStop),
                onPressed: onStop,
              ),
            ],
          );
        }
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canDictate)
              BistreIconButton(
                icon: BistreUiIcon.mic,
                size: 15,
                dimension: 32,
                active: dictating,
                color: dictating ? theme.accentWax : theme.inkSecondary,
                semanticsLabel: l10n.t(L10nKey.composerVoiceDictate),
                onPressed: onDictate,
              ),
            if (canCaptureMic) ...[
              if (canDictate) const SizedBox(width: 2),
              BistreIconButton(
                icon: BistreUiIcon.audioLines,
                size: 15,
                dimension: 32,
                active: liveVoiceActive,
                color: liveVoiceActive ? theme.accentWax : theme.inkSecondary,
                semanticsLabel: l10n.t(L10nKey.composerLiveVoicePill),
                onPressed: onToggleLive,
              ),
            ],
            const SizedBox(width: 6),
            ComposerCircleAction(
              icon: BistreUiIcon.send,
              primary: ready,
              muted: !ready,
              size: 34,
              iconSize: 15,
              semanticsLabel: l10n.t(L10nKey.shellComposerSend),
              onPressed: onSend,
            ),
          ],
        );
      },
    );
  }
}

/// Phone composer: the one action at the end of the row. Empty field: bare voice mic icon.
/// Text typed: circular `accentWax` send arrow. A reply running: circular stop, plus
/// circular `accentWax` queue arrow once there is text.
class ComposerSendActions extends StatelessWidget {
  const ComposerSendActions({
    super.key,
    required this.streaming,
    required this.hasText,
    required this.dictating,
    this.canDictate = true,
    required this.onSend,
    required this.onStop,
    required this.onDictate,
  });

  final bool streaming;
  final bool hasText;
  final bool dictating;
  final bool canDictate;
  final VoidCallback onSend;
  final VoidCallback onStop;
  final VoidCallback onDictate;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final send = ComposerCircleAction(
      key: ValueKey<String>(
        streaming ? 'composer_queue_phone' : 'composer_send_phone',
      ),
      icon: streaming ? BistreUiIcon.queue : BistreUiIcon.send,
      primary: hasText,
      semanticsLabel: l10n.t(
        streaming ? L10nKey.composerQueueAction : L10nKey.shellComposerSend,
      ),
      onPressed: hasText ? onSend : null,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (streaming) ...[
          ComposerCircleAction(
            key: const ValueKey<String>('composer_stop_phone'),
            icon: BistreUiIcon.stop,
            danger: true,
            iconSize: 13,
            semanticsLabel: l10n.t(L10nKey.chatActionStop),
            onPressed: onStop,
          ),
          if (hasText) const SizedBox(width: 6),
        ],
        if (hasText || (!streaming && !canDictate))
          send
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
    );
  }
}
