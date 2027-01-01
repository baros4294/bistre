import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show
        Folio3DBevelOverlay,
        folioCardPressedShadows,
        folioCardSurfaceGradient,
        folioKeycapShadows;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../markdown/markdown_code_card.dart' show CopiedFeedbackMixin;
import 'audio_waveform_scrubber.dart';

/// Resolves APCA (>= 60 Lc) and WCAG-readable ink over [surface].
Color readableAudioInk(BistreThemeData theme, Color ink, Color surface) =>
    Color(
      BistreContrast.ensureContrast(
        ink.toARGB32(),
        <int>[surface.toARGB32()],
        towardArgb: theme.inkPrimary.toARGB32(),
        minRatio: theme.reducedEffects ? 7.0 : 4.5,
        minApcaLc: theme.reducedEffects ? 75.0 : 60.0,
      ),
    );

/// Shared sculpted surface frame with 0 ms snap under reduced motion.
Widget buildAudioSurfaceFrame({
  required Key surfaceKey,
  required Color fill,
  required Color borderColor,
  required bool reduceMotion,
  required Widget child,
}) => Builder(
  builder: (context) {
    final theme = BistreTheme.of(context);
    final isSculpted = !theme.reducedEffects;
    final dec = BoxDecoration(
      color: isSculpted ? null : fill,
      gradient: isSculpted ? folioCardSurfaceGradient(theme, base: fill) : null,
      borderRadius: BistreRadius.surface,
      border: Border.all(color: borderColor),
    );
    final body = isSculpted
        ? Folio3DBevelOverlay(radius: BistreRadius.surface, child: child)
        : child;
    return ClipRRect(
      borderRadius: BistreRadius.surface,
      child: reduceMotion
          ? DecoratedBox(key: surfaceKey, decoration: dec, child: body)
          : EaseDecoration(key: surfaceKey, decoration: dec, child: body),
    );
  },
);

/// Shared borderless 32 dp text action for audio error recovery and voice pill controls.
class AudioTextAction extends StatelessWidget {
  const AudioTextAction({
    super.key,
    this.buttonKey,
    required this.label,
    required this.textColor,
    required this.onPressed,
    this.withHoverHint = false,
  });

  final Key? buttonKey;
  final String label;
  final Color textColor;
  final VoidCallback onPressed;
  final bool withHoverHint;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final control = BistreInteractive(
      key: buttonKey,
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
            .constrain(minHeight: 32),
      ),
    );
    return AdaptiveTapTarget(
      child: withHoverHint
          ? HoverHint(message: label, child: control)
          : control,
    );
  }
}

/// Shared borderless transcript copy button with check-icon flash and live announcement.
class AudioCopyTranscriptButton extends StatefulWidget {
  const AudioCopyTranscriptButton({
    super.key,
    required this.buttonKey,
    required this.transcript,
    required this.surfaceFill,
    required this.mutedInk,
    required this.feedbackTag,
    this.iconSize = 13,
    this.showCopiedBadge = false,
    this.onCopied,
  });

  final Key buttonKey;
  final String transcript, feedbackTag;
  final Color surfaceFill, mutedInk;
  final double iconSize;
  final bool showCopiedBadge;
  final VoidCallback? onCopied;

  @override
  State<AudioCopyTranscriptButton> createState() =>
      AudioCopyTranscriptButtonState();
}

class AudioCopyTranscriptButtonState extends State<AudioCopyTranscriptButton>
    with CopiedFeedbackMixin<AudioCopyTranscriptButton> {
  String _announcement = '';

  void copy() {
    if (!mounted) return;
    final text = widget.transcript.trim();
    if (text.isEmpty) return;
    final l10n = BistreLocalizations.of(context);
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    flashCopied(widget.feedbackTag);
    setState(() => _announcement = l10n.t(L10nKey.audioTranscriptCopied));
    widget.onCopied?.call();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final copiedInk = readableAudioInk(
      theme,
      theme.statusOk,
      widget.surfaceFill,
    );
    return bistreRow([
      BistreLiveStatus.announcer(announcement: _announcement),
      if (widget.showCopiedBadge && copiedFeedback) ...[
        InkText.caption(
          l10n.t(L10nKey.audioTranscriptCopied),
          key: const Key('audio_transcript_copied_badge'),
          color: copiedInk,
          fontWeight: FontWeight.w500,
          singleLine: true,
        ),
        const SizedBox(width: 4),
      ],
      BistreIconButton(
        key: widget.buttonKey,
        icon: copiedFeedback ? BistreUiIcon.check : BistreUiIcon.copy,
        size: widget.iconSize,
        dimension: 32,
        color: copiedFeedback ? copiedInk : widget.mutedInk,
        semanticsLabel: l10n.t(
          copiedFeedback
              ? L10nKey.audioTranscriptCopied
              : L10nKey.audioTranscriptCopy,
        ),
        onPressed: copy,
      ),
    ]);
  }
}

