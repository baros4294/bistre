import 'package:flutter/services.dart';

/// Shared Flutter-to-native host MethodChannel name (`bistre/desktop_host`).
const String kBistreHostChannelName = 'bistre/desktop_host';

/// Shared Flutter-to-native Android power guard MethodChannel name.
const String kBistrePowerGuardChannelName = 'dev.bistre.app/power_guard';

/// Structured error captured from the most recent failed native audio operation
/// (WASAPI HRESULT/stage on Windows, CLI exit/stderr on Linux, AudioRecord/MediaPlayer on Android).
class HostAudioError {
  const HostAudioError({
    required this.method,
    required this.code,
    this.message,
    this.hresultHex,
  });

  final String method;
  final String code;
  final String? message;
  final String? hresultHex;

  /// Compact, single-line diagnostic suitable for error toasts and logs.
  String get compactSummary {
    final cleanMsg = message?.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (hresultHex != null && hresultHex!.isNotEmpty) {
      return '$code ($hresultHex)';
    }
    if (cleanMsg != null && cleanMsg.isNotEmpty) {
      final short = cleanMsg.length > 120
          ? '${cleanMsg.substring(0, 117)}...'
          : cleanMsg;
      return short.contains(code) ? short : '$code: $short';
    }
    return code;
  }
}

const Set<String> _kAudioHostMethods = <String>{
  'playWavBytes',
  'playNotificationSound',
  'startMicCapture',
  'speakTextAloud',
  'playMediaFile',
  'pauseAudioPlayback',
  'resumeAudioPlayback',
  'seekAudioPlayback',
  'setAudioPlaybackRate',
  'probeAudioFile',
};

HostAudioError? _lastHostAudioError;

/// Most recent structured error from a native audio call, or `null` if the last call succeeded.
HostAudioError? get lastHostAudioError => _lastHostAudioError;

/// Clears the recorded host audio error before starting a new audio operation.
void clearLastHostAudioError() {
  _lastHostAudioError = null;
}

/// True when [method] is a native audio I/O channel method whose failures should be surfaced.
bool isAudioHostMethod(String method) => _kAudioHostMethods.contains(method);

/// Records a structured native audio error from a [PlatformException], [MissingPluginException], or FFI error.
void recordHostAudioError(String method, Object error) {
  if (error is PlatformException) {
    String? hex;
    if (error.details case final Map<Object?, Object?> map) {
      final rawHex = map['hresultHex'];
      if (rawHex is String && rawHex.isNotEmpty) hex = rawHex;
    }
    _lastHostAudioError = HostAudioError(
      method: method,
      code: error.code,
      message: error.message,
      hresultHex: hex,
    );
    return;
  }
  if (error is MissingPluginException) {
    _lastHostAudioError = HostAudioError(
      method: method,
      code: '${method}_missing_plugin',
      message: error.message ?? 'native host channel unavailable',
    );
    return;
  }
  final text = '$error'.replaceAll(RegExp(r'\s+'), ' ').trim();
  _lastHostAudioError = HostAudioError(
    method: method,
    code: '${method}_failed',
    message: text.isEmpty ? null : text,
  );
}

/// Records an explicit audio failure code when a call returns `false` without throwing.
void recordHostAudioFailure(String method, String code, {String? message}) {
  _lastHostAudioError = HostAudioError(
    method: method,
    code: code,
    message: message,
  );
}

/// Invokes [method] on [channel], returning [fallback] on null/platform/missing-plugin errors.
Future<T> invokeHostChannel<T>(
  MethodChannel channel,
  String method,
  T fallback, {
  Object? args,
  void Function(PlatformException e)? onPlatformError,
  void Function(MissingPluginException e)? onMissingPlugin,
}) async {
  try {
    return await channel.invokeMethod<T>(method, args) ?? fallback;
  } on PlatformException catch (e) {
    onPlatformError?.call(e);
    return fallback;
  } on MissingPluginException catch (e) {
    onMissingPlugin?.call(e);
    return fallback;
  }
}
