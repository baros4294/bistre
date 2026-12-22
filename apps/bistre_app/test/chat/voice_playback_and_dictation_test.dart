import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'slash_dispatch_and_fork_test_cases.dart';

void main() {
  testWidgets(
    'playLinuxWavBytesImpl serializes streamed chunks and stopAudioPlayback cancels queued ones',
    (tester) async {
      mockHostChannel(tester, (_) => true);
      final played = <int>[];
      final firstGate = Completer<bool>();
      debugLinuxPlayWavOverride = (bytes) {
        played.add(bytes.first);
        if (bytes.first == 1) return firstGate.future;
        return Future<bool>.value(true);
      };
      addTearDown(() => debugLinuxPlayWavOverride = null);

      expect(await playLinuxWavBytesImpl(const <int>[]), isFalse);
      final ok1 = await playLinuxWavBytesImpl(const <int>[1, 2, 3]);
      final ok2 = await playLinuxWavBytesImpl(const <int>[2, 3, 4]);
      final ok3 = await playLinuxWavBytesImpl(const <int>[3, 4, 5]);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect((ok1, ok2, ok3), (true, true, true));
      expect(played, [1]);

      await BistreDesktopHost.stopAudioPlayback();
      firstGate.complete(true);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(played, [1]);

      final ok4 = await playLinuxWavBytesImpl(const <int>[4, 5, 6]);
      final ok5 = await playLinuxWavBytesImpl(const <int>[5, 6, 7]);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect((ok4, ok5), (true, true));
      expect(played, [1, 4, 5]);
    },
  );

  testWidgets(
    'live voice shows connecting pill and stops mic if session errors during mic startup',
    (tester) async {
      final startSessionGate = Completer<String>();
      final startMicGate = Completer<bool>();
      var stopMicCalls = 0;
      mockHostChannel(tester, (call) {
        if (call.method == 'startMicCapture') return startMicGate.future;
        if (call.method == 'stopMicCapture') {
          stopMicCalls++;
          return true;
        }
        return true;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('startLiveVoiceSession', (_) => startSessionGate.future);

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final toggleFuture = ctrl.toggleLiveVoiceSession();
        await tester.pump();
        expect(ctrl.liveVoiceConnecting, isTrue);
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
        expect(ctrl.liveVoiceActive, isFalse);
        expect(ctrl.liveVoiceConnecting, isFalse);
        expect(stopMicCalls, greaterThan(stopsBeforeMicResolves));
      });
    },
  );

  testWidgets(
    'dictation and hands-free live voice fall back to mic capture and transcription',
    (tester) async {
      var micStarted = 0;
      var micStopped = 0;
      mockHostChannel(tester, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return '__bistre_status:mic_unavailable';
        }
        if (call.method == 'startMicCapture') {
          micStarted++;
          return true;
        }
        if (call.method == 'stopMicCapture') {
          micStopped++;
          return true;
        }
        return true;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<String>('transcribeDictationAudio', (_) async => 'hello fallback');
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final dictateFuture = ctrl.dictateVoiceOnce();
        await tester.pump();
        expect(micStarted, 1);

        final pcmChunk = base64Encode(Uint8List(16000));
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'bistre/desktop_host',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('onMicPcmChunk', pcmChunk),
          ),
          (_) {},
        );
        await ctrl.stopDictation();
        final heard = await tester.runAsync(() => dictateFuture);
        expect(heard, 'hello fallback');
        expect(micStopped, 1);

        ctrl.media.liveVoiceSessionId = 'hands_free';
        ctrl.session.chatState.liveVoiceHandsFree = true;
        final turnFuture = ctrl.runHandsFreeVoiceTurn();
        await tester.pump();
        expect(micStarted, 2);
        await ctrl.stopLiveVoice();
        await tester.runAsync(() => turnFuture);
        expect(ctrl.liveVoiceActive, isFalse);
        expect(micStopped, greaterThanOrEqualTo(2));
      });
    },
  );

  registerSlashDispatchAndForkTests();
}