/// Builds the responsive transport bar (32 dp play/pause, VSYNC scrubber,
/// narrow LTR timecode readout, and vertical playback speed selector).
Widget buildAudioPlaybackTransport(
  BuildContext context, {
  required bool isPlaying,
  required bool disabled,
  required double speed,
  required Duration duration,
  required List<double> bars,
  required ValueListenable<Duration> positionListenable,
  required ValueListenable<Duration?> hoverPositionListenable,
  required Color surfaceFill,
  required Color accentInk,
  required Color mutedInk,
  required bool reduceMotionOverride,
  required VoidCallback onTogglePlayPause,
  required ValueChanged<Duration> onSeek,
  required ValueChanged<Duration?> onHoverPositionChanged,
  required ValueChanged<double> onSpeedSelected,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final playButton = AdaptiveTapTarget(
    child: BistreInteractive(
      key: const Key('audio_play_pause_button'),
      semanticsLabel: l10n.t(
        isPlaying ? L10nKey.audioPause : L10nKey.audioPlay,
      ),
      onTap: disabled ? null : onTogglePlayPause,
      pressScale: 0.96,
      hoverScale: 1.01,
      stateBuilder: (_, hovered, _, pressed) {
        final baseFill = isPlaying && !theme.reducedEffects
            ? BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.24 : 0.16),
                theme.bgElevated,
              )
            : theme.bgElevated;
        final fill = (hovered || pressed) && !disabled
            ? BistreHsv.blendOver(theme.hoverTint, baseFill)
            : baseFill;
        final isSculpted = !theme.reducedEffects && !disabled;
        final glyph = SizedBox.square(
          dimension: 32,
          child: Center(
            child: RepaintBoundary(
              child: CustomPaint(
                size: const Size.square(12),
                painter: _PlayPauseGlyphPainter(
                  isPlaying: isPlaying,
                  color: readableAudioInk(theme, accentInk, fill),
                ),
              ),
            ),
          ),
        );
        return EaseDecoration(
          snap: pressed,
          decoration: BoxDecoration(
            color: isSculpted ? null : fill,
            gradient: isSculpted
                ? folioCardSurfaceGradient(theme, base: fill)
                : null,
            borderRadius: BistreRadius.chip,
            border: Border.all(
              color: isPlaying
                  ? theme.accentBrass
                  : (theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline),
            ),
            boxShadow: isSculpted
                ? (pressed
                      ? folioCardPressedShadows(theme)
                      : folioKeycapShadows(theme))
                : null,
          ),
          child: isSculpted
              ? ClipRRect(
                  borderRadius: BistreRadius.chip,
                  child: Folio3DBevelOverlay(
                    radius: BistreRadius.chip,
                    child: glyph,
                  ),
                )
              : glyph,
        );
      },
    ),
  );
  final durText = formatAudioTimecode(duration);
  final baseStyle = BistreTypography.captionMeta(
    mutedInk,
    config: theme.typography,
  ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);
  final timecode = ListenableBuilder(
    listenable: Listenable.merge(<Listenable>[
      positionListenable,
      hoverPositionListenable,
    ]),
    builder: (_, _) {
      final hovered = hoverPositionListenable.value;
      final activeColor = (hovered != null || isPlaying)
          ? theme.inkPrimary
          : readableAudioInk(theme, theme.inkSecondary, surfaceFill);
      return Directionality(
        textDirection: TextDirection.ltr,
        child: Text.rich(
          TextSpan(
            children: <InlineSpan>[
              TextSpan(
                text: formatAudioTimecode(hovered ?? positionListenable.value),
                style: baseStyle.copyWith(
                  color: activeColor,
                  fontWeight: hovered != null
                      ? FontWeight.w600
                      : FontWeight.w500,
                ),
              ),
              TextSpan(text: ' / $durText', style: baseStyle),
            ],
          ),
          key: const Key('audio_timecode_readout'),
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
      );
    },
  );
  final speedSelector = AdaptiveTapTarget(
    child: BistreDropdown<double>(
      key: const Key('audio_speed_dropdown'),
      options: <BistreDropdownOption<double>>[
        for (final s in kAudioPlaybackSpeeds)
          BistreDropdownOption<double>(value: s, label: formatPlaybackSpeed(s)),
      ],
      selected: speed,
      onSelected: onSpeedSelected,
      semanticsLabel: l10n.t(L10nKey.audioSpeedLabel),
      minMenuWidth: 96,
      quiet: true,
      reduceMotionOverride: reduceMotionOverride,
    ),
  );
  final unplayed = theme.reducedEffects
      ? theme.borderControl
      : BistreHsv.blendOver(
          theme.inkMuted.withValues(alpha: theme.isDark ? 0.36 : 0.30),
          surfaceFill,
        );
  final playhead = readableAudioInk(theme, theme.inkPrimary, surfaceFill);
  final scrubber = AudioWaveformScrubber(
    key: const Key('audio_waveform_scrubber'),
    position: positionListenable.value,
    positionListenable: positionListenable,
    duration: duration,
    bars: bars,
    playedColor: accentInk,
    unplayedColor: unplayed,
    axisColor: theme.borderHairline,
    playheadColor: playhead,
    semanticsLabel: l10n.t(L10nKey.audioScrubberLabel),
    onSeek: onSeek,
    onHoverPositionChanged: onHoverPositionChanged,
    onTogglePlayPause: onTogglePlayPause,
    reduceMotionOverride: reduceMotionOverride,
    highContrast: theme.reducedEffects,
  );
  return LayoutBuilder(
    builder: (context, constraints) {
      final primaryRow = bistreRow([playButton, scrubber.exp], spacing: 10);
      if (constraints.maxWidth < 360 ||
          MediaQuery.textScalerOf(context).scale(14) > 20) {
        return bistreColumn([
          primaryRow,
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [timecode, speedSelector],
          ),
        ], spacing: 6);
      }
      return bistreRow([primaryRow.exp, timecode, speedSelector], spacing: 8);
    },
  );
}

