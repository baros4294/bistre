import 'dart:convert';

import 'package:bistre_app/app/desktop_self_test.dart';
import 'package:bistre_app/bridge/api.dart';
import 'package:bistre_app/bridge/engine_records.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

class _SelfTestFakeGateway extends RecordingStubGateway {
  _SelfTestFakeGateway({
    this.healthOverride,
    this.failInit = false,
    this.corruptVaultReadback = false,
  });

  final EngineHealth? healthOverride;
  final bool failInit;
  final bool corruptVaultReadback;

  final Map<String, String> _keys = <String, String>{};
  final List<String> deletedProviders = <String>[];
  bool shutdownCalled = false;

  @override
  Future<EngineBootSnapshot> initAndLoadBootSnapshot(
    String dataDir, {
    int nodeWindowLimit = 24,
  }) async {
    if (failInit) {
      throw StateError('daemon connect refused');
    }
    return super.initAndLoadBootSnapshot(
      dataDir,
      nodeWindowLimit: nodeWindowLimit,
    );
  }

  @override
  Future<EngineHealth> getHealth() async =>
      healthOverride ??
      const EngineHealth(
        coreVersion: '0.1.0-test',
        schemaVersion: 1,
        walModeActive: true,
        threadCount: 0,
        nodeCount: 0,
        activeRuns: 0,
        statusKey: 'diag.ok',
      );

  @override
  Future<EngineProvider> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    required String customIconPath,
    String? apiKey,
  }) async => EngineProvider(
    id: 'prov_self_test_1',
    name: name,
    dialect: dialect,
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    keyHint: '',
    hasApiKey: apiKey != null && apiKey.isNotEmpty,
    isEnabled: true,
    isBuiltin: false,
    useServerStateCache: false,
    createdAtMs: 1,
    updatedAtMs: 1,
  );

  @override
  Future<EngineProvider> setProviderApiKey({
    required String providerId,
    required String apiKey,
  }) async {
    _keys[providerId] = apiKey;
    return EngineProvider(
      id: providerId,
      name: 'bistre-self-test-probe',
      dialect: 'openai',
      baseUrl: 'http://127.0.0.1:1',
      defaultModel: 'self-test-model',
      keyHint: 'probe',
      hasApiKey: true,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 1,
      updatedAtMs: 2,
    );
  }

  @override
  Future<List<String>> getProviderApiKeys(String providerId) async {
    final stored = _keys[providerId];
    if (stored == null) return const <String>[];
    if (corruptVaultReadback) return const <String>['corrupted-value'];
    return <String>[stored];
  }

  @override
  Future<EngineProvider> clearProviderApiKey(String providerId) async {
    _keys.remove(providerId);
    return EngineProvider(
      id: providerId,
      name: 'bistre-self-test-probe',
      dialect: 'openai',
      baseUrl: 'http://127.0.0.1:1',
      defaultModel: 'self-test-model',
      keyHint: '',
      hasApiKey: false,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 1,
      updatedAtMs: 3,
    );
  }

  @override
  Future<void> deleteProvider(String providerId) async {
    deletedProviders.add(providerId);
    _keys.remove(providerId);
  }

  @override
  Future<void> shutdown() async {
    shutdownCalled = true;
  }
}

