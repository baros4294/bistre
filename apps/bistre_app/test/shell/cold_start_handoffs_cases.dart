import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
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
      final quickThread = gw.seedThread(
        title: 'Quick Ask Chat',
        updatedAtMs: 1000,
      );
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
      BistreQuickAskHost.handleHostCall(
        MethodCall('onOpenThreadFromQuickAsk', <String, Object?>{
          AndroidHostContract.handoffPayloadKeyThreadId: quickThread.id,
          AndroidHostContract.handoffKeyId: 'h_open_1',
        }),
      );
      await tester.pump();

      // Nothing leaked into '__none__' or called listThreads before init.
      expect(ctrl.media.attachmentsFor('__none__'), isEmpty);
      expect(gw.callsTo('listThreads'), isEmpty);

      // Complete bootstrap and let post-boot metadata hydration finish.
      await ctrl.bootstrap('memory');
      await tester.pumpAndSettle();

      expect(ctrl.bootState, BootState.ready);
      expect(ctrl.media.attachmentsFor('__none__'), isEmpty);
      expect(
        ctrl.media
            .attachmentsFor(mainThread.id)
            .any((a) => a.path == pickedFile.path),
        isTrue,
      );
      expect(ctrl.workspaceRootPath, tmpDir.path);
      expect(gw.kvMeta['agent.workspace_root'], tmpDir.path);
      expect(ctrl.activeThread?.id, quickThread.id);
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

      await ctrl.bootstrap('memory');
      await tester.pumpAndSettle();

      final attached = ctrl.media
          .attachmentsFor(mainThread.id)
          .where((a) => a.path == pickedFile.path)
          .toList();
      expect(attached, hasLength(1));
      expect(ctrl.draftInsert?.text, 'First shared line');
    },
  );
}
