import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../bridge/api.dart' as core;
import '../bridge/bistre_engine.dart';

/// Invokes a method on the native `bistre/desktop_host` platform channel.
typedef HostChannelInvoke = Future<Object?> Function(
  String method, [
  Object? arguments,
]);

/// Adapter for probing the unified Rust FFI desktop audio engine during `--self-test`.
class DesktopAudioProbeAdapter {
  const DesktopAudioProbeAdapter({
    required this.listDevices,
    required this.setVolume,
    required this.playWavBytes,
    required this.stopPlayback,
    required this.startMicCapture,
    required this.stopMicCapture,
  });

  factory DesktopAudioProbeAdapter.live() => DesktopAudioProbeAdapter(
    listDevices: core.audioListDevices,
    setVolume: core.audioSetVolume,
    playWavBytes: (wavBytes, {required bool waitForCompletion}) =>
        core.audioPlayWavBytes(
          wavBytes: wavBytes,
          waitForCompletion: waitForCompletion,
        ),
    stopPlayback: core.audioStopPlayback,
    startMicCapture: core.audioStartMicCapture,
    stopMicCapture: core.audioStopMicCapture,
  );

  final Future<List<core.DesktopAudioDevice>> Function() listDevices;
  final Future<core.DesktopAudioVolume> Function({
    required double volume,
    required bool muted,
  })
  setVolume;
  final Future<void> Function(
    List<int> wavBytes, {
    required bool waitForCompletion,
  })
  playWavBytes;
  final Future<void> Function() stopPlayback;
  final Future<void> Function({
    required void Function(Uint8List pcm16, double rmsLevel) onFrame,
    required void Function(String error) onError,
  })
  startMicCapture;
  final Future<void> Function() stopMicCapture;
}

/// Result of a single desktop `--self-test` verification step.
class DesktopSelfTestStep {
  const DesktopSelfTestStep({
    required this.name,
    required this.passed,
    required this.durationMs,
    required this.detail,
  });

  final String name;
  final bool passed;
  final int durationMs;
  final String detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'passed': passed,
    'duration_ms': durationMs,
    'detail': detail,
  };
}

Future<DesktopSelfTestStep> _timedStep(
  String name,
  Future<(bool, String)> Function() run,
) async {
  final watch = Stopwatch()..start();
  try {
    final (passed, detail) = await run();
    watch.stop();
    return DesktopSelfTestStep(
      name: name,
      passed: passed,
      durationMs: watch.elapsedMilliseconds,
      detail: detail,
    );
  } on MissingPluginException catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: name,
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'MissingPluginException: ${error.message ?? error}',
    );
  } catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: name,
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'exception: $error',
    );
  }
}

/// Verifies embedded daemon boot snapshot, WAL mode, and unlocked vault health.
Future<DesktopSelfTestStep> runDaemonHealthStep(
  BistreEngineGateway gateway,
  String dataDir,
) => _timedStep('daemon_health', () async {
  await gateway.initAndLoadBootSnapshot(dataDir, nodeWindowLimit: 1);
  final health = await gateway.getHealth();
  final issues = <String>[
    if (health.statusKey != 'diag.ok') 'statusKey=${health.statusKey}',
    if (!health.walModeActive) 'walModeActive=false',
    if (health.vaultState != 'unlocked') 'vaultState=${health.vaultState}',
    if (health.coreVersion.trim().isEmpty) 'coreVersion=empty',
  ];
  if (issues.isNotEmpty) {
    return (false, 'unhealthy daemon: ${issues.join(', ')}');
  }
  return (
    true,
    'core=${health.coreVersion} wal=${health.walModeActive} vault=${health.vaultState}',
  );
});

