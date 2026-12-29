part of 'api.dart';

/// Unified desktop audio FFI bindings (Windows WASAPI + Linux PulseAudio/PipeWire/ALSA).
extension BistreNativeAudioBridge on BistreNativeBridge {
  static bool get _isDesktopAudioSupported =>
      Platform.isWindows || Platform.isLinux;

  Future<void> audioPlayWavBytes({
    required List<int> wavBytes,
    bool waitForCompletion = true,
  }) async {
    final fn = _audioPlayWavBytes;
    if (fn == null) throw UnsupportedError('bistre_audio_play_wav_bytes');
    final flag = waitForCompletion ? 1 : 0;
    await _withBytes(
      wavBytes,
      (p, l) => _expectVoid(_invokeAsync((id, cb) => fn(id, p, l, flag, cb))),
    );
  }

  Future<void> audioStopPlayback() {
    final fn = _audioStopPlayback;
    if (fn == null) throw UnsupportedError('bistre_audio_stop_playback');
    return _expectVoid(_invokeAsync(fn));
  }

  Future<DesktopAudioVolume> audioSetVolume({
    required double volume,
    bool muted = false,
  }) async {
    final fn = _audioSetVolume;
    if (fn == null) throw UnsupportedError('bistre_audio_set_volume');
    final mutedFlag = muted ? 1 : 0;
    final raw = await _expectString(
      _invokeAsync((id, cb) => fn(id, volume, mutedFlag, cb)),
    );
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException(
        'Audio volume failed: Native bridge returned malformed volume state. Retry the call.',
      );
    }
    return DesktopAudioVolume.fromJson(decoded);
  }

  Future<List<DesktopAudioDevice>> audioListDevices() async {
    final fn = _audioListDevices;
    if (fn == null) throw UnsupportedError('bistre_audio_list_devices');
    final raw = await _expectString(_invokeAsync(fn));
    final decoded = jsonDecode(raw);
    if (decoded is! List<Object?>) {
      throw const FormatException(
        'Audio device enumeration failed: Native bridge returned malformed device list. Retry listing devices.',
      );
    }
    return decoded
        .whereType<Map<String, Object?>>()
        .map(DesktopAudioDevice.fromJson)
        .toList(growable: false);
  }

  Future<void> audioStartMicCapture({
    required void Function(Uint8List pcm16, double rmsLevel) onFrame,
    required void Function(String error) onError,
    void Function()? onEnded,
  }) async {
    final fn = _audioStartMicCapture;
    if (fn == null) throw UnsupportedError('bistre_audio_start_mic_capture');
    _micCallable?.close();
    _micCallable = null;
    NativeCallable<_EventCbNative>? callable;
    callable = NativeCallable<_EventCbNative>.listener((
      int kind,
      Pointer<Uint8> ptr,
      int len,
    ) {
      final bytes = _takeBytes(ptr, len);
      if (kind == _kMicEventPcmFrame) {
        if (bytes.length < 4) return;
        final bd = ByteData.sublistView(bytes);
        final rms = bd.getFloat32(0, Endian.little);
        final pcm = bytes.length > 4 ? bytes.sublist(4) : Uint8List(0);
        onFrame(pcm, rms);
      } else if (kind == _kMicEventEnded) {
        if (identical(_micCallable, callable)) {
          _micCallable = null;
        }
        callable?.close();
        callable = null;
        onEnded?.call();
      } else if (kind == _kMicEventError) {
        if (identical(_micCallable, callable)) {
          _micCallable = null;
        }
        callable?.close();
        callable = null;
        final msg = bytes.isEmpty
            ? 'Microphone capture failed: Native audio error. Retry starting capture.'
            : utf8.decode(bytes, allowMalformed: true);
        onError(msg);
      }
    });
    _micCallable = callable;
    try {
      await _expectVoid(
        _invokeAsync((id, cb) => fn(id, callable!.nativeFunction, cb)),
      );
    } catch (_) {
      if (identical(_micCallable, callable)) {
        _micCallable = null;
      }
      callable?.close();
      callable = null;
      rethrow;
    }
  }

  Future<void> audioStopMicCapture() async {
    final fn = _audioStopMicCapture;
    if (fn == null) throw UnsupportedError('bistre_audio_stop_mic_capture');
    try {
      await _expectVoid(_invokeAsync(fn));
    } finally {
      _micCallable?.close();
      _micCallable = null;
    }
  }

  Future<DesktopAudioProbeReport> audioProbe() async {
    final fn = _audioProbe;
    if (fn == null) throw UnsupportedError('bistre_audio_probe');
    final raw = await _expectString(_invokeAsync(fn));
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException(
        'Audio probe failed: Native bridge returned malformed probe report. Retry the self-test.',
      );
    }
    return DesktopAudioProbeReport.fromJson(decoded);
  }
}

/// Enumerated desktop audio output or input device.
class DesktopAudioDevice {
  const DesktopAudioDevice({
    required this.id,
    required this.name,
    required this.kind,
    required this.isDefault,
  });

  factory DesktopAudioDevice.fromJson(Map<String, Object?> json) =>
      DesktopAudioDevice(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        kind: json['kind'] as String? ?? 'output',
        isDefault: json['isDefault'] as bool? ?? false,
      );

  final String id;
  final String name;
  final String kind;
  final bool isDefault;
}

/// Current desktop audio output volume (`0.0..=1.0`) and mute flag.
class DesktopAudioVolume {
  const DesktopAudioVolume({required this.volume, required this.muted});

  factory DesktopAudioVolume.fromJson(Map<String, Object?> json) =>
      DesktopAudioVolume(
        volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
        muted: json['muted'] as bool? ?? false,
      );

  final double volume;
  final bool muted;
}

/// Diagnostic report returned by `bistre_audio_probe`.
class DesktopAudioProbeReport {
  const DesktopAudioProbeReport({
    required this.backend,
    required this.outputDevices,
    required this.inputDevices,
    required this.playback,
    required this.capture,
  });

  factory DesktopAudioProbeReport.fromJson(Map<String, Object?> json) =>
      DesktopAudioProbeReport(
        backend: json['backend'] as String? ?? 'unknown',
        outputDevices: (json['outputDevices'] as num?)?.toInt() ?? 0,
        inputDevices: (json['inputDevices'] as num?)?.toInt() ?? 0,
        playback: json['playback'] as String? ?? '',
        capture: json['capture'] as String? ?? '',
      );

  final String backend;
  final int outputDevices;
  final int inputDevices;
  final String playback;
  final String capture;
}
