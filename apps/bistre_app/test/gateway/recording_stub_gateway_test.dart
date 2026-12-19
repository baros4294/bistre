import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:bistre_app/platform/vault_key_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineProvider _stubProvider({
  required String id,
  required String dialect,
  required String url,
  String model = '',
  bool hasKey = false,
  bool requiresKey = true,
}) => EngineProvider(
  id: id,
  name: id,
  dialect: dialect,
  baseUrl: url,
  defaultModel: model,
  keyHint: '',
  hasApiKey: hasKey,
  requiresApiKey: requiresKey,
  isEnabled: true,
  isBuiltin: false,
  useServerStateCache: false,
  createdAtMs: 1,
  updatedAtMs: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'BistreEngineGateway composes 5 domain interfaces & mirrors core v2.5.0',
    () async {
      final gw = RecordingStubGateway();
      expect(gw, isA<EngineSessionGateway>());
      expect(gw, isA<EngineThreadGateway>());
      expect(gw, isA<EngineCatalogGateway>());
      expect(gw, isA<EngineMediaGateway>());
      expect(gw, isA<EnginePrefsGateway>());

      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      expect(identical(ctrl.sessionGateway, gw), isTrue);
      expect(identical(ctrl.threadGateway, gw), isTrue);
      expect(identical(ctrl.catalogGateway, gw), isTrue);
      expect(identical(ctrl.mediaGateway, gw), isTrue);
      expect(identical(ctrl.prefsGateway, gw), isTrue);
      ctrl.dispose();

      final health = await gw.getHealth();
      final stats = await gw.getStorageStats();
      expect((health.coreVersion, health.schemaVersion), ('2.5.0', 15));
      expect((stats.coreVersion, stats.schemaVersion), ('2.5.0', 15));

      final byId = {for (final p in await gw.listProviders()) p.id: p};
      expect(
        byId.keys,
        containsAll(['openai', 'google_gemini', 'anthropic', 'openrouter']),
      );
      expect(
        byId['google_gemini']!.baseUrl,
        'https://generativelanguage.googleapis.com',
      );
      expect(byId['openrouter']!.dialect, 'custom_openai');
      expect(byId['openrouter']!.baseUrl, 'https://openrouter.ai/api/v1');
      expect(byId['openrouter']!.iconSlug, 'openrouter');

      gw.gate('allowUnpricedOnce');
      var done = false;
      final pending = gw.allowUnpricedOnce('t-1').then((_) => done = true);
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);
      expect(gw.callsTo('allowUnpricedOnce').single.arg(0), 't-1');
      gw.release('allowUnpricedOnce');
      await pending;
      expect(done, isTrue);

      gw.on<String>('getDiagnosticLog', (_) => 'custom-log-line');
      expect(await gw.getDiagnosticLog(), 'custom-log-line');
      expect(await gw.pendingUpdateVersion(), isNull);
      expect(await gw.getThreadGoal('t-missing'), isNull);
      await gw.shutdown();
    },
  );

  test('provider badges, readiness, safe paths, vault wipe, autostart, and diag/USD math', () {
    expect(
      providerMayStoreReplies(
        _stubProvider(
          id: 'g',
          dialect: 'google_gemini',
          url: 'https://example.invalid',
          model: 'm',
          hasKey: true,
        ),
      ),
      isTrue,
    );
    expect(
      _stubProvider(
        id: 'or',
        dialect: 'custom_openai',
        url: 'https://openrouter.ai/api/v1',
      ).isReady,
      isFalse,
    );
    expect(
      _stubProvider(
        id: 'local',
        dialect: 'custom_openai',
        url: 'http://127.0.0.1:11434/v1',
        model: 'local-m',
        requiresKey: false,
      ).isReady,
      isTrue,
    );

    final dir = Directory.systemTemp.createTempSync('bistre_safe_file_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final safe = File('${dir.path}${Platform.pathSeparator}note.txt')
      ..writeAsStringSync('ok');
    final exe = File('${dir.path}${Platform.pathSeparator}run.exe')
      ..writeAsStringSync('bin');
    expect(BistreDesktopHost.isSafeLocalFile(safe.path), isTrue);
    expect(BistreDesktopHost.isSafeLocalFile(exe.path), isFalse);
    expect(BistreDesktopHost.isSafeLocalFile('${exe.path}.'), isFalse);
    expect(BistreDesktopHost.isSafeLocalFile('${exe.path} '), isFalse);
    expect(
      BistreDesktopHost.isSafeLocalFile(r'\\server\share\note.txt'),
      isFalse,
    );

    final mutable = Uint8List.fromList(List.generate(32, (i) => i + 1));
    wipeVaultKeyBytes(mutable);
    expect(mutable.every((b) => b == 0), isTrue);
    final bd = ByteData(32);
    for (var i = 0; i < 32; i++) {
      bd.setUint8(i, i + 1);
    }
    expect(
      () =>
          wipeVaultKeyBytes(bd.asUnmodifiableView().buffer.asUint8List(0, 32)),
      returnsNormally,
    );
    expect(() => wipeVaultKeyBytes(null), returnsNormally);

    final entry = BistreDesktopHost.linuxAutostartEntry(
      r'/opt/My $App\bin/bistre',
    );
    expect(entry, startsWith('[Desktop Entry]\n'));
    expect(entry, contains(r'Exec="/opt/My \$App\\\\bin/bistre"'));
    expect(entry, contains('Type=Application\n'));

    expect(
      FolioController.extractDiagnosticKey(
        'AnyhowException(diag.provider.not_configured)',
      ),
      'diag.provider.not_configured',
    );
    expect(
      FolioController.extractDiagnosticKey('Unexpected'),
      'diag.internal.error',
    );
    expect(formatMicrosUsd(0), r'$0.00');
    expect(formatMicrosUsd(5000000), r'$5.00');
    expect(formatMicrosUsd(12340000), r'$12.34');
    expect(formatMicrosUsd(1200, showSubCent: true), r'$0.0012');
    expect(formatMicrosUsd(75000, exact: true, includeSymbol: false), '0.075');
    expect(FolioController.parseUsdToMicros('12.50'), 12500000);
    expect(FolioController.parseUsdToMicros(r'$0.75'), 750000);
  });

  test(
    'Android service plan, CrashRecorder scrubbing, and GPU cache cap',
    () async {
      expect(
        androidServicePlan(liveRuns: 1, waitingForApproval: 0, keepAwake: true),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          startingRuns: 1,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          activeBackgroundTasks: 1,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      expect(
        androidServicePlan(liveRuns: 2, waitingForApproval: 2, keepAwake: true),
        const AndroidServicePlan(run: true, activeCount: 2, holdLocks: false),
      );
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          keepReadyInBackground: true,
        ),
        const AndroidServicePlan(
          run: true,
          activeCount: 0,
          holdLocks: false,
          keepReady: true,
        ),
      );
      expect(
        androidServicePlan(
          liveRuns: 1,
          waitingForApproval: 0,
          keepAwake: true,
          keepReadyInBackground: true,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
        ).run,
        isFalse,
      );
      expect(
        androidServicePlan(
          liveRuns: 3,
          waitingForApproval: 0,
          keepAwake: false,
        ).run,
        isFalse,
      );

      final tmp = Directory.systemTemp.createTempSync('bistre_crash_test_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final secret = ['sk-', 'proj-', 'AbCdEf1234567890XyZ'].join();
      final gkey = ['AIza', 'Sy1234567890AbCdEfGhIjKlMnOp'].join();
      CrashRecorder.recordSync(
        tmp.path,
        StateError('Failed with Bearer secret_token_999 key=$gkey and $secret'),
        StackTrace.current,
      );
      final report = CrashRecorder.readAndClearPending(tmp.path);
      expect(report, isNotNull);
      expect(report, isNot(contains(secret)));
      expect(report, isNot(contains(gkey)));
      expect(report, isNot(contains('secret_token_999')));
      expect(report, contains('[REDACTED]'));
      expect(CrashRecorder.readAndClearPending(tmp.path), isNull);

      final skiaCalls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.skia, (call) async {
        skiaCalls.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.skia, null),
      );
      await configureGpuResourceCacheCap(lowMemory: false);
      await configureGpuResourceCacheCap(lowMemory: true);
      expect(skiaCalls.map((c) => c.method), [
        'Skia.setResourceCacheMaxBytes',
        'Skia.setResourceCacheMaxBytes',
      ]);
      expect(skiaCalls.map((c) => c.arguments), [
        kGpuResourceCacheNormalBytes,
        kGpuResourceCacheLowMemoryBytes,
      ]);
    },
  );

  testWidgets(
    'app exit shuts down once, HostActionRequestedEvent bridges native, and crash banner copies',
    (tester) async {
      const phoneUse = MethodChannel('bistre/phone_use');
      final handled = <Map<String, Object?>>[];
      Future<Object?> mockAction(MethodCall call) async {
        if (call.method == 'computerUse' || call.method == 'phoneUse') {
          handled.add(Map<String, Object?>.from(call.arguments as Map));
          return {
            'ok': true,
            'outputText': 'Captured 1280x720 screenshot.',
            'imageBase64': 'iVBORw0KGgo=',
          };
        }
        return null;
      }

      mockHostChannel(tester, mockAction);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(phoneUse, mockAction);
      addTearDown(() => messenger.setMockMethodCallHandler(phoneUse, null));
      final writes = mockClipboard(tester);

      final shell = await ShellHarness.pump(tester);
      shell.gateway.emit(
        HostActionRequestedEvent(
          requestId: 'host_req_1',
          threadId: shell.controller.activeThread!.id,
          runId: 'run_1',
          actionJson: jsonEncode({'action': 'screenshot'}),
        ),
      );
      await pumpFrames(tester, 5);
      expect(handled.single['action'], 'screenshot');
      final resp = shell.gateway.callsTo('respondHostAction').single;
      expect(resp.args['requestId'], 'host_req_1');
      expect(resp.args['ok'], isTrue);
      expect(resp.args['imageBase64'], 'iVBORw0KGgo=');

      shell.controller.setPendingCrashReport(
        'Bistre local crash report\nStateError: [REDACTED]',
      );
      await tester.pumpAndSettle();
      expect(find.text(shell.t(L10nKey.shellCrashBanner)), findsOneWidget);
      await tester.tap(find.text(shell.t(L10nKey.shellCrashCopy)));
      await tester.pumpAndSettle();
      expect(writes.last, contains('Bistre local crash report'));
      expect(writes.last, contains('[REDACTED]'));
      expect(shell.controller.pendingCrashReport, isNull);

      shell.controller.openSettings(SettingsTab.agent);
      await tester.pumpAndSettle();
      final cu = find.text(shell.t(L10nKey.settingsAgentComputerUse));
      await scrollSettingsTo(tester, cu);
      expect(cu, findsOneWidget);

      await tester.runAsync<void>(shell.controller.shutdownEngine);
      expect(shell.gateway.callsTo('shutdown'), hasLength(1));
      await tester.runAsync<void>(shell.controller.shutdownEngine);
      expect(shell.gateway.callsTo('shutdown'), hasLength(1));
      await shell.dispose();
    },
  );

  testWidgets(
    'window bounds debounce, pre-boot isolation, and Windows tray/autostart launch apply',
    (tester) async {
      final preGw = RecordingStubGateway(seedConnectedOpenAi: true);
      final preCtrl = FolioController(
        gateway: preGw,
        defaultThreadTitle: 'New chat',
      );
      await preCtrl.persistWindowBounds(
        const DesktopWindowBounds(
          x: 10,
          y: 20,
          width: 1200,
          height: 800,
          maximized: false,
        ),
      );
      await preCtrl.updateSettings(
        preCtrl.settings.copyWith(sidebarOpen: false),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(preGw.callsTo('saveSettings'), isEmpty);
      await preCtrl.bootstrap('memory');
      expect(
        (preCtrl.bootState, preCtrl.lastDiagnosticKey),
        (BootState.ready, null),
      );
      preCtrl.dispose();
      await preGw.shutdown();

      final calls = <MethodCall>[];
      mockHostChannel(tester, (call) {
        calls.add(call);
        return const {'setTrayEnabled', 'setAutoStart'}.contains(call.method)
            ? true
            : null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await gw.setKvMeta(
        'settings.ui_prefs',
        jsonEncode({'systemTrayEnabled': true, 'runOnStartup': true}),
      );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      if (Platform.isWindows) {
        Map<Object?, Object?>? argsOf(String m) =>
            calls.where((c) => c.method == m).lastOrNull?.arguments
                as Map<Object?, Object?>?;
        expect(argsOf('setTrayEnabled')?['enabled'], isTrue);
        expect(argsOf('setAutoStart')?['enabled'], isTrue);
      }

      final ctrl = shell.controller;
      final before = gw.callsTo('saveSettings').length;
      for (var w = 900; w < 1000; w += 10) {
        unawaited(
          ctrl.persistWindowBounds(
            DesktopWindowBounds(
              x: 10,
              y: 10,
              width: w,
              height: 700,
              maximized: false,
            ),
          ),
        );
      }
      final nextTheme = ctrl.isDark ? 'day' : 'night';
      await ctrl.updateSettings(ctrl.settings.copyWith(theme: nextTheme));
      await tester.pump(const Duration(seconds: 1));
      expect(gw.callsTo('saveSettings').length - before, lessThanOrEqualTo(2));
      final stored = await gw.loadSettings();
      expect(stored.theme, nextTheme);
      expect(stored.windowBoundsJson, contains('990'));
      await shell.dispose();
    },
  );
}
