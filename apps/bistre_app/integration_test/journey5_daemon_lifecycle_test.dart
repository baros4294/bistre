@Tags(<String>['ffi'])
library;

import 'dart:async';

import 'package:bistre_app/bridge/api.dart' show reclaimIdleMemoryIfAvailable;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ffi_journey_harness.dart';

Future<EngineProvider> _configureLoopbackProvider(
  FrbBistreEngineGateway gateway,
  LoopbackProviderServer server,
) async {
  final provider = await gateway.createProvider(
    name: 'Daemon Loopback',
    dialect: 'custom_openai',
    baseUrl: server.baseUrl,
    defaultModel: 'daemon-j5-model',
    iconSlug: 'ollama',
    customIconPath: '',
  );
  await gateway.applySettingMutation(
    EngineSettingMutation.textValue('active_provider_id', provider.id),
  );
  await gateway.applySettingMutation(
    const EngineSettingMutation.textValue('active_model_id', 'daemon-j5-model'),
  );
  return provider;
}

Future<bool> _waitForAssistantAndIdle(
  FrbBistreEngineGateway gateway,
  String threadId,
  String expectedSubstring,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (DateTime.now().isBefore(deadline)) {
    final nodes = await gateway.listNodes(threadId);
    final persisted = nodes.any(
      (n) => n.role == 'assistant' && n.content.contains(expectedSubstring),
    );
    if (persisted && (await gateway.listAgentRuns(onlyActive: true)).isEmpty) {
      return true;
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  return false;
}

void main() {
  final gateway = FrbBistreEngineGateway(libraryPath: locateFfiLibrary());

  test(
    'Journey 5: fresh dataDir auto-spawns daemon with WAL active, zero',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j5_cold_');
      final snap = await gateway.initAndLoadBootSnapshot(tmpDir.path);
      expect(snap.health.statusKey, 'diag.ok');
      expect(snap.health.walModeActive, isTrue);
      expect(snap.health.activeRuns, 0);
      expect(await gateway.listAgentRuns(onlyActive: true), isEmpty);
      expect((await gateway.powerGuardStatus()).platform, isNotEmpty);
    },
  );

  test(
    'Journey 5: daemon finishes background run after client close',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j5_happy_');
      final server = LoopbackProviderServer();
      await server.start();

      await gateway.init(tmpDir.path);
      await _configureLoopbackProvider(gateway, server);

      final ctrl1 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Daemon Background Chat',
      );
      await ctrl1.lifecycleController.bootstrap(tmpDir.path);
      final threadId = ctrl1.activeThread!.id;

      final holdGate = Completer<void>();
      final firstChunkSent = Completer<void>();
      server
        ..nextChunks = const <String>[
          'Background chunk 1, ',
          'completed while app was closed.',
        ]
        ..holdAfterFirstChunk = holdGate
        ..firstChunkSent = firstChunkSent;

      expect(
        await ctrl1.composerDraftController.submitPassage(
          'Run in daemon background',
        ),
        isTrue,
      );
      await firstChunkSent.future.timeout(const Duration(seconds: 8));

      // Close UI client and disconnect IPC without stopping bistre-daemon.
      ctrl1.dispose();
      await gateway.shutdown();

      // Release loopback stream so daemon finishes and commits to SQLite WAL while UI is closed.
      if (!holdGate.isCompleted) holdGate.complete();

      // Reopen a fresh controller on the same dataDir and verify background completion persisted.
      final ctrl2 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Daemon Background Chat',
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.lifecycleController.bootstrap(tmpDir.path);

      expect(
        await _waitForAssistantAndIdle(
          gateway,
          threadId,
          'completed while app was closed.',
        ),
        isTrue,
      );
      expect(await gateway.listAgentRuns(threadId: threadId), isNotEmpty);
      expect(await gateway.listAgentRuns(onlyActive: true), isEmpty);
    },
  );

  test(
    'Journey 5: client reattaches to active daemon run, cancels it',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j5_int_');
      final server = LoopbackProviderServer();
      await server.start();

      await gateway.init(tmpDir.path);
      await _configureLoopbackProvider(gateway, server);

      final ctrl1 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Interruptible Daemon Chat',
      );
      await ctrl1.lifecycleController.bootstrap(tmpDir.path);
      final threadId = ctrl1.activeThread!.id;

      final holdGate = Completer<void>();
      final firstChunkSent = Completer<void>();
      server
        ..nextChunks = const <String>['In-flight chunk ', 'held open']
        ..holdAfterFirstChunk = holdGate
        ..firstChunkSent = firstChunkSent;

      expect(
        await ctrl1.composerDraftController.submitPassage(
          'Hold open across reopen',
        ),
        isTrue,
      );
      await firstChunkSent.future.timeout(const Duration(seconds: 8));

      // Disconnect client 1 while daemon run is still active.
      ctrl1.dispose();
      await gateway.shutdown();

      // Reattach fresh client 2 while holdGate is still held.
      final ctrl2 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Interruptible Daemon Chat',
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.lifecycleController.bootstrap(tmpDir.path);

      final activeBeforeCancel = await gateway.listAgentRuns(onlyActive: true);
      expect(activeBeforeCancel.any((r) => r.threadId == threadId), isTrue);

      await ctrl2.composerDraftController.cancelStreamingFor(threadId);
      if (!holdGate.isCompleted) holdGate.complete();

      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (((await gateway.listAgentRuns(onlyActive: true)).isNotEmpty ||
              ctrl2.isStreaming) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(await gateway.listAgentRuns(onlyActive: true), isEmpty);
      expect(ctrl2.isStreaming, isFalse);

      // Verify a follow-up turn completes cleanly after mid-run interruption.
      server
        ..holdAfterFirstChunk = null
        ..firstChunkSent = null
        ..nextChunks = const <String>['Recovered after reattached cancel.'];
      expect(
        await ctrl2.composerDraftController.submitPassage('Follow up turn'),
        isTrue,
      );
      expect(
        await _waitForAssistantAndIdle(
          gateway,
          threadId,
          'Recovered after reattached cancel.',
        ),
        isTrue,
      );
      expect(await gateway.listAgentRuns(onlyActive: true), isEmpty);
    },
  );

  test(
    'Journey 5: idle resume, daemon stop, auto-restart, state continuity',
    () async {
      final tmpDir = openIsolatedFfiDir(gateway, prefix: 'bistre_j5_restart_');
      final server = LoopbackProviderServer();
      await server.start();

      await gateway.init(tmpDir.path);
      await _configureLoopbackProvider(gateway, server);

      final ctrl1 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Resumable Daemon Chat',
      );
      await ctrl1.lifecycleController.bootstrap(tmpDir.path);
      final threadId = ctrl1.activeThread!.id;
      const draftText = 'Draft persisted across idle resume and daemon stop';
      await gateway.saveDraft(threadId, draftText);

      // Simulate long-idle reclaim, power resume, and event stream reconnect.
      await reclaimIdleMemoryIfAvailable();
      await ctrl1.lifecycleController.onAppResumed();
      await ctrl1.engineEventController.reconnectEventStream();
      expect((await gateway.getHealth()).statusKey, 'diag.ok');

      // Stop daemon process to simulate crash/offline daemon, then auto-restart via fresh bootstrap.
      ctrl1.dispose();
      await gateway.shutdown();
      await stopDaemonForDir(tmpDir.path);

      final ctrl2 = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Resumable Daemon Chat',
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.lifecycleController.bootstrap(tmpDir.path);

      expect((await gateway.getHealth()).statusKey, 'diag.ok');
      final snap = await gateway.loadThreadSnapshot(
        EngineThreadSnapshotRequest(threadId: threadId),
      );
      expect(snap.draft, draftText);

      server.nextChunks = const <String>[
        'Turn succeeded after daemon restart.',
      ];
      expect(
        await ctrl2.composerDraftController.submitPassage(
          'Verify live daemon restart',
        ),
        isTrue,
      );
      expect(
        await _waitForAssistantAndIdle(
          gateway,
          threadId,
          'Turn succeeded after daemon restart.',
        ),
        isTrue,
      );
    },
  );
}
