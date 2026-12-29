import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/folio_message_cards.dart' show middleEllipsis;
import 'audio_playback_controls.dart';
import 'audio_waveform_scrubber.dart';

export 'audio_waveform_geometry.dart'
    show formatPlaybackSpeed, kAudioPlaybackSpeeds;

/// Playback and transcription lifecycle states for [AudioPlaybackCard].
enum AudioPlaybackState {
  idle,
  playing,
  paused,
  buffering,
  transcribing,
  error,
}

/// Hairline-framed audio player with narrow 60 fps listenables, VSYNC waveform
/// scrubber, vertical speed selector, and collapsible transcript.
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
    this.errorDetail,
    this.initiallyExpandedTranscript = false,
    this.reduceMotionOverride = false,
    this.onPlay,
    this.onPause,
    this.onSeek,
    this.onSpeedChanged,
    this.onCopiedTranscript,
    this.onOpenViewer,
    this.onRetry,
  });

  final String title, transcript;
  final String? errorDetail;
  final Duration duration, initialPosition;
  final double initialSpeed;
  final AudioPlaybackState initialState;
  final int sizeBytes;
  final List<double>? waveformBars;
  final bool initiallyExpandedTranscript, reduceMotionOverride;
  final VoidCallback? onPlay, onPause, onCopiedTranscript, onOpenViewer;
  final VoidCallback? onRetry;
  final ValueChanged<Duration>? onSeek;
  final ValueChanged<double>? onSpeedChanged;

  @override
  State<AudioPlaybackCard> createState() => _AudioPlaybackCardState();
}

