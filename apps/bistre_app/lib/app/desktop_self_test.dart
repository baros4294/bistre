import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/bistre_engine.dart';
import '../platform/desktop_host.dart';
import '../platform/host_channel.dart';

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

/// Structured report emitted by headless desktop `--self-test` execution.
class DesktopSelfTestReport {
  const DesktopSelfTestReport({
    required this.passed,
    required this.platform,
    required this.totalDurationMs,
    required this.steps,
  });

  final bool passed;
  final String platform;
  final int totalDurationMs;
  final List<DesktopSelfTestStep> steps;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': passed ? 'ok' : 'fail',
    'platform': platform,
    'total_duration_ms': totalDurationMs,
    'steps': steps.map((step) => step.toJson()).toList(growable: false),
  };

  /// Single-line machine-readable JSON diagnostic line for CI and release logs.
  String formatJsonLine() => '[BISTRE_SELF_TEST] ${jsonEncode(toJson())}';
}

/// Returns `true` when `--self-test` is passed on the command line or
/// `BISTRE_SELF_TEST` is set to a truthy value (`1`, `true`, `on`, `yes`).
bool isSelfTestRequested(List<String> args, [Map<String, String>? env]) {
  if (args.contains('--self-test')) {
    return true;
  }
  final effectiveEnv = env ?? Platform.environment;
  final raw = effectiveEnv['BISTRE_SELF_TEST']?.trim().toLowerCase() ?? '';
  return raw == '1' || raw == 'true' || raw == 'on' || raw == 'yes';
}

/// Runs the headless desktop `--self-test` suite end to end and returns the
/// process exit code (`0` on full pass, `1` on any check failure).
Future<int> runDesktopSelfTestEntrypoint(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  registerDesktopHostHooks();
  runApp(const SizedBox.shrink());

  final report = await runDesktopSelfTest();
  final line = report.formatJsonLine();
  stdout.writeln(line);
  if (!report.passed) {
    stderr.writeln(line);
    for (final step in report.steps) {
      if (!step.passed) {
        stderr.writeln(
          '[BISTRE_SELF_TEST] FAILED step=${step.name}: ${step.detail}',
        );
      }
    }
  }
  await stdout.flush();
  await stderr.flush();
  return report.passed ? 0 : 1;
}

/// Executes real production desktop initialization checks:
/// 1. Embedded daemon startup/attach and health verification over FFI/IPC.
/// 2. Platform vault key roundtrip (Windows DPAPI / Linux key + XChaCha20-Poly1305).
/// 3. Native `bistre/desktop_host` audio/mic handler registration parity.
Future<DesktopSelfTestReport> runDesktopSelfTest({
  BistreEngineGateway? gateway,
  HostChannelInvoke? invokeHost,
  String? dataDirOverride,
  String? platformOverride,
  Future<void> Function(String dataDir)? stopTempDaemon,
  Future<void> Function(String dataDir)? deleteTempDir,
}) async {
  final totalWatch = Stopwatch()..start();
  final platform = platformOverride ?? Platform.operatingSystem;
  final effectiveGateway = gateway ?? FrbBistreEngineGateway();
  final effectiveInvoke = invokeHost ?? _defaultInvokeHost;
  final steps = <DesktopSelfTestStep>[];

  final resolvedDir = await _resolveSelfTestDataDir(dataDirOverride);
  var engineInitialized = false;
  try {
    final healthStep = await _runDaemonHealthStep(
      effectiveGateway,
      resolvedDir.path,
    );
    steps.add(healthStep);
    engineInitialized = healthStep.passed;

    if (engineInitialized) {
      steps.add(await _runVaultRoundtripStep(effectiveGateway));
    } else {
      steps.add(
        const DesktopSelfTestStep(
          name: 'vault_roundtrip',
          passed: false,
          durationMs: 0,
          detail: 'skipped because daemon_health failed',
        ),
      );
    }

    steps.add(await _runAudioChannelParityStep(effectiveInvoke, platform));
  } finally {
    await _cleanupSelfTestRuntime(
      gateway: effectiveGateway,
      engineInitialized: engineInitialized,
      dataDir: resolvedDir.path,
      ownsTempDir: resolvedDir.owned,
      stopTempDaemon: stopTempDaemon ?? _stopSiblingTempDaemon,
      deleteTempDir: deleteTempDir ?? _deleteDirectoryQuietly,
    );
  }

  totalWatch.stop();
  final allPassed = steps.isNotEmpty && steps.every((step) => step.passed);
  return DesktopSelfTestReport(
    passed: allPassed,
    platform: platform,
    totalDurationMs: totalWatch.elapsedMilliseconds,
    steps: List<DesktopSelfTestStep>.unmodifiable(steps),
  );
}

