import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Compact single-row floating control capsule for OS dictation and Live Voice sessions.
/// Stacks cleanly above the composer alongside the icon-only Jump to latest button inside one
/// centered column so the two floating controls never overlap or wrap into a second row.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.voiceController.dictatingActive ||
      ctrl.voiceController.dictationPaused ||
      ctrl.voiceController.liveVoiceActive ||
      ctrl.voiceController.liveVoiceConnecting ||
      ctrl.voiceController.liveVoiceError != null;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.voiceControlsState,
    builder: (context, _, _) => _buildBody(context),
  );

  Widget _buildBody(BuildContext context) {
    final ctrl = controller;
    if (!shows(ctrl)) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final mediaWidth = MediaQuery.sizeOf(context).width;
    final scaledBody = MediaQuery.textScalerOf(context).scale(14);
    final hasError = ctrl.voiceController.liveVoiceError != null;
    final isLive =
        ctrl.voiceController.liveVoiceActive ||
        ctrl.voiceController.liveVoiceConnecting ||
        hasError;
    final isActivelyListening =
        !hasError && !ctrl.voiceController.dictationPaused;
    final showHandsFreeSeal =
        isLive &&
        ctrl.voiceController.liveVoiceHandsFree &&
        mediaWidth >= 480 &&
        scaledBody <= 20;

    final fallbackStatusText = hasError
        ? l10n.tRawKey(ctrl.voiceController.liveVoiceError!)
        : l10n.t(
            isLive && ctrl.voiceController.liveVoiceState == 'connecting'
                ? L10nKey.composerLiveVoiceConnecting
                : !isLive && ctrl.voiceController.dictationPaused
                ? L10nKey.voicePillPaused
                : L10nKey.voicePillListening,
          );

    return FolioSurface(
      tone: FolioTone.elevated,
      borderRadius: BistreRadius.pill,
      padding: BistreSpacing.steb(12, 5, 6, 5),
      boxShadow: theme.floatingShadow,
      child: bistreRow([
        if (isActivelyListening)
          StreamingPulseDot(
            color: theme.accentWax,
            size: 7,
            reduceMotionOverride: ctrl.reduceMotionOverride,
          )
        else
          bistreDot(hasError ? theme.statusErr : theme.inkMuted, 7),
        const SizedBox(width: BistreSpacing.s8),
        Flexible(
          flex: 2,
          child: ValueListenableBuilder<int>(
            valueListenable: ctrl.voiceController.liveVoiceTranscriptNotifier,
            builder: (_, _, _) => BistreLiveStatus.text(
              !hasError &&
                      isLive &&
                      ctrl.voiceController.liveVoiceTranscript.isNotEmpty
                  ? l10n.t(L10nKey.composerLiveVoiceLine, {
                      'speaker': l10n.t(
                        ctrl.voiceController.liveVoiceTranscriptIsUser
                            ? L10nKey.shellRoleUser
                            : L10nKey.shellRoleAssistant,
                      ),
                      'text': l10n.isolate(
                        ctrl.voiceController.liveVoiceTranscript,
                      ),
                    })
                  : fallbackStatusText,
              color: hasError ? theme.statusErr : theme.inkPrimary,
              singleLine: true,
              debounce: hasError
                  ? Duration.zero
                  : BistreLiveStatus.defaultDebounce,
            ),
          ),
        ),
        if (showHandsFreeSeal) ...[
          const SizedBox(width: BistreSpacing.s8),
          WaxSealBadge(label: l10n.t(L10nKey.voicePillHandsFreeMode)),
        ],
        const SizedBox(width: BistreSpacing.s8),
        Container(width: 1, height: 18, color: theme.borderHairline),
        const SizedBox(width: BistreSpacing.s4),
        if (!isLive) ...[
          Flexible(
            flex: 3,
            child: _pillTextAction(
              theme,
              l10n.t(
                ctrl.voiceController.dictationPaused
                    ? L10nKey.voicePillResumeMic
                    : L10nKey.voicePillPauseMic,
              ),
              () => unawaited(
                ctrl.voiceController.dictationPaused
                    ? ctrl.voiceController.resumeDictation()
                    : ctrl.voiceController.pauseDictation(),
              ),
            ),
          ),
          const SizedBox(width: 2),
          _pillIconBtn(
            theme,
            BistreUiIcon.audioLines,
            theme.accentWax,
            l10n.t(L10nKey.voicePillStartLive),
            () =>
                unawaited(ctrl.voiceController.escalateDictationToLiveVoice()),
          ),
          const SizedBox(width: 2),
          _pillIconBtn(
            theme,
            ctrl.voiceController.dictationPaused
                ? BistreUiIcon.close
                : BistreUiIcon.stop,
            theme.inkPrimary,
            l10n.t(L10nKey.voicePillStop),
            () => unawaited(ctrl.voiceController.stopDictation()),
            circled: true,
          ),
        ] else ...[
          if (hasError) ...[
            _pillTextAction(
              theme,
              l10n.t(L10nKey.commonRetry),
              () => unawaited(ctrl.voiceController.toggleLiveVoiceSession()),
            ).flexible,
            const SizedBox(width: 2),
            _pillIconBtn(
              theme,
              BistreUiIcon.settings,
              theme.inkSecondary,
              l10n.t(L10nKey.sidebarSettings),
              () {
                unawaited(ctrl.voiceController.stopLiveVoice());
                ctrl.openSettings(SettingsTab.providers);
              },
            ),
            const SizedBox(width: 2),
          ] else if (ctrl.voiceController.liveVoiceHandsFree) ...[
            _pillIconBtn(
              theme,
              BistreUiIcon.mic,
              theme.accentWax,
              l10n.t(L10nKey.voicePillContinue),
              () => unawaited(ctrl.voiceController.runHandsFreeVoiceTurn()),
            ),
            const SizedBox(width: 2),
          ],
          _pillIconBtn(
            theme,
            BistreUiIcon.stop,
            theme.statusErr,
            l10n.t(L10nKey.voicePillEndLive),
            () => unawaited(ctrl.voiceController.stopLiveVoice()),
            circled: true,
          ),
        ],
      ]),
    ).constrain(maxWidth: (mediaWidth - 32).clamp(220.0, 480.0));
  }

  Widget _pillIconBtn(
    BistreThemeData theme,
    BistreUiIcon icon,
    Color color,
    String label,
    VoidCallback onPressed, {
    bool circled = false,
  }) {
    final btn = BistreIconButton(
      icon: icon,
      size: circled ? 14 : 15,
      dimension: 34,
      color: color,
      semanticsLabel: label,
      onPressed: onPressed,
    );
    return circled
        ? bistrePanel(theme.bgSurface, radius: BistreRadius.full, child: btn)
        : btn;
  }
}

/// Borderless single-line text action inside [FloatingVoicePill] with hover tint, keyboard
/// focus ring, and an expanded accessible tap target.
Widget _pillTextAction(
  BistreThemeData theme,
  String label,
  VoidCallback onPressed,
) => TapTargetExpander(
  minSize: minTapTarget,
  child: HoverHint(
    message: label,
    child: BistreInteractive(
      semanticsLabel: label,
      focusBorderRadius: BistreRadius.r16,
      onTap: onPressed,
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.sheet,
        child: BistreSpacing.xy(10, 6)
            .pad(
              Center(
                widthFactor: 1,
                heightFactor: 1,
                child: InkText.caption(
                  label,
                  color: theme.inkSecondary,
                  singleLine: true,
                ),
              ),
            )
            .constrain(minHeight: 32),
      ),
    ),
  ),
);

/// Compact circular icon-only down-arrow pill (`Jump to latest`) with vsync spring enter
/// and exit so it never obscures the feed or overlaps the floating voice pill.
class JumpToLatestPill extends StatelessWidget {
  const JumpToLatestPill({
    super.key,
    required this.visible,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.2),
      beginScale: 0.92,
      reduceMotionOverride: reduceMotionOverride,
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: BistreRadius.pill,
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
    );
  }
}
