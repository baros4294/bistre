import 'dart:io';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/agent/android_termux_bridge_card.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_sheet.dart';
import 'package:bistre_app/features/settings/shared/settings_search.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Set<String> _parseRustAppSettingsUiKeys() {
  final file = File('../../crates/bistre-protocol/src/settings.rs');
  expect(
    file.existsSync(),
    isTrue,
    reason: 'Expected canonical Rust settings file at ${file.path}',
  );
  final src = file.readAsStringSync();
  final re = RegExp(r'#\[setting\(ui_key\s*=\s*"([^"]+)"\)\]');
  return <String>{
    for (final m in re.allMatches(src))
      if (m.group(1) case final key?) key,
  };
}

Finder _interactiveDescendants(Finder anchorFinder) => find.descendant(
  of: anchorFinder,
  matching: find.byWidgetPredicate(
    (w) =>
        w is BistreSwitch ||
        w is EditableText ||
        w is GestureDetector ||
        w is PressableArea ||
        w is BistreDropdown ||
        w is BistreSegmentedControl,
  ),
);

void _recordMountedInteractiveAnchors(
  WidgetTester tester,
  Set<String> wantedKeys,
  Set<String> mountedKeys,
  Set<String> interactiveKeys,
) {
  for (final key in wantedKeys) {
    final anchorFinder = find.byWidgetPredicate(
      (w) => w is BistreSettingAnchor && w.anchorKey == key,
    );
    if (anchorFinder.evaluate().isEmpty) continue;
    mountedKeys.add(key);
    final controls = _interactiveDescendants(anchorFinder);
    if (controls.evaluate().isNotEmpty &&
        tester.getSize(controls.first) != Size.zero) {
      interactiveKeys.add(key);
    }
  }
}