class _ResolvedDataDir {
  const _ResolvedDataDir(this.path, {required this.owned});

  final String path;
  final bool owned;
}

Future<_ResolvedDataDir> _resolveSelfTestDataDir(String? override) async {
  final explicit = (override ?? Platform.environment['BISTRE_DATA_DIR'] ?? '')
      .trim();
  if (explicit.isNotEmpty) {
    return _ResolvedDataDir(explicit, owned: false);
  }
  final dir = await Directory.systemTemp.createTemp('bistre_self_test_');
  return _ResolvedDataDir(dir.path, owned: true);
}

Future<Object?> _defaultInvokeHost(String method, [Object? arguments]) =>
    const MethodChannel(kBistreHostChannelName)
        .invokeMethod<Object?>(method, arguments);

Future<DesktopSelfTestStep> _runDaemonHealthStep(
  BistreEngineGateway gateway,
  String dataDir,
) async {
  final watch = Stopwatch()..start();
  try {
    await gateway.initAndLoadBootSnapshot(dataDir, nodeWindowLimit: 1);
    final health = await gateway.getHealth();
    final issues = <String>[];
    if (health.statusKey != 'diag.ok') {
      issues.add('statusKey=${health.statusKey}');
    }
    if (!health.walModeActive) {
      issues.add('walModeActive=false');
    }
    if (health.vaultState != 'unlocked') {
      issues.add('vaultState=${health.vaultState}');
    }
    if (health.coreVersion.trim().isEmpty) {
      issues.add('coreVersion=empty');
    }
    watch.stop();
    if (issues.isNotEmpty) {
      return DesktopSelfTestStep(
        name: 'daemon_health',
        passed: false,
        durationMs: watch.elapsedMilliseconds,
        detail: 'unhealthy daemon: ${issues.join(', ')}',
      );
    }
    return DesktopSelfTestStep(
      name: 'daemon_health',
      passed: true,
      durationMs: watch.elapsedMilliseconds,
      detail:
          'core=${health.coreVersion} wal=${health.walModeActive} vault=${health.vaultState}',
    );
  } catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: 'daemon_health',
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'exception: $error',
    );
  }
}

Future<DesktopSelfTestStep> _runVaultRoundtripStep(
  BistreEngineGateway gateway,
) async {
  final watch = Stopwatch()..start();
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
      watch.stop();
      return DesktopSelfTestStep(
        name: 'vault_roundtrip',
        passed: false,
        durationMs: watch.elapsedMilliseconds,
        detail: 'setProviderApiKey reported hasApiKey=false',
      );
    }
    final keys = await gateway.getProviderApiKeys(providerId);
    if (!keys.contains(probeToken)) {
      watch.stop();
      return DesktopSelfTestStep(
        name: 'vault_roundtrip',
        passed: false,
        durationMs: watch.elapsedMilliseconds,
        detail: 'unsealed key did not match written probe token',
      );
    }
    final cleared = await gateway.clearProviderApiKey(providerId);
    final afterClear = await gateway.getProviderApiKeys(providerId);
    if (cleared.hasApiKey || afterClear.isNotEmpty) {
      watch.stop();
      return DesktopSelfTestStep(
        name: 'vault_roundtrip',
        passed: false,
        durationMs: watch.elapsedMilliseconds,
        detail: 'clearProviderApiKey left key material behind',
      );
    }
    watch.stop();
    return DesktopSelfTestStep(
      name: 'vault_roundtrip',
      passed: true,
      durationMs: watch.elapsedMilliseconds,
      detail: 'seal/unseal/clear verified',
    );
  } catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: 'vault_roundtrip',
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'exception: $error',
    );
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
}