/// Verifies platform vault seal, unseal, and clear roundtrip on a temporary probe provider.
Future<DesktopSelfTestStep> runVaultRoundtripStep(
  BistreEngineGateway gateway,
) => _timedStep('vault_roundtrip', () async {
  String? providerId;
  try {
    final created = await gateway.createProvider(
      name: 'bistre-self-test-probe',
      dialect: 'openai',
      baseUrl: 'http://127.0.0.1:1',
      defaultModel: 'self-test-model',
      iconSlug: '',
      customIconPath: '',
    );
    providerId = created.id;
    final probeToken =
        'bistre-self-test-probe-${DateTime.now().microsecondsSinceEpoch}';
    final withKey = await gateway.setProviderApiKey(
      providerId: providerId,
      apiKey: probeToken,
    );
    if (!withKey.hasApiKey) {
      return (false, 'setProviderApiKey reported hasApiKey=false');
    }
    final keys = await gateway.getProviderApiKeys(providerId);
    if (!keys.contains(probeToken)) {
      return (false, 'unsealed key did not match written probe token');
    }
    final cleared = await gateway.clearProviderApiKey(providerId);
    final afterClear = await gateway.getProviderApiKeys(providerId);
    if (cleared.hasApiKey || afterClear.isNotEmpty) {
      return (false, 'clearProviderApiKey left key material behind');
    }
    return (true, 'seal/unseal/clear verified');
  } finally {
    if (providerId != null) {
      try {
        await gateway.deleteProvider(providerId);
      } catch (cleanupError) {
        stderr.writeln(
          '[BISTRE_SELF_TEST] WARN deleteProvider cleanup failed: $cleanupError',
        );
      }
    }
  }
});

bool _isExpectedHeadlessAudioError(String message) =>
    message.contains('Audio playback failed:') ||
    message.contains('Microphone capture failed:') ||
    message.contains('Microphone permission denied:');

/// Exercises the unified Rust FFI desktop audio engine (device enumeration,
/// volume/mute roundtrip, 5 ms silent WAV playback, stop, and mic start/stop).
///
/// Accepts structured `<Failure>: <Cause>. <Fix>` headless errors when no audio
/// hardware is attached, and fails on `MissingPluginException`, `UnsupportedError`,
/// or unstructured failures.
Future<DesktopSelfTestStep> runAudioFfiProbeStep(
  DesktopAudioProbeAdapter audio,
  String platform,
) => _timedStep('audio_ffi_probe', () async {
  final devices = await audio.listDevices();
  final outputs = devices.where((d) => d.kind == 'output').length;
  final inputs = devices.where((d) => d.kind == 'input').length;

  final muted = await audio.setVolume(volume: 0.5, muted: true);
  final restored = await audio.setVolume(volume: 1.0, muted: false);
  if (!muted.muted || restored.muted) {
    return (false, 'volume state roundtrip mismatch');
  }

  String playbackNote;
  try {
    await audio.playWavBytes(_buildSilentWavBytes(), waitForCompletion: true);
    await audio.stopPlayback();
    playbackNote = 'playback=ok';
  } on MissingPluginException {
    rethrow;
  } on UnsupportedError {
    rethrow;
  } on Object catch (error) {
    final msg = '$error';
    if (!_isExpectedHeadlessAudioError(msg)) {
      return (false, 'unstructured playback error: $msg');
    }
    playbackNote = 'playback=headless_no_device';
  }

  String captureNote;
  try {
    await audio.startMicCapture(onFrame: (_, _) {}, onError: (_) {});
    await audio.stopMicCapture();
    captureNote = 'capture=started_and_stopped';
  } on MissingPluginException {
    rethrow;
  } on UnsupportedError {
    rethrow;
  } on Object catch (error) {
    final msg = '$error';
    if (!_isExpectedHeadlessAudioError(msg)) {
      return (false, 'unstructured capture error: $msg');
    }
    captureNote = 'capture=headless_no_device';
  }

  return (
    true,
    'platform=$platform outputs=$outputs inputs=$inputs $playbackNote $captureNote',
  );
});

/// Builds a minimal valid 16 kHz mono 16-bit PCM WAV buffer (5 ms of silence).
Uint8List _buildSilentWavBytes() {
  const sampleRate = 16000,
      numChannels = 1,
      bitsPerSample = 16,
      dataBytes = 160;
  const blockAlign = numChannels * (bitsPerSample ~/ 8);
  const byteRate = sampleRate * blockAlign;
  final buffer = ByteData(44 + dataBytes);
  final bytes = buffer.buffer.asUint8List();
  bytes
    ..setRange(0, 4, ascii.encode('RIFF'))
    ..setRange(8, 12, ascii.encode('WAVE'))
    ..setRange(12, 16, ascii.encode('fmt '))
    ..setRange(36, 40, ascii.encode('data'));
  buffer
    ..setUint32(4, 36 + dataBytes, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, numChannels, Endian.little)
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, byteRate, Endian.little)
    ..setUint16(32, blockAlign, Endian.little)
    ..setUint16(34, bitsPerSample, Endian.little)
    ..setUint32(40, dataBytes, Endian.little);
  return bytes;
}
