import 'package:bistre_app/design/controls/bistre_settings_section.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/shared/settings_helpers.dart';
import 'package:bistre_app/features/settings/shared/settings_layout_surface.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

bool _panelHasBoxShadow(WidgetTester tester, Finder panelFinder) {
  for (final el in panelFinder.evaluate()) {
    final childBoxes = tester.widgetList<DecoratedBox>(
      find.descendant(
        of: find.byWidget(el.widget),
        matching: find.byType(DecoratedBox),
      ),
    );
    if (childBoxes.isEmpty) continue;
    final dec = childBoxes.first.decoration;
    if (dec is BoxDecoration && (dec.boxShadow?.isNotEmpty ?? false)) {
      return true;
    }
  }
  return false;
}

void main() {
  testWidgets(
    'Settings tabs render flat editorial surfaces with zero FolioSurface, WaxSealBadge, or panel shadows',
    (tester) async {
      await withShell(tester, (s) async {
        for (final tab in const <SettingsTab>[
          SettingsTab.providers,
          SettingsTab.trust,
          SettingsTab.appearance,
          SettingsTab.agent,
          SettingsTab.data,
        ]) {
          await openSettingsTab(tester, s.controller, tab);
          expect(find.byType(FolioSurface), findsNothing);
          expect(find.byType(WaxSealBadge), findsNothing);
          expect(
            _panelHasBoxShadow(tester, find.byType(SettingsEditorialPanel)),
            isFalse,
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'SettingsDirtyBar and SettingsEditorialPanel use hairline borders normally and borderControl in High Contrast',
    (tester) async {
      final normal = BistreThemeData.resolve(isDark: false, themeId: 'sepia');
      final hcDark = BistreThemeData.resolve(
        isDark: true,
        themeId: 'night',
        highContrast: true,
      );

      await pumpFresh(
        tester,
        SettingsDirtyBar(onSave: () {}, onDiscard: () {}),
        theme: normal,
        size: const Size(520, 140),
      );
      expect(find.byType(FolioSurface), findsNothing);
      expect(find.byType(WaxSealBadge), findsNothing);
      expect(find.byType(SettingsEditorialPanel), findsOneWidget);
      expect(find.byType(SettingsStatusIndicator), findsOneWidget);

      final normalBox = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(SettingsEditorialPanel),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((d) => d.decoration)
          .whereType<BoxDecoration>()
          .first;
      expect((normalBox.border! as Border).top.color, normal.borderHairline);
      expect(normalBox.boxShadow ?? const <BoxShadow>[], isEmpty);

      await pumpFresh(
        tester,
        SettingsDirtyBar(onSave: () {}, onDiscard: () {}),
        theme: hcDark,
        size: const Size(520, 140),
      );
      final hcBox = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(SettingsEditorialPanel),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((d) => d.decoration)
          .whereType<BoxDecoration>()
          .first;
      expect((hcBox.border! as Border).top.color, hcDark.borderControl);
      expect(hcBox.boxShadow ?? const <BoxShadow>[], isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Settings editorial surfaces stay crisp on 320 dp phone, 200% text scale, Arabic RTL, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await openSettingsTab(tester, s.controller, SettingsTab.providers);
          expect(find.byType(FolioSurface), findsNothing);
          expect(find.byType(WaxSealBadge), findsNothing);
          expect(
            _panelHasBoxShadow(tester, find.byType(MobileSettingsCard)),
            isFalse,
          );
          expect(tester.takeException(), isNull);

          await openSettingsTab(tester, s.controller, SettingsTab.trust);
          expect(find.byType(FolioSurface), findsNothing);
          expect(find.byType(WaxSealBadge), findsNothing);
          expect(tester.takeException(), isNull);
        },
        layout: ShellLayout.phone,
        scale: 2.0,
      );

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await withShell(tester, (s) async {
        await openSettingsTab(tester, s.controller, SettingsTab.providers);
        expect(find.byType(SettingsEditorialPanel), findsNothing);
        expect(find.byType(FolioSurface), findsNothing);
        expect(find.byType(WaxSealBadge), findsNothing);
        await tester.tap(find.text(s.controller.providers.first.name).first);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsPageHeader), findsWidgets);
        expect(find.byType(SettingsEditorialPanel), findsNothing);
        expect(find.byType(SettingsStatusIndicator), findsWidgets);
        expect(find.byType(FolioSurface), findsNothing);
        expect(find.byType(WaxSealBadge), findsNothing);
        expect(tester.takeException(), isNull);
      }, locale: 'ar');
    },
  );
}
