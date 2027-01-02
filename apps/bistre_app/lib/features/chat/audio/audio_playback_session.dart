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

  final String id, path, title, transcript;
  final int sizeBytes;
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
  bool probing = false, hostEngineLoaded = false;

  bool get isAtEnd =>
      snapshot.duration > Duration.zero && position.value >= snapshot.duration;

  void dispose() => position.dispose();
}

/// Shared single-track audio playback session synchronized across the chat
/// feed (`SentAttachmentStrip`) and attachment lightbox (`AttachmentViewerModal`).
class AudioPlaybackSession extends ChangeNotifier {
  AudioPlaybackSession({
    AudioHostAdapter host = const BistreAudioHostAdapter(),
    this.defaultBarCount = 44,
  }) : _host = host;

  final AudioHostAdapter _host;
  final int defaultBarCount;

  final Map<String, _TrackEntry> _tracks = <String, _TrackEntry>{};
  final Set<Future<void>> _inFlightProbes = <Future<void>>{};
  String? _activeTrackId;
  int _playbackGeneration = 0;
  bool _disposed = false;

  String? get activeTrackId => _activeTrackId;

  @visibleForTesting
  Future<void> settleProbes() async {
    while (_inFlightProbes.isNotEmpty) {
      await Future.wait<void>(List<Future<void>>.of(_inFlightProbes));
    }
  }

  void _startProbe(_TrackEntry entry) {
    late final Future<void> tracked;
    tracked = _probeTrack(entry).whenComplete(() {
      _inFlightProbes.remove(tracked);
    });
    _inFlightProbes.add(tracked);
    unawaited(tracked);
  }

  AudioTrackSnapshot snapshotFor(String trackId) =>
      _tracks[trackId]?.snapshot ?? const AudioTrackSnapshot();

  ValueListenable<Duration> positionListenableFor(String trackId) =>
      _ensureEntry(AudioTrackDescriptor(id: trackId, path: '', title: ''))
          .position;

  void ensureLoaded(AudioTrackDescriptor track) {
    if (_disposed || track.id.isEmpty) return;
    final entry = _ensureEntry(track);
    if (!entry.snapshot.metadataLoaded &&
        !entry.probing &&
        track.path.isNotEmpty) {
      _startProbe(entry);
    }
  }

  static Duration _clampMs(int ms, Duration duration) {
    final maxMs = duration.inMilliseconds;
    return Duration(
      milliseconds: maxMs > 0 ? ms.clamp(0, maxMs) : (ms < 0 ? 0 : ms),
    );
  }

  Future<void> _guardedHost(
    _TrackEntry entry,
    bool Function() isStale,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (err) {
      if (isStale()) return;
      entry.hostEngineLoaded = false;
      _setTrackError(entry, _formatHostError(err));
    }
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
      _startProbe(entry);
    }

    if (_activeTrackId == track.id &&
        entry.hostEngineLoaded &&
        entry.snapshot.state == AudioPlaybackState.paused) {
      if (!entry.isAtEnd) {
        await resume(track.id);
        return;
      }
      if (_disposed) return;
      entry.position.value = Duration.zero;
    }

