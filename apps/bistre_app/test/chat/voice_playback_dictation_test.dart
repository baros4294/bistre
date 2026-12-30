import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'playDesktopWavBytesImpl forwards WAV chunks and stopAudioPlayback invokes desktop stop',
    (tester) async {
      mockHostChannel(
        tester,
        (call) => call.method == 'stopAudioPlayback' ? true : null,
      );
      final played = <int>[];
      var stopCalls = 0;
      debugDesktopPlayWavOverride =
          (bytes, {required bool waitForCompletion}) async {
            played.add(bytes.first);
            return true;
          };
      debugDesktopStopPlaybackOverride = () async {
        stopCalls++;
      };
      addTearDown(() {
        debugDesktopPlayWavOverride = null;
        debugDesktopStopPlaybackOverride = null;
      });

      expect(await playDesktopWavBytesImpl(const <int>[]), isFalse);
      final ok1 = await playDesktopWavBytesImpl(const <int>[1, 2, 3]);
      final ok2 = await playDesktopWavBytesImpl(const <int>[2, 3, 4]);
      expect((ok1, ok2), (true, true));
      expect(played, [1, 2]);

      await BistreDesktopHost.stopAudioPlayback();
      expect(stopCalls, 1);

      final ok3 = await playDesktopWavBytesImpl(const <int>[4, 5, 6]);
      expect(ok3, isTrue);
      expect(played, [1, 2, 4]);
    },
  );

  testWidgets(
    'live voice shows connecting pill and stops mic if session errors during mic startup',
    (tester) async {
      final startSessionGate = Completer<String>();
      final startMicGate = Completer<bool>();
      var stopMicCalls = 0;
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) => startMicGate.future;
      debugDesktopStopMicCaptureOverride = () async {
        stopMicCalls++;
      };
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) => null);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('startLiveVoiceSession', (_) => startSessionGate.future);

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final toggleFuture = ctrl.voiceController.toggleLiveVoiceSession();
        await tester.pump();
        expect(ctrl.voiceController.liveVoiceConnecting, isTrue);
        expect(FloatingVoicePill.shows(ctrl), isTrue);
        expect(find.byType(FloatingVoicePill), findsOneWidget);
        expect(
          find.text(shell.t(L10nKey.composerLiveVoiceConnecting)),
          findsOneWidget,
        );

        startSessionGate.complete('lv-race-1');
        await tester.pump();
        gw.emit(
          const LiveVoiceStateEvent(
            sessionId: 'lv-race-1',
            state: 'error',
            detail: 'diag.provider.request_failed',
          ),
        );
        await tester.pump();
        final stopsBeforeMicResolves = stopMicCalls;

        startMicGate.complete(true);
        await tester.runAsync(() => toggleFuture);
        await tester.pump();
        expect(ctrl.voiceController.liveVoiceActive, isFalse);
        expect(ctrl.voiceController.liveVoiceConnecting, isFalse);
        expect(stopMicCalls, greaterThan(stopsBeforeMicResolves));
      });
    },
  );

  testWidgets(
    'dictation and hands-free live voice fall back to mic capture and transcription',
    (tester) async {
      var micStarted = 0;
      var micStopped = 0;
      void Function(Uint8List pcm16, double rmsLevel)? capturedOnFrame;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            micStarted++;
            capturedOnFrame = onFrame;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {
        micStopped++;
      };
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        return null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) async => 'hello fallback');
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final dictateFuture = ctrl.voiceController.dictateVoiceOnce();
        await tester.pump();
        expect(micStarted, 1);

        capturedOnFrame?.call(Uint8List(16000), 0.25);
        await ctrl.voiceController.stopDictation();
        final heard = await tester.runAsync(() => dictateFuture);
        expect(heard, 'hello fallback');
        expect(micStopped, 1);

        ctrl.media.liveVoiceSessionId = 'hands_free';
        ctrl.session.chatState.liveVoiceHandsFree = true;
        final turnFuture = ctrl.voiceController.runHandsFreeVoiceTurn();
        await tester.pump();
        expect(micStarted, 2);
        await ctrl.voiceController.stopLiveVoice();
        await tester.runAsync(() => turnFuture);
        expect(ctrl.voiceController.liveVoiceActive, isFalse);
        expect(micStopped, greaterThanOrEqualTo(2));
      });
    },
  );

  testWidgets(
    'dual-lane steering: Enter queues steer, Alt+Enter queues follow_up, banner promotes/edits/removes',
    (t) async {
      final (gw, queue) = _steeringStubGateway();
      await withShell(t, gw: gw, (s) async {
        final tid = s.controller.activeThread!.id;
        gw.emit(RunStartedEvent(threadId: tid, nodeId: 'assistant-live'));
        await _pump50(t);
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        EditableText field() => t.widget<EditableText>(input);

        await t.tap(input);
        await t.enterText(input, 'Skip lint and fix test');
        await _pump50(t);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await _pump50(t);
        expect(gw.callsTo('enqueueSteering').last.named['lane'], 'steer');
        expect(field().controller.text, isEmpty);

        await t.enterText(input, 'Then write changelog');
        await _pump50(t);
        await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await t.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await t.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await _pump50(t);
        expect(gw.callsTo('enqueueSteering').last.named['lane'], 'follow_up');

        expect(
          find.text(s.t(L10nKey.composerSteerLaneFollowUp)),
          findsOneWidget,
        );
        final followUp = s.controller.pendingSteering.last;
        final laneRect = t.getRect(
          find.byKey(ValueKey<String>('steering_lane_${followUp.id}')),
        );
        final editRect = t.getRect(
          find.byKey(ValueKey<String>('steering_edit_${followUp.id}')),
        );
        expect(editRect.top, greaterThanOrEqualTo(laneRect.bottom - 1));
        await t.tap(
          find.byKey(ValueKey<String>('steering_promote_${followUp.id}')),
        );
        await _pump50(t);
        expect(gw.callsTo('promoteSteering').length, 1);
        expect(gw.callsTo('cancelActiveRun'), isEmpty);

        final first = s.controller.pendingSteering.first;
        await t.tap(find.byKey(ValueKey<String>('steering_edit_${first.id}')));
        await _pump50(t);
        expect(field().controller.text, 'Skip lint and fix test');
        expect(queue.length, 1);

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.shellRemove)));
        await _pump50(t);
        expect(s.controller.pendingSteering, isEmpty);
      });
    },
  );

  testWidgets(
    'queued steering rows stack cleanly at 320dp phone width and 200% text scale',
    (t) async {
      final (gw, _) = _steeringStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      final tid = ctrl.activeThread!.id;
      gw.emit(RunStartedEvent(threadId: tid, nodeId: 'assistant-live'));
      await ctrl.sessionOpsController.enqueueSteeringMessage(
        'Keep the migration backward compatible with existing SQLite snapshots.',
        lane: 'follow_up',
      );
      await pumpThemed(
        t,
        SizedBox(
          width: 320,
          child: Builder(
            builder: (ctx) => buildComposerSteeringBanner(ctx, ctrl, (_) {}),
          ),
        ),
        textScale: 2.0,
        settle: true,
      );
      final item = ctrl.pendingSteering.single;
      final textRect = t.getRect(find.textContaining('SQLite snapshots'));
      final editRect = t.getRect(
        find.byKey(ValueKey<String>('steering_edit_${item.id}')),
      );
      expect(editRect.top, greaterThanOrEqualTo(textRect.bottom - 1));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'dual-lane steering: Up/Alt+Up pulls, race-safe pull, IME & trigger guard, and Stop cancels',
    (t) async {
      final (gw, queue) = _steeringStubGateway();
      await withShell(t, gw: gw, (s) async {
        final tid = s.controller.activeThread!.id;
        gw.emit(RunStartedEvent(threadId: tid, nodeId: 'assistant-live'));
        await s.controller.sessionOpsController.enqueueSteeringMessage(
          'First queued',
        );
        await s.controller.sessionOpsController.enqueueSteeringMessage(
          'Latest queued',
          lane: 'follow_up',
        );
        await _pump50(t);
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        EditableText field() => t.widget<EditableText>(input);

        await t.tap(input);
        await _pump50(t);
        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await _pump50(t);
        expect(field().controller.text, 'Latest queued');
        expect(s.controller.pendingSteering.length, 1);

        // Active IME composition must not pull.
        t.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'vie',
            selection: TextSelection.collapsed(offset: 3),
            composing: TextRange(start: 0, end: 3),
          ),
        );
        await _pump50(t);
        await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await t.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
        await t.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
        await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await _pump50(t);
        expect(s.controller.pendingSteering.length, 1);

        // Active slash menu must not pull.
        await t.enterText(input, '/');
        await _pump50(t);
        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await _pump50(t);
        expect(s.controller.pendingSteering.length, 1);

        // Race-safe pull: engine drained before Alt+Up leaves editor unchanged.
        queue.clear();
        await t.enterText(input, 'Draft');
        await _pump50(t);
        await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await t.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
        await t.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
        await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await _pump50(t);
        expect(field().controller.text, 'Draft');
        expect(s.controller.pendingSteering, isEmpty);

        // Stop still hard-cancels active run immediately.
        await t.tap(find.byKey(const ValueKey<String>('composer_stop')));
        await _pump50(t);
        expect(gw.callsTo('cancelActiveRun').length, 1);
      });
    },
  );

  testWidgets(
    'Live Voice transcript chunks update FloatingVoicePill without rebuilding PassageItem or composer controls',
    (tester) async {
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) async => true;
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) => null);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Voice stream');
      final u1 = gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'First prompt',
      );
      final a1 = gw.seedNode(
        threadId: thread.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'First reply',
      );
      final u2 = gw.seedNode(
        threadId: thread.id,
        parentId: a1.id,
        role: 'user',
        content: 'Second prompt',
      );
      gw.seedNode(
        threadId: thread.id,
        parentId: u2.id,
        role: 'assistant',
        content: 'Second reply',
      );
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        await ctrl.selectThread(thread.id);
        await tester.pumpAndSettle();
        expect(find.byType(PassageItem), findsNWidgets(4));
        expect(find.byType(ComposerDesktopTrailingActions), findsOneWidget);

        await ctrl.voiceController.toggleLiveVoiceSession();
        await tester.pump();
        final sid = ctrl.voiceController.liveVoiceSessionId!;
        expect(find.byType(FloatingVoicePill), findsOneWidget);

        var passageRebuilds = 0;
        var composerRebuilds = 0;
        final prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
          final w = e.widget;
          if (w is PassageItem) passageRebuilds++;
          if (w is ComposerDesktopTrailingActions || w is FolioComposer) {
            composerRebuilds++;
          }
          prevHook?.call(e, builtOnce);
        };
        try {
          for (final chunk in const ['Checking ', 'WAL ', 'checkpoints']) {
            gw.emit(
              LiveVoiceTranscriptEvent(
                sessionId: sid,
                role: 'assistant',
                text: chunk,
                isFinal: false,
              ),
            );
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 200));
        } finally {
          debugOnRebuildDirtyWidget = prevHook;
        }

        expect(passageRebuilds, 0);
        expect(composerRebuilds, 0);
        expect(find.textContaining('Checking WAL checkpoints'), findsOneWidget);

        final revBeforeStop =
            ctrl.voiceController.liveVoiceTranscriptNotifier.value;
        await ctrl.voiceController.stopLiveVoice();
        await tester.pump();
        expect(ctrl.voiceController.liveVoiceTranscript, isEmpty);
        expect(
          ctrl.voiceController.liveVoiceTranscriptNotifier.value,
          greaterThan(revBeforeStop),
        );
      });
    },
  );

  testWidgets(
    'FloatingVoicePill Live Voice error renders Retry, Settings, End Live, and single HoverHint',
    (tester) async {
      var micStarts = false;
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) async => micStarts;
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) => null);
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        await ctrl.voiceController.toggleLiveVoiceSession();
        await tester.pump();

        final pill = find.byType(FloatingVoicePill);
        final retry = find.descendant(
          of: pill,
          matching: find.text(shell.t(L10nKey.commonRetry)),
        );
        final settings = find.descendant(
          of: pill,
          matching: iconButtonByLabel(shell.t(L10nKey.sidebarSettings)),
        );
        final endLive = find.descendant(
          of: pill,
          matching: iconButtonByLabel(shell.t(L10nKey.voicePillEndLive)),
        );
        expect(retry, findsOneWidget);
        expect(settings, findsOneWidget);
        expect(endLive, findsOneWidget);
        expect(
          find.descendant(
            of: pill,
            matching: iconButtonByLabel(shell.t(L10nKey.voicePillContinue)),
          ),
          findsNothing,
        );
        expect(
          find.descendant(of: pill, matching: find.byType(HoverHint)),
          findsNWidgets(3),
        );
        for (final btn in [settings, endLive]) {
          expect(
            find.descendant(of: btn, matching: find.byType(HoverHint)),
            findsOneWidget,
          );
          expect(
            find.ancestor(of: btn, matching: find.byType(HoverHint)),
            findsNothing,
          );
        }

        final callsBefore = shell.gateway
            .callsTo('startLiveVoiceSession')
            .length;
        micStarts = true;
        await tester.tap(retry);
        await pumpFrames(tester, 4);
        expect(
          shell.gateway.callsTo('startLiveVoiceSession').length,
          callsBefore + 1,
        );
        expect(ctrl.voiceController.liveVoiceError, isNull);
        expect(ctrl.voiceController.liveVoiceActive, isTrue);

        shell.gateway.emit(
          LiveVoiceStateEvent(
            sessionId: ctrl.voiceController.liveVoiceSessionId!,
            state: 'error',
            detail: 'diag.provider.request_failed',
          ),
        );
        await tester.pump();
        await tester.tap(settings);
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(ctrl.voiceController.liveVoiceError, isNull);
        expect(ctrl.settingsOpen, isTrue);
        expect(ctrl.settingsTab, SettingsTab.providers);
        expect(pill, findsNothing);
      });
    },
  );

  testWidgets(
    'FloatingVoicePill Live Voice error stays single-row across phone, desktop, RTL, and 200% text',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) async => false;
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) => null);
      await withShell(tester, layout: ShellLayout.phone, (shell) async {
        final ctrl = shell.controller;
        for (final (layout, locale, scale) in const [
          (ShellLayout.phone, 'en', 1.0),
          (ShellLayout.desktop, 'en', 1.0),
          (ShellLayout.phone, 'en', 2.0),
          (ShellLayout.phone, 'ar', 1.0),
        ]) {
          tester.view.physicalSize = layout.size;
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          shell.l10n.setLocale(locale);
          await ctrl.voiceController.toggleLiveVoiceSession();
          await tester.pumpAndSettle(const Duration(milliseconds: 250));

          final pill = find.byType(FloatingVoicePill);
          expect(pill, findsOneWidget);
          expect(
            tester.getRect(pill).height,
            lessThanOrEqualTo(scale > 1.5 ? 72.0 : 54.0),
          );
          expect(
            find.descendant(
              of: pill,
              matching: find.text(shell.t(L10nKey.commonRetry)),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: pill,
              matching: iconButtonByLabel(shell.t(L10nKey.sidebarSettings)),
            ),
            findsOneWidget,
          );
          final endLive = find.descendant(
            of: pill,
            matching: iconButtonByLabel(shell.t(L10nKey.voicePillEndLive)),
          );
          expect(endLive, findsOneWidget);
          await tester.tap(endLive);
          await tester.pumpAndSettle(const Duration(milliseconds: 250));
          expect(pill, findsNothing);
          expect(tester.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'read aloud uses speech model or system voice, strips Markdown, checks Live Voice host',
    (tester) async {
      final spoken = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method == 'speakTextAloud') {
          spoken.add((call.arguments as Map)['text'] as String);
          return false;
        }
        return call.method == 'stopAudioPlayback' ? true : null;
      });
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        final p = ctrl.providers.first;
        await ctrl.providerCatalogController.setActiveProviderAndModel(
          p.id,
          kTestTtsModel,
        );
        expect(
          (ctrl.activeModelId, ctrl.readAloudModel),
          (kTestTtsModel, null),
        );
        expect(
          iconButtonByLabel(shell.t(L10nKey.composerLiveVoicePill)),
          (Platform.isWindows || Platform.isLinux)
              ? findsWidgets
              : findsNothing,
        );
        await ctrl.voiceController.speakAssistantMessage(
          'n1',
          '**Bold** and `code` reply',
        );
        if (Platform.isWindows || Platform.isAndroid)
          expect(spoken, ['Bold and code reply']);
        expect(ctrl.toast.value?.key, L10nKey.toastReadAloudUnavailable);
        ctrl.openSettings(SettingsTab.defaultModels);
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        final sys = shell.t(L10nKey.settingsDefaultModelsSystemVoice);
        final drop = find.byKey(
          const ValueKey<String>('default_models_speech_provider_dropdown'),
        );
        await scrollSettingsTo(tester, drop);
        expect(
          find.descendant(of: drop, matching: find.text(sys)),
          findsOneWidget,
        );
        await ctrl.modelCatalogController.saveDefaultModels(
          ctrl.modelCatalogController.defaultModels.copyWith(
            speechProviderId: p.id,
            speechModelId: 'speech-model',
          ),
        );
        expect(
          (ctrl.readAloudModel?.provider.id, ctrl.readAloudModel?.modelId),
          (p.id, 'speech-model'),
        );
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        await tester.tap(drop);
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
        await tester.tap(find.descendant(of: menu, matching: find.text(sys)));
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(
          (
            ctrl.readAloudModel,
            ctrl.modelCatalogController.defaultModels.speechModelId,
          ),
          (null, ''),
        );
      });
    },
  );

  testWidgets('live voice handles mic failure, transcript, and error key', (
    t,
  ) async {
    var micStarts = false;
    debugDesktopStartMicCaptureOverride = ({
      required onFrame,
      required onError,
    }) async => micStarts;
    debugDesktopStopMicCaptureOverride = () async {};
    addTearDown(() {
      debugDesktopStartMicCaptureOverride = null;
      debugDesktopStopMicCaptureOverride = null;
    });
    mockHostChannel(t, (c) => null);
    await withShell(t, (s) async {
      final c = s.controller;
      await c.voiceController.toggleLiveVoiceSession();
      await t.pump();
      expect(
        (c.voiceController.liveVoiceActive, c.voiceController.liveVoiceError),
        (false, 'diag.voice.mic_unavailable'),
      );
      expect(s.gateway.callsTo('stopLiveVoiceSession'), isNotEmpty);
      await c.voiceController.stopLiveVoice();
      expect(c.voiceController.liveVoiceError, isNull);
      if (Platform.isWindows || Platform.isLinux) {
        micStarts = true;
        await c.voiceController.toggleLiveVoiceSession();
        await t.pump();
        final sid = c.voiceController.liveVoiceSessionId!;
        s.gateway
          ..emit(
            LiveVoiceTranscriptEvent(
              sessionId: sid,
              role: 'user',
              text: 'Hello there',
              isFinal: true,
            ),
          )
          ..emit(
            LiveVoiceStateEvent(
              sessionId: sid,
              state: 'error',
              detail: 'diag.provider.request_failed (live_ws_connect)',
            ),
          );
        await t.pumpAndSettle();
        expect(
          (
            c.voiceController.liveVoiceTranscript,
            c.voiceController.liveVoiceTranscriptIsUser,
            c.voiceController.liveVoiceError,
          ),
          ('Hello there', true, 'diag.provider.request_failed'),
        );
        expect(
          find.textContaining(s.l10n.tRawKey('diag.provider.request_failed')),
          findsOneWidget,
        );
      }
    });
  });

  testWidgets(
    'wide desktop and compact composers show and invoke dictation on shared capability',
    (tester) async {
      expect(
        BistreDesktopHost.canDictateOrCaptureMic,
        BistreDesktopHost.canDictate || BistreDesktopHost.canCaptureMic,
      );
      var micStarted = 0;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            micStarted++;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        return null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) async => 'dictated note');

      await withShell(tester, gw: gw, (s) async {
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        if (!BistreDesktopHost.canDictateOrCaptureMic) {
          expect(mic, findsNothing);
          return;
        }
        expect(mic, findsOneWidget);
        await tester.tap(mic);
        await tester.pump();
        expect(micStarted, 1);
        final pcmChunk = base64Encode(_tonePcm16(4000, 8000));
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'bistre/desktop_host',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('onMicPcmChunk', pcmChunk),
          ),
          (_) {},
        );
        await tester.tap(mic);
        await tester.pumpAndSettle();
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        expect(
          tester.widget<EditableText>(input).controller.text,
          'dictated note',
        );
      });

      final compactGw = RecordingStubGateway(seedConnectedOpenAi: true);
      compactGw.on<String>(
        'transcribeDictationAudio',
        (_) async => 'dictated note',
      );
      await withShell(tester, gw: compactGw, layout: ShellLayout.phone, (
        s,
      ) async {
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        if (!BistreDesktopHost.canDictateOrCaptureMic) {
          expect(mic, findsNothing);
          return;
        }
        expect(mic, findsOneWidget);
        expect(
          tester
              .widget<ComposerCircleAction>(find.byType(ComposerCircleAction))
              .primary,
          isFalse,
        );
        await tester.tap(mic);
        await tester.pump();
        expect(micStarted, 2);
        await s.controller.voiceController.stopDictation();
        await tester.pumpAndSettle();

        final input = find.byKey(const Key('composer_input'));
        await tester.enterText(input, 'typed draft');
        await tester.pump();
        expect(
          tester
              .widget<ComposerCircleAction>(find.byType(ComposerCircleAction))
              .primary,
          isTrue,
        );

        await tester.enterText(input, '');
        await tester.pump();
        expect(mic, findsOneWidget);
        expect(
          tester
              .widget<ComposerCircleAction>(find.byType(ComposerCircleAction))
              .primary,
          isFalse,
        );

        final tid = s.controller.activeThread!.id;
        compactGw.emit(
          RunStartedEvent(threadId: tid, nodeId: 'stream-compact'),
        );
        await _pump50(tester);
        expect(mic, findsNothing);
        expect(find.byKey(const ValueKey('composer_stop')), findsOneWidget);

        await tester.enterText(input, 'queued note');
        await tester.pump();
        expect(mic, findsNothing);
        expect(find.byKey(const ValueKey('composer_queue')), findsOneWidget);
      });
    },
  );

  testWidgets(
    'composer dictation guards against thread switches and draft epoch changes',
    (tester) async {
      if (!BistreDesktopHost.canDictateOrCaptureMic) return;
      _mockFallbackDictationHost(tester);
      final pendingStt = <Completer<String>>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) {
        final c = Completer<String>();
        pendingStt.add(c);
        return c.future;
      });
      await withShell(tester, gw: gw, (s) async {
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        String composerText() =>
            tester.widget<EditableText>(input).controller.text;

        await tester.enterText(input, 'Existing');
        await tester.pump();
        await tester.tap(mic);
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await tester.tap(mic);
        await tester.pump();
        pendingStt.removeAt(0).complete('spoken words');
        await tester.pumpAndSettle();
        expect(composerText(), 'Existing spoken words');

        await tester.tap(mic);
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await tester.tap(mic);
        await tester.pump();
        await s.controller.createNewFolio();
        await tester.pumpAndSettle();
        final threadBId = s.controller.activeThread!.id;
        await tester.enterText(input, 'Thread B draft');
        await tester.pump();
        pendingStt.removeAt(0).complete('stale from A');
        await tester.pumpAndSettle();
        expect(composerText(), 'Thread B draft');
        await s.controller.flushPendingDraft();
        expect(gw.drafts[threadBId], 'Thread B draft');

        await tester.tap(mic);
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await tester.tap(mic);
        await tester.pump();
        s.controller.threadStore.draftEpoch++;
        pendingStt.removeAt(0).complete('stale epoch');
        await tester.pumpAndSettle();
        expect(composerText(), 'Thread B draft');
      });
    },
  );

  testWidgets(
    'continueDictationIntoComposer guards against thread switches and draft epoch changes',
    (tester) async {
      if (!BistreDesktopHost.canDictateOrCaptureMic) return;
      _mockFallbackDictationHost(tester);
      final pendingStt = <Completer<String>>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) {
        final c = Completer<String>();
        pendingStt.add(c);
        return c.future;
      });
      await withShell(tester, gw: gw, (s) async {
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        String composerText() =>
            tester.widget<EditableText>(input).controller.text;

        final sameThreadFuture = s.controller.voiceController
            .continueDictationIntoComposer();
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await s.controller.voiceController.stopDictation();
        await tester.pump();
        pendingStt.removeAt(0).complete('resumed note');
        await tester.runAsync(() => sameThreadFuture);
        await tester.pumpAndSettle();
        expect(
          s.controller.composerDraftController.draftInsert?.text,
          'resumed note',
        );
        expect(composerText(), 'resumed note');

        final crossThreadFuture = s.controller.voiceController
            .continueDictationIntoComposer();
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await s.controller.voiceController.stopDictation();
        await tester.pump();
        await s.controller.createNewFolio();
        await tester.pumpAndSettle();
        pendingStt.removeAt(0).complete('cross-thread resumed');
        await tester.runAsync(() => crossThreadFuture);
        await tester.pumpAndSettle();
        expect(
          s.controller.composerDraftController.draftInsert?.text,
          isNot('cross-thread resumed'),
        );
        expect(composerText(), isEmpty);

        final staleEpochFuture = s.controller.voiceController
            .continueDictationIntoComposer();
        await tester.pump();
        await _sendFallbackPcmChunk(tester);
        await s.controller.voiceController.stopDictation();
        await tester.pump();
        s.controller.threadStore.draftEpoch++;
        pendingStt.removeAt(0).complete('stale epoch resumed');
        await tester.runAsync(() => staleEpochFuture);
        await tester.pumpAndSettle();
        expect(
          s.controller.composerDraftController.draftInsert?.text,
          isNot('stale epoch resumed'),
        );
        expect(composerText(), isEmpty);
      });
    },
  );

  testWidgets(
    'streaming dictation commits immediately on silence-tail Stop with zero extra STT calls',
    (tester) async {
      void Function(Uint8List pcm16, double rmsLevel)? capturedOnFrame;
      var stopMicCalls = 0;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            capturedOnFrame = onFrame;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {
        stopMicCalls++;
      };
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        return null;
      });
      var sttCalls = 0;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) async {
        sttCalls++;
        return 'already transcribed';
      });
      await withShell(tester, gw: gw, (s) async {
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        String composerText() =>
            tester.widget<EditableText>(input).controller.text;

        await tester.tap(mic);
        await tester.pump();
        // Speech followed by >= 500 ms silence boundary flushes segment in background.
        capturedOnFrame?.call(_tonePcm16(4000, 8000), 0.35);
        capturedOnFrame?.call(Uint8List(16000), 0.0);
        await tester.pump();
        expect(sttCalls, 1);
        expect(
          s.controller.voiceController.dictationPreview,
          'already transcribed',
        );

        // Press Stop after pause: 0 extra STT calls, words appear immediately.
        await tester.tap(mic);
        await tester.pump();
        expect(sttCalls, 1);
        expect(stopMicCalls, 1);
        expect(composerText(), 'already transcribed');
        expect(FloatingVoicePill.shows(s.controller), isFalse);
      });
    },
  );

  testWidgets(
    'streaming dictation commits ready segments immediately on Stop while tail finishes and keeps pill visible',
    (tester) async {
      void Function(Uint8List pcm16, double rmsLevel)? capturedOnFrame;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            capturedOnFrame = onFrame;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        return null;
      });
      final pendingStt = <Completer<String>>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) {
        final c = Completer<String>();
        pendingStt.add(c);
        return c.future;
      });
      await withShell(tester, gw: gw, (s) async {
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        String composerText() =>
            tester.widget<EditableText>(input).controller.text;

        await tester.tap(mic);
        await tester.pump();
        // Segment 1 flushes on pause and finishes before Stop.
        capturedOnFrame?.call(_tonePcm16(4000, 8000), 0.35);
        capturedOnFrame?.call(Uint8List(16000), 0.0);
        await tester.pump();
        expect(pendingStt.length, 1);
        pendingStt.removeAt(0).complete('first sentence');
        await tester.pump();
        expect(s.controller.voiceController.dictationPreview, 'first sentence');

        // User speaks tail and immediately presses Stop.
        capturedOnFrame?.call(_tonePcm16(4000, 6400), 0.35);
        await tester.tap(mic);
        await tester.pump();

        // First segment is in composer immediately; pill stays visible while tail finishes.
        expect(composerText(), 'first sentence');
        expect(s.controller.voiceController.dictatingTranscribing, isTrue);
        expect(FloatingVoicePill.shows(s.controller), isTrue);
        expect(pendingStt.length, 1);

        // Tail returns and appends cleanly.
        pendingStt.removeAt(0).complete('and tail');
        await tester.pumpAndSettle();
        expect(composerText(), 'first sentence and tail');
        expect(s.controller.voiceController.dictatingTranscribing, isFalse);
        expect(FloatingVoicePill.shows(s.controller), isFalse);
      });
    },
  );

  testWidgets(
    'cancelDictation discards pending streaming segments without inserting into composer',
    (tester) async {
      void Function(Uint8List pcm16, double rmsLevel)? capturedOnFrame;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            capturedOnFrame = onFrame;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        return null;
      });
      final pendingStt = <Completer<String>>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) {
        final c = Completer<String>();
        pendingStt.add(c);
        return c.future;
      });
      await withShell(tester, gw: gw, (s) async {
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        String composerText() =>
            tester.widget<EditableText>(input).controller.text;

        await tester.tap(mic);
        await tester.pump();
        capturedOnFrame?.call(_tonePcm16(4000, 8000), 0.35);
        capturedOnFrame?.call(Uint8List(16000), 0.0);
        await tester.pump();
        expect(pendingStt.length, 1);

        await s.controller.voiceController.cancelDictation();
        await tester.pump();
        pendingStt.removeAt(0).complete('discarded words');
        await tester.pumpAndSettle();
        expect(composerText(), isEmpty);
        expect(FloatingVoicePill.shows(s.controller), isFalse);
      });
    },
  );

  testWidgets(
    'live dictation partials stream into composer with composing style and commit cleanly on Stop',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        final pendingHost = Completer<String?>();
        s.controller.voiceController.debugDictateHostOverride = () =>
            pendingHost.future;
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        ComposerTextEditingController ctrl() =>
            tester.widget<EditableText>(input).controller
                as ComposerTextEditingController;

        await tester.tap(mic);
        await tester.pump();

        await _sendDictationPartial(tester, 'hello');
        await tester.pump();
        expect(ctrl().text, 'hello');
        expect(ctrl().dictationPartialRange, const TextRange(start: 0, end: 5));
        final partialSpan = ctrl().buildTextSpan(
          context: tester.element(input),
          style: const TextStyle(),
          withComposing: true,
        );
        expect(
          (partialSpan.children!.single as TextSpan).style?.fontStyle,
          FontStyle.italic,
        );

        await _sendDictationPartial(tester, 'hello world');
        await tester.pump();
        expect(ctrl().text, 'hello world');
        expect(
          ctrl().dictationPartialRange,
          const TextRange(start: 0, end: 11),
        );

        await tester.tap(mic);
        await tester.pump();
        pendingHost.complete('hello world today');
        await tester.pumpAndSettle();
        expect(ctrl().text, 'hello world today');
        expect(ctrl().dictationPartialRange, TextRange.empty);
        await s.controller.flushPendingDraft();
        expect(gw.drafts[s.controller.activeThread!.id], 'hello world today');
      });
    },
  );

  testWidgets(
    'live dictation partials preserve pre-existing draft text before and after cursor',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        final pendingHost = Completer<String?>();
        s.controller.voiceController.debugDictateHostOverride = () =>
            pendingHost.future;
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        ComposerTextEditingController ctrl() =>
            tester.widget<EditableText>(input).controller
                as ComposerTextEditingController;

        await tester.enterText(input, 'Prefix suffix');
        await tester.pump();
        ctrl().selection = const TextSelection.collapsed(offset: 6);
        await tester.pump();

        await tester.tap(mic);
        await tester.pump();
        await _sendDictationPartial(tester, 'spoken');
        await tester.pump();
        expect(ctrl().text, 'Prefix spoken suffix');
        expect(
          ctrl().dictationPartialRange,
          const TextRange(start: 7, end: 13),
        );

        await _sendDictationPartial(tester, 'spoken words');
        await tester.pump();
        expect(ctrl().text, 'Prefix spoken words suffix');

        pendingHost.complete('spoken words');
        await tester.pumpAndSettle();
        expect(ctrl().text, 'Prefix spoken words suffix');
        expect(ctrl().dictationPartialRange, TextRange.empty);
      });
    },
  );

  testWidgets(
    'cancelDictation and thread switch remove uncommitted live partial span cleanly',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        var pendingHost = Completer<String?>();
        s.controller.voiceController.debugDictateHostOverride = () =>
            pendingHost.future;
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        final mic = iconButtonByLabel(s.t(L10nKey.composerVoiceDictate));
        ComposerTextEditingController ctrl() =>
            tester.widget<EditableText>(input).controller
                as ComposerTextEditingController;

        final threadAId = s.controller.activeThread!.id;
        await tester.enterText(input, 'Keep draft');
        await tester.pump();
        await s.controller.flushPendingDraft();

        await tester.tap(mic);
        await tester.pump();
        await _sendDictationPartial(tester, 'temporary words');
        await tester.pump();
        expect(ctrl().text, 'Keep draft temporary words');
        expect(ctrl().dictationPartialRange.isCollapsed, isFalse);

        await s.controller.voiceController.cancelDictation();
        await tester.pump();
        expect(ctrl().text, 'Keep draft');
        expect(ctrl().dictationPartialRange, TextRange.empty);
        pendingHost.complete('__bistre_status:cancelled');
        await tester.pumpAndSettle();
        expect(ctrl().text, 'Keep draft');

        pendingHost = Completer<String?>();
        await tester.tap(mic);
        await tester.pump();
        await _sendDictationPartial(tester, 'unsaved tail');
        await tester.pump();
        expect(ctrl().text, 'Keep draft unsaved tail');

        await s.controller.createNewFolio();
        await tester.pumpAndSettle();
        pendingHost.complete('__bistre_status:cancelled');
        await tester.pumpAndSettle();
        expect(ctrl().text, isEmpty);
        expect(ctrl().dictationPartialRange, TextRange.empty);
        expect(gw.drafts[threadAId], 'Keep draft');
      });
    },
  );
}