Future<DesktopSelfTestStep> _runAudioChannelParityStep(
  HostChannelInvoke invokeHost,
  String platform,
) async {
  final watch = Stopwatch()..start();
  final notes = <String>[];
  try {
    await invokeHost('stopAudioPlayback');
    notes.add('stopAudioPlayback=ok');
    await invokeHost('stopMicCapture');
    notes.add('stopMicCapture=ok');

    final micNote = await _probeMicStart(invokeHost);
    notes.add(micNote);

    if (platform == 'windows') {
      final playbackNote = await _probeWindowsWavPlayback(invokeHost);
      notes.add(playbackNote);
    }

    watch.stop();
    return DesktopSelfTestStep(
      name: 'audio_channel_parity',
      passed: true,
      durationMs: watch.elapsedMilliseconds,
      detail: notes.join('; '),
    );
  } on MissingPluginException catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: 'audio_channel_parity',
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'MissingPluginException: ${error.message ?? error}',
    );
  } catch (error) {
    watch.stop();
    return DesktopSelfTestStep(
      name: 'audio_channel_parity',
      passed: false,
      durationMs: watch.elapsedMilliseconds,
      detail: 'exception: $error',
    );
  }
}

Future<String> _probeMicStart(HostChannelInvoke invokeHost) async {
  try {
    final started = await invokeHost('startMicCapture');
    if (started == true) {
      await invokeHost('stopMicCapture');
      return 'startMicCapture=started_and_stopped';
    }
    return 'startMicCapture=returned_$started';
  } on PlatformException catch (error) {
    // Headless CI runners without physical audio hardware return a structured
    // PlatformException (never MissingPluginException).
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
  const sampleRate = 16000;
  const numChannels = 1;
  const bitsPerSample = 16;
  const dataBytes = 160;
  const byteRate = sampleRate * numChannels * (bitsPerSample ~/ 8);
  const blockAlign = numChannels * (bitsPerSample ~/ 8);
  final buffer = ByteData(44 + dataBytes);
  final bytes = buffer.buffer.asUint8List();
  bytes.setRange(0, 4, ascii.encode('RIFF'));
  buffer.setUint32(4, 36 + dataBytes, Endian.little);
  bytes.setRange(8, 12, ascii.encode('WAVE'));
  bytes.setRange(12, 16, ascii.encode('fmt '));
  buffer.setUint32(16, 16, Endian.little);
  buffer.setUint16(20, 1, Endian.little);
  buffer.setUint16(22, numChannels, Endian.little);
  buffer.setUint32(24, sampleRate, Endian.little);
  buffer.setUint32(28, byteRate, Endian.little);
  buffer.setUint16(32, blockAlign, Endian.little);
  buffer.setUint16(34, bitsPerSample, Endian.little);
  bytes.setRange(36, 40, ascii.encode('data'));
  buffer.setUint32(40, dataBytes, Endian.little);
  return bytes;
}

Future<void> _cleanupSelfTestRuntime({
  required BistreEngineGateway gateway,
  required bool engineInitialized,
  required String dataDir,
  required bool ownsTempDir,
  required Future<void> Function(String dataDir) stopTempDaemon,
  required Future<void> Function(String dataDir) deleteTempDir,
}) async {
  if (engineInitialized) {
    try {
      await gateway.shutdown();
    } catch (error) {
      stderr.writeln('[BISTRE_SELF_TEST] WARN shutdown failed: $error');
    }
  }
  if (!ownsTempDir) {
    return;
  }
  try {
    await stopTempDaemon(dataDir);
  } catch (error) {
    stderr.writeln('[BISTRE_SELF_TEST] WARN stopTempDaemon failed: $error');
  }
  try {
    await deleteTempDir(dataDir);
  } catch (error) {
    stderr.writeln('[BISTRE_SELF_TEST] WARN deleteTempDir failed: $error');
  }
}

Future<void> _stopSiblingTempDaemon(String dataDir) async {
  final exeDir = File(Platform.resolvedExecutable).parent;
  final daemonName = Platform.isWindows ? 'bistre-daemon.exe' : 'bistre-daemon';
  final daemonPath = '${exeDir.path}${Platform.pathSeparator}$daemonName';
  try {
    await Process.run(daemonPath, <String>[
      '--stop',
      '--data-dir',
      dataDir,
    ]).timeout(const Duration(seconds: 10));
  } on ProcessException catch (error) {
    stderr.writeln(
      '[BISTRE_SELF_TEST] WARN sibling bistre-daemon stop skipped: $error',
    );
  }
}

Future<void> _deleteDirectoryQuietly(String dataDir) async {
  try {
    await Directory(dataDir).delete(recursive: true);
  } on PathNotFoundException {
    // Already removed.
  }
}
