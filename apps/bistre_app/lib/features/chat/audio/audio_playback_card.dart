import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/folio_message_cards.dart' show middleEllipsis;
import '../markdown/markdown_code_card.dart' show CopiedFeedbackMixin;
import 'audio_waveform_scrubber.dart';

/// Playback and transcription lifecycle states for [AudioPlaybackCard].
enum AudioPlaybackState { idle, playing, paused, transcribing, error }

/// Supported playback speed steps for Bistre's vertical speed selector.
const List<double> kAudioPlaybackSpeeds = <double>[0.75, 1.0, 1.25, 1.5, 2.0];

/// Formats a playback speed factor cleanly (e.g. `0.75x`, `1.0x`, `1.25x`).
String formatPlaybackSpeed(double speed) =>
    speed == speed.truncateToDouble() ||
        (speed * 10).truncateToDouble() == speed * 10
    ? '${speed.toStringAsFixed(1)}x'
    : '${speed.toStringAsFixed(2)}x';

/// Editorial hairline audio player, VSYNC waveform scrubber, vertical playback
/// speed selector, and accessible collapsible transcript with copy kinetics.
class AudioPlaybackCard extends StatefulWidget {
  const AudioPlaybackCard({
    super.key,
    required this.title,
    this.duration = const Duration(seconds: 92),
    this.initialPosition = Duration.zero,
    this.initialSpeed = 1.0,
    this.initialState = AudioPlaybackState.idle,
    this.sizeBytes = 0,
    this.waveformBars,
    this.transcript = '',
    this.initiallyExpandedTranscript = false,
    this.reduceMotionOverride = false,
    this.onPlay,
    this.onPause,
    this.onSeek,
    this.onSpeedChanged,
    this.onCopiedTranscript,
    this.onOpenViewer,
  });

  final String title, transcript;
  final Duration duration, initialPosition;
  final double initialSpeed;
  final AudioPlaybackState initialState;
  final int sizeBytes;
  final List<double>? waveformBars;
  final bool initiallyExpandedTranscript, reduceMotionOverride;
  final VoidCallback? onPlay, onPause, onCopiedTranscript, onOpenViewer;
  final ValueChanged<Duration>? onSeek;
  final ValueChanged<double>? onSpeedChanged;

  @override
  State<AudioPlaybackCard> createState() => _AudioPlaybackCardState();
}