/// Builds the collapsible selectable transcript disclosure with shared copy control.
Widget buildAudioTranscriptSection(
  BuildContext context, {
  required GlobalKey<AudioCopyTranscriptButtonState> copyStateKey,
  required String transcript,
  required bool open,
  required bool reduceMotionOverride,
  required Color surfaceFill,
  required Color mutedInk,
  required VoidCallback onToggle,
  VoidCallback? onCopied,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  return BistreSpacing.steb(16, 6, 10, 8).pad(
    bistreColumn([
      bistreRow([
        AdaptiveTapTarget(
          child: BistreInteractive(
            key: const Key('audio_transcript_toggle'),
            semanticsLabel: l10n.t(L10nKey.audioTranscriptToggle),
            expanded: open,
            onTap: onToggle,
            builder: (_, hovered, _) => BistreSpacing.xy(0, 4).pad(
              bistreRow([
                InkText.caption(
                  l10n.t(L10nKey.audioTranscriptToggle),
                  color: hovered || open
                      ? theme.inkPrimary
                      : theme.inkSecondary,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ).flexible,
                VSyncDisclosureChevron(
                  open: open,
                  size: 11,
                  color: hovered || open ? theme.inkPrimary : mutedInk,
                  reduceMotionOverride: reduceMotionOverride,
                ),
              ], spacing: 6),
            ),
          ),
        ).exp,
        AudioCopyTranscriptButton(
          key: copyStateKey,
          buttonKey: const Key('audio_transcript_copy_button'),
          transcript: transcript,
          surfaceFill: surfaceFill,
          mutedInk: mutedInk,
          feedbackTag: 'transcript',
          showCopiedBadge: true,
          onCopied: onCopied,
        ),
      ]),
      DisclosureReveal(
        open: open,
        reduceMotionOverride: reduceMotionOverride,
        child: BistreSpacing.only(t: 6, b: 2).pad(
          BistreSelectableRegion(
            child: InkText(
              transcript,
              key: const Key('audio_transcript_body'),
              role: InkTextRole.bodyCompact,
              color: theme.inkPrimary,
            ),
          ),
        ),
      ),
    ]),
  );
}

class _PlayPauseGlyphPainter extends CustomPainter {
  const _PlayPauseGlyphPainter({required this.isPlaying, required this.color});

  final bool isPlaying;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final paint = Paint()..color = color;
    final w = size.width, h = size.height;
    if (isPlaying) {
      final bw = w * 0.28, gap = w * 0.22, x = (w - (bw * 2 + gap)) * 0.5;
      final r = Radius.circular(bw * 0.35);
      for (final left in <double>[x, x + bw + gap]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, h * 0.12, bw, h * 0.76),
            r,
          ),
          paint,
        );
      }
      return;
    }
    canvas.drawPath(
      Path()
        ..moveTo(w * 0.22, h * 0.12)
        ..lineTo(w * 0.88, h * 0.50)
        ..lineTo(w * 0.22, h * 0.88)
        ..close(),
      paint,
    );
  }

  @override
  bool shouldRepaint(_PlayPauseGlyphPainter old) =>
      old.isPlaying != isPlaying || old.color != color;
}