class _AudioPlaybackCardState extends State<AudioPlaybackCard>
    with SingleTickerProviderStateMixin {
  late AudioPlaybackState _state = widget.initialState;
  late double _speed = widget.initialSpeed;
  late bool _transcriptOpen = widget.initiallyExpandedTranscript;
  late List<double> _bars =
      widget.waveformBars ?? deriveAudioWaveformBars(widget.title);
  late final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(widget.initialPosition);
  final ValueNotifier<Duration?> _hoverPositionNotifier =
      ValueNotifier<Duration?>(null);
  final GlobalKey<AudioCopyTranscriptButtonState> _copyKey =
      GlobalKey<AudioCopyTranscriptButtonState>();

  String _announcement = '';
  Ticker? _ticker;
  Duration? _lastTickElapsed;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant AudioPlaybackCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.title != widget.title ||
        oldWidget.waveformBars != widget.waveformBars) {
      _bars = widget.waveformBars ?? deriveAudioWaveformBars(widget.title);
    }
    if (oldWidget.initialPosition != widget.initialPosition) {
      _positionNotifier.value = widget.initialPosition;
    }
    if (oldWidget.initialState != widget.initialState) {
      _state = widget.initialState;
      _syncTicker();
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _positionNotifier.dispose();
    _hoverPositionNotifier.dispose();
    super.dispose();
  }

  void _syncTicker() {
    _lastTickElapsed = null;
    if (_state == AudioPlaybackState.playing) {
      if (_ticker != null && !_ticker!.isActive) _ticker!.start();
    } else {
      _ticker?.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastTickElapsed;
    _lastTickElapsed = elapsed;
    if (!mounted || prev == null || _state != AudioPlaybackState.playing) {
      return;
    }
    final deltaMs = ((elapsed - prev).inMilliseconds * _speed).round();
    if (deltaMs <= 0) return;
    final nextMs = _positionNotifier.value.inMilliseconds + deltaMs;
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs > 0 && nextMs >= totalMs) {
      _ticker?.stop();
      _lastTickElapsed = null;
      _positionNotifier.value = widget.duration;
      setState(() => _state = AudioPlaybackState.paused);
      widget.onPause?.call();
      return;
    }
    _positionNotifier.value = Duration(milliseconds: nextMs);
  }

  void _togglePlayPause(BistreLocalizationController l10n) {
    if (_state == AudioPlaybackState.error ||
        _state == AudioPlaybackState.buffering) {
      return;
    }
    final pausing = _state == AudioPlaybackState.playing;
    if (!pausing &&
        _positionNotifier.value >= widget.duration &&
        widget.duration > Duration.zero) {
      _positionNotifier.value = Duration.zero;
    }
    setState(() {
      _state = pausing ? AudioPlaybackState.paused : AudioPlaybackState.playing;
      _announcement = l10n.t(
        pausing ? L10nKey.audioStatePaused : L10nKey.audioStatePlaying,
      );
    });
    _syncTicker();
    (pausing ? widget.onPause : widget.onPlay)?.call();
  }

  void _handleSeek(Duration target, BistreLocalizationController l10n) {
    if (!mounted) return;
    final clamped = Duration(
      milliseconds: target.inMilliseconds.clamp(
        0,
        widget.duration.inMilliseconds,
      ),
    );
    _positionNotifier.value = clamped;
    setState(() {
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

  Color _railAccent(BistreThemeData theme) => switch (_state) {
    AudioPlaybackState.playing ||
    AudioPlaybackState.buffering ||
    AudioPlaybackState.transcribing =>
      theme.reducedEffects ? theme.borderControl : theme.accentBrass,
    AudioPlaybackState.error => theme.statusErr,
    AudioPlaybackState.idle || AudioPlaybackState.paused => theme.inkMuted,
  };

  String _stateLabel(BistreLocalizationController l10n) => switch (_state) {
    AudioPlaybackState.playing => l10n.t(L10nKey.audioStatePlaying),
    AudioPlaybackState.paused => l10n.t(L10nKey.audioStatePaused),
    AudioPlaybackState.buffering => l10n.t(L10nKey.asyncPanelLoading),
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
    final surfaceFill = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : _state == AudioPlaybackState.error
        ? theme.statusErr.withValues(alpha: theme.isDark ? 0.46 : 0.36)
        : _state == AudioPlaybackState.playing
        ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.42 : 0.34)
        : theme.borderHairline;
    final accentInk = readableAudioInk(theme, _railAccent(theme), surfaceFill);
    final mutedInk = readableAudioInk(theme, theme.inkMuted, surfaceFill);
    final trimmedTranscript = widget.transcript.trim();
    final hasTranscript = trimmedTranscript.isNotEmpty;
    final errorDetail = widget.errorDetail?.trim() ?? '';
    final showErrorRow =
        _state == AudioPlaybackState.error &&
        (errorDetail.isNotEmpty || widget.onRetry != null);
    final cardBody = bistreColumn([
      BistreLiveStatus.announcer(announcement: _announcement),
      BistreSpacing.steb(14, 10, 12, 10).pad(
        bistreColumn([
          _buildHeaderRow(theme, l10n, accentInk, mutedInk),
          buildAudioPlaybackTransport(
            context,
            isPlaying: _state == AudioPlaybackState.playing,
            disabled:
                _state == AudioPlaybackState.error ||
                _state == AudioPlaybackState.buffering,
            speed: _speed,
            duration: widget.duration,
            bars: _bars,
            positionListenable: _positionNotifier,
            hoverPositionListenable: _hoverPositionNotifier,
            surfaceFill: surfaceFill,
            accentInk: accentInk,
            mutedInk: mutedInk,
            reduceMotionOverride: widget.reduceMotionOverride,
            onTogglePlayPause: () => _togglePlayPause(l10n),
            onSeek: (d) => _handleSeek(d, l10n),
            onHoverPositionChanged: (d) {
              if (mounted && _hoverPositionNotifier.value != d) {
                _hoverPositionNotifier.value = d;
              }
            },
            onSpeedSelected: (s) => _handleSpeedSelected(s, l10n),
          ),
          if (showErrorRow)
            bistreRow([
              InkText.caption(
                errorDetail.isNotEmpty
                    ? errorDetail
                    : l10n.t(L10nKey.audioStateError),
                key: const Key('audio_playback_error_detail'),
                color: readableAudioInk(theme, theme.statusErr, surfaceFill),
                fontWeight: FontWeight.w500,
              ).exp,
              if (widget.onRetry case final retry?)
                AudioTextAction(
                  buttonKey: const Key('audio_playback_retry_button'),
                  label: l10n.t(L10nKey.commonRetry),
                  textColor: theme.inkPrimary,
                  onPressed: retry,
                ),
            ], spacing: 8),
        ], spacing: 8),
      ),
      if (hasTranscript) ...[
        const FolioDivider(),
        buildAudioTranscriptSection(
          context,
          copyStateKey: _copyKey,
          transcript: trimmedTranscript,
          open: _transcriptOpen,
          reduceMotionOverride: widget.reduceMotionOverride,
          surfaceFill: surfaceFill,
          mutedInk: mutedInk,
          onToggle: () => setState(() => _transcriptOpen = !_transcriptOpen),
          onCopied: widget.onCopiedTranscript,
        ),
      ],
    ]);

    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        final hw = HardwareKeyboard.instance;
        if (hasTranscript &&
            event is KeyDownEvent &&
            (hw.isControlPressed || hw.isMetaPressed) &&
            hw.isShiftPressed &&
            event.logicalKey == LogicalKeyboardKey.keyC) {
          _copyKey.currentState?.copy();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: buildAudioSurfaceFrame(
        surfaceKey: const Key('audio_playback_card'),
        fill: surfaceFill,
        borderColor: borderColor,
        reduceMotion: reduce,
        child: cardBody,
      ),
    );
  }

  Widget _buildHeaderRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color accentInk,
    Color mutedInk,
  ) {
    final stateText = _stateLabel(l10n);
    final metaParts = <String>[
      if (stateText.isNotEmpty) stateText,
      if (widget.sizeBytes > 0) l10n.fileSize(widget.sizeBytes),
    ];
    final isError = _state == AudioPlaybackState.error;
    return bistreRow([
      BistreUiIcon.audioLines.glyph(14, accentInk),
      Directionality(
        textDirection: TextDirection.ltr,
        child: InkText.caption(
          middleEllipsis(widget.title, max: 36),
          color: theme.inkPrimary,
          fontWeight: FontWeight.w500,
          singleLine: true,
        ),
      ).exp,
      if (metaParts.isNotEmpty)
        InkText.caption(
          l10n.joinMeta(metaParts),
          key: const Key('audio_playback_state_label'),
          color: isError ? accentInk : mutedInk,
          fontWeight: isError ? FontWeight.w500 : FontWeight.w400,
          singleLine: true,
          tabularFigures: true,
        ).flexible,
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
}
