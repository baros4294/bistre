import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_projection_stub.dart';
import '../support/shell_harness.dart';

void registerTrayQuitTests() {
  testWidgets(
    'WindowActionRequestedEvent(quit) flushes draft, deletes, settings, and shutdown before quitWindow',
    (tester) async {
      const channel = MethodChannel('bistre/desktop_host');
      final timeline = <String>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final active = gw.seedThread(title: 'Active chat');
      final deleted = gw.seedThread(title: 'Pending delete chat');
      final saveSettingsGate = Completer<void>();

      gw.on<void>('saveDraft', (call) {
        timeline.add('saveDraft:${call.arg(0)}:${call.arg(1)}');
        gw.drafts[call.arg(0)! as String] = call.arg(1)! as String;
      });
      gw.on<void>('deleteThread', (call) {
        timeline.add('deleteThread:${call.arg(0)}');
        gw.threads.removeWhere((t) => t.id == call.arg(0));
      });
      gw.on<EngineSettingMutationResult>('applySettingMutation', (call) async {
        await saveSettingsGate.future;
        timeline.add('applySettingMutation');
        return applyStubSettingMutation(
          gw,
          call.arg(0)! as EngineSettingMutation,
        );
      });
      gw.on<void>('shutdown', (_) {
        timeline.add('shutdown');
      });

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'quitWindow') {
          timeline.add('quitWindow');
          return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);

      final ctrl = harness.controller;
      await ctrl.selectThread(active.id);
      ctrl.composerDraftController.scheduleDraftSave('unsaved tray quit draft');
      await ctrl.threadController.deleteThread(deleted.id);
      ctrl.toggleTheme();
      await tester.pump();

      expect(gw.callsTo('saveDraft'), isEmpty);
      expect(gw.callsTo('deleteThread'), hasLength(1));
      expect(gw.callsTo('applySettingMutation'), hasLength(1));
      expect(gw.callsTo('shutdown'), isEmpty);

      gw.emit(const WindowActionRequestedEvent(action: 'quit'));
      await tester.pump();
      await pumpFrames(tester, 2);
      expect(gw.callsTo('shutdown'), isEmpty);

      saveSettingsGate.complete();
      await pumpFrames(tester, 6);

      // A repeated quit event must remain idempotent and never double-shutdown.
      gw.emit(const WindowActionRequestedEvent(action: 'quit'));
      await pumpFrames(tester);

      expect(
        timeline,
        contains('saveDraft:${active.id}:unsaved tray quit draft'),
      );
      expect(timeline, contains('deleteThread:${deleted.id}'));
      expect(timeline, contains('applySettingMutation'));
      expect(gw.callsTo('shutdown').length, 1);

      if (Platform.isLinux) {
        final quitIdx = timeline.indexOf('quitWindow');
        expect(quitIdx, greaterThan(-1));
        expect(
          timeline.indexOf('saveDraft:${active.id}:unsaved tray quit draft'),
          lessThan(quitIdx),
        );
        expect(
          timeline.indexOf('deleteThread:${deleted.id}'),
          lessThan(quitIdx),
        );
        expect(timeline.indexOf('applySettingMutation'), lessThan(quitIdx));
        expect(timeline.indexOf('shutdown'), lessThan(quitIdx));
      }
    },
  );
}
