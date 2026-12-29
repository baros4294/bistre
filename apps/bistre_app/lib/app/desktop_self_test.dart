import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/bistre_engine.dart';
import '../platform/desktop_host.dart';
import '../platform/host_channel.dart';
import 'desktop_self_test_probes.dart';

export 'desktop_self_test_probes.dart'
    show DesktopSelfTestStep, HostChannelInvoke;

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
  if (args.contains('--self-test')) return true;
  final raw =
      (env ?? Platform.environment)['BISTRE_SELF_TEST']?.trim().toLowerCase() ??
      '';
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
    for (final step in report.steps.where((s) => !s.passed)) {
      stderr.writeln(
        '[BISTRE_SELF_TEST] FAILED step=${step.name}: ${step.detail}',
      );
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

  final (dataDir, ownsTempDir) = await _resolveSelfTestDataDir(dataDirOverride);
  var engineInitialized = false;
  try {
    final healthStep = await runDaemonHealthStep(effectiveGateway, dataDir);
    steps.add(healthStep);
    engineInitialized = healthStep.passed;

    steps.add(
      engineInitialized
          ? await runVaultRoundtripStep(effectiveGateway)
          : const DesktopSelfTestStep(
              name: 'vault_roundtrip',
              passed: false,
              durationMs: 0,
              detail: 'skipped because daemon_health failed',
            ),
    );
    steps.add(await runAudioChannelParityStep(effectiveInvoke, platform));
  } finally {
    await _cleanupSelfTestRuntime(
      gateway: effectiveGateway,
      engineInitialized: engineInitialized,
      dataDir: dataDir,
      ownsTempDir: ownsTempDir,
      stopTempDaemon: stopTempDaemon ?? _stopSiblingTempDaemon,
      deleteTempDir: deleteTempDir ?? _deleteDirectoryQuietly,
    );
  }

  totalWatch.stop();
  return DesktopSelfTestReport(
    passed: steps.isNotEmpty && steps.every((step) => step.passed),
    platform: platform,
    totalDurationMs: totalWatch.elapsedMilliseconds,
    steps: List<DesktopSelfTestStep>.unmodifiable(steps),
  );
}

Future<(String, bool)> _resolveSelfTestDataDir(String? override) async {
  final explicit = (override ?? Platform.environment['BISTRE_DATA_DIR'] ?? '')
      .trim();
  if (explicit.isNotEmpty) return (explicit, false);
  final dir = await Directory.systemTemp.createTemp('bistre_self_test_');
  return (dir.path, true);
}

Future<Object?> _defaultInvokeHost(String method, [Object? arguments]) =>
    const MethodChannel(kBistreHostChannelName)
        .invokeMethod<Object?>(method, arguments);

Future<void> _cleanupSelfTestRuntime({
  required BistreEngineGateway gateway,
  required bool engineInitialized,
  required String dataDir,
  required bool ownsTempDir,
  required Future<void> Function(String dataDir) stopTempDaemon,
  required Future<void> Function(String dataDir) deleteTempDir,
}) async {
  Future<void> runGuarded(String label, Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      stderr.writeln('[BISTRE_SELF_TEST] WARN $label failed: $error');
    }
  }

  if (engineInitialized) await runGuarded('shutdown', gateway.shutdown);
  if (!ownsTempDir) return;
  await runGuarded('stopTempDaemon', () => stopTempDaemon(dataDir));
  await runGuarded('deleteTempDir', () => deleteTempDir(dataDir));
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
