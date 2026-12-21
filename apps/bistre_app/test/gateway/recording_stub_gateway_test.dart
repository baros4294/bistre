import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/daily_spend_strip.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:bistre_app/platform/vault_key_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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
      await gw.shutdown();
    },
  );

  test('RecordingStubGateway seeds starter providers and supports call gating and overrides', () async {
    final gw = RecordingStubGateway();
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
    await Future<void>.microtask(() {});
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
  });

  test('provider badges, readiness, safe local paths, vault wipe, and Linux autostart', () {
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
  });

  test('diagnostic extraction and fixed-point USD formatting/parsing', () {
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

  test('Android service plan and GPU resource cache cap', () async {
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
  });

  test(
    'CrashRecorder scrubs secrets and enforces private owner-only permissions',
    () {
      final tmp = Directory.systemTemp.createTempSync('bistre_crash_priv_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final secret = ['sk-', 'proj-', 'AbCdEf1234567890XyZ'].join();
      final gkey = ['AIza', 'Sy1234567890AbCdEfGhIjKlMnOp'].join();
      CrashRecorder.recordSync(
        tmp.path,
        StateError('Failed with Bearer secret_token_999 key=$gkey and $secret'),
        StackTrace.current,
      );
      final reportPath = CrashRecorder.reportPathFor(tmp.path);
      expect(File(reportPath).existsSync(), isTrue);
      final leftoverTmps = tmp
          .listSync()
          .where((e) => e.path.endsWith('.tmp'))
          .toList();
      expect(leftoverTmps, isEmpty);
      if (Platform.isLinux || Platform.isMacOS || Platform.isAndroid) {
        expect(FileStat.statSync(reportPath).mode & 0x1FF, 0x180);
        expect(FileStat.statSync(tmp.path).mode & 0x1FF, 0x1C0);
      } else if (Platform.isWindows) {
        final icacls = Process.runSync('icacls', <String>[reportPath]);
        expect(icacls.exitCode, 0);
        final out = icacls.stdout as String;
        expect(out, isNot(contains('(I)')));
        expect(out, isNot(contains('BUILTIN\\Users')));
      }
      final report = CrashRecorder.readAndClearPending(tmp.path);
      expect(report, isNotNull);
      expect(report, isNot(contains(secret)));
      expect(report, isNot(contains(gkey)));
      expect(report, isNot(contains('secret_token_999')));
      expect(report, contains('[REDACTED]'));
      expect(CrashRecorder.readAndClearPending(tmp.path), isNull);
    },
  );

  testWidgets(
    'mobile clipboard thread export scrubs volatile provider metadata with sanitize_portable_meta parity',
    (tester) async {
      final writes = mockClipboard(tester);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final dirtyMeta = jsonEncode(<String, Object?>{
        'thinking_text': 'portable_thought',
        'usage': <String, int>{'input_tokens': 12},
        'server_state': 'opaque_state',
        'reasoning_blocks': <Object?>['raw'],
        'signature': 'opaque_sig_123',
        'encrypted_content': 'opaque_enc_456',
        'thought_signature': 'top_sig',
        'redacted_thinking': 'redacted_blob',
        'response_id': 'resp_001',
        'interaction_id': 'inter_002',
        'tool_calls': <Map<String, Object?>>[
          <String, Object?>{
            'call_id': 'c1',
            'thought_signature': 'call_sig_789',
          },
        ],
      });
      final dirtyExport = jsonEncode(<String, Object?>{
        'thread': <String, Object?>{'id': 't-1', 'title': 'Export'},
        'nodes': <Map<String, Object?>>[
          <String, Object?>{
            'id': 'n-1',
            'role': 'assistant',
            'content': 'Reply',
            'provider_meta_json': dirtyMeta,
          },
          <String, Object?>{
            'id': 'n-2',
            'role': 'assistant',
            'content': 'Volatile only',
            'provider_meta_json': jsonEncode(<String, Object?>{
              'signature': 'only_sig',
            }),
          },
        ],
      });
      gw.on<String>('exportThread', (_) => dirtyExport);
      final shell = await ShellHarness.pump(tester, gateway: gw);

      final exported = await shell.controller.exportActiveThread('json');
      expect(exported, isNotNull);
      await shell.controller.copyExportedThreadToClipboard(dirtyExport, 'json');
      expect(writes, isNotEmpty);
      final clipped = writes.last;
      expect(clipped, contains('portable_thought'));
      expect(clipped, contains('c1'));
      for (final secret in const <String>[
        'opaque_state',
        'opaque_sig_123',
        'opaque_enc_456',
        'top_sig',
        'redacted_blob',
        'resp_001',
        'inter_002',
        'call_sig_789',
        'only_sig',
      ]) {
        expect(clipped, isNot(contains(secret)));
      }
      expect(sanitizePortableMetaJson('{"signature":"x"}'), isNull);
      expect(sanitizePortableMetaJson('{not json'), isNull);
      await shell.dispose();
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

      shell.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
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

  testWidgets(
    'SpendBreakdownSection renders daily spend strip and exports CSV and JSON ledgers',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_ledger_export_');
      final csvPath = '${dir.path}${Platform.pathSeparator}ledger.csv';
      final jsonPath = '${dir.path}${Platform.pathSeparator}ledger.json';
      addTearDown(() => dir.deleteSync(recursive: true));

      final requestedFormats = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method != 'saveLocalFile') return null;
        final name =
            (call.arguments as Map<Object?, Object?>?)?['defaultName']
                as String? ??
            '';
        return name.endsWith('.json') ? jsonPath : csvPath;
      });

      const breakdown = EngineWalletSpendBreakdown(
        totalRequests: 3,
        totalInputTokens: 460,
        totalOutputTokens: 290,
        totalCostMicros: 6500,
        byModel: [
          EngineSpendBreakdownRow(
            key: 'test-chat-model',
            requests: 3,
            inputTokens: 460,
            outputTokens: 290,
            costMicros: 6500,
          ),
        ],
        byDay: [
          EngineDailySpendRow(
            dayUtc: '2026-01-01',
            requests: 2,
            inputTokens: 160,
            outputTokens: 90,
            costMicros: 2000,
          ),
          EngineDailySpendRow(
            dayUtc: '2026-01-02',
            requests: 1,
            inputTokens: 300,
            outputTokens: 200,
            costMicros: 4500,
          ),
        ],
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>(
          'getWalletSpendBreakdown',
          (_) => breakdown,
        )
        ..on<String>('exportWalletLedger', (call) {
          final fmt = call.arg(1)! as String;
          requestedFormats.add(fmt);
          return fmt == 'csv' ? 'id,cost_micros\n1,6500\n' : '[{"id":"1"}]';
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_ledger_export_test');

      await pumpFresh(
        tester,
        BudgetSafetySettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(find.byType(DailySpendStrip), findsOneWidget);
      expect(find.textContaining('2026-01-01'), findsOneWidget);

      for (final keyName in const ['spend_export_csv', 'spend_export_json']) {
        final prevId = ctrl.toast.value?.id;
        await tester.tap(find.byKey(ValueKey<String>(keyName)));
        for (var i = 0; i < 200; i++) {
          await tester.pump();
          final msg = ctrl.toast.value;
          if (msg != null &&
              msg.id != prevId &&
              msg.key == L10nKey.toastExported) {
            break;
          }
          await tester.runAsync(() => Future<void>(() {}));
        }
        await tester.pumpAndSettle();
      }
      expect(requestedFormats, const ['csv', 'json']);
      expect(File(csvPath).readAsStringSync(), 'id,cost_micros\n1,6500\n');
      expect(File(jsonPath).readAsStringSync(), '[{"id":"1"}]');
      expect(tester.takeException(), isNull);
    },
  );
}
