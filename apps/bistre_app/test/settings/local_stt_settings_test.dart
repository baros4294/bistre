import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/providers/local_stt_settings_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_base.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/test_helpers.dart';

EngineLocalSttStatus _status({
  String selectedModelId = 'whisper-base',
  String? activeLoadedModelId,
  int totalDiskBytes = 0,
  List<EngineLocalSttModel>? models,
}) => EngineLocalSttStatus(
  selectedModelId: selectedModelId,
  activeLoadedModelId: activeLoadedModelId,
  runtimeInstalled: totalDiskBytes > 0,
  totalDiskBytes: totalDiskBytes,
  models:
      models ??
      const <EngineLocalSttModel>[
        EngineLocalSttModel(
          id: 'whisper-tiny',
          tier: EngineLocalSttTier.fast,
          displayLabel: 'Whisper Tiny (Q5_1)',
          sizeBytes: 32177911,
          state: EngineLocalSttInstallState.notInstalled,
        ),
        EngineLocalSttModel(
          id: 'whisper-base',
          tier: EngineLocalSttTier.balanced,
          displayLabel: 'Whisper Base (Q5_1)',
          sizeBytes: 59707625,
          state: EngineLocalSttInstallState.notInstalled,
        ),
        EngineLocalSttModel(
          id: 'whisper-small',
          tier: EngineLocalSttTier.highAccuracy,
          displayLabel: 'Whisper Small (Q5_1)',
          sizeBytes: 190085487,
          state: EngineLocalSttInstallState.notInstalled,
        ),
      ],
);

Future<(RecordingStubGateway, FolioController)> _makeController() async {
  final gw = RecordingStubGateway();
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.lifecycleController.bootstrap('/tmp/bistre_local_stt_test');
  return (gw, ctrl);
}

