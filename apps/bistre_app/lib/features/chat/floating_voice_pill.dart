import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/bistre_icons.dart';
import '../../design/bistre_motion_widgets.dart';
import '../../design/bistre_theme.dart';
import '../../design/hover_hint.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';

/// Compact single-row floating control capsule for OS dictation and Live Voice sessions.
/// Stacks cleanly above the composer alongside the icon-only Jump to latest button inside one
/// centered column so the two floating controls never overlap or wrap into a second row.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.dictatingActive ||
      ctrl.dictationPaused ||
      ctrl.liveVoiceActive ||
      ctrl.liveVoiceError != null;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: controller.voiceState,
      builder: (context, _, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final ctrl = controller;
    if (!shows(ctrl)) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final mediaWidth = MediaQuery.sizeOf(context).width;
    final scaledBody = MediaQuery.textScalerOf(context).scale(14);
    final isLive = ctrl.liveVoiceActive || ctrl.liveVoiceError != null;
    final hasError = ctrl.liveVoiceError != null;
    final isActivelyListening = !hasError && !ctrl.dictationPaused;
    final showHandsFreeSeal =
        isLive &&
        ctrl.liveVoiceHandsFree &&
        mediaWidth >= 480 &&
        scaledBody <= 20;

    final String statusText;
    if (hasError) {
      statusText = l10n.tRawKey(ctrl.liveVoiceError!);
    } else if (isLive) {
      if (ctrl.liveVoiceTranscript.isNotEmpty) {
        statusText = l10n.t(L10nKey.composerLiveVoiceLine, <String, Object?>{
          'speaker': ctrl.liveVoiceTranscriptIsUser
              ? l10n.t(L10nKey.shellRoleUser)
              : l10n.t(L10nKey.shellRoleAssistant),
          'text': l10n.isolate(ctrl.liveVoiceTranscript),
        });
      } else {
        statusText = l10n.t(
          ctrl.liveVoiceState == 'connecting'
              ? L10nKey.composerLiveVoiceConnecting
              : L10nKey.voicePillListening,
        );
      }
    } else {
      statusText = l10n.t(
        ctrl.dictationPaused
            ? L10nKey.voicePillPaused
            : L10nKey.voicePillListening,
      );
    }

    final pauseResumeLabel = l10n.t(
      ctrl.dictationPaused
          ? L10nKey.voicePillResumeMic
          : L10nKey.voicePillPauseMic,
    );
    final startLiveLabel = l10n.t(L10nKey.voicePillStartLive);
    final stopLabel = l10n.t(L10nKey.voicePillStop);
    final continueLiveLabel = l10n.t(L10nKey.voicePillContinue);
    final endLiveLabel = l10n.t(L10nKey.voicePillEndLive);

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (mediaWidth - 32).clamp(220.0, 480.0),
      ),
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: 22,
        padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 6, 5),
        boxShadow: theme.floatingShadow,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isActivelyListening)
              StreamingPulseDot(
                color: theme.accentWax,
                size: 7,
                reduceMotionOverride: ctrl.reduceMotionOverride,
              )
            else
              SizedBox.square(
                dimension: 7,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: hasError ? theme.statusErr : theme.inkMuted,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            const SizedBox(width: BistreSpacing.s8),
            Flexible(
              flex: 2,
              child: InkText(
                statusText,
                role: InkTextRole.captionMeta,
                color: hasError ? theme.statusErr : theme.inkPrimary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (showHandsFreeSeal) ...[
              const SizedBox(width: BistreSpacing.s8),
              WaxSealBadge(label: l10n.t(L10nKey.voicePillHandsFreeMode)),
            ],
            const SizedBox(width: BistreSpacing.s8),
            SizedBox(
              width: 1,
              height: 18,
              child: DecoratedBox(
                decoration: BoxDecoration(color: theme.borderHairline),
              ),
            ),
            const SizedBox(width: BistreSpacing.s4),
            if (!isLive) ...[
              Flexible(
                flex: 3,
                child: _PillTextAction(
                  label: pauseResumeLabel,
                  onPressed: () => unawaited(
                    ctrl.dictationPaused
                        ? ctrl.resumeDictation()
                        : ctrl.pauseDictation(),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              HoverHint(
                message: startLiveLabel,
                child: BistreIconButton(
                  icon: BistreUiIcon.audioLines,
                  size: 15,
                  dimension: 34,
                  color: theme.accentWax,
                  semanticsLabel: startLiveLabel,
                  onPressed: () =>
                      unawaited(ctrl.escalateDictationToLiveVoice()),
                ),
              ),
              const SizedBox(width: 2),
              HoverHint(
                message: stopLabel,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.bgSurface,
                    shape: BoxShape.circle,
                  ),
                  child: BistreIconButton(
                    icon: ctrl.dictationPaused
                        ? BistreUiIcon.close
                        : BistreUiIcon.stop,
                    size: 14,
                    dimension: 34,
                    color: theme.inkPrimary,
                    semanticsLabel: stopLabel,
                    onPressed: () => unawaited(ctrl.stopDictation()),
                  ),
                ),
              ),
            ] else ...[
              if (ctrl.liveVoiceHandsFree && !hasError) ...[
                HoverHint(
                  message: continueLiveLabel,
                  child: BistreIconButton(
                    icon: BistreUiIcon.mic,
                    size: 15,
                    dimension: 34,
                    color: theme.accentWax,
                    semanticsLabel: continueLiveLabel,
                    onPressed: () => unawaited(ctrl.runHandsFreeVoiceTurn()),
                  ),
                ),
                const SizedBox(width: 2),
              ],
              HoverHint(
                message: endLiveLabel,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.bgSurface,
                    shape: BoxShape.circle,
                  ),
                  child: BistreIconButton(
                    icon: BistreUiIcon.stop,
                    size: 14,
                    dimension: 34,
                    color: theme.statusErr,
                    semanticsLabel: endLiveLabel,
                    onPressed: () => unawaited(ctrl.stopLiveVoice()),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Borderless single-line text action inside [FloatingVoicePill] with hover tint, keyboard
/// focus ring, and an expanded accessible tap target.
class _PillTextAction extends StatefulWidget {
  const _PillTextAction({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  State<_PillTextAction> createState() => _PillTextActionState();
}

class _PillTextActionState extends State<_PillTextAction> {
  bool _hovered = false;
  bool _focused = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: widget.label,
        child: PressFeedback(
          child: Semantics(
            button: true,
            label: widget.label,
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
                onTapDown: (_) => setState(() => _pressed = true),
                onTapUp: (_) {
                  setState(() => _pressed = false);
                  widget.onPressed();
                },
                onTapCancel: () => setState(() => _pressed = false),
                child: EaseDecoration(
                  decoration: BoxDecoration(
                    color: _pressed || _hovered ? theme.hoverTint : null,
                    borderRadius: BorderRadius.circular(16),
                    border: _focused
                        ? Border.all(color: theme.accentBrass, width: 2)
                        : null,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 32),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: InkText(
                          widget.label,
                          role: InkTextRole.captionMeta,
                          color: theme.inkSecondary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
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

/// Compact circular icon-only down-arrow pill (`Jump to latest`) with vsync spring enter
/// and exit so it never obscures the feed or overlaps the floating voice pill.
class JumpToLatestPill extends StatelessWidget {
  const JumpToLatestPill({
    super.key,
    required this.visible,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible;
  final bool reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    final dur = BistreMotion.overlayDuration(
      context,
      reduceMotionOverride: reduceMotionOverride,
    );

    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1.0 : 0.0,
        duration: dur,
        child: AnimatedScale(
          scale: visible ? 1.0 : 0.85,
          duration: dur,
          curve: BistreMotion.easeOut,
          child: HoverHint(
            message: label,
            child: Semantics(
              button: true,
              label: label,
              child: FolioSurface(
                tone: FolioTone.elevated,
                borderRadius: 999,
                padding: EdgeInsetsDirectional.zero,
                boxShadow: theme.floatingShadow,
                child: BistreIconButton(
                  icon: BistreUiIcon.chevronDown,
                  size: 16,
                  dimension: 36,
                  color: theme.inkPrimary,
                  semanticsLabel: label,
                  onPressed: onPressed,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