Future<void> _sendDictationPartial(WidgetTester tester, String text) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'bistre/desktop_host',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onDictationPartial', text),
      ),
      (_) {},
    );

Uint8List _tonePcm16(int sampleValue, int sampleCount) {
  final pcm = Uint8List(sampleCount * 2);
  final data = ByteData.sublistView(pcm);
  for (var i = 0; i < sampleCount; i++) {
    data.setInt16(i * 2, sampleValue, Endian.little);
  }
  return pcm;
}

void _mockFallbackDictationHost(WidgetTester tester) {
  debugDesktopStartMicCaptureOverride = ({
    required onFrame,
    required onError,
  }) async => true;
  debugDesktopStopMicCaptureOverride = () async {};
  addTearDown(() {
    debugDesktopStartMicCaptureOverride = null;
    debugDesktopStopMicCaptureOverride = null;
  });
  mockHostChannel(tester, (call) {
    if (call.method == 'dictateVoiceOnce') {
      return '__bistre_status:mic_unavailable';
    }
    return null;
  });
}

Future<void> _sendFallbackPcmChunk(WidgetTester tester) {
  final pcm = Uint8List(16000);
  final data = ByteData.sublistView(pcm);
  for (var i = 0; i < pcm.length ~/ 2; i++) {
    data.setInt16(i * 2, 4000, Endian.little);
  }
  return tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'bistre/desktop_host',
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('onMicPcmChunk', base64Encode(pcm)),
    ),
    (_) {},
  );
}

