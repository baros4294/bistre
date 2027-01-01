import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../audio/audio_playback_controls.dart'
    show
        AudioCopyTranscriptButton,
        AudioTextAction,
        buildAudioSurfaceFrame,
        readableAudioInk;
import 'voice_acoustic_waveform.dart';

/// Floating acoustic dock for OS dictation and Live Voice sessions.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) {
    final vc = ctrl.voiceController;
    return vc.dictatingActive ||
        vc.dictatingTranscribing ||
        vc.dictationPaused ||
        vc.liveVoiceActive ||
        vc.liveVoiceConnecting ||
        vc.liveVoiceError != null;
  }

  static VoiceAcousticPhase resolvePhase(FolioController ctrl) {
    final vc = ctrl.voiceController;
    if (vc.liveVoiceError != null) return VoiceAcousticPhase.error;
    if (vc.liveVoiceConnecting || vc.liveVoiceState == 'connecting') {
      return VoiceAcousticPhase.connecting;
    }
    if (vc.dictatingTranscribing || vc.liveVoiceState == 'transcribing') {
      return VoiceAcousticPhase.transcribing;
    }
    if (!vc.liveVoiceActive && vc.dictationPaused) {
      return VoiceAcousticPhase.paused;
    }
    return VoiceAcousticPhase.listening;
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: controller.voiceControlsState,
    builder: (context, _, _) => _buildBody(context),
  );

  Widget _buildBody(BuildContext context) {
    final ctrl = controller;
    if (!shows(ctrl)) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final vc = ctrl.voiceController;
    final mediaWidth = MediaQuery.sizeOf(context).width;
    final scaledBody = MediaQuery.textScalerOf(context).scale(14);
    final phase = resolvePhase(ctrl);
    final hasError = phase == VoiceAcousticPhase.error;
    final isLive = vc.liveVoiceActive || vc.liveVoiceConnecting || hasError;
    final hc = theme.reducedEffects;
    final dark = theme.isDark;
    final rawAccent = switch (phase) {
      VoiceAcousticPhase.error => theme.statusErr,
      VoiceAcousticPhase.listening => theme.accentWax,
      VoiceAcousticPhase.connecting ||
      VoiceAcousticPhase.transcribing => theme.accentBrass,
      VoiceAcousticPhase.paused => theme.inkMuted,
    };
    final surfaceFill = hc
        ? theme.bgElevated
        : BistreHsv.blendOver(
            rawAccent.withValues(alpha: dark ? 0.11 : 0.055),
            theme.bgElevated,
          );
    final surfaceBorder = hc
        ? theme.borderControl
        : hasError
        ? theme.statusErr.withValues(alpha: dark ? 0.46 : 0.36)
        : phase == VoiceAcousticPhase.listening
        ? theme.accentBrass.withValues(alpha: dark ? 0.34 : 0.26)
        : theme.borderHairline;
    final dividerColor = hc ? theme.borderControl : theme.borderHairline;
    final fallbackStatus = hasError
        ? l10n.tRawKey(vc.liveVoiceError!)
        : l10n.t(switch (phase) {
            VoiceAcousticPhase.connecting =>
              L10nKey.composerLiveVoiceConnecting,
            VoiceAcousticPhase.transcribing => L10nKey.audioStateTranscribing,
            VoiceAcousticPhase.paused => L10nKey.voicePillPaused,
            VoiceAcousticPhase.listening ||
            VoiceAcousticPhase.error => L10nKey.voicePillListening,
          });
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    );
    final statusColor = hasError
        ? readableAudioInk(theme, theme.statusErr, surfaceFill)
        : theme.inkPrimary;
    Widget hairline(double h, {double end = 8}) =>
        BistreSpacing.steb(8, 0, end, 0).pad(
          ColoredBox(
            color: dividerColor,
            child: SizedBox(width: 1, height: h),
          ),
        );
    final normalText = scaledBody <= 20;
    final stripRow = BistreSpacing.steb(14, 6, 8, 6).pad(
      bistreRow([
        VoiceAcousticWaveform(
          phase: phase,
          color: readableAudioInk(theme, rawAccent, surfaceFill),
          axisColor: dividerColor,
          amplitudeListenable: vc.voiceAmplitudeNotifier,
          highContrast: hc,
          width: mediaWidth < 380 || !normalText ? 30.0 : 40.0,
          reduceMotionOverride: ctrl.reduceMotionOverride,
        ),
        const SizedBox(width: 10),
        Flexible(
          flex: 2,
          child: ValueListenableBuilder<int>(
            valueListenable: vc.liveVoiceTranscriptNotifier,
            builder: (_, _, _) => BistreLiveStatus.text(
              !hasError && isLive && vc.liveVoiceTranscript.isNotEmpty
                  ? l10n.t(L10nKey.composerLiveVoiceLine, {
                      'speaker': l10n.t(
                        vc.liveVoiceTranscriptIsUser
                            ? L10nKey.shellRoleUser
                            : L10nKey.shellRoleAssistant,
                      ),
                      'text': l10n.isolate(vc.liveVoiceTranscript),
                    })
                  : !hasError && !isLive && vc.dictationPreview.isNotEmpty
                  ? vc.dictationPreview
                  : fallbackStatus,
              color: statusColor,
              singleLine: true,
              debounce: hasError
                  ? Duration.zero
                  : BistreLiveStatus.defaultDebounce,
            ),
          ),
        ),
        if (!hasError && mediaWidth >= 420 && normalText) ...[
          const SizedBox(width: BistreSpacing.s8),
          VoiceElapsedReadout(
            running:
                phase == VoiceAcousticPhase.listening ||
                phase == VoiceAcousticPhase.connecting,
            color: readableAudioInk(theme, theme.inkMuted, surfaceFill),
            sessionKey: isLive
                ? (vc.liveVoiceSessionId ?? 'live')
                : 'dictation',
          ),
        ],
        if (isLive &&
            vc.liveVoiceHandsFree &&
            mediaWidth >= 480 &&
            normalText) ...[
          hairline(14),
          InkText.caption(
            l10n.t(L10nKey.voicePillHandsFreeMode),
            color: readableAudioInk(theme, theme.accentBrass, surfaceFill),
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
        ],
        hairline(18, end: 4),
        ..._buildPillActions(
          ctrl,
          theme,
          l10n,
          surfaceFill,
          isLive,
          hasError,
          phase,
        ),
      ]),
    );

    return Align(
      alignment: AlignmentDirectional.center,
      heightFactor: 1.0,
      child: FolioFadeSlide(
        beginOffset: const Offset(0, 0.14),
        beginScale: 0.97,
        fade: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: (mediaWidth - 32).clamp(220.0, 560.0),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BistreRadius.surface,
              boxShadow: folioFloatingShadows(theme),
            ),
            child: buildAudioSurfaceFrame(
              surfaceKey: const Key('floating_voice_strip'),
              fill: surfaceFill,
              borderColor: surfaceBorder,
              reduceMotion: reduce,
              child: folioTopRimOverlay(theme, inset: 16, child: stripRow),
            ),
          ),
        ),
      ),
    );
  }
}

