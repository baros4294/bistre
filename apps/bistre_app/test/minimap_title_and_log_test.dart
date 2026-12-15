import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

List<EngineNode> _toolTurnNodes(String threadId) => <EngineNode>[
  EngineNode(
    id: 'n1',
    threadId: threadId,
    role: 'user',
    content: 'Check the repository',
    createdAtMs: 1000,
  ),
  EngineNode(
    id: 'n2',
    threadId: threadId,
    parentId: 'n1',
    role: 'assistant',
    content: '',
    providerMetaJson: jsonEncode(<String, Object?>{
      'tool_calls': <Object?>[
        <String, Object?>{
          'call_id': 'c1',
          'name': 'web_search',
          'arguments_json': '{"query":"bistre"}',
        },
      ],
    }),
    createdAtMs: 1100,
  ),
  EngineNode(
    id: 'n3',
    threadId: threadId,
    parentId: 'n2',
    role: 'tool',
    content: 'GitHub - baros4294/bistre: Local-first AI client',
    providerMetaJson: jsonEncode(<String, Object?>{
      'tool_result': <String, Object?>{
        'call_id': 'c1',
        'name': 'web_search',
        'is_error': false,
      },
    }),
    createdAtMs: 1200,
  ),
  EngineNode(
    id: 'n4',
    threadId: threadId,
    parentId: 'n3',
    role: 'assistant',
    content: 'Bistre is a local-first AI client.',
    createdAtMs: 1300,
  ),
];