Future<void> _pump50(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 50));
}

(RecordingStubGateway, List<EngineSteeringMessage>) _steeringStubGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final queue = <EngineSteeringMessage>[];
  gw.on<EngineSteeringMessage>('enqueueSteering', (c) {
    final msg = EngineSteeringMessage(
      id: 'st-${++gw.clock}',
      threadId: c.named['threadId']! as String,
      content: c.named['content']! as String,
      status: 'pending',
      lane: c.named['lane'] as String? ?? 'steer',
      createdAtMs: gw.clock,
    );
    queue.add(msg);
    return msg;
  });
  gw.on<List<EngineSteeringMessage>>(
    'listPendingSteering',
    (c) => queue.where((m) => m.threadId == c.arg(0)).toList(growable: false),
  );
  gw.on<void>(
    'deleteSteering',
    (c) => queue.removeWhere((m) => m.id == c.arg(0)),
  );
  gw.on<EngineSteeringMessage?>('promoteSteering', (c) {
    final i = queue.indexWhere((m) => m.id == c.arg(0));
    if (i < 0) return null;
    final m = queue[i];
    return queue[i] = EngineSteeringMessage(
      id: m.id,
      threadId: m.threadId,
      content: m.content,
      status: m.status,
      lane: 'steer',
      createdAtMs: m.createdAtMs,
    );
  });
  gw.on<EngineSteeringMessage?>('takeSteeringMessage', (c) {
    final tid = c.positional[0]! as String;
    final sid = c.named['steeringId'] as String?;
    final i = sid != null
        ? queue.indexWhere((m) => m.threadId == tid && m.id == sid)
        : queue.lastIndexWhere((m) => m.threadId == tid);
    return i < 0 ? null : queue.removeAt(i);
  });
  return (gw, queue);
}