void main() {
  setUpAll(() async {
    await LazyFontGate.mono.ensureLoaded();
    await LazyFontGate.arabic.ensureLoaded();
  });

  testWidgets(
    'Every AppSettings #[setting(ui_key = "...")] is mounted and interactive in Settings UI',
    (tester) async {
      final uiKeys = _parseRustAppSettingsUiKeys();
      expect(uiKeys.length, greaterThanOrEqualTo(30));

      final mountedKeys = <String>{};
      final interactiveKeys = <String>{};

      await withShell(tester, (s) async {
        final ctrl = s.controller;
        for (final (tab, sec) in const <(SettingsTab, String?)>[
          (SettingsTab.general, null),
          (SettingsTab.general, 'shortcuts'),
          (SettingsTab.appearance, null),
          (SettingsTab.defaultModels, null),
          (SettingsTab.trust, null),
          (SettingsTab.agent, 'workspace'),
          (SettingsTab.data, 'updates'),
          (SettingsTab.data, 'storage'),
        ]) {
          await openSettingsTab(tester, ctrl, tab, sectionKey: sec);
          _recordMountedInteractiveAnchors(
            tester,
            uiKeys,
            mountedKeys,
            interactiveKeys,
          );
        }

        // Exercise a real tap on a mounted settings control to confirm interactivity.
        await openSettingsTab(tester, ctrl, SettingsTab.general);
        final enterSendsAnchor = find.byWidgetPredicate(
          (w) =>
              w is BistreSettingAnchor &&
              w.anchorKey == 'appearance.enter_sends',
        );
        final toggle = find.descendant(
          of: enterSendsAnchor,
          matching: find.byType(BistreSwitch),
        );
        final before = ctrl.settings.sendOnEnter;
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle(const Duration(milliseconds: 200));
        expect(ctrl.settings.sendOnEnter, !before);
      });

      // Verify platform-gated settings (Windows & Android) mount and stay tappable.
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_settings_parity_platform',
      );
      await ctrl.refreshSettingsProjection();

      await pumpFresh(
        tester,
        Builder(
          builder: (context) {
            final l10n = BistreLocalizations.of(context);
            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SchemaSettingsSheet(
                    controller: ctrl,
                    sectionIds: const ['agent.sleep'],
                    platformEnv: const SettingsPlatformEnv(isWindows: true),
                  ),
                  AndroidTermuxBridgeCard(
                    controller: ctrl,
                    onToggle: (_) {},
                    onRequestGrant: () {},
                  ),
                  ...buildAndroidPowerSettingsRows(ctrl, l10n),
                ],
              ),
            );
          },
        ),
        size: const Size(1280, 1200),
        settle: true,
      );
      _recordMountedInteractiveAnchors(
        tester,
        uiKeys,
        mountedKeys,
        interactiveKeys,
      );

      final missingMounted = uiKeys.difference(mountedKeys).toList()..sort();
      final missingInteractive = uiKeys.difference(interactiveKeys).toList()
        ..sort();
      expect(
        missingMounted,
        isEmpty,
        reason:
            'AppSettings ui_keys not mounted in Flutter UI: $missingMounted',
      );
      expect(
        missingInteractive,
        isEmpty,
        reason:
            'AppSettings ui_keys without tappable/interactive control: $missingInteractive',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'sepia folio cards separate cleanly from parchment and HC preserves explicit control borders',
    (tester) async {
      final sepia = BistreThemeData.resolve(isDark: false, themeId: 'sepia');
      expect(
        sepia.bgElevated.computeLuminance(),
        greaterThan(sepia.bgCanvas.computeLuminance() + 0.05),
      );
      expect(sepia.cardShadow, hasLength(1));

      final hcNight = BistreThemeData.resolve(
        isDark: true,
        themeId: 'night',
        highContrast: true,
      );
      expect(hcNight.reducedEffects, isTrue);
      expect(hcNight.cardShadow, isEmpty);

      await pumpFresh(
        tester,
        const BistreSettingsSection(
          title: 'Profile',
          children: [SizedBox(height: 40, width: 200)],
        ),
        theme: hcNight,
        size: const Size(480, 240),
      );

      expect(find.byType(FolioDivider), findsNWidgets(2));
      expect(find.byType(FolioSurface), findsNothing);

      await pumpFresh(
        tester,
        const FolioSurface(
          tone: FolioTone.elevated,
          child: SizedBox(height: 40, width: 200),
        ),
        theme: hcNight,
        size: const Size(480, 240),
      );

      final hcSurface = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((d) => d.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.color == hcNight.bgElevated)
          .first;
      expect((hcSurface.border! as Border).top.color, hcNight.borderControl);
      expect(hcSurface.boxShadow ?? const <BoxShadow>[], isEmpty);
    },
  );

  testWidgets(
    'QuillInput inset uses warm hairline at rest, accent focus ring on focus, and explicit borderControl in HC',
    (tester) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      const standard = BistreThemeData.warmSepia;
      await pumpFresh(
        tester,
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: 'Your name',
          semanticsLabel: 'Your name',
          onSubmitted: () {},
          inset: true,
        ),
        size: const Size(420, 120),
      );

      BoxDecoration readBox() =>
          tester
                  .widget<DecoratedBox>(
                    find.descendant(
                      of: find.byType(QuillInput),
                      matching: find.byType(DecoratedBox),
                    ),
                  )
                  .decoration
              as BoxDecoration;

      expect((readBox().border! as Border).top.color, standard.borderHairline);
      expect(readBox().boxShadow ?? const <BoxShadow>[], isEmpty);

      focus.requestFocus();
      await tester.pumpAndSettle();
      expect((readBox().border! as Border).top.color, standard.accentBrass);
      expect(readBox().color, standard.bgElevated);
      expect(readBox().boxShadow, hasLength(1));

      focus.unfocus();
      final hc = BistreThemeData.resolve(
        isDark: true,
        themeId: 'night',
        highContrast: true,
      );
      await pumpFresh(
        tester,
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: 'Your name',
          semanticsLabel: 'Your name',
          onSubmitted: () {},
          inset: true,
        ),
        theme: hc,
        size: const Size(420, 120),
      );

      expect((readBox().border! as Border).top.color, hc.borderControl);
      expect(readBox().color, hc.bgElevated);
      expect(readBox().boxShadow ?? const <BoxShadow>[], isEmpty);
    },
  );
}
