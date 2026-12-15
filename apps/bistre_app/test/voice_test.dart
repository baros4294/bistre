import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

/// Read aloud uses the speech model chosen in Settings > Default models, never a guess from
/// the chat model's name; without one the system voice reads. Live voice speaks the user's
/// language and its notice can always be dismissed.
void main() {
  testWidgets('a chat model is never taken for a speech model', (tester) async {
    final shell = await ShellHarness.pump(tester);
    final ctrl = shell.controller;
    await ctrl.setActiveProviderAndModel(
      ctrl.providers.first.id,
      'gpt-4o-mini-tts',
    );
    expect(ctrl.activeModelId, 'gpt-4o-mini-tts');
    expect(ctrl.readAloudModel, isNull);
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets('Read aloud names its speech model, or the system voice', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    final ctrl = shell.controller;
    final provider = ctrl.providers.first;
    ctrl.openSettings();
    await tester.pumpAndSettle();

    final systemVoiceLabel = shell.t(L10nKey.settingsDefaultModelsSystemVoice);
    final speechDropdown = find.byKey(
      const ValueKey<String>('default_models_speech_provider_dropdown'),
    );
    await scrollSettingsTo(tester, speechDropdown);
    expect(
      find.descendant(
        of: speechDropdown,
        matching: find.text(systemVoiceLabel),
      ),
      findsOneWidget,
    );

    await ctrl.saveDefaultModels(
      ctrl.defaultModels.copyWith(
        speechProviderId: provider.id,
        speechModelId: 'speech-model',
      ),
    );
    expect(ctrl.readAloudModel?.provider.id, provider.id);
    expect(ctrl.readAloudModel?.modelId, 'speech-model');

    await tester.pumpAndSettle();
    await tester.tap(speechDropdown);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
        matching: find.text(systemVoiceLabel),
      ),
    );
    await tester.pumpAndSettle();
    expect(ctrl.readAloudModel, isNull);
    expect(ctrl.defaultModels.speechModelId, isEmpty);
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets('Live Voice is offered only where the host streams the mic', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.semanticsLabel == shell.t(L10nKey.composerLiveVoicePill),
      ),
      Platform.isWindows ? findsWidgets : findsNothing,
    );
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets('live voice ends with a reason in words when the mic fails', (
    tester,
  ) async {
    _mockHost(tester, micStarts: false);
    final shell = await ShellHarness.pump(tester);
    final ctrl = shell.controller;
    await ctrl.toggleLiveVoiceSession();
    await tester.pump();
    expect(ctrl.liveVoiceActive, isFalse);
    expect(ctrl.liveVoiceError, 'diag.voice.mic_unavailable');
    expect(shell.gateway.callsTo('stopLiveVoiceSession'), isNotEmpty);

    await ctrl.stopLiveVoice();
    expect(ctrl.liveVoiceError, isNull, reason: 'End dismisses the notice');
  });

  testWidgets('a live voice failure shows a key, and words carry no prefix', (
    tester,
  ) async {
    _mockHost(tester, micStarts: true);
    final shell = await ShellHarness.pump(tester);
    final ctrl = shell.controller;
    await ctrl.toggleLiveVoiceSession();
    await tester.pump();
    final sid = ctrl.liveVoiceSessionId!;

    shell.gateway.emit(
      LiveVoiceTranscriptEvent(
        sessionId: sid,
        role: 'user',
        text: 'Hello there',
        isFinal: true,
      ),
    );
    await tester.pump();
    expect(ctrl.liveVoiceTranscript, 'Hello there');
    expect(ctrl.liveVoiceTranscriptIsUser, isTrue);

    shell.gateway.emit(
      LiveVoiceStateEvent(
        sessionId: sid,
        state: 'error',
        detail: 'diag.provider.request_failed (live_ws_connect)',
      ),
    );
    await tester.pump();
    expect(ctrl.liveVoiceError, 'diag.provider.request_failed');
    await tester.pumpAndSettle();
    expect(
      find.textContaining(shell.l10n.tRawKey('diag.provider.request_failed')),
      findsOneWidget,
    );
  }, skip: !Platform.isWindows); // The live-voice mic is a Windows host call.

  for (final cfg in <(String, ShellLayout, String, double)>[
    ('phone 360dp LTR', ShellLayout.phone, 'en', 1.0),
    ('desktop 1280dp LTR', ShellLayout.desktop, 'en', 1.0),
    ('phone 360dp 200% text', ShellLayout.phone, 'en', 2.0),
    ('phone 360dp Arabic RTL', ShellLayout.phone, 'ar', 1.0),
  ]) {
    testWidgets(
      'FloatingVoicePill renders as a compact single-row capsule without overflow (${cfg.$1})',
      (tester) async {
        const host = MethodChannel('bistre/desktop_host');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          host,
          (call) async => call.method == 'stopVoiceDictation' ? true : null,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            host,
            null,
          ),
        );

        final shell = await ShellHarness.pump(
          tester,
          layout: cfg.$2,
          locale: cfg.$3,
          textScale: cfg.$4,
        );
        final ctrl = shell.controller;

        // Paused dictation renders FloatingVoicePill on every host OS (including Linux CI).
        await ctrl.pauseDictation();
        await tester.pumpAndSettle();

        final pillFinder = find.byType(FloatingVoicePill);
        expect(pillFinder, findsOneWidget);
        final rect = tester.getRect(pillFinder);
        // Single-row compact capsule height (never wraps into a tall two-row lozenge).
        expect(
          rect.height,
          lessThanOrEqualTo(cfg.$4 > 1.5 ? 72.0 : 54.0),
          reason: 'Voice pill wrapped or grew too tall: $rect',
        );
        expect(find.text(shell.t(L10nKey.voicePillPaused)), findsOneWidget);
        expect(find.text(shell.t(L10nKey.voicePillResumeMic)), findsOneWidget);
        // Redundant Continue button is absent during OS dictation.
        expect(find.text(shell.t(L10nKey.voicePillContinue)), findsNothing);
        // Icon-only Start Live and Stop actions remain accessible.
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.semanticsLabel == shell.t(L10nKey.voicePillStartLive),
          ),
          findsOneWidget,
        );
        final stopBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == shell.t(L10nKey.voicePillStop),
        );
        expect(stopBtn, findsOneWidget);

        // Tap Stop -> dismisses pill cleanly.
        await tester.tap(stopBtn);
        await tester.pumpAndSettle();
        expect(find.byType(FloatingVoicePill), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 9));
      },
    );
  }

  testWidgets(
    'FloatingVoicePill transitions from active Listening to Paused and Stop',
    (tester) async {
      final dictateCompleter = Completer<String?>();
      const host = MethodChannel('bistre/desktop_host');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(host, (
        call,
      ) async {
        if (call.method == 'dictateVoiceOnce') {
          return dictateCompleter.future;
        }
        if (call.method == 'stopVoiceDictation') {
          if (!dictateCompleter.isCompleted) {
            dictateCompleter.complete(null);
          }
          return true;
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          host,
          null,
        ),
      );

      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      final ctrl = shell.controller;

      unawaited(ctrl.dictateVoiceOnce());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final pillFinder = find.byType(FloatingVoicePill);
      expect(pillFinder, findsOneWidget);
      expect(tester.getRect(pillFinder).height, lessThanOrEqualTo(54.0));
      expect(find.text(shell.t(L10nKey.voicePillListening)), findsOneWidget);
      expect(find.text(shell.t(L10nKey.voicePillPauseMic)), findsOneWidget);

      await tester.tap(find.text(shell.t(L10nKey.voicePillPauseMic)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text(shell.t(L10nKey.voicePillPaused)), findsOneWidget);
      expect(find.text(shell.t(L10nKey.voicePillResumeMic)), findsOneWidget);

      await tester.tap(
        find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == shell.t(L10nKey.voicePillStop),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(FloatingVoicePill), findsNothing);
      await tester.pump(const Duration(seconds: 9));
    },
    skip: !(Platform.isWindows || Platform.isAndroid),
  );
}

/// The desktop host channel, answering whether the microphone starts.
void _mockHost(WidgetTester tester, {required bool micStarts}) {
  const host = MethodChannel('bistre/desktop_host');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    host,
    (call) async => call.method == 'startMicCapture' ? micStarts : null,
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      host,
      null,
    ),
  );
}
