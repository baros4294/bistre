import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../platform/host_bridge.dart';
import 'audio_playback_card.dart' show AudioPlaybackState;
import 'audio_waveform_decoder.dart';

/// Identifies an audio attachment bound to [AudioPlaybackSession].
@immutable
class AudioTrackDescriptor {
  const AudioTrackDescriptor({
    required this.id,
    required this.path,
    required this.title,
    this.sizeBytes = 0,
    this.transcript = '',
  });

  /// Stable attachment key shared across feed cards and the lightbox viewer
  /// (`blobRelPath` / `ComposerAttachment.id`).
  final String id;
  final String path;
  final String title;
  final int sizeBytes;
  final String transcript;
}

/// Immutable per-track playback metadata and lifecycle state.
@immutable
class AudioTrackSnapshot {
  const AudioTrackSnapshot({
    this.state = AudioPlaybackState.idle,
    this.duration = Duration.zero,
    this.waveformBars = const <double>[],
    this.speed = 1.0,
    this.errorDetail,
    this.metadataLoaded = false,
  });

  final AudioPlaybackState state;
  final Duration duration;
  final List<double> waveformBars;
  final double speed;
  final String? errorDetail;
  final bool metadataLoaded;

  AudioTrackSnapshot copyWith({
    AudioPlaybackState? state,
    Duration? duration,
    List<double>? waveformBars,
    double? speed,
    String? errorDetail,
    bool clearErrorDetail = false,
    bool? metadataLoaded,
  }) => AudioTrackSnapshot(
    state: state ?? this.state,
    duration: duration ?? this.duration,
    waveformBars: waveformBars ?? this.waveformBars,
    speed: speed ?? this.speed,
    errorDetail: clearErrorDetail ? null : (errorDetail ?? this.errorDetail),
    metadataLoaded: metadataLoaded ?? this.metadataLoaded,
  );
}

/// Narrow host audio engine adapter so [AudioPlaybackSession] can be driven by
/// [BistreHostBridge] in production and deterministic fakes in tests.
abstract interface class AudioHostAdapter {
  Future<bool> play({
    required String path,
    required String title,
    Duration startPosition = Duration.zero,
    double playbackRate = 1.0,
  });

  Future<bool> pause();
  Future<bool> resume();
  Future<bool> seek(Duration position);
  Future<bool> setRate(double rate);
  Future<void> stop();

  Future<HostAudioProbeResult?> probe({
    required String path,
    int barCount = 44,
  });
}

/// Production [AudioHostAdapter] backed by [BistreHostBridge].
class BistreAudioHostAdapter implements AudioHostAdapter {
  const BistreAudioHostAdapter();

  @override
  Future<bool> play({
    required String path,
    required String title,
    Duration startPosition = Duration.zero,
    double playbackRate = 1.0,
  }) => BistreHostBridge.playMediaFile(
    path: path,
    title: title,
    video: false,
    startPositionMs: startPosition.inMilliseconds,
    playbackRate: playbackRate,
  );

  @override
  Future<bool> pause() => BistreHostBridge.pauseAudioPlayback();

  @override
  Future<bool> resume() => BistreHostBridge.resumeAudioPlayback();

  @override
  Future<bool> seek(Duration position) =>
      BistreHostBridge.seekAudioPlayback(position);

  @override
  Future<bool> setRate(double rate) =>
      BistreHostBridge.setAudioPlaybackRate(rate);

  @override
  Future<void> stop() => BistreHostBridge.stopAudioPlayback();

  @override
  Future<HostAudioProbeResult?> probe({
    required String path,
    int barCount = 44,
  }) => BistreHostBridge.probeAudioFile(path: path, barCount: barCount);
}

class _TrackEntry {
  _TrackEntry(this.descriptor);

  AudioTrackDescriptor descriptor;
  AudioTrackSnapshot snapshot = const AudioTrackSnapshot();
  final ValueNotifier<Duration> position = ValueNotifier<Duration>(
    Duration.zero,
  );
  bool probing = false;
  bool hostEngineLoaded = false;

  void dispose() => position.dispose();
}

/// Shared single-track audio playback session synchronized across the chat
/// feed (`SentAttachmentStrip`) and attachment lightbox (`AttachmentViewerModal`).
///
/// Playback progress is driven exclusively by native host callbacks; this
/// controller never falls back to a simulated timer or synthetic waveform.
class AudioPlaybackSession extends ChangeNotifier {
  AudioPlaybackSession({
    AudioHostAdapter host = const BistreAudioHostAdapter(),
    this.defaultBarCount = 44,
  }) : _host = host;

  final AudioHostAdapter _host;
  final int defaultBarCount;

