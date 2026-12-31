import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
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
import 'audio_playback_session.dart';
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

/// Hairline-framed audio player bound to external playback state, decoded
/// waveform peaks, and a narrow [ValueListenable<Duration>] playhead.
class AudioPlaybackCard extends StatefulWidget {
  const AudioPlaybackCard({
    super.key,
    required this.title,
    this.duration = Duration.zero,
    this.position = Duration.zero,
    this.positionListenable,
    this.speed = 1.0,
    this.state = AudioPlaybackState.idle,
    this.sizeBytes = 0,
    this.waveformBars = const <double>[],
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
  final Duration duration, position;
  final ValueListenable<Duration>? positionListenable;
  final double speed;
  final AudioPlaybackState state;
  final int sizeBytes;
  final List<double> waveformBars;
  final bool initiallyExpandedTranscript, reduceMotionOverride;
  final VoidCallback? onPlay, onPause, onCopiedTranscript, onOpenViewer;
  final VoidCallback? onRetry;
  final ValueChanged<Duration>? onSeek;
  final ValueChanged<double>? onSpeedChanged;

  @override
  State<AudioPlaybackCard> createState() => _AudioPlaybackCardState();
}

class _AudioPlaybackCardState extends State<AudioPlaybackCard> {
  late bool _transcriptOpen = widget.initiallyExpandedTranscript;
  late final ValueNotifier<Duration> _fallbackPositionNotifier =
      ValueNotifier<Duration>(widget.position);
  final ValueNotifier<Duration?> _hoverPositionNotifier =
      ValueNotifier<Duration?>(null);
  final GlobalKey<AudioCopyTranscriptButtonState> _copyKey =
      GlobalKey<AudioCopyTranscriptButtonState>();

  String _announcement = '';

  ValueListenable<Duration> get _activePositionListenable =>
      widget.positionListenable ?? _fallbackPositionNotifier;

  @override
  void didUpdateWidget(covariant AudioPlaybackCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.positionListenable == null &&
        oldWidget.position != widget.position) {
      _fallbackPositionNotifier.value = widget.position;
    }
  }

  @override
  void dispose() {
    _fallbackPositionNotifier.dispose();
    _hoverPositionNotifier.dispose();
    super.dispose();
  }

  void _togglePlayPause(BistreLocalizationController l10n) {
    if (widget.state == AudioPlaybackState.error ||
        widget.state == AudioPlaybackState.buffering) {
      return;
    }
    final pausing = widget.state == AudioPlaybackState.playing;
    setState(() {
      _announcement = l10n.t(
        pausing ? L10nKey.audioStatePaused : L10nKey.audioStatePlaying,
      );
    });
    (pausing ? widget.onPause : widget.onPlay)?.call();
  }

  void _handleSeek(Duration target, BistreLocalizationController l10n) {
    if (!mounted) return;
    final maxMs = widget.duration.inMilliseconds;
    final clamped = maxMs > 0
        ? Duration(milliseconds: target.inMilliseconds.clamp(0, maxMs))
        : Duration.zero;
    if (widget.positionListenable == null) {
      _fallbackPositionNotifier.value = clamped;
    }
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
      _announcement = l10n.t(L10nKey.audioSpeedAnnouncement, {
        'speed': bidiIsolateLtr(formatPlaybackSpeed(speed)),
      });
    });
    widget.onSpeedChanged?.call(speed);
  }

  Color _railAccent(BistreThemeData theme) => switch (widget.state) {
    AudioPlaybackState.playing ||
    AudioPlaybackState.buffering ||
    AudioPlaybackState.transcribing =>
      theme.reducedEffects ? theme.borderControl : theme.accentBrass,
    AudioPlaybackState.error => theme.statusErr,
    AudioPlaybackState.idle || AudioPlaybackState.paused => theme.inkMuted,
  };

  String _stateLabel(BistreLocalizationController l10n) =>
      switch (widget.state) {
        AudioPlaybackState.playing => l10n.t(L10nKey.audioStatePlaying),
        AudioPlaybackState.paused => l10n.t(L10nKey.audioStatePaused),
        AudioPlaybackState.buffering => l10n.t(L10nKey.asyncPanelLoading),
        AudioPlaybackState.transcribing => l10n.t(
          L10nKey.audioStateTranscribing,
        ),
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
        : widget.state == AudioPlaybackState.error
        ? theme.statusErr.withValues(alpha: theme.isDark ? 0.46 : 0.36)
        : widget.state == AudioPlaybackState.playing
        ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.42 : 0.34)
        : theme.borderHairline;
    final accentInk = readableAudioInk(theme, _railAccent(theme), surfaceFill);
    final mutedInk = readableAudioInk(theme, theme.inkMuted, surfaceFill);
    final trimmedTranscript = widget.transcript.trim();
    final hasTranscript = trimmedTranscript.isNotEmpty;
    final errorDetail = widget.errorDetail?.trim() ?? '';
    final showErrorRow =
        widget.state == AudioPlaybackState.error &&
        (errorDetail.isNotEmpty || widget.onRetry != null);
    final cardBody = bistreColumn([
      BistreLiveStatus.announcer(announcement: _announcement),
      BistreSpacing.steb(14, 10, 12, 10).pad(
        bistreColumn([
          _buildHeaderRow(theme, l10n, accentInk, mutedInk),
          buildAudioPlaybackTransport(
            context,
            isPlaying: widget.state == AudioPlaybackState.playing,
            disabled:
                widget.state == AudioPlaybackState.error ||
                widget.state == AudioPlaybackState.buffering,
            speed: widget.speed,
            duration: widget.duration,
            bars: widget.waveformBars,
            positionListenable: _activePositionListenable,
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
    final isError = widget.state == AudioPlaybackState.error;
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

/// Binds an [AudioTrackDescriptor] to a shared [AudioPlaybackSession] so feed
/// cards and the attachment lightbox share one real playback clock, decoded
/// duration, and waveform cache.
class SessionAudioPlaybackCard extends StatefulWidget {
  const SessionAudioPlaybackCard({
    super.key,
    required this.session,
    required this.track,
    this.initiallyExpandedTranscript = false,
    this.reduceMotionOverride = false,
    this.onCopiedTranscript,
    this.onOpenViewer,
  });

  final AudioPlaybackSession session;
  final AudioTrackDescriptor track;
  final bool initiallyExpandedTranscript;
  final bool reduceMotionOverride;
  final VoidCallback? onCopiedTranscript;
  final VoidCallback? onOpenViewer;

  @override
  State<SessionAudioPlaybackCard> createState() =>
      _SessionAudioPlaybackCardState();
}

class _SessionAudioPlaybackCardState extends State<SessionAudioPlaybackCard> {
  @override
  void initState() {
    super.initState();
    widget.session.ensureLoaded(widget.track);
  }

  @override
  void didUpdateWidget(covariant SessionAudioPlaybackCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.track.id != widget.track.id ||
        oldWidget.track.path != widget.track.path) {
      widget.session.ensureLoaded(widget.track);
    }
  }

  @override
  Widget build(BuildContext context) {
    final positionListenable = widget.session.positionListenableFor(
      widget.track.id,
    );
    return ListenableBuilder(
      listenable: widget.session,
      builder: (_, _) {
        final snap = widget.session.snapshotFor(widget.track.id);
        return AudioPlaybackCard(
          title: widget.track.title,
          duration: snap.duration,
          positionListenable: positionListenable,
          speed: snap.speed,
          state: snap.state,
          sizeBytes: widget.track.sizeBytes,
          waveformBars: snap.waveformBars,
          transcript: widget.track.transcript,
          errorDetail: snap.errorDetail,
          initiallyExpandedTranscript: widget.initiallyExpandedTranscript,
          reduceMotionOverride: widget.reduceMotionOverride,
          onPlay: () => unawaited(widget.session.play(widget.track)),
          onPause: () => unawaited(widget.session.pause(widget.track.id)),
          onSeek: (pos) => unawaited(widget.session.seek(widget.track.id, pos)),
          onSpeedChanged: (s) =>
              unawaited(widget.session.setSpeed(widget.track.id, s)),
          onRetry: () => unawaited(widget.session.retry(widget.track)),
          onCopiedTranscript: widget.onCopiedTranscript,
          onOpenViewer: widget.onOpenViewer,
        );
      },
    );
  }
}
