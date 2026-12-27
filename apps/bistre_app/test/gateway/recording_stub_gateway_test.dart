import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_base.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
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

  test('BistreEngineGateway composes 5 domain interfaces and mirrors test core version', () async {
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
    expect(identical(ctrl.gateway, gw), isTrue);
    ctrl.dispose();

    final health = await gw.getHealth();
    final stats = await gw.getStorageStats();
    expect((health.coreVersion, health.schemaVersion), (kTestCoreVersion, 15));
    expect((stats.coreVersion, stats.schemaVersion), (kTestCoreVersion, 15));
    await gw.shutdown();
  });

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
      FolioControllerBase.extractDiagKey(
        'AnyhowException(diag.provider.not_configured)',
      ),
      'diag.provider.not_configured',
    );
    expect(
      FolioControllerBase.extractDiagKey('Unexpected'),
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
    await configureGpuResourceCacheCap(
      lowMemory: false,
      isAndroidOverride: false,
    );
    await configureGpuResourceCacheCap(
      lowMemory: true,
      isAndroidOverride: false,
    );
    await configureGpuResourceCacheCap(
      lowMemory: false,
      idle: true,
      isAndroidOverride: false,
    );
    await configureGpuResourceCacheCap(
      lowMemory: false,
      isAndroidOverride: true,
    );
    await configureGpuResourceCacheCap(
      lowMemory: true,
      isAndroidOverride: true,
    );
    expect(kGpuResourceCacheIdleBytes, lessThan(4 * 1024 * 1024));
    expect(skiaCalls.map((c) => c.method), [
      'Skia.setResourceCacheMaxBytes',
      'Skia.setResourceCacheMaxBytes',
      'Skia.setResourceCacheMaxBytes',
    ]);
    expect(skiaCalls.map((c) => c.arguments), [
      kGpuResourceCacheNormalBytes,
      kGpuResourceCacheLowMemoryBytes,
      kGpuResourceCacheIdleBytes,
    ]);

    configureImageCacheCap(lowMemory: false, isAndroidOverride: false);
    expect(
      PaintingBinding.instance.imageCache.maximumSize,
      kDesktopImageCacheMaxCount,
    );
    expect(
      PaintingBinding.instance.imageCache.maximumSizeBytes,
      kDesktopImageCacheMaxBytes,
    );
    configureImageCacheCap(lowMemory: false, isAndroidOverride: true);
    expect(
      PaintingBinding.instance.imageCache.maximumSize,
      kAndroidImageCacheMaxCount,
    );
    expect(
      PaintingBinding.instance.imageCache.maximumSizeBytes,
      kAndroidImageCacheMaxBytes,
    );
    configureImageCacheCap(lowMemory: true, isAndroidOverride: true);
    expect(
      PaintingBinding.instance.imageCache.maximumSize,
      kAndroidLowMemoryImageCacheMaxCount,
    );
    expect(
      PaintingBinding.instance.imageCache.maximumSizeBytes,
      kAndroidLowMemoryImageCacheMaxBytes,
    );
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

      final exported = await shell.controller.threadTransferController
          .exportActiveThread('json');
      expect(exported, isNotNull);
      await shell.controller.threadTransferController
          .copyExportedThreadToClipboard(dirtyExport, 'json');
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

      shell.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'device');
      await tester.pumpAndSettle();
      final cu = find.text(shell.t(L10nKey.settingsAgentComputerUse));
      await scrollSettingsTo(tester, cu);
      expect(cu, findsOneWidget);

      await tester.runAsync<void>(
        shell.controller.lifecycleController.shutdownEngine,
      );
      expect(shell.gateway.callsTo('shutdown'), hasLength(1));
      await tester.runAsync<void>(
        shell.controller.lifecycleController.shutdownEngine,
      );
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
      await preCtrl.applySettingMutation(
        const EngineSettingMutation.boolValue('sidebar_open', false),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(preGw.callsTo('applySettingMutation'), isEmpty);
      await preCtrl.lifecycleController.bootstrap('memory');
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
      final before = gw.callsTo('applySettingMutation').length;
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
      await ctrl.applySettingMutation(
        EngineSettingMutation.textValue('theme', nextTheme),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        gw.callsTo('applySettingMutation').length - before,
        lessThanOrEqualTo(2),
      );
      final stored = await gw.loadSettings();
      expect(stored.theme, nextTheme);
      expect(stored.windowBoundsJson, contains('990'));
      await shell.dispose();
    },
  );

  testWidgets(
    'ModelPickerField keeps overlay open on Tab to Load models and Close, scrolls, and announces',
    (tester) async {
      final h = await _pumpModelPickerHarness(tester);
      final popover = find.byKey(
        const ValueKey<String>('model_picker_popover'),
      );
      await tester.tap(find.byType(EditableText));
      await tester.pumpAndSettle();
      String liveText() => tester
          .widget<BistreLiveStatus>(
            find.descendant(
              of: find.byType(BistreListboxLiveAnnouncement),
              matching: find.byType(BistreLiveStatus),
            ),
          )
          .announcement;
      expect(liveText(), 'test-model-00');
      for (var i = 0; i < 11; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(h.focus.hasFocus, isTrue);
      expect(liveText(), 'test-model-11');
      final pos = tester
          .state<ScrollableState>(
            find.descendant(of: popover, matching: find.byType(Scrollable)),
          )
          .position;
      expect(pos.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(popover, findsOneWidget);
      final loadBtn = find.descendant(
        of: popover,
        matching: find.text(h.l10n.t(L10nKey.providerActionLoadModels)),
      );
      expect(Focus.of(tester.element(loadBtn)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final closeBtn = find.descendant(
        of: popover,
        matching: find.bySemanticsLabel(h.l10n.t(L10nKey.shellClose)),
      );
      expect(
        Focus.of(
          tester.element(
            find.descendant(of: closeBtn, matching: find.byType(BistreIcon)),
          ),
        ).hasFocus,
        isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
      expect(h.focus.hasFocus, isTrue);
      await tester.tap(iconButtonByIcon(BistreUiIcon.chevronDown));
      await tester.pumpAndSettle();
      h.outsideFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
    },
  );
}

Future<
  ({BistreLocalizationController l10n, FocusNode focus, FocusNode outsideFocus})
>
_pumpModelPickerHarness(WidgetTester tester) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (_) => <EngineProviderModel>[
        for (var i = 0; i < 16; i++)
          EngineProviderModel(
            id: 'test-model-${i.toString().padLeft(2, '0')}',
            displayName: 'Test Model $i',
          ),
      ],
    );
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  final textCtrl = TextEditingController();
  final focus = FocusNode();
  final outsideFocus = FocusNode();
  addTearDown(() async {
    textCtrl.dispose();
    focus.dispose();
    outsideFocus.dispose();
    c.dispose();
    await gw.shutdown();
  });
  await c.lifecycleController.bootstrap('memory');
  await c.fetchModelsForProvider('openai');
  final l10n = await pumpFresh(
    tester,
    Column(
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(16),
          child: ModelPickerField(
            controller: c,
            providerId: 'openai',
            textController: textCtrl,
            focusNode: focus,
            placeholder: 'Model',
            onSelectedModel: (_) {},
          ),
        ),
        Focus(
          focusNode: outsideFocus,
          child: const SizedBox(width: 40, height: 40),
        ),
      ],
    ),
    settle: true,
  );
  return (l10n: l10n, focus: focus, outsideFocus: outsideFocus);
}