void main() {
  testWidgets(
    'LocalSttSettingsSection renders curated models, downloads with progress, cancels, switches, removes, and unloads',
    (tester) async {
      final (gw, ctrl) = await _makeController();
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      var current = _status();
      final called = <String>[];
      gw
        ..on<EngineLocalSttStatus>('localSttStatus', (_) => current)
        ..on<EngineLocalSttStatus>('localSttDownloadModel', (c) {
          final id = c.arg(0)! as String;
          called.add('download:$id');
          current = _status(
            models: [
              for (final m in current.models)
                if (m.id == id)
                  EngineLocalSttModel(
                    id: m.id,
                    tier: m.tier,
                    displayLabel: m.displayLabel,
                    sizeBytes: m.sizeBytes,
                    state: EngineLocalSttInstallState.downloading,
                    progress: EngineLocalSttProgress(
                      modelId: m.id,
                      downloadedBytes: m.sizeBytes ~/ 2,
                      totalBytes: m.sizeBytes,
                      percent: 48,
                      state: EngineLocalSttInstallState.downloading,
                    ),
                  )
                else
                  m,
            ],
          );
          return current;
        })
        ..on<EngineLocalSttStatus>('localSttCancelDownload', (c) {
          final id = c.arg(0)! as String;
          called.add('cancel:$id');
          current = _status();
          return current;
        })
        ..on<EngineLocalSttStatus>('localSttSelectModel', (c) {
          final id = c.arg(0)! as String;
          called.add('select:$id');
          current = _status(
            selectedModelId: id,
            activeLoadedModelId: current.activeLoadedModelId,
            totalDiskBytes: current.totalDiskBytes,
            models: current.models,
          );
          return current;
        })
        ..on<EngineLocalSttStatus>('localSttRemoveModel', (c) {
          final id = c.arg(0)! as String;
          called.add('remove:$id');
          current = _status(
            selectedModelId: current.selectedModelId,
            models: [
              for (final m in current.models)
                if (m.id == id)
                  EngineLocalSttModel(
                    id: m.id,
                    tier: m.tier,
                    displayLabel: m.displayLabel,
                    sizeBytes: m.sizeBytes,
                    state: EngineLocalSttInstallState.notInstalled,
                  )
                else
                  m,
            ],
          );
          return current;
        })
        ..on<EngineLocalSttStatus>('localSttUnload', (_) {
          called.add('unload');
          current = _status(
            selectedModelId: current.selectedModelId,
            totalDiskBytes: current.totalDiskBytes,
            models: current.models,
          );
          return current;
        });

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: LocalSttSettingsSection(
            controller: ctrl,
            isDesktopOverride: true,
          ),
        ),
        size: const Size(760, 720),
        settle: true,
      );

      expect(find.text('Whisper Tiny (Q5_1)'), findsOneWidget);
      expect(find.text('Whisper Base (Q5_1)'), findsOneWidget);
      expect(find.text('Whisper Small (Q5_1)'), findsOneWidget);
      expect(find.text('Fast'), findsOneWidget);
      expect(find.text('Balanced'), findsOneWidget);
      expect(find.text('High-Accuracy'), findsOneWidget);

      // Start download on whisper-base and verify live progress + cancel button.
      await tester.tap(
        find.byKey(const ValueKey('local_stt_download_whisper-base')),
      );
      await tester.pump();
      expect(called, contains('download:whisper-base'));
      expect(find.text('Downloading 48%'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local_stt_cancel_whisper-base')),
        findsOneWidget,
      );

      // Cancel download.
      await tester.tap(
        find.byKey(const ValueKey('local_stt_cancel_whisper-base')),
      );
      await tester.pump();
      expect(called, contains('cancel:whisper-base'));
      expect(find.text('Downloading 48%'), findsNothing);

      // Now simulate two installed models with whisper-base loaded in RAM.
      current = _status(
        activeLoadedModelId: 'whisper-base',
        totalDiskBytes: 91885536,
        models: const <EngineLocalSttModel>[
          EngineLocalSttModel(
            id: 'whisper-tiny',
            tier: EngineLocalSttTier.fast,
            displayLabel: 'Whisper Tiny (Q5_1)',
            sizeBytes: 32177911,
            state: EngineLocalSttInstallState.installed,
            installedBytes: 32177911,
          ),
          EngineLocalSttModel(
            id: 'whisper-base',
            tier: EngineLocalSttTier.balanced,
            displayLabel: 'Whisper Base (Q5_1)',
            sizeBytes: 59707625,
            state: EngineLocalSttInstallState.installed,
            installedBytes: 59707625,
          ),
          EngineLocalSttModel(
            id: 'whisper-small',
            tier: EngineLocalSttTier.highAccuracy,
            displayLabel: 'Whisper Small (Q5_1)',
            sizeBytes: 190085487,
            state: EngineLocalSttInstallState.notInstalled,
          ),
        ],
      );

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: LocalSttSettingsSection(
            key: const ValueKey('reloaded_installed'),
            controller: ctrl,
            isDesktopOverride: true,
          ),
        ),
        size: const Size(760, 720),
        settle: true,
      );

      // Verify sibling Use + Remove buttons align within <= 1.5 dp vertical center delta.
      final useRect = tester.getRect(
        find.byKey(const ValueKey('local_stt_use_whisper-tiny')),
      );
      final removeRect = tester.getRect(
        find.byKey(const ValueKey('local_stt_remove_whisper-tiny')),
      );
      expect(
        (useRect.center.dy - removeRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );

      // Switch to whisper-tiny.
      await tester.tap(
        find.byKey(const ValueKey('local_stt_use_whisper-tiny')),
      );
      await tester.pump();
      expect(called, contains('select:whisper-tiny'));

      // Unload resident worker.
      expect(
        find.byKey(const ValueKey('local_stt_unload_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('local_stt_unload_button')));
      await tester.pump();
      expect(called, contains('unload'));
      expect(
        find.byKey(const ValueKey('local_stt_unload_button')),
        findsNothing,
      );

      // Remove whisper-base.
      await tester.tap(
        find.byKey(const ValueKey('local_stt_remove_whisper-base')),
      );
      await tester.pump();
      expect(called, contains('remove:whisper-base'));
      expect(
        find.byKey(const ValueKey('local_stt_download_whisper-base')),
        findsOneWidget,
      );
    },
  );

  testWidgets('LocalSttSettingsSection is completely hidden on Android', (
    tester,
  ) async {
    final (gw, ctrl) = await _makeController();
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      LocalSttSettingsSection(controller: ctrl, isDesktopOverride: false),
      size: const Size(420, 720),
      settle: true,
    );

    expect(find.text('Offline speech to text'), findsNothing);
    expect(find.text('Whisper Base (Q5_1)'), findsNothing);
    expect(gw.calls.where((c) => c.method == 'localSttStatus'), isEmpty);
  });

  testWidgets(
    'LocalSttSettingsSection renders without overflow at phone width and 200% text scale',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final (gw, ctrl) = await _makeController();
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      gw.on<EngineLocalSttStatus>(
        'localSttStatus',
        (_) => _status(
          activeLoadedModelId: 'whisper-base',
          totalDiskBytes: 91885536,
          models: const <EngineLocalSttModel>[
            EngineLocalSttModel(
              id: 'whisper-tiny',
              tier: EngineLocalSttTier.fast,
              displayLabel: 'Whisper Tiny (Q5_1)',
              sizeBytes: 32177911,
              state: EngineLocalSttInstallState.installed,
              installedBytes: 32177911,
            ),
            EngineLocalSttModel(
              id: 'whisper-small',
              tier: EngineLocalSttTier.highAccuracy,
              displayLabel: 'Whisper Small (Q5_1)',
              sizeBytes: 190085487,
              state: EngineLocalSttInstallState.notInstalled,
            ),
          ],
        ),
      );
      for (final (locale, scale) in const [('en', 2.0), ('ar', 2.0)]) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: LocalSttSettingsSection(
              key: ValueKey('narrow_${locale}_$scale'),
              controller: ctrl,
              isDesktopOverride: true,
            ),
          ),
          size: const Size(360, 720),
          locale: locale,
          textScale: scale,
          settle: true,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  test(
    'resolveDictationErrorKey maps missing local STT model to guidance key',
    () {
      expect(
        FolioControllerBase.resolveDictationErrorKey(
          StateError(
            'diag.provider.model_required: local_stt_model_not_installed',
          ),
        ),
        L10nKey.voiceDictateLocalModelRequired,
      );
      expect(
        FolioControllerBase.resolveDictationErrorKey(
          StateError('diag.provider.not_configured'),
        ),
        L10nKey.diagProviderNotConfigured,
      );
    },
  );
}
