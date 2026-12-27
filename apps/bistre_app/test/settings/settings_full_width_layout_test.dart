import 'package:bistre_app/design/controls/bistre_settings_section.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_editorial_surface.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Desktop Settings expands navigation rail and fills wide detail pane across all tabs',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.general);
        final navRect = tester.getRect(
          find.byType(SlidingRubricSelectionRail<SettingsTab>),
        );
        expect(navRect.width, greaterThanOrEqualTo(280.0));

        for (final tab in const <SettingsTab>[
          SettingsTab.general,
          SettingsTab.appearance,
          SettingsTab.providers,
          SettingsTab.defaultModels,
          SettingsTab.trust,
          SettingsTab.agent,
          SettingsTab.data,
        ]) {
          await openSettingsTab(tester, s.controller, tab);
          final sections = find.byType(BistreSettingsSection);
          expect(sections, findsWidgets, reason: 'sections on $tab');
          final maxRight = sections
              .evaluate()
              .map((e) => tester.getRect(find.byWidget(e.widget)).right)
              .reduce((a, b) => a > b ? a : b);
          expect(
            maxRight,
            greaterThanOrEqualTo(1820.0),
            reason: '$tab should fill 1920dp desktop without dead right gutter',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'AppearancePreviewCard fills desktop width with zero nested bordered rounded boxes',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.appearance);
        final preview = find.byType(AppearancePreviewCard);
        expect(preview, findsOneWidget);
        expect(tester.getRect(preview).width, greaterThanOrEqualTo(1000.0));

        final borderedBoxes = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: preview, matching: find.byType(DecoratedBox)),
            )
            .where((d) {
              final dec = d.decoration;
              return dec is BoxDecoration && dec.border != null;
            });
        expect(borderedBoxes, isEmpty);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 23 Settings layout stays overflow-free at 320 dp phone, 200% scale, RTL, vi, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          for (final tab in const <SettingsTab>[
            SettingsTab.general,
            SettingsTab.appearance,
            SettingsTab.defaultModels,
            SettingsTab.trust,
            SettingsTab.agent,
            SettingsTab.data,
          ]) {
            await openSettingsTab(tester, s.controller, tab);
            expect(tester.takeException(), isNull, reason: '320dp 200% $tab');
          }
        },
        layout: ShellLayout.phone,
        scale: 2.0,
      );

      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, (s) async {
          await openSettingsTab(tester, s.controller, SettingsTab.general);
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          await openSettingsTab(tester, s.controller, SettingsTab.agent);
          expect(tester.takeException(), isNull, reason: 'locale $locale');
        }, locale: locale);
      }

      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.id == 'night' || preset.id == 'pure_black',
          themeId: preset.id,
          highContrast: true,
        );
        await pumpFresh(
          tester,
          const SettingsTwoColumnBand(
            start: AppearancePreviewCard(),
            end: AppearancePreviewCard(),
          ),
          theme: theme,
          size: const Size(1280, 320),
        );
        expect(tester.takeException(), isNull, reason: 'preset ${preset.id}');
      }
    },
  );
}
