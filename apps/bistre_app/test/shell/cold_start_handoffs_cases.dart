import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_screen.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void registerColdStartHandoffsCases() {
  testWidgets(
    'pre-boot picker file, folder, and Quick Ask openThread handoffs drain safely after bootstrap',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync(
        'bistre_cold_handoff_',
      );
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final pickedFile = File('${tmpDir.path}${Platform.pathSeparator}note.md')
        ..writeAsStringSync('hello');

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.kvMeta['agent.workspace_root'] = '/stale/workspace/root';
      final mainThread = gw.seedThread(title: 'Main Chat', updatedAtMs: 2000);
      gw.on<List<EngineThread>>('listThreads', (_) {
        if (gw.callsTo('init').isEmpty) {
          throw StateError('engine_not_initialized');
        }
        return List<EngineThread>.of(gw.threads);
      });

      final harness = await ShellHarness.pumpPreBoot(tester, gateway: gw);
      addTearDown(harness.dispose);
      final ctrl = harness.controller;
      expect(ctrl.bootState, BootState.loading);
      // Frame 1 must paint only the boot canvas without mounting WidgetsApp or FolioShellScreen.
      expect(find.byType(ColoredBox), findsOneWidget);
      expect(find.byType(WidgetsApp), findsNothing);
      expect(find.byType(FolioShellScreen), findsNothing);

      // Deliver picker file, picker folder, and Quick Ask openThread before bootstrap completes.
      BistreAndroidHostCallbacks.handleHostCall(
        MethodCall(
          AndroidHostContract.callbackPendingPickerResult,
          <String, Object?>{
            AndroidHostContract.pickerKeyKind:
                AndroidHostContract.pickerKindFile,
            AndroidHostContract.pickerKeyPath: pickedFile.path,
            AndroidHostContract.handoffKeyId: 'h_file_1',
          },
        ),
      );
      BistreAndroidHostCallbacks.handleHostCall(
        MethodCall(
          AndroidHostContract.callbackPendingPickerResult,
          <String, Object?>{
            AndroidHostContract.pickerKeyKind:
                AndroidHostContract.pickerKindFolder,
            AndroidHostContract.pickerKeyPath: tmpDir.path,
            AndroidHostContract.handoffKeyId: 'h_folder_1',
          },
        ),
      );
      await tester.pump();

      // Nothing leaked into '__none__' or called listThreads before init.
      expect(ctrl.media.attachmentsFor('__none__'), isEmpty);
      expect(gw.callsTo('listThreads'), isEmpty);

      // Complete bootstrap and let post-boot metadata hydration finish.
      await ctrl.lifecycleController.bootstrap('memory');
      await tester.pumpAndSettle();

      expect(ctrl.bootState, BootState.ready);
      expect(find.byType(WidgetsApp), findsOneWidget);
      expect(find.byType(FolioShellScreen), findsOneWidget);
      expect(ctrl.media.attachmentsFor('__none__'), isEmpty);
      expect(
        ctrl.media
            .attachmentsFor(mainThread.id)
            .any((a) => a.path == pickedFile.path),
        isTrue,
      );
      expect(ctrl.workspaceRootPath, tmpDir.path);
      expect(gw.kvMeta['agent.workspace_root'], tmpDir.path);
    },
  );

  testWidgets(
    'consumePendingHandoffs pull-on-startup deduplicates against live push with same handoff ID',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_dedup_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final pickedFile = File('${tmpDir.path}${Platform.pathSeparator}dup.txt')
        ..writeAsStringSync('dedup');

      const hostChannel = MethodChannel(AndroidHostContract.desktopHostChannel);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var consumeCalls = 0;
      messenger.setMockMethodCallHandler(hostChannel, (call) async {
        if (call.method == AndroidHostContract.methodConsumePendingHandoffs) {
          consumeCalls++;
          return <Object?>[
            <String, Object?>{
              AndroidHostContract.handoffKeyId: 'dup_picker_1',
              AndroidHostContract.handoffKeyKind:
                  AndroidHostContract.handoffKindPickerResult,
              AndroidHostContract.handoffKeyPayload: <String, Object?>{
                AndroidHostContract.pickerKeyKind:
                    AndroidHostContract.pickerKindFile,
                AndroidHostContract.pickerKeyPath: pickedFile.path,
              },
            },
            <String, Object?>{
              AndroidHostContract.handoffKeyId: 'share_1',
              AndroidHostContract.handoffKeyKind:
                  AndroidHostContract.handoffKindSharedText,
              AndroidHostContract.handoffKeyPayload: <String, Object?>{
                AndroidHostContract.handoffPayloadKeyText: 'First shared line',
              },
            },
          ];
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(hostChannel, null));

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final mainThread = gw.seedThread(title: 'Main Chat', updatedAtMs: 2000);
      final harness = await ShellHarness.pumpPreBoot(tester, gateway: gw);
      addTearDown(harness.dispose);
      final ctrl = harness.controller;

      // Live push with the same handoff ID as the pulled picker result.
      BistreAndroidHostCallbacks.handleHostCall(
        MethodCall(
          AndroidHostContract.callbackPendingPickerResult,
          <String, Object?>{
            AndroidHostContract.pickerKeyKind:
                AndroidHostContract.pickerKindFile,
            AndroidHostContract.pickerKeyPath: pickedFile.path,
            AndroidHostContract.handoffKeyId: 'dup_picker_1',
          },
        ),
      );
      await tester.pump();
      expect(consumeCalls, 1);

      await ctrl.lifecycleController.bootstrap('memory');
      await tester.pumpAndSettle();

      final attached = ctrl.media
          .attachmentsFor(mainThread.id)
          .where((a) => a.path == pickedFile.path)
          .toList();
      expect(attached, hasLength(1));
      expect(
        ctrl.composerDraftController.draftInsert?.text,
        'First shared line',
      );
    },
  );

  test('bootstrap overlaps gateway.init and boot snapshot with l10nReady before onLocaleSynced', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.seedThread(title: 'Main Chat', updatedAtMs: 2000);
    final l10nReady = Completer<void>();
    var localeSynced = false;
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      onLocaleSynced: (_) async {
        expect(l10nReady.isCompleted, isTrue);
        localeSynced = true;
      },
    );
    addTearDown(ctrl.dispose);

    final bootFuture = ctrl.lifecycleController.bootstrap(
      'memory',
      l10nReady: l10nReady.future,
    );
    await Future<void>.delayed(Duration.zero);

    expect(gw.callsTo('init'), hasLength(1));
    expect(gw.callsTo('loadBootSnapshot'), hasLength(1));
    expect(localeSynced, isFalse);
    expect(ctrl.bootState, BootState.loading);

    l10nReady.complete();
    await bootFuture;

    expect(localeSynced, isTrue);
    expect(ctrl.bootState, BootState.ready);
  });

  test('BistreLocalizationController loads manifest.json and en catalog concurrently', () async {
    final manifestCompleter = Completer<String>();
    final enCompleter = Completer<String>();
    final requested = <String>[];
    final bundle = _RecordingAssetBundle((key) {
      requested.add(key);
      if (key == 'assets/l10n/manifest.json') return manifestCompleter.future;
      if (key == 'assets/l10n/en.bistre-l10n.json') return enCompleter.future;
      throw StateError('unexpected asset $key');
    });

    final loadFuture = BistreLocalizationController.loadBundled(bundle: bundle);
    expect(requested, <String>[
      'assets/l10n/manifest.json',
      'assets/l10n/en.bistre-l10n.json',
    ]);

    manifestCompleter.complete('{"locales":["en","vi"]}');
    enCompleter.complete(
      '{"locale":"en","name":"English","direction":"ltr","entries":{"app.title":"Bistre"}}',
    );
    final l10n = await loadFuture;
    addTearDown(l10n.dispose);

    expect(l10n.activeLocale, 'en');
    expect(l10n.tRawKey('app.title'), 'Bistre');
  });

  test('waitForFirstFrameDisplayed gates Android bootstrap until host signals Frame 1 display', () async {
    BistreAndroidHostCallbacks.resetFirstFrameGateForTest();
    const hostChannel = MethodChannel(AndroidHostContract.desktopHostChannel);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final gateCompleter = Completer<bool>();
    var hostCalls = 0;
    messenger.setMockMethodCallHandler(hostChannel, (call) async {
      if (call.method == AndroidHostContract.methodWaitForFirstFrameDisplayed) {
        hostCalls++;
        return gateCompleter.future;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(hostChannel, null);
      BistreAndroidHostCallbacks.resetFirstFrameGateForTest();
    });

    // Off-Android platforms bypass the host channel completely.
    await BistreAndroidHostCallbacks.waitForFirstFrameDisplayed(
      isAndroidOverride: false,
    );
    expect(hostCalls, 0);

    // On Android, bootstrap waits until the host resolves waitForFirstFrameDisplayed.
    var released = false;
    final waitFuture =
        BistreAndroidHostCallbacks.waitForFirstFrameDisplayed(
          isAndroidOverride: true,
        ).then((_) {
          released = true;
        });
    await Future<void>.delayed(Duration.zero);
    expect(hostCalls, 1);
    expect(released, isFalse);

    gateCompleter.complete(true);
    await waitFuture;
    expect(released, isTrue);
  });
}

class _RecordingAssetBundle extends CachingAssetBundle {
  _RecordingAssetBundle(this._load);

  final Future<String> Function(String key) _load;

  @override
  Future<ByteData> load(String key) => throw UnimplementedError();

  @override
  Future<String> loadString(String key, {bool cache = true}) => _load(key);
}
