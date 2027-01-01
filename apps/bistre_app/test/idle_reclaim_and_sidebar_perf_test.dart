import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

EngineAgentRun _makeRun({
  required String id,
  required String threadId,
  required EngineRunStatus status,
  int updatedAtMs = 100,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  mode: 'act',
  status: status,
  stepIndex: 1,
  maxSteps: 4,
  unattendedPolicy: 'pause_and_notify',
  lastHeartbeatMs: updatedAtMs,
  costMicros: 0,
  createdAtMs: updatedAtMs,
  updatedAtMs: updatedAtMs,
);

ToolActivityEntry _makeTool(String id, String threadId, String runId) =>
    ToolActivityEntry(
      id: id,
      toolName: 'read_file',
      summary: 'read',
      status: 'completed',
      argumentsJson: '{}',
      riskTier: 'safe',
      outputText: 'ok',
      threadId: threadId,
      runId: runId,
    );

void main() {
  tearDown(() {
    IdleMemoryManager.instance.resetForTest();
    BistreFontManager.clearSystemFontsCache();
  });

  test('runIdleCompaction trims inactive runs, cold catalog lists, and system fonts', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final activeThread = gw.seedThread(title: 'Active');
    final coldThread = gw.seedThread(title: 'Cold');
    final runningThread = gw.seedThread(title: 'Running');
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    addTearDown(ctrl.dispose);

    ctrl.catalog.providers = gw.providers;
    ctrl.threadStore
      ..threads = <EngineThread>[activeThread, coldThread, runningThread]
      ..activeThread = activeThread;
    ctrl.session
      ..activeThreadId = activeThread.id
      ..agentRuns = <EngineAgentRun>[
        _makeRun(
          id: 'run-active-thread',
          threadId: activeThread.id,
          status: EngineRunStatus.completed,
        ),
        _makeRun(
          id: 'run-cold',
          threadId: coldThread.id,
          status: EngineRunStatus.completed,
        ),
        _makeRun(
          id: 'run-live',
          threadId: runningThread.id,
          status: EngineRunStatus.running,
        ),
      ];

    ctrl.session.putHydratedRunSteps('run-active-thread', [
      _makeTool('c1', activeThread.id, 'run-active-thread'),
    ]);
    ctrl.session.putHydratedRunSteps('run-cold', [
      _makeTool('c2', coldThread.id, 'run-cold'),
    ]);
    ctrl.session.putHydratedRunSteps('run-live', [
      _makeTool('c3', runningThread.id, 'run-live'),
    ]);
    ctrl.session.recordLiveToolActivity(
      _makeTool('l1', activeThread.id, 'run-active-thread'),
    );
    ctrl.session.recordLiveToolActivity(
      _makeTool('l2', coldThread.id, 'run-cold'),
    );
    ctrl.session.recordLiveToolActivity(
      _makeTool('l3', runningThread.id, 'run-live'),
    );

    ctrl.catalog
      ..storageFiles = const <EngineStorageFileEntry>[
        EngineStorageFileEntry(
          relPath: 'attachments/a.png',
          category: EngineStorageFileCategory.attachments,
          sizeBytes: 1024,
          modifiedMs: 1,
          deletable: true,
        ),
      ]
      ..modelsByProvider['openai'] = const <EngineProviderModel>[
        EngineProviderModel(id: kTestChatModel, displayName: kTestChatModel),
      ]
      ..modelsByProvider['anthropic'] = const <EngineProviderModel>[
        EngineProviderModel(id: kTestProModel, displayName: kTestProModel),
      ]
      ..catalogInfoByKey['openai\n$kTestChatModel'] =
          const EngineModelCatalogInfo(contextWindow: 128000)
      ..catalogInfoByKey['anthropic\n$kTestProModel'] =
          const EngineModelCatalogInfo(contextWindow: 200000)
      ..mcpCachedTools = const <String, List<String>>{
        'srv-1': <String>['search'],
      }
      ..contextLimit = 128000
      ..modelInfo = const EngineModelCatalogInfo(contextWindow: 128000);

    BistreFontManager.debugSetCachedSystemFonts(const <LocalFontEntry>[
      LocalFontEntry(familyName: 'TestFont', filePath: '/fonts/test.ttf'),
    ]);
    ctrl.prefs
      ..systemFonts = const <LocalFontEntry>[
        LocalFontEntry(familyName: 'TestFont', filePath: '/fonts/test.ttf'),
      ]
      ..systemFontsLoaded = true;

    IdleMemoryManager.instance.trimHostMemoryOverride = () async {};
    await IdleMemoryManager.instance.runIdleCompaction(
      isActive: () => true,
      clearDartCaches: () {},
      reclaimEngineMemory: () async {},
      trimHost: false,
    );

    expect(ctrl.session.hasCachedRunSteps('run-active-thread'), isTrue);
    expect(ctrl.session.hasCachedRunSteps('run-live'), isTrue);
    expect(ctrl.session.hasCachedRunSteps('run-cold'), isFalse);
    expect(
      ctrl.session.toolActivitiesByThread.containsKey(coldThread.id),
      isFalse,
    );
    expect(
      ctrl.session.toolActivitiesByThread.containsKey(activeThread.id),
      isTrue,
    );
    expect(
      ctrl.session.toolActivitiesByThread.containsKey(runningThread.id),
      isTrue,
    );
    expect(ctrl.session.liveToolActivityRunCount, 2);

    expect(ctrl.catalog.storageFiles, isEmpty);
    expect(ctrl.catalog.modelsByProvider.containsKey('openai'), isTrue);
    expect(ctrl.catalog.modelsByProvider.containsKey('anthropic'), isFalse);
    expect(ctrl.catalog.catalogInfoByKey.keys, <String>[
      'openai\n$kTestChatModel',
    ]);
    expect(ctrl.catalog.mcpCachedTools, isEmpty);
    expect(ctrl.catalog.contextLimit, 128000);
    expect(ctrl.catalog.modelInfo?.contextWindow, 128000);

    expect(BistreFontManager.debugHasCachedSystemFonts, isFalse);
    expect(ctrl.prefs.systemFonts, isEmpty);
    expect(ctrl.prefs.systemFontsLoaded, isFalse);
  });

  test('clearDecodeCaches evicts inactive locale tables and rehydrates on switch back', () async {
    var viLoads = 0;
    final viBytes = File('assets/l10n/vi.bin.gz').readAsBytesSync();
    final arBytes = File('assets/l10n/ar.bin.gz').readAsBytesSync();
    final l10n = BistreLocalizationController(
      assetLoader: (path) async {
        if (path.endsWith('vi.bin.gz')) {
          viLoads++;
          return Uint8List.fromList(viBytes);
        }
        return Uint8List.fromList(arBytes);
      },
    );
    addTearDown(l10n.dispose);

    l10n.setLocale('vi');
    await Future<void>.delayed(Duration.zero);
    final viTitle = l10n.t(L10nKey.sidebarNewFolio);
    expect(viLoads, 1);
    expect(l10n.hasHydratedLocale('vi'), isTrue);

    l10n.setLocale('ar');
    await Future<void>.delayed(Duration.zero);
    expect(l10n.hasHydratedLocale('ar'), isTrue);

    final detach = IdleMemoryManager.instance.registerCacheClearHook(
      l10n.clearDecodeCaches,
    );
    addTearDown(detach);
    await IdleMemoryManager.instance.runIdleCompaction(
      isActive: () => true,
      clearDartCaches: () {},
      reclaimEngineMemory: () async {},
      trimHost: false,
    );

    // Active locale ('ar') and English fallback ('en') remain; inactive 'vi' is evicted.
    expect(l10n.hasHydratedLocale('ar'), isTrue);
    expect(l10n.hasHydratedLocale('en'), isTrue);
    expect(l10n.hasHydratedLocale('vi'), isFalse);
    expect(l10n.t(L10nKey.sidebarNewFolio), isNotEmpty);

    // Switching back to 'vi' seamlessly re-hydrates from the asset loader.
    l10n.setLocale('vi');
    await Future<void>.delayed(Duration.zero);
    expect(viLoads, 2);
    expect(l10n.hasHydratedLocale('vi'), isTrue);
    expect(l10n.t(L10nKey.sidebarNewFolio), viTitle);
  });

  test(
    'clearDecodeCaches does not corrupt shared non-rehydratable catalogs',
    () {
      final arBytes = File('assets/l10n/ar.bin.gz').readAsBytesSync();
      final sharedAr = decodeLocaleCatalogBinGz(
        'ar',
        Uint8List.fromList(arBytes),
      );
      final expected = sharedAr.lookup(L10nKey.sidebarNewFolio);
      expect(expected, isNotNull);

      final l10n = BistreLocalizationController(
        catalogs: <String, BistreLocaleCatalog>{
          'en': BistreLocalizationController.embeddedEnglishCatalog,
          'ar': sharedAr,
        },
      );
      addTearDown(l10n.dispose);

      l10n.clearDecodeCaches();
      expect(l10n.hasHydratedLocale('ar'), isFalse);
      sharedAr.evictDecodedTable();
      expect(sharedAr.hasDecodedTable, isTrue);
      expect(sharedAr.lookup(L10nKey.sidebarNewFolio), expected);
    },
  );

  test('refreshAfterRun gates health, storageStats, and recent runs on view visibility', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final chat = gw.seedThread(title: 'Gated');
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('memory');
    await ctrl.lifecycleController.ensureSecondaryPostBootMetadataLoaded();

    gw.calls.clear();
    expect(ctrl.settingsOpen, isFalse);
    expect(ctrl.settingsController.workbenchOpen, isFalse);

    await ctrl.threadActivationController.refreshAfterRun(chat.id);
    expect(gw.callsTo('getHealth'), isEmpty);
    expect(gw.callsTo('getStorageStats'), isEmpty);
    expect(
      gw.callsTo('listAgentRuns').where((c) => c.args['onlyActive'] != true),
      isEmpty,
    );
    expect(ctrl.session.settingsMetricsStale, isTrue);
    expect(ctrl.session.recentRunsStale, isTrue);

    // Opening Settings fetches stale health and storageStats.
    ctrl.settingsController.openSettings(SettingsTab.data);
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsTo('getHealth'), hasLength(1));
    expect(gw.callsTo('getStorageStats'), hasLength(1));
    expect(ctrl.session.settingsMetricsStale, isFalse);

    // Opening the Runs Dock fetches stale recent runs.
    ctrl.settingsController.openStudioPane();
    await Future<void>.delayed(Duration.zero);
    expect(
      gw
          .callsTo('listAgentRuns')
          .where((c) => c.args['limit'] == SessionStore.kAgentRunsPageLimit),
      hasLength(1),
    );
    expect(ctrl.session.recentRunsStale, isFalse);

    // With both surfaces open, refreshAfterRun fetches them directly.
    gw.calls.clear();
    ctrl.prefs
      ..settingsOpen = true
      ..workbenchOpen = true;
    await ctrl.threadActivationController.refreshAfterRun(chat.id);
    expect(gw.callsTo('getHealth'), hasLength(1));
    expect(gw.callsTo('getStorageStats'), hasLength(1));
    expect(
      gw
          .callsTo('listAgentRuns')
          .where((c) => c.args['limit'] == SessionStore.kAgentRunsPageLimit),
      hasLength(1),
    );
  });

  testWidgets(
    'FolioSidebar skips recomputes on active-thread updates and runs on list mutations',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Alpha', updatedAtMs: 1000);
      final t2 = gw.seedThread(title: 'Beta', updatedAtMs: 900);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      var recomputes = 0;
      await pumpFresh(
        tester,
        FolioSidebar(
          controller: ctrl,
          onSelectThreadComplete: () {},
          debugOnRecompute: () => recomputes++,
        ),
      );
      expect(recomputes, 1);

      // Active-thread-only updates must not trigger _recomputeSidebarState.
      ctrl.threadStore.restoredDraft = 'draft edit';
      ctrl.threadStore.draftSavedState.value = true;
      ctrl.notify(StoreMask.thread);
      await tester.pump();

      ctrl.threadStore.selectedChildIndex['root'] = 1;
      ctrl.threadStore.branchSelectionVersion++;
      ctrl.notify(StoreMask.thread);
      await tester.pump();

      ctrl.threadStore.renderProjection = EngineRenderProjection(
        threadId: t1.id,
      );
      ctrl.threadStore.bumpThreadRevision(t1.id);
      ctrl.notify(StoreMask.thread);
      await tester.pump();
      expect(recomputes, 1);

      // Adding a thread recomputes sidebar state.
      final t3 = gw.seedThread(title: 'Gamma', updatedAtMs: 1100);
      ctrl.threadStore.upsertThread(t3, reorder: true);
      await tester.pump();
      expect(recomputes, 2);

      // Renaming a thread recomputes sidebar state.
      ctrl.threadStore.upsertThread(
        EngineThread(
          id: t1.id,
          workspaceId: t1.workspaceId,
          title: 'Alpha Renamed',
          mode: t1.mode,
          createdAtMs: t1.createdAtMs,
          updatedAtMs: t1.updatedAtMs,
          isPinned: t1.isPinned,
        ),
      );
      await tester.pump();
      expect(recomputes, 3);

      // Pinning a thread recomputes sidebar state.
      ctrl.threadStore.upsertThread(t2.copyWith(isPinned: true), reorder: true);
      await tester.pump();
      expect(recomputes, 4);

      // Archiving a thread recomputes sidebar state.
      ctrl.threadStore.archivedThreadIds = <String>{t2.id};
      await tester.pump();
      expect(recomputes, 5);

      // Reordering threads recomputes sidebar state.
      ctrl.threadStore.threads = ctrl.threadStore.threads.reversed.toList(
        growable: false,
      );
      await tester.pump();
      expect(recomputes, 6);
    },
  );
}