  final Map<String, _TrackEntry> _tracks = <String, _TrackEntry>{};
  String? _activeTrackId;
  int _playbackGeneration = 0;
  bool _disposed = false;

  /// Currently active track ID (playing, paused, or buffering), if any.
  String? get activeTrackId => _activeTrackId;

  /// Returns the current immutable snapshot for [trackId].
  AudioTrackSnapshot snapshotFor(String trackId) =>
      _tracks[trackId]?.snapshot ?? const AudioTrackSnapshot();

  /// Returns the narrow [ValueListenable] driving playhead position for [trackId].
  ValueListenable<Duration> positionListenableFor(String trackId) =>
      _ensureEntry(AudioTrackDescriptor(id: trackId, path: '', title: ''))
          .position;

  /// Registers [track] and probes its decoded duration and real waveform peaks
  /// off the UI isolate once per track ID.
  void ensureLoaded(AudioTrackDescriptor track) {
    if (_disposed || track.id.isEmpty) return;
    final entry = _ensureEntry(track);
    if (entry.snapshot.metadataLoaded || entry.probing || track.path.isEmpty) {
      return;
    }
    unawaited(_probeTrack(entry));
  }

  /// Starts or resumes playback of [track], enforcing single-track exclusivity.
  Future<void> play(AudioTrackDescriptor track) async {
    if (_disposed || track.id.isEmpty) return;
    final entry = _ensureEntry(track);
    if (track.path.isEmpty) {
      _setTrackError(entry, 'Audio file path is unavailable.');
      return;
    }

    if (!entry.snapshot.metadataLoaded && !entry.probing) {
      unawaited(_probeTrack(entry));
    }

    // Resume directly when this track is already loaded and paused on the host.
    if (_activeTrackId == track.id &&
        entry.hostEngineLoaded &&
        entry.snapshot.state == AudioPlaybackState.paused) {
      final atEnd =
          entry.snapshot.duration > Duration.zero &&
          entry.position.value >= entry.snapshot.duration;
      if (!atEnd) {
        await resume(track.id);
        return;
      }
      if (_disposed) return;
      entry.position.value = Duration.zero;
    }

    // Pause/deactivate any other track to enforce single-track exclusivity.
    if (_activeTrackId != null && _activeTrackId != track.id) {
      final prev = _tracks[_activeTrackId!];
      if (prev != null) {
        prev.hostEngineLoaded = false;
        if (prev.snapshot.state == AudioPlaybackState.playing ||
            prev.snapshot.state == AudioPlaybackState.buffering) {
          prev.snapshot = prev.snapshot.copyWith(
            state: prev.position.value > Duration.zero
                ? AudioPlaybackState.paused
                : AudioPlaybackState.idle,
          );
        }
      }
      await _host.stop();
      if (_disposed) return;
    }

    final gen = ++_playbackGeneration;
    _activeTrackId = track.id;
    final atEnd =
        entry.snapshot.duration > Duration.zero &&
        entry.position.value >= entry.snapshot.duration;
    if (atEnd) {
      if (_disposed) return;
      entry.position.value = Duration.zero;
    }
    final startPos = entry.position.value;
    entry.snapshot = entry.snapshot.copyWith(
      state: AudioPlaybackState.buffering,
      clearErrorDetail: true,
    );
    _safeNotify();

    try {
      final started = await _host.play(
        path: entry.descriptor.path,
        title: entry.descriptor.title,
        startPosition: startPos,
        playbackRate: entry.snapshot.speed,
      );
      if (_disposed || gen != _playbackGeneration) return;
      if (!started) {
        entry.hostEngineLoaded = false;
        _setTrackError(
          entry,
          'Native audio playback could not start for this file.',
        );
        return;
      }
      entry.hostEngineLoaded = true;
      entry.snapshot = entry.snapshot.copyWith(
        state: AudioPlaybackState.playing,
        clearErrorDetail: true,
      );
      _safeNotify();
    } catch (err) {
      if (_disposed || gen != _playbackGeneration) return;
      entry.hostEngineLoaded = false;
      _setTrackError(entry, _formatHostError(err));
    }
  }

  /// Pauses playback of [trackId] while preserving its exact playhead offset.
  Future<void> pause(String trackId) async {
    if (_disposed || _activeTrackId != trackId) return;
    final entry = _tracks[trackId];
    if (entry == null) return;
    if (entry.snapshot.state != AudioPlaybackState.playing &&
        entry.snapshot.state != AudioPlaybackState.buffering) {
      return;
    }
    try {
      final paused = await _host.pause();
      if (_disposed || _activeTrackId != trackId) return;
      if (!paused) {
        await _host.stop();
        entry.hostEngineLoaded = false;
      }
      entry.snapshot = entry.snapshot.copyWith(
        state: AudioPlaybackState.paused,
      );
      _safeNotify();
    } catch (err) {
      if (_disposed || _activeTrackId != trackId) return;
      entry.hostEngineLoaded = false;
      _setTrackError(entry, _formatHostError(err));
    }
  }

