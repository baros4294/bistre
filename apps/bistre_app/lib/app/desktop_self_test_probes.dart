import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../bridge/bistre_engine.dart';

/// Invokes a method on the native `bistre/desktop_host` platform channel.
typedef HostChannelInvoke = Future<Object?> Function(
  String method, [
  Object? arguments,
]);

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

/// Verifies native `bistre/desktop_host` audio and microphone handler registration parity.
Future<DesktopSelfTestStep> runAudioChannelParityStep(
  HostChannelInvoke invokeHost,
  String platform,
) => _timedStep('audio_channel_parity', () async {
  await invokeHost('stopAudioPlayback');
  await invokeHost('stopMicCapture');
  final notes = <String>[
    'stopAudioPlayback=ok',
    'stopMicCapture=ok',
    await _probeMicStart(invokeHost),
    if (platform == 'windows') await _probeWindowsWavPlayback(invokeHost),
  ];
  return (true, notes.join('; '));
});

Future<String> _probeMicStart(HostChannelInvoke invokeHost) async {
  try {
    final started = await invokeHost('startMicCapture');
    if (started == true) {
      await invokeHost('stopMicCapture');
      return 'startMicCapture=started_and_stopped';
    }
    return 'startMicCapture=returned_$started';
  } on PlatformException catch (error) {
    return 'startMicCapture=headless_platform_error(${error.code})';
  }
}

Future<String> _probeWindowsWavPlayback(HostChannelInvoke invokeHost) async {
  try {
    final played = await invokeHost('playWavBytes', <String, Object?>{
      'bytes': _buildSilentWavBytes(),
    });
    await invokeHost('stopAudioPlayback');
    return 'playWavBytes=returned_$played';
  } on PlatformException catch (error) {
    return 'playWavBytes=headless_platform_error(${error.code})';
  }
}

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
