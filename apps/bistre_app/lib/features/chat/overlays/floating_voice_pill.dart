import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_code_card.dart' show CopiedFeedbackMixin;
import 'voice_acoustic_waveform.dart';

/// Sculpted editorial acoustic dock for OS dictation and Live Voice sessions.
///
/// Pairs a directional 2.5 px start-edge acoustic rail, 60 fps VSYNC
/// [VoiceAcousticWaveform] reactive to microphone PCM RMS amplitude, live
/// transcript/status readout (`BistreLiveStatus`), tabular elapsed duration,
/// and borderless tactile controls with zero nested bordered boxes or shadows.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.voiceController.dictatingActive ||
      ctrl.voiceController.dictationPaused ||
      ctrl.voiceController.liveVoiceActive ||
      ctrl.voiceController.liveVoiceConnecting ||
      ctrl.voiceController.liveVoiceError != null;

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
  Widget build(BuildContext context) => ValueListenableBuilder(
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
    final isTimerRunning =
        phase == VoiceAcousticPhase.listening ||
        phase == VoiceAcousticPhase.connecting;
    final showTimer = !hasError && mediaWidth >= 360 && scaledBody <= 20;
    final showHandsFree =
        isLive &&
        vc.liveVoiceHandsFree &&
        mediaWidth >= 480 &&
        scaledBody <= 20;

    final rawAccent = switch (phase) {
      VoiceAcousticPhase.error => theme.statusErr,
      VoiceAcousticPhase.listening => theme.accentWax,
      VoiceAcousticPhase.connecting ||
      VoiceAcousticPhase.transcribing => theme.accentBrass,
      VoiceAcousticPhase.paused => theme.inkMuted,
    };
    final surfaceFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            rawAccent.withValues(alpha: theme.isDark ? 0.11 : 0.055),
            theme.bgElevated,
          );
    final surfaceBorder = theme.reducedEffects
        ? theme.borderControl
        : hasError
        ? theme.statusErr.withValues(alpha: theme.isDark ? 0.46 : 0.36)
        : phase == VoiceAcousticPhase.listening
        ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.34 : 0.26)
        : theme.borderHairline;
    final accentInk = _inkOn(theme, rawAccent, surfaceFill);
    final statusInk = hasError
        ? _inkOn(theme, theme.statusErr, surfaceFill)
        : theme.inkPrimary;
    final mutedInk = _inkOn(theme, theme.inkMuted, surfaceFill);
    final dividerColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final compactWaveform = mediaWidth < 380 || scaledBody > 20;

    final fallbackStatusText = hasError
        ? l10n.tRawKey(vc.liveVoiceError!)
        : l10n.t(
            phase == VoiceAcousticPhase.connecting
                ? L10nKey.composerLiveVoiceConnecting
                : phase == VoiceAcousticPhase.paused
                ? L10nKey.voicePillPaused
                : L10nKey.voicePillListening,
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
          child: Stack(
            children: [
              EaseDecoration(
                key: const Key('floating_voice_strip'),
                decoration: BoxDecoration(
                  color: surfaceFill,
                  borderRadius: BistreRadius.surface,
                  border: Border.all(color: surfaceBorder),
                ),
                child: BistreSpacing.steb(16, 6, 8, 6).pad(
                  bistreRow([
                    VoiceAcousticWaveform(
                      phase: phase,
                      color: accentInk,
                      axisColor: dividerColor,
                      amplitudeListenable: vc.voiceAmplitudeNotifier,
                      highContrast: theme.reducedEffects,
                      width: compactWaveform ? 30.0 : 40.0,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      flex: 2,
                      child: _buildLiveStatusText(
                        l10n: l10n,
                        isLive: isLive,
                        hasError: hasError,
                        fallbackText: fallbackStatusText,
                        textColor: statusInk,
                      ),
                    ),
                    if (showTimer) ...[
                      const SizedBox(width: BistreSpacing.s8),
                      VoiceElapsedReadout(
                        running: isTimerRunning,
                        color: mutedInk,
                        sessionKey: isLive
                            ? (vc.liveVoiceSessionId ?? 'live')
                            : 'dictation',
                      ),
                    ],
                    if (showHandsFree) ...[
                      const SizedBox(width: BistreSpacing.s8),
                      _hairlineDivider(dividerColor, 14),
                      const SizedBox(width: BistreSpacing.s8),
                      InkText.caption(
                        l10n.t(L10nKey.voicePillHandsFreeMode),
                        color: _inkOn(theme, theme.accentBrass, surfaceFill),
                        fontWeight: FontWeight.w500,
                        singleLine: true,
                      ),
                    ],
                    const SizedBox(width: BistreSpacing.s8),
                    _hairlineDivider(dividerColor, 18),
                    const SizedBox(width: BistreSpacing.s4),
                    ..._buildActions(
                      theme: theme,
                      l10n: l10n,
                      surfaceFill: surfaceFill,
                      isLive: isLive,
                      hasError: hasError,
                    ),
                  ]),
                ),
              ),
              PositionedDirectional(
                start: 6,
                top: 9,
                bottom: 9,
                width: 2.5,
                child: IgnorePointer(
                  child: EaseDecoration(
                    key: const Key('voice_acoustic_rail'),
                    decoration: BoxDecoration(
                      color: accentInk,
                      borderRadius: const BorderRadius.all(Radius.circular(2)),
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLiveStatusText({
    required BistreLocalizationController l10n,
    required bool isLive,
    required bool hasError,
    required String fallbackText,
    required Color textColor,
  }) {
    final vc = controller.voiceController;
    return ValueListenableBuilder<int>(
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
            : fallbackText,
        color: textColor,
        singleLine: true,
        debounce: hasError ? Duration.zero : BistreLiveStatus.defaultDebounce,
      ),
    );
  }

  List<Widget> _buildActions({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required Color surfaceFill,
    required bool isLive,
    required bool hasError,
  }) {
    final ctrl = controller;
    final vc = ctrl.voiceController;
    final actionTextInk = _inkOn(theme, theme.inkSecondary, surfaceFill);
    final waxInk = _inkOn(theme, theme.accentWax, surfaceFill);
    final errInk = _inkOn(theme, theme.statusErr, surfaceFill);

    if (!isLive) {
      return <Widget>[
        Flexible(
          flex: 3,
          child: _pillTextAction(
            theme,
            l10n.t(
              vc.dictationPaused
                  ? L10nKey.voicePillResumeMic
                  : L10nKey.voicePillPauseMic,
            ),
            actionTextInk,
            () => unawaited(
              vc.dictationPaused ? vc.resumeDictation() : vc.pauseDictation(),
            ),
          ),
        ),
        const SizedBox(width: 2),
        _pillIconBtn(
          theme,
          BistreUiIcon.audioLines,
          waxInk,
          l10n.t(L10nKey.voicePillStartLive),
          () => unawaited(vc.escalateDictationToLiveVoice()),
        ),
        const SizedBox(width: 2),
        _pillIconBtn(
          theme,
          vc.dictationPaused ? BistreUiIcon.close : BistreUiIcon.stop,
          theme.inkPrimary,
          l10n.t(L10nKey.voicePillStop),
          () => unawaited(vc.stopDictation()),
          tonalWell: true,
        ),
      ];
    }

    return <Widget>[
      if (hasError) ...[
        _pillTextAction(
          theme,
          l10n.t(L10nKey.commonRetry),
          actionTextInk,
          () => unawaited(vc.toggleLiveVoiceSession()),
        ).flexible,
        const SizedBox(width: 2),
        _pillIconBtn(
          theme,
          BistreUiIcon.settings,
          actionTextInk,
          l10n.t(L10nKey.sidebarSettings),
          () {
            unawaited(vc.stopLiveVoice());
            ctrl.openSettings(SettingsTab.providers);
          },
        ),
        const SizedBox(width: 2),
      ] else if (vc.liveVoiceHandsFree) ...[
        _pillIconBtn(
          theme,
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
              : _VoiceTranscriptCopyAction(
                  transcript: vc.liveVoiceTranscript,
                  surfaceFill: surfaceFill,
                  mutedInk: actionTextInk,
                ),
        ),
      _pillIconBtn(
        theme,
        BistreUiIcon.stop,
        errInk,
        l10n.t(L10nKey.voicePillEndLive),
        () => unawaited(vc.stopLiveVoice()),
        tonalWell: true,
        destructiveTint: true,
      ),
    ];
  }

  Color _inkOn(BistreThemeData theme, Color ink, Color surface) =>
      BistreAccentOption.readableInk(ink, <Color>[surface], theme.inkPrimary);

  Widget _hairlineDivider(Color color, double height) =>
      Container(width: 1, height: height, color: color);

  Widget _pillIconBtn(
    BistreThemeData theme,
    BistreUiIcon icon,
    Color color,
    String label,
    VoidCallback onPressed, {
    bool tonalWell = false,
    bool destructiveTint = false,
  }) {
    final wellFill = !tonalWell
        ? null
        : destructiveTint && !theme.reducedEffects
        ? BistreHsv.blendOver(
            theme.statusErr.withValues(alpha: theme.isDark ? 0.20 : 0.11),
            theme.bgSurface,
          )
        : theme.bgSurface;
    final iconColor = wellFill == null ? color : _inkOn(theme, color, wellFill);
    final btn = BistreIconButton(
      icon: icon,
      size: tonalWell ? 13 : 15,
      dimension: 32,
      color: iconColor,
      semanticsLabel: label,
      onPressed: onPressed,
    );
    if (wellFill == null) return btn;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: wellFill,
        borderRadius: BistreRadius.chip,
      ),
      child: btn,
    );
  }
}

/// Borderless single-line text action inside [FloatingVoicePill] with hover tint,
/// keyboard focus ring, and an expanded accessible tap target.
Widget _pillTextAction(
  BistreThemeData theme,
  String label,
  Color textColor,
  VoidCallback onPressed,
) => TapTargetExpander(
  minSize: minTapTarget,
  child: HoverHint(
    message: label,
    child: BistreInteractive(
      semanticsLabel: label,
      onTap: onPressed,
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.control,
        child: BistreSpacing.xy(9, 5)
            .pad(
              Center(
                widthFactor: 1,
                heightFactor: 1,
                child: InkText.caption(
                  label,
                  color: textColor,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            )
            .constrain(minHeight: 30),
      ),
    ),
  ),
);

/// Tactile borderless copy control for the live voice transcript inside
/// [FloatingVoicePill] with check-icon flash and live-region announcement.
class _VoiceTranscriptCopyAction extends StatefulWidget {
  const _VoiceTranscriptCopyAction({
    required this.transcript,
    required this.surfaceFill,
    required this.mutedInk,
  });

  final String transcript;
  final Color surfaceFill, mutedInk;

  @override
  State<_VoiceTranscriptCopyAction> createState() =>
      _VoiceTranscriptCopyActionState();
}

class _VoiceTranscriptCopyActionState extends State<_VoiceTranscriptCopyAction>
    with CopiedFeedbackMixin<_VoiceTranscriptCopyAction> {
  String _announcement = '';

  void _copy(BistreLocalizationController l10n) {
    final text = widget.transcript.trim();
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    flashCopied('live_voice');
    setState(() => _announcement = l10n.t(L10nKey.audioTranscriptCopied));
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final copiedInk = BistreAccentOption.readableInk(theme.statusOk, <Color>[
      widget.surfaceFill,
    ], theme.inkPrimary);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BistreLiveStatus.announcer(announcement: _announcement),
        BistreIconButton(
          key: const Key('voice_pill_copy_transcript'),
          icon: copiedFeedback ? BistreUiIcon.check : BistreUiIcon.copy,
          size: 14,
          dimension: 32,
          color: copiedFeedback ? copiedInk : widget.mutedInk,
          semanticsLabel: l10n.t(
            copiedFeedback
                ? L10nKey.audioTranscriptCopied
                : L10nKey.audioTranscriptCopy,
          ),
          onPressed: () => _copy(l10n),
        ),
        const SizedBox(width: 2),
      ],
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
      fade: true,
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