List<Widget> _buildPillActions(
  FolioController controller,
  BistreThemeData theme,
  BistreLocalizationController l10n,
  Color surfaceFill,
  bool isLive,
  bool hasError,
  VoiceAcousticPhase phase,
) {
  final vc = controller.voiceController;
  final secondaryInk = readableAudioInk(theme, theme.inkSecondary, surfaceFill);
  final waxInk = readableAudioInk(theme, theme.accentWax, surfaceFill);
  Widget iconBtn(
    BistreUiIcon icon,
    Color color,
    String label,
    VoidCallback onPressed, {
    Key? key,
  }) => BistreIconButton(
    key: key,
    icon: icon,
    size: 14,
    dimension: 32,
    color: color,
    semanticsLabel: label,
    onPressed: onPressed,
  );

  if (!isLive) {
    if (phase == VoiceAcousticPhase.transcribing) {
      return <Widget>[
        iconBtn(
          BistreUiIcon.close,
          secondaryInk,
          l10n.t(L10nKey.threadCancel),
          () => unawaited(vc.cancelDictation()),
          key: const Key('voice_pill_cancel_dictation'),
        ),
      ];
    }
    final paused = vc.dictationPaused;
    return <Widget>[
      Flexible(
        flex: 3,
        child: bistreWrap(
          [
            AudioTextAction(
              label: l10n.t(
                paused ? L10nKey.voicePillResumeMic : L10nKey.voicePillPauseMic,
              ),
              textColor: secondaryInk,
              withHoverHint: true,
              onPressed: () => unawaited(
                paused ? vc.resumeDictation() : vc.pauseDictation(),
              ),
            ),
            iconBtn(
              BistreUiIcon.audioLines,
              waxInk,
              l10n.t(L10nKey.voicePillStartLive),
              () => unawaited(vc.escalateDictationToLiveVoice()),
            ),
            if (!paused)
              iconBtn(
                BistreUiIcon.close,
                secondaryInk,
                l10n.t(L10nKey.threadCancel),
                () => unawaited(vc.cancelDictation()),
                key: const Key('voice_pill_cancel_dictation'),
              ),
            iconBtn(
              paused ? BistreUiIcon.close : BistreUiIcon.stop,
              paused ? secondaryInk : waxInk,
              l10n.t(L10nKey.voicePillStop),
              () => unawaited(vc.stopDictation()),
              key: const Key('voice_pill_commit_dictation'),
            ),
          ],
          spacing: 0,
          runSpacing: 2,
          center: true,
        ),
      ),
    ];
  }

  return <Widget>[
    if (hasError) ...[
      AudioTextAction(
        label: l10n.t(L10nKey.commonRetry),
        textColor: secondaryInk,
        withHoverHint: true,
        onPressed: () => unawaited(vc.toggleLiveVoiceSession()),
      ).flexible,
      const SizedBox(width: 2),
      iconBtn(
        BistreUiIcon.settings,
        secondaryInk,
        l10n.t(L10nKey.sidebarSettings),
        () {
          unawaited(vc.stopLiveVoice());
          controller.settingsController.openSettings(SettingsTab.providers);
        },
      ),
      const SizedBox(width: 2),
    ] else if (vc.liveVoiceHandsFree) ...[
      iconBtn(
        BistreUiIcon.mic,
        waxInk,
        l10n.t(L10nKey.voicePillContinue),
        () => unawaited(vc.runHandsFreeVoiceTurn()),
      ),
      const SizedBox(width: 2),
    ],
    if (!hasError)
      ValueListenableBuilder<int>(
        valueListenable: vc.liveVoiceTranscriptNotifier,
        builder: (_, _, _) => vc.liveVoiceTranscript.trim().isEmpty
            ? const SizedBox.shrink()
            : BistreSpacing.only(e: 2).pad(
                AudioCopyTranscriptButton(
                  buttonKey: const Key('voice_pill_copy_transcript'),
                  transcript: vc.liveVoiceTranscript,
                  surfaceFill: surfaceFill,
                  mutedInk: secondaryInk,
                  feedbackTag: 'live_voice',
                  iconSize: 14,
                ),
              ),
      ),
    DecoratedBox(
      decoration: BoxDecoration(
        color: theme.reducedEffects ? theme.statusErr : null,
        gradient: theme.reducedEffects
            ? null
            : satinBronzeOrbGradient(theme, baseColor: theme.accentWax),
        shape: BoxShape.circle,
        border: Border.all(
          color: theme.reducedEffects
              ? theme.borderControl
              : (theme.isDark
                    ? const Color(0xFFFFF4E0).withValues(alpha: 0.45)
                    : const Color(0xFF4A270B).withValues(alpha: 0.45)),
        ),
        boxShadow: satinBronzeShadows(theme),
      ),
      child: FolioMetallicBevelOverlay(
        circular: true,
        child: BistreIconButton(
          key: const Key('voice_pill_end_live'),
          icon: BistreUiIcon.stop,
          size: 12,
          dimension: 30,
          color: theme.onAccentWax,
          semanticsLabel: l10n.t(L10nKey.voicePillEndLive),
          onPressed: () => unawaited(vc.stopLiveVoice()),
        ),
      ),
    ),
  ];
}
