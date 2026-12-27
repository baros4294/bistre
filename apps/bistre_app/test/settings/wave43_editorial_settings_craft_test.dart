import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_selection_frame.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/provider_model_config_row.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_editorial_surface.dart';
import 'package:bistre_app/features/settings/shared/settings_search.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 43: Desktop settings nav rubric, RepaintBoundary VSYNC pane, and tactile 4-preset swatches',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.5;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.appearance);

        final navRubric = find.byKey(
          const ValueKey('settings_nav_active_rubric'),
        );
        expect(navRubric, findsOneWidget);
        expect(tester.getSize(navRubric).width, closeTo(2.5, 0.01));

        expect(
          find.ancestor(
            of: find.byType(FolioFadeSlide).first,
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );

        final presetsFinder = find.byType(ThemePresetChoices);
        expect(presetsFinder, findsOneWidget);
        expect(
          find.descendant(
            of: presetsFinder,
            matching: find.byType(BistreSelectionFrame),
          ),
          findsNWidgets(4),
        );

        for (final preset in BistreThemePreset.presets.reversed) {
          final presetId = preset.id;
          final tile = find.byKey(
            ValueKey<String>('theme_preset_specimen_$presetId'),
          );
          expect(tile, findsOneWidget, reason: 'specimen $presetId');
          await tester.ensureVisible(tile);
          await tester.tap(tile);
          await tester.pumpAndSettle(const Duration(milliseconds: 250));
          expect(s.controller.settings.theme, presetId);
          expect(
            find.byKey(ValueKey<String>('theme_preset_rubric_$presetId')),
            findsOneWidget,
          );
        }

        expect(find.byType(SettingsTwoColumnBand), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 43: Mobile settings drill-down rubric and reduced-motion instant snap',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1080, 2340);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await openSettingsTab(tester, s.controller, SettingsTab.appearance);
        await tester.pump();

        final headerRubric = find.byKey(
          const ValueKey('settings_mobile_header_rubric'),
        );
        expect(headerRubric, findsOneWidget);
        expect(tester.getSize(headerRubric).width, closeTo(2.5, 0.01));
        expect(find.byType(ThemePresetChoices), findsOneWidget);
        expect(tester.takeException(), isNull);
      }, layout: ShellLayout.phone);
    },
  );

  testWidgets(
    'Wave 43: ProviderModelsList uses FolioDivider flush rows with 2.5 px rubric and tabular context readout',
    (tester) async {
      final filterCtrl = TextEditingController();
      final filterFocus = FocusNode();
      addTearDown(filterCtrl.dispose);
      addTearDown(filterFocus.dispose);

      String selected = 'gpt-4.1';
      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) => SizedBox(
            width: 480,
            child: ProviderModelsList(
              providerId: 'openai',
              selectedModelId: selected,
              models: const <EngineProviderModel>[
                EngineProviderModel(
                  id: 'gpt-4.1',
                  displayName: 'GPT-4.1',
                  catalog: EngineModelCatalogInfo(contextWindow: 1000000),
                ),
                EngineProviderModel(
                  id: 'gpt-4o',
                  displayName: 'GPT-4o',
                  catalog: EngineModelCatalogInfo(contextWindow: 128000),
                ),
              ],
              filterCtrl: filterCtrl,
              filterFocus: filterFocus,
              onFilterChanged: (_) {},
              onSelectModel: (id) => setState(() => selected = id),
              onConfigureModel: (_) {},
              onHideModel: (_) {},
            ),
          ),
        ),
        settle: true,
      );

      expect(find.byType(FolioDivider), findsOneWidget);
      expect(find.text('1M'), findsOneWidget);
      expect(find.text('128k'), findsOneWidget);

      final ctxText = tester.widget<InkText>(
        find.ancestor(of: find.text('128k'), matching: find.byType(InkText)),
      );
      expect(ctxText.tabularFigures, isTrue);

      await tester.tap(find.text('gpt-4o'));
      await tester.pumpAndSettle();
      expect(selected, 'gpt-4o');
      expect(
        find.descendant(
          of: find.byType(SelectableModelRow).last,
          matching: find.byType(BistreIcon),
        ),
        findsWidgets,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 43: MobileSettingsCard renders vertical FolioDivider match rows instead of horizontal chip wrap',
    (tester) async {
      var expanded = false;
      SettingsSearchMatch? tapped;
      final matches = <SettingsSearchMatch>[
        for (var i = 0; i < 4; i++)
          SettingsSearchMatch(
            entry: SettingsSearchEntry(
              tab: SettingsTab.appearance,
              sectionKey: 'appearance',
              anchorKey: 'appearance.row_$i',
            ),
            label: 'Match Row $i',
            rank: 0,
          ),
      ];
      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) => SizedBox(
            width: 320,
            child: MobileSettingsCard(
              icon: BistreUiIcon.settings,
              label: 'Appearance',
              summary: 'Themes and fonts',
              matches: matches,
              expanded: expanded,
              onTap: () {},
              onMatchTap: (m) => tapped = m,
              onToggleExpanded: () => setState(() => expanded = !expanded),
            ),
          ),
        ),
        settle: true,
      );

      expect(
        find.descendant(
          of: find.byType(MobileSettingsCard),
          matching: find.byType(Wrap),
        ),
        findsNothing,
      );
      expect(find.byType(FolioDivider), findsAtLeastNWidgets(2));

      await tester.tap(find.text('Match Row 0'));
      await tester.pump();
      expect(tapped?.entry.anchorKey, 'appearance.row_0');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 43: Settings stays overflow-free across 320 dp @ 200%, Arabic RTL, Vietnamese, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 720);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          for (final tab in const <SettingsTab>[
            SettingsTab.appearance,
            SettingsTab.providers,
            SettingsTab.general,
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
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          await openSettingsTab(tester, s.controller, SettingsTab.providers);
          expect(tester.takeException(), isNull, reason: 'locale $locale');
        }, locale: locale);
      }

      for (final preset in BistreThemePreset.presets) {
        await pumpFresh(
          tester,
          Builder(
            builder: (context) => SizedBox(
              width: 320,
              child: ThemePresetChoices(
                activePresetId: preset.id,
                l10n: BistreLocalizations.of(context),
                onSelectPreset: (_) {},
              ),
            ),
          ),
          theme: BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: true,
            reducedEffects: true,
          ),
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'high contrast ${preset.id}',
        );
      }
    },
  );
}
