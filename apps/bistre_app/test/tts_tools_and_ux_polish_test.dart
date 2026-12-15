import 'dart:io';

import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  test('AndroidManifest declares TTS_SERVICE query for Android 11+', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android.intent.action.TTS_SERVICE'));
  });

  test('Windows Inno Setup script prompts to purge user data on uninstall', () {
    final iss = File('../../packaging/windows/bistre.iss').readAsStringSync();
    expect(iss, contains('/PURGEDATA'));
    expect(iss, contains('MB_DEFBUTTON2'));
    expect(iss, contains('DelTree'));
  });

  test('AssistantPresetIcon catalog has 12 curated .vec assets', () {
    expect(AssistantPresetIcon.values.length, 12);
    for (final preset in AssistantPresetIcon.values) {
      expect(
        File(preset.assetPath).existsSync(),
        isTrue,
        reason: 'Missing compiled vector asset: ${preset.assetPath}',
      );
      expect(AssistantPresetIcon.fromStored(preset.storedSlug), preset);
    }
    expect(File(BistreUiIcon.user.assetPath).existsSync(), isTrue);
  });

  testWidgets(
    'HoverHint shows tooltip on mobile touch long-press without tap',
    (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(390, 844)),
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (_) => Center(
                      child: ComposerCircleAction(
                        icon: BistreUiIcon.send,
                        primary: true,
                        semanticsLabel: 'Send message',
                        onPressed: () => tapped = true,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final target = find.byType(ComposerCircleAction);
      final gesture = await tester.startGesture(tester.getCenter(target));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Send message'), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(
        tapped,
        isFalse,
        reason: 'Long-press tooltip must not trigger tap',
      );
      // Auto-dismisses cleanly so no timer outlives the test.
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Send message'), findsNothing);
    },
  );

  testWidgets('Composer placeholder, circular Send, and tool access presets', (
    tester,
  ) async {
    // Header pin button is hidden on an empty unpinned thread (sidebar may still have row pin).
    final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
    final ctrl = shell.controller;

    // Built-in default assistant shows warm "Message Bistre..." placeholder.
    expect(find.text('Message Bistre...'), findsOneWidget);

    // Header pin button is hidden on an empty unpinned thread.
    expect(find.bySemanticsLabel('Pin chat'), findsNothing);

    // On phone, empty field shows Mic where dictation is supported (Windows/Android),
    // and a disabled circular Send on Linux; entering text activates circular primary Send.
    if (BistreDesktopHost.canDictate) {
      expect(find.byType(ComposerCircleAction), findsNothing);
    } else {
      final sendEmpty = tester.widget<ComposerCircleAction>(
        find.byType(ComposerCircleAction),
      );
      expect(sendEmpty.onPressed, isNull);
    }
    await tester.enterText(find.byKey(const Key('composer_input')), 'Hello');
    await tester.pump();
    final sendAfter = tester.widget<ComposerCircleAction>(
      find.byType(ComposerCircleAction),
    );
    expect(sendAfter.primary, isTrue);

    // Auto-lift No tools -> Balanced when enabling Web search.
    await ctrl.setEffectiveTrustPreset('off');
    expect(ctrl.effectiveTrustPreset, 'off');
    await ctrl.setEffectiveWebSearchEndpoint('duckduckgo');
    expect(ctrl.effectiveTrustPreset, 'guided_craft');
    expect(ctrl.effectiveWebSearchEndpoint, 'duckduckgo');

    // Per-assistant overrides take precedence over global preset & web search.
    final asstId = ctrl.activeAssistant!.id;
    await ctrl.saveAssistantTools(
      asstId,
      const AssistantToolConfig(
        trustPreset: 'unchained_sandbox',
        webSearchEndpoint: '',
      ),
    );
    expect(ctrl.activeAssistantHasToolOverrides, isTrue);
    expect(ctrl.effectiveTrustPreset, 'unchained_sandbox');
    expect(ctrl.effectiveWebSearchEndpoint, isEmpty);

    // Reset user settings records gateway call and shows toast.
    expect(await ctrl.resetUserSettings(), isTrue);
    expect(shell.gateway.callsTo('resetUserSettings'), hasLength(1));
    expect(ctrl.toast.value?.key, L10nKey.toastSettingsReset);
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets(
    'speakAssistantMessage strips Markdown and toasts if unavailable',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      final ctrl = shell.controller;
      const channel = MethodChannel('bistre/desktop_host');
      final spokenTexts = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'speakTextAloud') {
              spokenTexts.add((call.arguments as Map)['text'] as String);
              return false;
            }
            if (call.method == 'stopAudioPlayback') return true;
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await ctrl.speakAssistantMessage('n1', '**Bold** and `code` reply');
      if (Platform.isWindows || Platform.isAndroid) {
        expect(spokenTexts, <String>['Bold and code reply']);
      }
      expect(ctrl.toast.value?.key, L10nKey.toastReadAloudUnavailable);
      await tester.pump(const Duration(seconds: 9));
    },
  );
}