class _AudioPlaybackCardState extends State<AudioPlaybackCard>
    with
        SingleTickerProviderStateMixin,
        CopiedFeedbackMixin<AudioPlaybackCard> {
  late AudioPlaybackState _state = widget.initialState;
  late Duration _position = widget.initialPosition;
  late double _speed = widget.initialSpeed;
  late bool _transcriptOpen = widget.initiallyExpandedTranscript;
  late List<double> _bars =
      widget.waveformBars ?? deriveAudioWaveformBars(widget.title);

  Duration? _hoverPosition;
  String _announcement = '';
  Ticker? _ticker;
  Duration? _lastTickElapsed;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (_state == AudioPlaybackState.playing) _startTicker();
  }

  @override
  void didUpdateWidget(covariant AudioPlaybackCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.title != widget.title ||
        oldWidget.waveformBars != widget.waveformBars) {
      _bars = widget.waveformBars ?? deriveAudioWaveformBars(widget.title);
    }
    if (oldWidget.initialState != widget.initialState) {
      _state = widget.initialState;
      _syncTicker();
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    super.dispose();
  }

  void _startTicker() {
    _lastTickElapsed = null;
    if (_ticker != null && !_ticker!.isActive) _ticker!.start();
  }

  void _stopTicker() {
    _ticker?.stop();
    _lastTickElapsed = null;
  }

  void _syncTicker() {
    if (_state == AudioPlaybackState.playing) {
      _startTicker();
    } else {
      _stopTicker();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastTickElapsed;
    _lastTickElapsed = elapsed;
    if (prev == null || _state != AudioPlaybackState.playing) return;
    final deltaMs = ((elapsed - prev).inMilliseconds * _speed).round();
    if (deltaMs <= 0) return;
    final nextMs = _position.inMilliseconds + deltaMs;
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs > 0 && nextMs >= totalMs) {
      _stopTicker();
      setState(() {
        _position = widget.duration;
        _state = AudioPlaybackState.paused;
      });
      widget.onPause?.call();
    } else {
      setState(() => _position = Duration(milliseconds: nextMs));
    }
  }

  void _togglePlayPause(BistreLocalizationController l10n) {
    if (_state == AudioPlaybackState.error) return;
    if (_state == AudioPlaybackState.playing) {
      _stopTicker();
      setState(() {
        _state = AudioPlaybackState.paused;
        _announcement = l10n.t(L10nKey.audioStatePaused);
      });
      widget.onPause?.call();
      return;
    }
    if (_position >= widget.duration && widget.duration > Duration.zero) {
      _position = Duration.zero;
    }
    setState(() {
      _state = AudioPlaybackState.playing;
      _announcement = l10n.t(L10nKey.audioStatePlaying);
    });
    _startTicker();
    widget.onPlay?.call();
  }

  void _handleSeek(Duration target, BistreLocalizationController l10n) {
    final clampedMs = target.inMilliseconds.clamp(
      0,
      widget.duration.inMilliseconds,
    );
    final clamped = Duration(milliseconds: clampedMs);
    setState(() {
      _position = clamped;
      _announcement = l10n.t(L10nKey.audioSeekAnnouncement, {
        'position': formatAudioTimecode(clamped),
        'duration': formatAudioTimecode(widget.duration),
      });
    });
    widget.onSeek?.call(clamped);
  }

  void _handleSpeedSelected(double speed, BistreLocalizationController l10n) {
    setState(() {
      _speed = speed;
      _announcement =
          '${l10n.t(L10nKey.audioSpeedLabel)} ${formatPlaybackSpeed(speed)}';
    });
    widget.onSpeedChanged?.call(speed);
  }

  void _copyTranscript(BistreLocalizationController l10n) {
    final text = widget.transcript.trim();
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    flashCopied('transcript');
    setState(() => _announcement = l10n.t(L10nKey.audioTranscriptCopied));
    widget.onCopiedTranscript?.call();
  }

  Color _inkOn(BistreThemeData theme, Color ink, Color surface) =>
      BistreAccentOption.readableInk(ink, <Color>[surface], theme.inkPrimary);

  Color _railAccent(BistreThemeData theme) {
    if (copiedFeedback) return theme.statusOk;
    return switch (_state) {
      AudioPlaybackState.playing || AudioPlaybackState.transcribing =>
        theme.reducedEffects ? theme.borderControl : theme.accentBrass,
      AudioPlaybackState.error => theme.statusErr,
      AudioPlaybackState.idle || AudioPlaybackState.paused => theme.inkMuted,
    };
  }

  String _stateLabel(BistreLocalizationController l10n) => switch (_state) {
    AudioPlaybackState.playing => l10n.t(L10nKey.audioStatePlaying),
    AudioPlaybackState.paused => l10n.t(L10nKey.audioStatePaused),
    AudioPlaybackState.transcribing => l10n.t(L10nKey.audioStateTranscribing),
    AudioPlaybackState.error => l10n.t(L10nKey.audioStateError),
    AudioPlaybackState.idle => '',
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final rawAccent = _railAccent(theme);
    final surfaceFill = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : _state == AudioPlaybackState.error
        ? theme.statusErr.withValues(alpha: theme.isDark ? 0.46 : 0.36)
        : theme.borderHairline;
    final accentInk = _inkOn(theme, rawAccent, surfaceFill);
    final mutedInk = _inkOn(theme, theme.inkMuted, surfaceFill);
    final hasTranscript = widget.transcript.trim().isNotEmpty;
    final cardDecoration = BoxDecoration(
      color: surfaceFill,
      borderRadius: BistreRadius.surface,
      border: Border.all(color: borderColor),
    );
    final cardBody = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BistreLiveStatus.announcer(announcement: _announcement),
        Padding(
          padding: BistreSpacing.steb(16, 10, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              _buildHeaderRow(theme, l10n, surfaceFill, accentInk, mutedInk),
              _buildTransportRow(theme, l10n, surfaceFill, accentInk, mutedInk),
            ],
          ),
        ),
        if (hasTranscript) ...[
          const FolioDivider(),
          _buildTranscriptSection(theme, l10n, surfaceFill, mutedInk),
        ],
      ],
    );
    final cardSurface = reduce
        ? DecoratedBox(
            key: const Key('audio_playback_card'),
            decoration: cardDecoration,
            child: cardBody,
          )
        : EaseDecoration(
            key: const Key('audio_playback_card'),
            decoration: cardDecoration,
            child: cardBody,
          );
    final railDecoration = BoxDecoration(color: accentInk);
    final railWidget = reduce
        ? DecoratedBox(
            key: const Key('audio_playback_rail'),
            decoration: railDecoration,
            child: const SizedBox.expand(),
          )
        : EaseDecoration(
            key: const Key('audio_playback_rail'),
            decoration: railDecoration,
            child: const SizedBox.expand(),
          );

    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        if (!hasTranscript || event is! KeyDownEvent) {
          return KeyEventResult.ignored;
        }
        final hw = HardwareKeyboard.instance;
        final mod = hw.isControlPressed || hw.isMetaPressed;
        if (mod &&
            hw.isShiftPressed &&
            event.logicalKey == LogicalKeyboardKey.keyC) {
          _copyTranscript(l10n);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: ClipRRect(
        borderRadius: BistreRadius.surface,
        child: Stack(
          children: [
            cardSurface,
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              width: 2.0,
              child: IgnorePointer(child: railWidget),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color surfaceFill,
    Color accentInk,
    Color mutedInk,
  ) {
    final stateText = _stateLabel(l10n);
    final sizeText = widget.sizeBytes > 0
        ? l10n.fileSize(widget.sizeBytes)
        : '';
    final metaParts = <String>[
      if (stateText.isNotEmpty) stateText,
      if (sizeText.isNotEmpty) sizeText,
    ];
    return bistreRow([
      BistreUiIcon.audioLines.glyph(14, accentInk),
      Expanded(
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            middleEllipsis(widget.title, max: 36),
            color: theme.inkPrimary,
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
        ),
      ),
      if (metaParts.isNotEmpty)
        Flexible(
          child: InkText.caption(
            l10n.joinMeta(metaParts),
            key: const Key('audio_playback_state_label'),
            color: _state == AudioPlaybackState.error ? accentInk : mutedInk,
            fontWeight: _state == AudioPlaybackState.error
                ? FontWeight.w500
                : FontWeight.w400,
            singleLine: true,
            tabularFigures: true,
          ),
        ),
      if (widget.onOpenViewer != null)
        AdaptiveTapTarget(
          child: BistreIconButton(
            key: const Key('audio_open_viewer_button'),
            icon: BistreUiIcon.eye,
            size: 13,
            dimension: 28,
            color: mutedInk,
            semanticsLabel: widget.title,
            onPressed: widget.onOpenViewer,
          ),
        ),
    ], spacing: 8);
  }

  Widget _buildTransportRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color surfaceFill,
    Color accentInk,
    Color mutedInk,
  ) {
    final isPlaying = _state == AudioPlaybackState.playing;
    final shownPos = _hoverPosition ?? _position;
    final timecode =
        '${formatAudioTimecode(shownPos)} / ${formatAudioTimecode(widget.duration)}';
    final timecodeWidget = Directionality(
      textDirection: TextDirection.ltr,
      child: InkText.caption(
        timecode,
        key: const Key('audio_timecode_readout'),
        color: _hoverPosition != null ? theme.inkPrimary : mutedInk,
        fontWeight: FontWeight.w500,
        singleLine: true,
        tabularFigures: true,
      ),
    );
    final speedSelector = AdaptiveTapTarget(
      child: BistreDropdown<double>(
        key: const Key('audio_speed_dropdown'),
        options: <BistreDropdownOption<double>>[
          for (final s in kAudioPlaybackSpeeds)
            BistreDropdownOption<double>(
              value: s,
              label: formatPlaybackSpeed(s),
              searchTerms: <String>[s.toString(), formatPlaybackSpeed(s)],
            ),
        ],
        selected: _speed,
        onSelected: (s) => _handleSpeedSelected(s, l10n),
        semanticsLabel: l10n.t(L10nKey.audioSpeedLabel),
        minMenuWidth: 96,
        quiet: true,
        reduceMotionOverride: widget.reduceMotionOverride,
      ),
    );
    final playButton = AdaptiveTapTarget(
      child: BistreInteractive(
        key: const Key('audio_play_pause_button'),
        semanticsLabel: l10n.t(
          isPlaying ? L10nKey.audioPause : L10nKey.audioPlay,
        ),
        onTap: _state == AudioPlaybackState.error
            ? null
            : () => _togglePlayPause(l10n),
        builder: (_, hovered, _) {
          final wellFill = hovered
              ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
              : theme.bgElevated;
          final glyphColor = _inkOn(theme, accentInk, wellFill);
          return DecoratedBox(
            decoration: BoxDecoration(
              color: wellFill,
              borderRadius: BistreRadius.chip,
            ),
            child: SizedBox.square(
              dimension: 32,
              child: Center(
                child: CustomPaint(
                  size: const Size.square(12),
                  painter: _PlayPauseGlyphPainter(
                    isPlaying: isPlaying,
                    color: glyphColor,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    final unplayedColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final scrubber = AudioWaveformScrubber(
      key: const Key('audio_waveform_scrubber'),
      position: _position,
      duration: widget.duration,
      bars: _bars,
      playedColor: accentInk,
      unplayedColor: unplayedColor,
      axisColor: unplayedColor,
      playheadColor: theme.inkPrimary,
      semanticsLabel: l10n.t(L10nKey.audioScrubberLabel),
      onSeek: (d) => _handleSeek(d, l10n),
      onHoverPositionChanged: (d) {
        if (_hoverPosition != d) setState(() => _hoverPosition = d);
      },
      onTogglePlayPause: () => _togglePlayPause(l10n),
      reduceMotionOverride: widget.reduceMotionOverride,
      highContrast: theme.reducedEffects,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledBody = MediaQuery.textScalerOf(context).scale(14);
        final stacked = constraints.maxWidth < 360 || scaledBody > 20;
        if (stacked) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Row(
                children: [
                  playButton,
                  const SizedBox(width: 10),
                  Expanded(child: scrubber),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [timecodeWidget, speedSelector],
              ),
            ],
          );
        }
        return Row(
          children: [
            playButton,
            const SizedBox(width: 10),
            Expanded(child: scrubber),
            const SizedBox(width: 10),
            timecodeWidget,
            const SizedBox(width: 6),
            speedSelector,
          ],
        );
      },
    );
  }

  Widget _buildTranscriptSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color surfaceFill,
    Color mutedInk,
  ) {
    final copiedInk = _inkOn(theme, theme.statusOk, surfaceFill);
    return Padding(
      padding: BistreSpacing.steb(16, 6, 10, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: AdaptiveTapTarget(
                  child: BistreInteractive(
                    key: const Key('audio_transcript_toggle'),
                    semanticsLabel: l10n.t(L10nKey.audioTranscriptToggle),
                    onTap: () =>
                        setState(() => _transcriptOpen = !_transcriptOpen),
                    builder: (_, hovered, _) => Padding(
                      padding: BistreSpacing.xy(0, 4),
                      child: bistreRow([
                        (_transcriptOpen
                                ? BistreUiIcon.chevronUp
                                : BistreUiIcon.chevronDown)
                            .glyph(13, hovered ? theme.inkPrimary : mutedInk),
                        Flexible(
                          child: InkText.caption(
                            l10n.t(L10nKey.audioTranscriptToggle),
                            color: hovered
                                ? theme.inkPrimary
                                : theme.inkSecondary,
                            fontWeight: FontWeight.w500,
                            singleLine: true,
                          ),
                        ),
                      ], spacing: 6),
                    ),
                  ),
                ),
              ),
              if (copiedFeedback) ...[
                InkText.caption(
                  l10n.t(L10nKey.audioTranscriptCopied),
                  key: const Key('audio_transcript_copied_badge'),
                  color: copiedInk,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
                const SizedBox(width: 4),
              ],
              AdaptiveTapTarget(
                child: BistreIconButton(
                  key: const Key('audio_transcript_copy_button'),
                  icon: copiedFeedback ? BistreUiIcon.check : BistreUiIcon.copy,
                  size: 13,
                  dimension: 30,
                  color: copiedFeedback ? copiedInk : mutedInk,
                  semanticsLabel: l10n.t(
                    copiedFeedback
                        ? L10nKey.audioTranscriptCopied
                        : L10nKey.audioTranscriptCopy,
                  ),
                  onPressed: () => _copyTranscript(l10n),
                ),
              ),
            ],
          ),
          DisclosureReveal(
            open: _transcriptOpen,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: Padding(
              padding: BistreSpacing.only(t: 6, b: 2),
              child: BistreSelectableRegion(
                child: InkText(
                  widget.transcript.trim(),
                  key: const Key('audio_transcript_body'),
                  role: InkTextRole.bodyCompact,
                  color: theme.inkPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Crisp geometric play triangle / pause twin-bars painter (zero `saveLayer`).
class _PlayPauseGlyphPainter extends CustomPainter {
  const _PlayPauseGlyphPainter({required this.isPlaying, required this.color});

  final bool isPlaying;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    if (isPlaying) {
      final barW = size.width * 0.28;
      final gap = size.width * 0.22;
      final startX = (size.width - (barW * 2 + gap)) * 0.5;
      final r = Radius.circular(barW * 0.35);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(startX, size.height * 0.12, barW, size.height * 0.76),
          r,
        ),
        paint,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(
            startX + barW + gap,
            size.height * 0.12,
            barW,
            size.height * 0.76,
          ),
          r,
        ),
        paint,
      );
      return;
    }
    final path = Path()
      ..moveTo(size.width * 0.22, size.height * 0.12)
      ..lineTo(size.width * 0.88, size.height * 0.50)
      ..lineTo(size.width * 0.22, size.height * 0.88)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_PlayPauseGlyphPainter old) =>
      old.isPlaying != isPlaying || old.color != color;
}
