import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets(
    'OTA staging shows one top-banner Install CTA with no duplicate toast',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      final ctrl = shell.controller;
      final gw = shell.gateway;
      gw.updateCheckOverride = const EngineUpdateCheck(
        currentVersion: '2.4.0',
        latestVersion: '2.5.0',
        updateAvailable: true,
        track: 'track_b',
        ownershipMode: 'direct',
        releaseNotes: 'Polished mobile settings.',
        signatureVerified: true,
        activeRunsBlocking: false,
        downloadUrl: 'https://releases.bistre.dev/v2.5.0/bistre.zip',
        sha256Hex: 'deadbeef',
        downloadSizeBytes: 12 * 1024 * 1024,
        checkedAtMs: 1700000000000,
      );

      await ctrl.checkForUpdates();
      await tester.pumpAndSettle();
      await ctrl.stageAvailableUpdate();
      await tester.pumpAndSettle();

      // Top banner shows the single Install update button; no duplicate staged toast.
      expect(ctrl.toastKey, isNull);
      expect(find.text(shell.t(L10nKey.settingsOtaInstall)), findsOneWidget);
    },
  );

  testWidgets('QuillInput wraps placeholder text when maxLines > 1', (
    tester,
  ) async {
    final textCtrl = TextEditingController();
    final focus = FocusNode();
    addTearDown(() {
      textCtrl.dispose();
      focus.dispose();
    });

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: Center(
            child: SizedBox(
              width: 240,
              child: QuillInput(
                controller: textCtrl,
                focusNode: focus,
                placeholder: 'A longer placeholder that wraps cleanly',
                maxLines: 3,
                onSubmitted: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final placeholder = tester.widget<Text>(
      find.text('A longer placeholder that wraps cleanly'),
    );
    expect(placeholder.maxLines, 3);
  });

  testWidgets(
    'API key eye icon is vertically centered beside the single-line key input',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      shell.controller.openSettings(SettingsTab.providers);
      await tester.pumpAndSettle();

      final inputFinder = find.byKey(const Key('provider_api_key_input'));
      expect(inputFinder, findsOneWidget);
      final inputRow = find
          .ancestor(of: inputFinder, matching: find.byType(Row))
          .first;
      final eyeFinder = find.descendant(
        of: inputRow,
        matching: find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.eye,
        ),
      );
      expect(eyeFinder, findsOneWidget);

      final inputCenterY = tester.getCenter(inputFinder).dy;
      final eyeCenterY = tester.getCenter(eyeFinder).dy;
      expect((eyeCenterY - inputCenterY).abs(), lessThanOrEqualTo(2.0));
    },
  );

  testWidgets(
    'Phone Settings uses 2-step List -> Detail for Providers, Assistants, and empty Projects',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      final ctrl = shell.controller;

      // 1. Providers opens to the list card first; tapping a provider opens its editor.
      ctrl.openSettings(SettingsTab.providers);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_api_key_input')), findsNothing);

      final firstProvider = ctrl.providers.first.name;
      await tester.tap(find.text(firstProvider).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_api_key_input')), findsOneWidget);

      // Tapping back returns to the list.
      await tester.tap(
        find.widgetWithText(
          EngravedButton,
          shell.t(L10nKey.settingsTabProviders),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_api_key_input')), findsNothing);

      // 2. Step back to Settings root and open Assistants -> opens to list first.
      await tester.tap(
        find.widgetWithText(EngravedButton, shell.t(L10nKey.settingsTitle)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(shell.t(L10nKey.settingsTabAssistants)).first);
      await tester.pumpAndSettle();
      expect(
        find.text(shell.t(L10nKey.settingsAssistantsEditTitle)),
        findsNothing,
      );
      await tester.tap(find.text(ctrl.assistants.first.name).first);
      await tester.pumpAndSettle();
      expect(
        find.text(shell.t(L10nKey.settingsAssistantsEditTitle)),
        findsOneWidget,
      );

      // 3. Step back to Settings root and open empty Projects -> opens directly to form.
      await tester.tap(
        find.widgetWithText(EngravedButton, shell.t(L10nKey.settingsTitle)),
      );
      await tester.pumpAndSettle();
      expect(ctrl.projects, isEmpty);
      await tester.tap(find.text(shell.t(L10nKey.settingsTabProjects)).first);
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(
          EngravedButton,
          shell.t(L10nKey.settingsProjectsNew),
        ),
        findsNothing,
      );
      expect(find.text(shell.t(L10nKey.settingsProjectsNew)), findsOneWidget);
    },
  );

  testWidgets(
    'BistreDropdown with preferAbove opens above its trigger when room allows',
    (tester) async {
      var selected = 'a';
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => Align(
                    alignment: const Alignment(0, 0.35),
                    child: BistreDropdown<String>(
                      preferAbove: true,
                      selected: selected,
                      onSelected: (v) => selected = v,
                      options: const [
                        BistreDropdownOption(value: 'a', label: 'Sepia Warm'),
                        BistreDropdownOption(value: 'b', label: 'GitHub Light'),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final triggerFinder = find.byType(BistreDropdown<String>);
      final triggerTop = tester.getTopLeft(triggerFinder).dy;
      await tester.tap(triggerFinder);
      await tester.pumpAndSettle();

      final menuFinder = find.byKey(
        const ValueKey<String>('bistre_dropdown_menu'),
      );
      expect(menuFinder, findsOneWidget);
      final menuBottom = tester.getBottomLeft(menuFinder).dy;
      expect(menuBottom, lessThanOrEqualTo(triggerTop));
    },
  );

  testWidgets('Engine metrics pluralize singular chat and message counts', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    final formatted = shell.l10n.t(L10nKey.settingsEngineMetrics, {
      'version': '2.4.0',
      'schema': 14,
      'threads': 1,
      'nodes': 1,
      'runs': 0,
    });
    expect(formatted, contains('1 chat'));
    expect(formatted, isNot(contains('1 chats')));
    expect(formatted, contains('1 message'));
    expect(formatted, isNot(contains('1 messages')));
    unawaited(Future<void>.value());
  });
}