  /// Resumes a paused track from its preserved playhead offset.
  Future<void> resume(String trackId) async {
    if (_disposed) return;
    final entry = _tracks[trackId];
    if (entry == null) return;
    if (_activeTrackId != trackId || !entry.hostEngineLoaded) {
      await play(entry.descriptor);
      return;
    }
    try {
      final resumed = await _host.resume();
      if (_disposed || _activeTrackId != trackId) return;
      if (!resumed) {
        entry.hostEngineLoaded = false;
        await play(entry.descriptor);
        return;
      }
      entry.snapshot = entry.snapshot.copyWith(
        state: AudioPlaybackState.playing,
        clearErrorDetail: true,
      );
      _safeNotify();
    } catch (err) {
      if (_disposed || _activeTrackId != trackId) return;
      entry.hostEngineLoaded = false;
      _setTrackError(entry, _formatHostError(err));
    }
  }

  /// Seeks [trackId] to [position] and synchronizes the native host if active.
  Future<void> seek(String trackId, Duration position) async {
    if (_disposed) return;
    final entry = _tracks[trackId];
    if (entry == null) return;
    final maxMs = entry.snapshot.duration.inMilliseconds;
    final clampedMs = maxMs > 0
        ? position.inMilliseconds.clamp(0, maxMs)
        : position.inMilliseconds < 0
        ? 0
        : position.inMilliseconds;
    final clamped = Duration(milliseconds: clampedMs);
    entry.position.value = clamped;
    if (_activeTrackId == trackId && entry.hostEngineLoaded) {
      try {
        await _host.seek(clamped);
      } catch (err) {
        if (_disposed || _activeTrackId != trackId) return;
        entry.hostEngineLoaded = false;
        _setTrackError(entry, _formatHostError(err));
      }
    }
  }

  /// Updates playback speed for [trackId] and pushes it to the host if active.
  Future<void> setSpeed(String trackId, double speed) async {
    if (_disposed) return;
    final entry = _tracks[trackId];
    if (entry == null) return;
    final safeSpeed = speed.clamp(0.25, 4.0);
    entry.snapshot = entry.snapshot.copyWith(speed: safeSpeed);
    _safeNotify();
    if (_activeTrackId == trackId && entry.hostEngineLoaded) {
      try {
        await _host.setRate(safeSpeed);
      } on Object catch (err) {
        debugPrint('[bistre] non-fatal audio_set_rate: $err');
      }
    }
  }

  /// Retries playback after an error state.
  Future<void> retry(AudioTrackDescriptor track) async {
    if (_disposed) return;
    final entry = _ensureEntry(track);
    entry.hostEngineLoaded = false;
    entry.snapshot = entry.snapshot.copyWith(
      state: AudioPlaybackState.idle,
      clearErrorDetail: true,
    );
    _safeNotify();
    await play(track);
  }

  /// Stops active playback across all tracks.
  Future<void> stopAll() async {
    if (_disposed) return;
    ++_playbackGeneration;
    final activeId = _activeTrackId;
    _activeTrackId = null;
    if (activeId != null) {
      final entry = _tracks[activeId];
      if (entry != null) {
        entry.hostEngineLoaded = false;
        entry.snapshot = entry.snapshot.copyWith(
          state: AudioPlaybackState.idle,
        );
      }
    }
    _safeNotify();
    await _host.stop();
  }

  /// Handles periodic progress callbacks emitted by the native host runner.
  void handleHostProgress(HostMediaPlaybackProgress progress) {
    if (_disposed || _activeTrackId == null) return;
    final entry = _tracks[_activeTrackId!];
    if (entry == null) return;

    var changed = false;
    var nextSnapshot = entry.snapshot;
    final progressDuration = Duration(milliseconds: progress.durationMs);
    if (progressDuration > Duration.zero &&
        progressDuration != nextSnapshot.duration) {
      nextSnapshot = nextSnapshot.copyWith(duration: progressDuration);
      changed = true;
    }

    final maxMs = nextSnapshot.duration.inMilliseconds;
    final clampedPos = maxMs > 0
        ? Duration(milliseconds: progress.positionMs.clamp(0, maxMs))
        : Duration(
            milliseconds: progress.positionMs < 0 ? 0 : progress.positionMs,
          );
    if (entry.position.value != clampedPos) {
      entry.position.value = clampedPos;
    }

    if (progress.isPlaying &&
        nextSnapshot.state != AudioPlaybackState.playing &&
        nextSnapshot.state != AudioPlaybackState.error) {
      nextSnapshot = nextSnapshot.copyWith(
        state: AudioPlaybackState.playing,
        clearErrorDetail: true,
      );
      changed = true;
    } else if (!progress.isPlaying &&
        nextSnapshot.state == AudioPlaybackState.playing) {
      nextSnapshot = nextSnapshot.copyWith(state: AudioPlaybackState.paused);
      changed = true;
    }

    if (changed) {
      entry.snapshot = nextSnapshot;
      _safeNotify();
    }
  }