void main() {
  group('isSelfTestRequested', () {
    test('detects --self-test CLI flag and BISTRE_SELF_TEST env', () {
      expect(
        isSelfTestRequested(<String>['--self-test'], const <String, String>{}),
        isTrue,
      );
      expect(
        isSelfTestRequested(<String>[
          '--foo',
          '--self-test',
        ], const <String, String>{}),
        isTrue,
      );
      for (final truthy in const <String>['1', 'true', 'TRUE', 'on', 'yes']) {
        expect(
          isSelfTestRequested(const <String>[], <String, String>{
            'BISTRE_SELF_TEST': truthy,
          }),
          isTrue,
          reason: 'Expected BISTRE_SELF_TEST=$truthy to enable self-test',
        );
      }
      for (final falsy in const <String>['', '0', 'false', 'off', 'no']) {
        expect(
          isSelfTestRequested(const <String>[], <String, String>{
            'BISTRE_SELF_TEST': falsy,
          }),
          isFalse,
          reason: 'Expected BISTRE_SELF_TEST=$falsy to keep GUI mode',
        );
      }
    });
  });

  group('runDesktopSelfTest', () {
    DesktopAudioProbeAdapter makeOkProbe({
      List<String>? calls,
      void Function(List<int> wav)? onPlayWav,
      Future<void> Function()? onPlayError,
      Future<void> Function()? onMicError,
    }) => DesktopAudioProbeAdapter(
      listDevices: () async {
        calls?.add('listDevices');
        return const <DesktopAudioDevice>[];
      },
      setVolume: ({required double volume, required bool muted}) async {
        calls?.add('setVolume($volume,$muted)');
        return DesktopAudioVolume(volume: volume, muted: muted);
      },
      playWavBytes: (wavBytes, {required bool waitForCompletion}) async {
        calls?.add('playWavBytes');
        onPlayWav?.call(wavBytes);
        if (onPlayError != null) await onPlayError();
      },
      stopPlayback: () async => calls?.add('stopPlayback'),
      startMicCapture: ({required onFrame, required onError}) async {
        calls?.add('startMicCapture');
        if (onMicError != null) await onMicError();
      },
      stopMicCapture: () async => calls?.add('stopMicCapture'),
    );

    test('passes end-to-end on headless Linux with structured FFI no-device errors', () async {
      final gateway = _SelfTestFakeGateway();
      final calls = <String>[];
      var stoppedDaemon = false;
      var deletedTempDir = false;

      final report = await runDesktopSelfTest(
        gateway: gateway,
        platformOverride: 'linux',
        audioProbe: makeOkProbe(
          calls: calls,
          onPlayError: () => Future<void>.error(
            'Audio playback failed: No active output device. Connect speakers or headphones and try again.',
          ),
          onMicError: () => Future<void>.error(
            'Microphone capture failed: No default input device. Connect a microphone and try again.',
          ),
        ),
        stopTempDaemon: (_) async => stoppedDaemon = true,
        deleteTempDir: (_) async => deletedTempDir = true,
      );

      expect(report.passed, isTrue);
      expect(report.steps.map((s) => s.name), <String>[
        'daemon_health',
        'vault_roundtrip',
        'audio_ffi_probe',
      ]);
      expect(report.steps.every((s) => s.passed), isTrue);
      expect(calls, <String>[
        'listDevices',
        'setVolume(0.5,true)',
        'setVolume(1.0,false)',
        'playWavBytes',
        'startMicCapture',
      ]);
      expect(gateway.deletedProviders, <String>['prov_self_test_1']);
      expect(gateway.shutdownCalled, isTrue);
      expect(stoppedDaemon, isTrue);
      expect(deletedTempDir, isTrue);

      final jsonLine = report.formatJsonLine();
      expect(jsonLine, startsWith('[BISTRE_SELF_TEST] '));
      final decoded = jsonDecode(
        jsonLine.substring('[BISTRE_SELF_TEST] '.length),
      ) as Map<String, Object?>;
      expect(decoded['status'], 'ok');
      expect(decoded['platform'], 'linux');
    });

    test('exercises 5 ms silent WAV playback and mic capture on Windows via Rust FFI', () async {
      final gateway = _SelfTestFakeGateway();
      final calls = <String>[];
      Uint8List? capturedWav;

      final report = await runDesktopSelfTest(
        gateway: gateway,
        platformOverride: 'windows',
        dataDirOverride: '/tmp/explicit-dir',
        audioProbe: makeOkProbe(
          calls: calls,
          onPlayWav: (wav) => capturedWav = Uint8List.fromList(wav),
        ),
      );

      expect(report.passed, isTrue);
      expect(calls, <String>[
        'listDevices',
        'setVolume(0.5,true)',
        'setVolume(1.0,false)',
        'playWavBytes',
        'stopPlayback',
        'startMicCapture',
        'stopMicCapture',
      ]);
      expect(capturedWav, isNotNull);
      expect(capturedWav!.length, 44 + 160);
      expect(ascii.decode(capturedWav!.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(capturedWav!.sublist(8, 12)), 'WAVE');
    });

    test(
      'fails audio_ffi_probe on MissingPluginException or unstructured error',
      () async {
        final gateway = _SelfTestFakeGateway();

        final report = await runDesktopSelfTest(
          gateway: gateway,
          platformOverride: 'linux',
          dataDirOverride: '/tmp/explicit-dir',
          audioProbe: makeOkProbe(
            onMicError: () => Future<void>.error(
              MissingPluginException('No implementation found'),
            ),
          ),
        );

        expect(report.passed, isFalse);
        final audioStep = report.steps.firstWhere(
          (s) => s.name == 'audio_ffi_probe',
        );
        expect(audioStep.passed, isFalse);
        expect(audioStep.detail, contains('MissingPluginException'));
        expect(gateway.shutdownCalled, isTrue);
      },
    );

    test(
      'fails daemon_health and skips vault_roundtrip when daemon init throws',
      () async {
        final gateway = _SelfTestFakeGateway(failInit: true);
        var deletedTempDir = false;

        final report = await runDesktopSelfTest(
          gateway: gateway,
          platformOverride: 'linux',
          audioProbe: makeOkProbe(),
          stopTempDaemon: (_) async {},
          deleteTempDir: (_) async => deletedTempDir = true,
        );

        expect(report.passed, isFalse);
        expect(report.steps[0].name, 'daemon_health');
        expect(report.steps[0].passed, isFalse);
        expect(report.steps[0].detail, contains('daemon connect refused'));
        expect(report.steps[1].name, 'vault_roundtrip');
        expect(report.steps[1].passed, isFalse);
        expect(report.steps[1].detail, contains('skipped'));
        expect(deletedTempDir, isTrue);
      },
    );

    test('fails vault_roundtrip when unsealed key mismatches and still deletes probe provider', () async {
      final gateway = _SelfTestFakeGateway(corruptVaultReadback: true);

      final report = await runDesktopSelfTest(
        gateway: gateway,
        platformOverride: 'linux',
        dataDirOverride: '/tmp/explicit-dir',
        audioProbe: makeOkProbe(),
      );

      expect(report.passed, isFalse);
      final vaultStep = report.steps.firstWhere(
        (s) => s.name == 'vault_roundtrip',
      );
      expect(vaultStep.passed, isFalse);
      expect(vaultStep.detail, contains('did not match'));
      expect(gateway.deletedProviders, <String>['prov_self_test_1']);
      expect(gateway.shutdownCalled, isTrue);
    });

    test(
      'fails daemon_health when daemon reports locked vault or non-ok status',
      () async {
        final gateway = _SelfTestFakeGateway(
          healthOverride: const EngineHealth(
            coreVersion: '0.1.0-test',
            schemaVersion: 1,
            walModeActive: false,
            threadCount: 0,
            nodeCount: 0,
            activeRuns: 0,
            statusKey: 'diag.degraded',
            vaultState: 'locked',
          ),
        );

        final report = await runDesktopSelfTest(
          gateway: gateway,
          platformOverride: 'linux',
          dataDirOverride: '/tmp/explicit-dir',
          audioProbe: makeOkProbe(),
        );

        expect(report.passed, isFalse);
        expect(report.steps[0].name, 'daemon_health');
        expect(report.steps[0].passed, isFalse);
        expect(report.steps[0].detail, contains('vaultState=locked'));
        expect(report.steps[0].detail, contains('walModeActive=false'));
      },
    );
  });
}