    if (_activeTrackId != null && _activeTrackId != track.id) {
      if (_tracks[_activeTrackId!] case final prev?) {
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
    if (entry.isAtEnd) {
      if (_disposed) return;
      entry.position.value = Duration.zero;
    }
    final startPos = entry.position.value;
    entry.snapshot = entry.snapshot.copyWith(
      state: AudioPlaybackState.buffering,
      clearErrorDetail: true,
    );
    _safeNotify();

    bool stale() => _disposed || gen != _playbackGeneration;
    await _guardedHost(entry, stale, () async {
      final started = await _host.play(
        path: entry.descriptor.path,
        title: entry.descriptor.title,
        startPosition: startPos,
        playbackRate: entry.snapshot.speed,
      );
      if (stale()) return;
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
    });
  }

  /// Pauses playback of [trackId] while preserving its exact playhead offset.
  Future<void> pause(String trackId) async {
    if (_disposed || _activeTrackId != trackId) return;
    final entry = _tracks[trackId];
    if (entry == null ||
        (entry.snapshot.state != AudioPlaybackState.playing &&
            entry.snapshot.state != AudioPlaybackState.buffering)) {
      return;
    }
    bool stale() => _disposed || _activeTrackId != trackId;
    await _guardedHost(entry, stale, () async {
      final paused = await _host.pause();
      if (stale()) return;
      if (!paused) {
        await _host.stop();
        entry.hostEngineLoaded = false;
      }
      entry.snapshot = entry.snapshot.copyWith(
        state: AudioPlaybackState.paused,
      );
      _safeNotify();
    });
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
    bool stale() => _disposed || _activeTrackId != trackId;
    await _guardedHost(entry, stale, () async {
      final resumed = await _host.resume();
      if (stale()) return;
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
    });
  }

  /// Seeks [trackId] to [position] and synchronizes the native host if active.
  Future<void> seek(String trackId, Duration position) async {
    if (_disposed) return;
    final entry = _tracks[trackId];
    if (entry == null) return;
    final clamped = _clampMs(position.inMilliseconds, entry.snapshot.duration);
    entry.position.value = clamped;
    if (_activeTrackId == trackId && entry.hostEngineLoaded) {
      await _guardedHost(
        entry,
        () => _disposed || _activeTrackId != trackId,
        () => _host.seek(clamped),
      );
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
    final entry = _ensureEntry(track)..hostEngineLoaded = false;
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
    if (activeId != null && _tracks[activeId] != null) {
      final entry = _tracks[activeId]!..hostEngineLoaded = false;
      entry.snapshot = entry.snapshot.copyWith(state: AudioPlaybackState.idle);
    }
    _safeNotify();
    await _host.stop();
  }

  _TrackEntry? get _activeEntry =>
      _disposed || _activeTrackId == null ? null : _tracks[_activeTrackId!];

  /// Handles periodic progress callbacks emitted by the native host runner.
  void handleHostProgress(HostMediaPlaybackProgress progress) {
    final entry = _activeEntry;
    if (entry == null) return;
    var changed = false;
    var next = entry.snapshot;
    final dur = Duration(milliseconds: progress.durationMs);
    if (dur > Duration.zero && dur != next.duration) {
      next = next.copyWith(duration: dur);
      changed = true;
    }
    final clampedPos = _clampMs(progress.positionMs, next.duration);
    if (entry.position.value != clampedPos) entry.position.value = clampedPos;
    if (progress.isPlaying &&
        next.state != AudioPlaybackState.playing &&
        next.state != AudioPlaybackState.error) {
      next = next.copyWith(
        state: AudioPlaybackState.playing,
        clearErrorDetail: true,
      );
      changed = true;
    } else if (!progress.isPlaying &&
        next.state == AudioPlaybackState.playing) {
      next = next.copyWith(state: AudioPlaybackState.paused);
      changed = true;
    }
    if (changed) {
      entry.snapshot = next;
      _safeNotify();
    }
  }

  /// Handles end-of-stream completion emitted by the native host runner.
  void handleHostCompleted([int durationMs = 0]) {
    final entry = _activeEntry;
    if (entry == null) return;
    entry.hostEngineLoaded = false;
    var next = entry.snapshot;
    if (durationMs > 0 && next.duration == Duration.zero) {
      next = next.copyWith(duration: Duration(milliseconds: durationMs));
    }
    if (next.duration > Duration.zero) entry.position.value = next.duration;
    entry.snapshot = next.copyWith(
      state: AudioPlaybackState.paused,
      clearErrorDetail: true,
    );
    _safeNotify();
  }

  /// Handles runtime decode/playback errors emitted by the native host runner.
  void handleHostFailed([String? detail]) {
    final entry = _activeEntry;
    if (entry == null) return;
    entry.hostEngineLoaded = false;
    final trimmed = detail?.trim() ?? '';
    _setTrackError(
      entry,
      trimmed.isNotEmpty ? trimmed : 'Audio playback failed on this device.',
    );
  }

  _TrackEntry _ensureEntry(AudioTrackDescriptor track) {
    final existing = _tracks[track.id];
    if (existing != null) {
      if (track.path.isNotEmpty || track.title.isNotEmpty) {
        final d = existing.descriptor;
        existing.descriptor = AudioTrackDescriptor(
          id: track.id,
          path: track.path.isNotEmpty ? track.path : d.path,
          title: track.title.isNotEmpty ? track.title : d.title,
          sizeBytes: track.sizeBytes > 0 ? track.sizeBytes : d.sizeBytes,
          transcript: track.transcript.isNotEmpty
              ? track.transcript
              : d.transcript,
        );
      }
      return existing;
    }
    return _tracks[track.id] = _TrackEntry(track);
  }

  Future<void> _probeTrack(_TrackEntry entry) async {
    entry.probing = true;
    try {
      final path = entry.descriptor.path;
      final isWav = path.toLowerCase().endsWith('.wav');
      DecodedAudioWaveform? decoded = isWav
          ? await decodeWavFileOffIsolate(path, barCount: defaultBarCount)
          : null;
      if (decoded == null) {
        if (await _host.probe(path: path, barCount: defaultBarCount)
            case final p?) {
          decoded = (
            duration: Duration(milliseconds: p.durationMs),
            bars: p.peaks,
          );
        } else if (!isWav) {
          decoded = await decodeWavFileOffIsolate(
            path,
            barCount: defaultBarCount,
          );
        }
      }
      if (_disposed || decoded == null) return;
      entry.snapshot = entry.snapshot.copyWith(
        duration: decoded.duration > Duration.zero
            ? decoded.duration
            : entry.snapshot.duration,
        waveformBars: decoded.bars,
        metadataLoaded: true,
      );
      _safeNotify();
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

  static String _formatHostError(Object err) {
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
