import 'package:bistre_app/bridge/api.dart' show BistreNativeBridge;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart' show BistreApp;
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('SessionStore owns activeThreadId, diagnostics parsing, and backoff directly', () {
    final session = SessionStore(shouldPace: () => false);
    addTearDown(session.dispose);

    var settingsTicks = 0;
    session.settingsDiagnosticRevision.addListener(() => settingsTicks++);

    session.activeThreadId = 't1';
    expect(session.activeThreadId, 't1');

    session.setSettingsDiagnostic(
      'Bad state: diag.provider.auth_failed: reason=bad_key',
    );
    expect(settingsTicks, 1);
    expect(session.settingsDiagnostic?.key, 'diag.provider.auth_failed');
    expect(session.settingsDiagnostic?.reason, 'bad_key');
    expect(session.lastDiagnosticKey, isNull);

    session.setDiagnosticFor(null, 'diag.daemon.disconnected');
    expect(session.lastDiagnosticKey, 'diag.daemon.disconnected');

    session.setDiagnosticFor(
      't1',
      'diag.provider.rate_limited: reason=rpm_cap',
    );
    expect(session.lastDiagnosticKey, 'diag.provider.rate_limited');
    expect(session.lastDiagnosticReason, 'rpm_cap');

    session.recordBackoffFromDetail(
      't1',
      'retry_in_ms=5000;attempt=2;reason=rpm',
    );
    expect(session.backoffAttempt, 2);
    expect(session.retryReasonDetail, 'rpm');
    expect(session.backoffRetryAt, isNotNull);

    session.clearThreadData('t1');
    expect(session.backoffFor('t1'), isNull);
    expect(session.diagnosticFor('t1')?.key, 'diag.daemon.disconnected');

    session.clearDisconnectDiagnostic();
    expect(session.lastDiagnosticKey, isNull);

    session.clearSettingsDiagnostic();
    expect(session.settingsDiagnostic, isNull);
    expect(settingsTicks, 2);
  });

  test('FolioController resolves provider/model precedence, sidebar filters, and runs from Dart stores', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    const t1 = EngineThread(
      id: 'thread-1',
      workspaceId: 'ws-default',
      title: 'Alpha Notes',
      topic: 'rust',
      mode: 'act',
      isPinned: true,
      createdAtMs: 20,
      updatedAtMs: 20,
    );
    const t2 = EngineThread(
      id: 'thread-2',
      workspaceId: 'ws-default',
      title: 'Beta Draft',
      topic: 'flutter',
      mode: 'chat',
      createdAtMs: 10,
      updatedAtMs: 10,
    );
    gw.threads.addAll(<EngineThread>[t1, t2]);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await ctrl.lifecycleController.bootstrap('/tmp/shell_store_direct_test');
    expect(ctrl.activeThread?.id, t1.id);
    expect(ctrl.activeThreadMode, 'act');
    expect(ctrl.hasConfiguredProvider, isTrue);
    expect(ctrl.readyProviderCount, 1);
    expect(ctrl.filteredThreads.length, 2);
    expect(ctrl.pinnedThreads.map((t) => t.id).toList(), <String>[t1.id]);

    ctrl.setSidebarFilter('beta');
    expect(ctrl.filteredThreads.map((t) => t.title).toList(), <String>[
      'Beta Draft',
    ]);
    expect(ctrl.pinnedThreads, isEmpty);

    ctrl.setSidebarFilter('');
    expect(ctrl.filteredThreads.length, 2);

    final nowMs = ctrl.now().millisecondsSinceEpoch;
    ctrl.session.upsertStartedRun('t-bg', 'n-bg', nowMs);
    expect(ctrl.hasAnyActiveRun, isTrue);
    expect(ctrl.activeRunCount, 1);
    expect(ctrl.backgroundStreamingCount, 1);

    ctrl.session.endLiveRun('t-bg');
    expect(ctrl.hasAnyActiveRun, isFalse);
    expect(ctrl.activeRunCount, 0);
    expect(ctrl.backgroundStreamingCount, 0);
  });

  testWidgets(
    'FolioController construction, runApp mount, notify, and getters never load FFI before bootstrap',
    (tester) async {
      BistreNativeBridge.resetForTesting();
      expect(BistreNativeBridge.isInitialized, isFalse);

      final l10n = BistreLocalizationController.fromPlatformLocale();
      final ctrl = FolioController(
        gateway: FrbBistreEngineGateway(),
        defaultThreadTitle: 'New chat',
        translateKey: l10n.t,
      );
      addTearDown(() {
        ctrl.dispose();
        l10n.dispose();
      });

      expect(BistreNativeBridge.isInitialized, isFalse);

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      expect(BistreNativeBridge.isInitialized, isFalse);

      ctrl.notify();
      expect(ctrl.activeThreadMode, 'act');
      expect(ctrl.activeAssistantId, 'default_assistant');
      expect(ctrl.activeProvider, isNull);
      expect(ctrl.activeModelId, '');
      expect(ctrl.readyProviderCount, 0);
      expect(ctrl.hasConfiguredProvider, isFalse);
      expect(ctrl.activeThreadSpendMicros, 0);
      expect(ctrl.filteredThreads, isEmpty);
      expect(ctrl.pinnedThreads, isEmpty);
      expect(ctrl.filteredPinnedNodes, isEmpty);
      expect(ctrl.backgroundStreamingCount, 0);
      expect(ctrl.hasAnyActiveRun, isFalse);
      expect(ctrl.activeRunCount, 0);
      expect(BistreNativeBridge.isInitialized, isFalse);
    },
  );
}