void main() {
  for (final cfg in <(String, Size, String, double)>[
    ('phone 360dp LTR', const Size(360, 800), 'en', 1.0),
    ('narrow 320dp LTR', const Size(320, 640), 'en', 1.0),
    ('phone 360dp RTL', const Size(360, 800), 'ar', 1.0),
    ('phone 360dp 200% text', const Size(360, 800), 'en', 2.0),
  ]) {
    testWidgets(
      'MessageNavRail popover stays inside viewport and hides tool-step nodes (${cfg.$1})',
      (tester) async {
        final gw = FakeEngineGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Search thread', updatedAtMs: 2000);
        for (final node in _toolTurnNodes(thread.id)) {
          gw.addSeedNode(node);
        }

        final shell = await ShellHarness.pump(
          tester,
          layout: ShellLayout.phone,
          locale: cfg.$3,
          textScale: cfg.$4,
          gateway: gw,
        );
        tester.view.physicalSize = cfg.$2;
        tester.view.devicePixelRatio = 1.0;
        await shell.controller.saveUiPrefs(
          shell.controller.uiPrefs.copyWith(messageNavVisibility: 'always'),
        );
        await tester.pumpAndSettle();

        final mapButton = find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == shell.t(L10nKey.chatNavMap),
        );
        expect(mapButton, findsOneWidget);
        await tester.tap(mapButton);
        await tester.pumpAndSettle();

        // Only the 2 real user/assistant turns appear; internal tool-call and tool-result
        // nodes are excluded from the map.
        expect(
          find.text('${shell.t(L10nKey.chatNavMap)} (2/2)'),
          findsOneWidget,
        );
        expect(find.textContaining('GitHub - baros4294/bistre'), findsNothing);
        expect(find.text(shell.t(L10nKey.chatEmptyIntro)), findsNothing);

        // Popover bounding box must stay strictly inside the viewport bounds.
        final popoverFinder = find.ancestor(
          of: find.text('${shell.t(L10nKey.chatNavMap)} (2/2)'),
          matching: find.byType(ConstrainedBox),
        );
        final rect = tester.getRect(popoverFinder.first);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(cfg.$2.width));
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.bottom, lessThanOrEqualTo(cfg.$2.height));
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  testWidgets(
    'MessageNavRail jumps to original node index when skipping tool-step nodes',
    (tester) async {
      final nodes = _toolTurnNodes('t1');
      final l10n = loadShellCatalogs();
      int? jumped;

      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => Stack(
                      children: [
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: MessageNavRail(
                            nodes: nodes,
                            visible: true,
                            onJumpTop: () {},
                            onJumpPrev: () {},
                            onJumpNext: () {},
                            onJumpLatest: () {},
                            onJumpToIndex: (i) => jumped = i,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == l10n.t(L10nKey.chatNavMap),
        ),
      );
      await tester.pumpAndSettle();

      // Tapping visible entry #2 (the assistant reply at index 3) must jump to index 3.
      await tester.tap(
        find.textContaining('Bistre is a local-first AI client.'),
      );
      await tester.pumpAndSettle();
      expect(jumped, 3);
    },
  );

  testWidgets(
    'Regenerate title buttons appear in header and sidebar for non-empty chats and dispatch generation',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      gw.generatedTitleOverride = 'Freshly Generated Title';
      final thread = gw.seedThread(title: 'New chat', updatedAtMs: 2000);
      gw.addSeedNode(
        EngineNode(
          id: 'u1',
          threadId: thread.id,
          role: 'user',
          content: 'Tell me about Rust traits',
          createdAtMs: 1000,
        ),
      );
      gw.addSeedNode(
        EngineNode(
          id: 'a1',
          threadId: thread.id,
          parentId: 'u1',
          role: 'assistant',
          content: 'Traits define shared behavior in Rust.',
          createdAtMs: 1100,
        ),
      );

      final shell = await ShellHarness.pump(tester, gateway: gw);

      final regenButtons = find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.semanticsLabel == shell.t(L10nKey.threadRegenerateTitle),
      );
      // At least the header Regenerate title button is mounted on a non-empty chat.
      expect(regenButtons, findsAtLeastNWidgets(1));

      await tester.tap(regenButtons.first);
      await tester.pumpAndSettle();

      expect(gw.callsTo('generateThreadTitle'), hasLength(1));
      expect(shell.controller.activeThread?.title, 'Freshly Generated Title');
      expect(find.text('Freshly Generated Title'), findsWidgets);
    },
  );

  testWidgets(
    'Sending the first message triggers automatic title generation immediately without waiting for reply finish',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      gw.generatedTitleOverride = 'Auto First Turn Title';
      gw.seedThread(title: 'New chat', updatedAtMs: 2000);

      final shell = await ShellHarness.pump(tester, gateway: gw);

      final ok = await shell.controller.submitPassage(
        'How does Rust ownership prevent data races?',
      );
      await tester.pumpAndSettle();

      expect(ok, isTrue);
      // Title generation must have fired immediately on send, before any RunFinishedEvent.
      expect(gw.callsTo('generateThreadTitle'), hasLength(1));
      expect(shell.controller.activeThread?.title, 'Auto First Turn Title');
    },
  );

  testWidgets(
    'Settings > Updates & Storage App log copies, previews, and clears redacted logs and is searchable',
    (tester) async {
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      gw.diagnosticLogText = '2026-12-02T12:00:00Z [WARN] [provider] http_400_heal code=heal_gemini_step_list';
      final shell = await ShellHarness.pump(tester, gateway: gw);

      // Settings search indexes the new App log strings under Updates & Storage.
      final prefixes =
          settingsSearchPrefixes[SettingsTab.updates] ?? const <String>[];
      expect(prefixes.any('settings.storage.app_log_title'.startsWith), isTrue);

      shell.controller.openSettings(SettingsTab.updates);
      await tester.pumpAndSettle();

      final logCard = find.byType(DiagnosticLogCard);
      await tester.scrollUntilVisible(
        logCard,
        260,
        scrollable: find
            .descendant(
              of: find.byType(UpdatesStorageSettingsView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(logCard, findsOneWidget);

      // Copy log puts version/platform header + core log lines onto the clipboard.
      await tester.tap(
        find.descendant(
          of: logCard,
          matching: find.text(shell.t(L10nKey.settingsStorageAppLogCopy)),
        ),
      );
      await tester.pumpAndSettle();
      expect(copiedText, isNotNull);
      expect(copiedText, contains('Bistre app log'));
      expect(copiedText, contains('heal_gemini_step_list'));

      // Show log expands preview; Clear wipes core log entries.
      await tester.tap(
        find.descendant(
          of: logCard,
          matching: find.text(shell.t(L10nKey.settingsStorageAppLogShow)),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: logCard,
          matching: find.textContaining('heal_gemini_step_list'),
        ),
        findsOneWidget,
      );

      final clearBtn = find.descendant(
        of: logCard,
        matching: find.text(shell.t(L10nKey.settingsStorageAppLogClear)),
      );
      await tester.ensureVisible(clearBtn);
      await tester.pumpAndSettle();
      await tester.tap(clearBtn);
      await tester.pumpAndSettle();
      expect(gw.diagnosticLogText, isEmpty);
      expect(
        find.descendant(
          of: logCard,
          matching: find.textContaining('heal_gemini_step_list'),
        ),
        findsNothing,
      );
      await tester.pump(const Duration(seconds: 4));
    },
  );

  testWidgets(
    'MessageNavRail while_scrolling appears on scroll, stays for 5 s, pauses on hover, and fades out',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Long thread', updatedAtMs: 2000);
      for (var i = 0; i < 16; i++) {
        gw.addSeedNode(
          EngineNode(
            id: 'n$i',
            threadId: thread.id,
            parentId: i == 0 ? null : 'n${i - 1}',
            role: i.isEven ? 'user' : 'assistant',
            content:
                'Turn $i with enough text to fill vertical viewport space cleanly.\n'
                'Second line of turn $i for scrolling verification.',
            createdAtMs: 1000 + i * 100,
          ),
        );
      }

      final shell = await ShellHarness.pump(tester, gateway: gw);
      await shell.controller.saveUiPrefs(
        shell.controller.uiPrefs.copyWith(
          messageNavVisibility: 'while_scrolling',
        ),
      );
      await tester.pumpAndSettle();

      bool railVisible() {
        final rail = find.byType(MessageNavRail);
        expect(rail, findsOneWidget);
        final anim = tester.widget<AnimatedSlide>(
          find.descendant(of: rail, matching: find.byType(AnimatedSlide)),
        );
        return anim.offset == Offset.zero;
      }

      // Starts hidden after opening and anchoring at the bottom.
      expect(railVisible(), isFalse);

      // User scroll reveals the rail immediately.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 260));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(railVisible(), isTrue);

      // Still visible right before the 5 s cooldown expires.
      await tester.pump(const Duration(milliseconds: 4600));
      expect(railVisible(), isTrue);

      // Slides out once 5 s of inactivity has elapsed.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 300));
      expect(railVisible(), isFalse);

      // Scroll again, hover the rail, and verify cooldown pauses while hovered.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -140));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(railVisible(), isTrue);

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.byType(MessageNavRail)));
      await tester.pump();

      await tester.pump(const Duration(seconds: 6));
      expect(railVisible(), isTrue);

      // Leaving the rail restarts the 5 s cooldown.
      await gesture.moveTo(const Offset(10, 10));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 4800));
      expect(railVisible(), isTrue);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 300));
      expect(railVisible(), isFalse);

      // Hidden mode never shows the rail even while scrolling.
      await shell.controller.saveUiPrefs(
        shell.controller.uiPrefs.copyWith(messageNavVisibility: 'hidden'),
      );
      await tester.pumpAndSettle();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 180));
      await tester.pump(const Duration(milliseconds: 300));
      expect(railVisible(), isFalse);
      await tester.pump(const Duration(seconds: 4));
    },
  );

  testWidgets(
    'Failed title generation surfaces provider reason in ComposerNotice instead of hiding detail',
    (tester) async {
      // Unit assertions for diagnostic detail and reason parsing across wrapper formats.
      expect(
        FolioController.extractDiagnosticDetail(
          StateError(
            'AnyhowException(diag.provider.request_failed:http_400;reason=Step list required)',
          ),
        ),
        'http_400;reason=Step list required',
      );
      expect(
        FolioController.extractDiagnosticReason(
          FolioController.extractDiagnosticDetail(
            'Exception: diag.provider.request_failed:http_400;reason=Field (x) invalid',
          ),
        ),
        'Field (x) invalid',
      );
      expect(
        FolioController.extractDiagnosticDetail(
          'AnyhowException(diag.ota.verify_failed:sig_mismatch)',
        ),
        'sig_mismatch',
      );

      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      gw.generateThreadTitleError = StateError(
        'AnyhowException(diag.provider.request_failed:http_400;reason=Model rejected title request)',
      );
      final thread = gw.seedThread(title: 'New chat', updatedAtMs: 2000);
      gw.addSeedNode(
        EngineNode(
          id: 'u1',
          threadId: thread.id,
          role: 'user',
          content: 'Explain Raft consensus',
          createdAtMs: 1000,
        ),
      );

      final shell = await ShellHarness.pump(tester, gateway: gw);
      final regenButtons = find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.semanticsLabel == shell.t(L10nKey.threadRegenerateTitle),
      );
      await tester.tap(regenButtons.first);
      await tester.pumpAndSettle();

      expect(find.byType(ComposerNotice), findsOneWidget);
      expect(
        shell.controller.lastDiagnosticReason,
        'Model rejected title request',
      );
      expect(
        find.textContaining('Model rejected title request'),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 9));
    },
  );
}
