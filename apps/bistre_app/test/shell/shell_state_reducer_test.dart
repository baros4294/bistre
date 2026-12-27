import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'ShellStateAdapter dispatches binary UI-local intents and isolates slices',
    () {
      final adapter = ShellStateAdapter();
      addTearDown(adapter.dispose);
      expect(adapter.isNativeAttached, isTrue);

      var headerTicks = 0, sidebarTicks = 0, composerTicks = 0;
      var bannerTicks = 0, chromeTicks = 0;
      adapter.headerSlice.addListener(() => headerTicks++);
      adapter.sidebarSlice.addListener(() => sidebarTicks++);
      adapter.composerSlice.addListener(() => composerTicks++);
      adapter.bannerSlice.addListener(() => bannerTicks++);
      adapter.chromeSlice.addListener(() => chromeTicks++);

      adapter.setSidebarFilter('rust');
      expect(sidebarTicks, 1);
      expect(headerTicks, 0);
      expect(composerTicks, 0);
      expect(bannerTicks, 0);
      expect(chromeTicks, 0);

      // Repeating the same filter is a no-op delta (changedSlices == 0).
      final noop = adapter.setSidebarFilter('rust');
      expect(noop.changedSlices, 0);
      expect(sidebarTicks, 1);

      adapter.setChromePanel(settingsOpen: true, settingsTab: 'appearance');
      expect(chromeTicks, 1);
      expect(sidebarTicks, 1);
      expect(composerTicks, 0);

      adapter.setDiagnostic(
        scope: 'settings',
        rawError: 'Bad state: diag.provider.auth_failed: reason=bad_key',
      );
      expect(bannerTicks, 1);
      expect(
        adapter.current.banner.settingsDiagnostic?.key,
        'diag.provider.auth_failed',
      );
      expect(adapter.current.banner.settingsDiagnostic?.reason, 'bad_key');
      expect(adapter.current.banner.activeDiagnostic, isNull);
      expect(sidebarTicks, 1);
    },
  );

  test('ShellStateAdapter binary commands update boot, thread, backoff, and sidebar', () {
    final adapter = ShellStateAdapter();
    addTearDown(adapter.dispose);

    adapter.setBootState(BootState.ready, safeMode: false, lowMemoryMode: true);
    expect(adapter.current.banner.bootState, 'ready');
    expect(adapter.current.banner.safeMode, isFalse);
    expect(adapter.current.banner.lowMemoryMode, isTrue);

    adapter.setActiveThread('t1', switching: true);
    expect(adapter.current.activeThreadId, 't1');
    expect(adapter.current.composer.isSwitchingThread, isTrue);

    adapter.setSwitchingThread(false);
    expect(adapter.current.composer.isSwitchingThread, isFalse);

    adapter.setBackoff(
      threadId: 't1',
      retryAtMs: 1700000000000,
      attempt: 2,
      reasonDetail: 'rpm',
    );
    expect(adapter.current.banner.activeBackoff?.attempt, 2);
    expect(adapter.current.banner.activeBackoff?.reasonDetail, 'rpm');

    adapter.clearBackoff('t1');
    expect(adapter.current.banner.activeBackoff, isNull);

    adapter.setSidebarTab(SidebarTab.assistant);
    adapter.setSidebarOpen(false);
    expect(adapter.current.sidebar.sidebarTab, 'assistant');
    expect(adapter.current.sidebar.sidebarOpen, isFalse);

    adapter.setCrashReport('panic');
    expect(adapter.current.banner.pendingCrashReport, 'panic');
    adapter.setCrashReport(null);
    expect(adapter.current.banner.pendingCrashReport, isNull);
  });

  test('FolioController works with stub gateway without Dart bulk ShellReducer sync', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Alpha', updatedAtMs: 20);
    gw.seedThread(title: 'Beta', updatedAtMs: 10);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await ctrl.lifecycleController.bootstrap('/tmp/shell_reducer_test');
    expect(ctrl.shellState.isNativeAttached, isTrue);
    expect(ctrl.activeThread?.id, t1.id);
    expect(ctrl.hasConfiguredProvider, isTrue);
    expect(ctrl.filteredThreads.length, 2);

    ctrl.setSidebarFilter('beta');
    expect(ctrl.shellState.current.sidebar.filterQuery, 'beta');
    expect(ctrl.filteredThreads.map((t) => t.title).toList(), <String>['Beta']);

    ctrl.setSidebarFilter('');
    expect(ctrl.filteredThreads.length, 2);
  });
}