  /// Handles end-of-stream completion emitted by the native host runner.
  void handleHostCompleted([int durationMs = 0]) {
    if (_disposed || _activeTrackId == null) return;
    final entry = _tracks[_activeTrackId!];
    if (entry == null) return;
    entry.hostEngineLoaded = false;
    var nextSnapshot = entry.snapshot;
    if (durationMs > 0 && nextSnapshot.duration == Duration.zero) {
      nextSnapshot = nextSnapshot.copyWith(
        duration: Duration(milliseconds: durationMs),
      );
    }
    if (nextSnapshot.duration > Duration.zero) {
      entry.position.value = nextSnapshot.duration;
    }
    entry.snapshot = nextSnapshot.copyWith(
      state: AudioPlaybackState.paused,
      clearErrorDetail: true,
    );
    _safeNotify();
  }

  /// Handles runtime decode/playback errors emitted by the native host runner.
  void handleHostFailed([String? detail]) {
    if (_disposed || _activeTrackId == null) return;
    final entry = _tracks[_activeTrackId!];
    if (entry == null) return;
    entry.hostEngineLoaded = false;
    final message = (detail != null && detail.trim().isNotEmpty)
        ? detail.trim()
        : 'Audio playback failed on this device.';
    _setTrackError(entry, message);
  }

  _TrackEntry _ensureEntry(AudioTrackDescriptor track) {
    final existing = _tracks[track.id];
    if (existing != null) {
      if (track.path.isNotEmpty || track.title.isNotEmpty) {
        existing.descriptor = AudioTrackDescriptor(
          id: track.id,
          path: track.path.isNotEmpty ? track.path : existing.descriptor.path,
          title: track.title.isNotEmpty
              ? track.title
              : existing.descriptor.title,
          sizeBytes: track.sizeBytes > 0
              ? track.sizeBytes
              : existing.descriptor.sizeBytes,
          transcript: track.transcript.isNotEmpty
              ? track.transcript
              : existing.descriptor.transcript,
        );
      }
      return existing;
    }
    final created = _TrackEntry(track);
    _tracks[track.id] = created;
    return created;
  }

  Future<void> _probeTrack(_TrackEntry entry) async {
    entry.probing = true;
    try {
      final path = entry.descriptor.path;
      DecodedAudioWaveform? decoded;
      if (path.toLowerCase().endsWith('.wav')) {
        decoded = await decodeWavFileOffIsolate(
          path,
          barCount: defaultBarCount,
        );
      }
      if (decoded == null) {
        final hostProbe = await _host.probe(
          path: path,
          barCount: defaultBarCount,
        );
        if (hostProbe != null) {
          decoded = (
            duration: Duration(milliseconds: hostProbe.durationMs),
            bars: hostProbe.peaks,
          );
        } else if (!path.toLowerCase().endsWith('.wav')) {
          // Last-resort check for RIFF/WAV bytes stored under another extension.
          decoded = await decodeWavFileOffIsolate(
            path,
            barCount: defaultBarCount,
          );
        }
      }
      if (_disposed) return;
      if (decoded != null) {
        entry.snapshot = entry.snapshot.copyWith(
          duration: decoded.duration > Duration.zero
              ? decoded.duration
              : entry.snapshot.duration,
          waveformBars: decoded.bars,
          metadataLoaded: true,
        );
        _safeNotify();
      }
    } on Object catch (err) {
      debugPrint('[bistre] non-fatal audio_probe: $err');
    } finally {
      entry.probing = false;
    }
  }

  void _setTrackError(_TrackEntry entry, String message) {
    entry.snapshot = entry.snapshot.copyWith(
      state: AudioPlaybackState.error,
      errorDetail: message,
    );
    _safeNotify();
  }

  String _formatHostError(Object err) {
    final text = err.toString().trim();
    if (text.isEmpty) return 'Audio playback failed.';
    return text.length > 160 ? '${text.substring(0, 157)}...' : text;
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _tracks.values) {
      entry.dispose();
    }
    _tracks.clear();
    super.dispose();
  }
}
