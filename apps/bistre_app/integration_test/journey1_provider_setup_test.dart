@Tags(<String>['ffi'])
library;

import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ffi_journey_harness.dart';

Future<void> _sendAndWaitForFinish(
  FrbBistreEngineGateway gateway,
  String threadId,
  String prompt,
) async {
  final done = Completer<void>();
  final sub = gateway.subscribeEvents().listen((event) {
    if (event is RunFinishedEvent &&
        event.threadId == threadId &&
        !done.isCompleted) {
      done.complete();
    }
  });
  try {
    await gateway.sendAndStreamReply(threadId: threadId, userContent: prompt);
    await done.future.timeout(const Duration(seconds: 8));
  } finally {
    await sub.cancel();
  }
}

void main() {
  final gateway = FrbBistreEngineGateway(libraryPath: locateFfiLibrary());

  test(
    'Journey 1: first launch seeds Big 4 built-in providers, fails closed',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j1_cold_');
      final health = await gateway.init(tmpDir.path);
      expect((health.statusKey, health.walModeActive), ('diag.ok', true));

      final presets = gateway.providerPresets();
      expect(presets.length, 5);
      expect(presets.map((p) => p.dialect).toSet(), <String>{
        'openai',
        'anthropic',
        'google_gemini',
        'custom_openai',
      });
      expect(
        presets.any((p) => p.name.toLowerCase().contains('openrouter')),
        isTrue,
      );

      final providers = await gateway.listProviders();
      expect(providers.map((p) => p.id).toSet(), <String>{
        'openai',
        'google_gemini',
        'anthropic',
        'openrouter',
      });
      expect(providers.every((p) => !p.hasApiKey), isTrue);

      for (final p in providers) {
        await gateway.deleteProvider(p.id);
      }
      expect(await gateway.listProviders(), isEmpty);

      final thread = await gateway.createThread('Cold Start', 'chat');
      await expectLater(
        () => gateway.sendAndStreamReply(
          threadId: thread.id,
          userContent: 'Hello without provider',
        ),
        throwsA(
          predicate<Object>(
            (e) => e.toString().contains('diag.provider.not_configured'),
          ),
        ),
      );
    },
  );

  test(
    'Journey 1: provider config, multi-key vault, catalog auto-fill',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j1_happy_');
      final ctrl = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Chat',
      );
      await ctrl.lifecycleController.bootstrap(tmpDir.path);

      final server = LoopbackProviderServer()
        ..modelIds = <String>['journey1-chat-model', 'journey1-fast-model']
        ..nextChunks = const <String>['First turn ', 'persisted via real FFI.'];
      await server.start();

      final created = await gateway.createProvider(
        name: 'Local Journey Server',
        dialect: 'custom_openai',
        baseUrl: server.baseUrl,
        defaultModel: '',
        iconSlug: 'ollama',
        customIconPath: '',
      );
      final withPrimary = await gateway.setProviderApiKey(
        providerId: created.id,
        apiKey: 'sk-journey1-primary-1111',
      );
      expect((withPrimary.hasApiKey, withPrimary.keyHint), (true, '••••1111'));

      expect(
        await ctrl.providerCatalogController.addProviderApiKey(
          created.id,
          'sk-journey1-backup-2222',
        ),
        isTrue,
      );
      expect(
        await ctrl.providerCatalogController.promoteProviderApiKey(
          created.id,
          1,
        ),
        isTrue,
      );
      expect(
        await ctrl.providerCatalogController.removeProviderApiKeyAt(
          created.id,
          1,
        ),
        isTrue,
      );
      expect(await gateway.getProviderApiKeys(created.id), <String>[
        'sk-journey1-backup-2222',
      ]);

      final models = await gateway.fetchProviderModels(created.id);
      expect(
        models.map((m) => m.id),
        containsAll(<String>['journey1-chat-model', 'journey1-fast-model']),
      );
      final updated = await gateway.updateProvider(
        providerId: created.id,
        defaultModel: models.first.id,
      );
      expect(updated.defaultModel, 'journey1-chat-model');
      await ctrl.modelCatalogController.ensureCachedModelsLoaded(created.id);
      expect(
        ctrl.modelsForProvider(created.id).map((m) => m.id),
        contains('journey1-chat-model'),
      );
      ctrl.dispose();

      await gateway.saveSettings(
        EngineSettings(
          theme: 'warm_sepia',
          trustPreset: 'strict',
          walletDailyCeilingMicros: null,
          fontSizePx: 16,
          lineHeightBps: 16500,
          readingWidthPx: 720,
          activeProviderId: created.id,
          activeModelId: 'journey1-chat-model',
        ),
      );
      final thread = await gateway.createThread('First Chat', 'chat');
      await _sendAndWaitForFinish(gateway, thread.id, 'Verify first chat turn');
      final nodes = await gateway.listNodes(thread.id);
      expect(
        nodes.any(
          (n) =>
              n.role == 'assistant' &&
              n.content == 'First turn persisted via real FFI.',
        ),
        isTrue,
      );

      await gateway.shutdown();
      await gateway.init(tmpDir.path);
      expect(await gateway.getProviderApiKeys(created.id), <String>[
        'sk-journey1-backup-2222',
      ]);
      expect((await gateway.listNodes(thread.id)).length, 2);
    },
  );

  test(
    'Journey 1: aborted catalog fetch, cancelled first turn leave setup',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j1_int_');
      await gateway.init(tmpDir.path);

      final server = LoopbackProviderServer()
        ..modelIds = <String>['journey1-chat-model']
        ..abortNextModelsConnection = true;
      await server.start();

      final provider = await gateway.createProvider(
        name: 'Interrupted Setup Server',
        dialect: 'custom_openai',
        baseUrl: server.baseUrl,
        defaultModel: 'journey1-chat-model',
        iconSlug: 'ollama',
        customIconPath: '',
      );
      await gateway.setProviderApiKey(
        providerId: provider.id,
        apiKey: 'sk-journey1-int-9999',
      );

      await expectLater(
        () => gateway.fetchProviderModels(provider.id),
        throwsA(isA<Object>()),
      );
      expect(await gateway.getProviderApiKeys(provider.id), <String>[
        'sk-journey1-int-9999',
      ]);

      final models = await gateway.fetchProviderModels(provider.id);
      expect(models.map((m) => m.id), contains('journey1-chat-model'));

      await gateway.saveSettings(
        EngineSettings(
          theme: 'warm_sepia',
          trustPreset: 'strict',
          walletDailyCeilingMicros: null,
          fontSizePx: 16,
          lineHeightBps: 16500,
          readingWidthPx: 720,
          activeProviderId: provider.id,
          activeModelId: 'journey1-chat-model',
        ),
      );

      final holdGate = Completer<void>();
      final started = Completer<void>();
      server
        ..holdAfterFirstChunk = holdGate
        ..firstChunkSent = started
        ..nextChunks = const <String>['Partial ', 'never finished'];

      final thread = await gateway.createThread('Interrupted Turn', 'chat');
      final finished = Completer<void>();
      final sub = gateway.subscribeEvents().listen((event) {
        if (event is RunFinishedEvent &&
            event.threadId == thread.id &&
            !finished.isCompleted) {
          finished.complete();
        }
      });
      try {
        await gateway.sendAndStreamReply(
          threadId: thread.id,
          userContent: 'Cancel mid first turn',
        );
        await started.future.timeout(const Duration(seconds: 8));
        await gateway.cancelActiveRun(thread.id);
        if (!holdGate.isCompleted) holdGate.complete();
        await finished.future.timeout(const Duration(seconds: 8));
      } finally {
        await sub.cancel();
      }

      server
        ..holdAfterFirstChunk = null
        ..firstChunkSent = null
        ..nextChunks = const <String>['Clean turn after interruption.'];
      await _sendAndWaitForFinish(gateway, thread.id, 'Retry after cancel');
      final nodes = await gateway.listNodes(thread.id);
      expect(
        nodes.any(
          (n) =>
              n.role == 'assistant' &&
              n.content == 'Clean turn after interruption.',
        ),
        isTrue,
      );
    },
  );

  test(
    'Journey 1: dead endpoint fails closed then recovers catalog, chat',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j1_off_');
      await gateway.init(tmpDir.path);
      final deadPort = await reserveClosedLoopbackPort();

      final offline = await gateway.createProvider(
        name: 'Offline Endpoint',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:$deadPort/v1',
        defaultModel: 'journey1-chat-model',
        iconSlug: 'server',
        customIconPath: '',
      );
      await expectLater(
        () => gateway.fetchProviderModels(offline.id),
        throwsA(isA<Object>()),
      );

      final liveServer = LoopbackProviderServer()
        ..modelIds = <String>['journey1-chat-model']
        ..nextChunks = const <String>['Recovered first turn online.'];
      await liveServer.start();

      await gateway.updateProvider(
        providerId: offline.id,
        baseUrl: liveServer.baseUrl,
      );
      final recovered = await gateway.fetchProviderModels(offline.id);
      expect(recovered.map((m) => m.id), contains('journey1-chat-model'));

      await gateway.saveSettings(
        EngineSettings(
          theme: 'warm_sepia',
          trustPreset: 'strict',
          walletDailyCeilingMicros: null,
          fontSizePx: 16,
          lineHeightBps: 16500,
          readingWidthPx: 720,
          activeProviderId: offline.id,
          activeModelId: 'journey1-chat-model',
        ),
      );
      final thread = await gateway.createThread('Recovered Chat', 'chat');
      await _sendAndWaitForFinish(gateway, thread.id, 'Verify online recovery');
      final nodes = await gateway.listNodes(thread.id);
      expect(
        nodes.any(
          (n) =>
              n.role == 'assistant' &&
              n.content == 'Recovered first turn online.',
        ),
        isTrue,
      );
    },
  );
}
