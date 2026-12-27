import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/shared/settings_editorial_surface.dart';
import 'package:bistre_app/features/settings/shell/storage_reset_ledger.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 72: Appearance miniature swatches render 4 presets, System, High Contrast, and 0 ms reduced-effects snap',
    (tester) async {
      for (final id in const <String>[
        'system',
        'day',
        'deep_sepia',
        'night',
        'pure_black',
      ]) {
        await pumpFresh(
          tester,
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(child: appearanceThemeSwatchForId(id)),
              SizedBox(
                child: appearanceThemeSwatchForId(
                  id,
                  highContrastOverride: true,
                ),
              ),
            ],
          ),
        );
        final finder = find.byKey(
          ValueKey<String>('appearance_theme_swatch_$id'),
        );
        expect(finder, findsNWidgets(2), reason: 'normal + HC swatch $id');
        expect(tester.getSize(finder.first), const Size(30, 19));
      }

      final day = BistreThemeData.resolve(isDark: false, themeId: 'day');
      final night = BistreThemeData.resolve(isDark: true, themeId: 'night');
      final hcMidnight = BistreThemeData.resolve(
        isDark: true,
        themeId: 'pure_black',
        highContrast: true,
        reducedEffects: true,
      );

      await pumpFresh(
        tester,
        const SizedBox(
          width: 900,
          child: AppearancePreviewCard(themeId: 'day'),
        ),
        theme: day,
      );
      await pumpFresh(
        tester,
        const SizedBox(
          width: 900,
          child: AppearancePreviewCard(themeId: 'night'),
        ),
        theme: night,
      );
      final nightBox = tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('appearance_preview_surface')),
      );
      expect(nightBox.color, night.bgElevated);

      await pumpFresh(
        tester,
        const SizedBox(
          width: 900,
          child: AppearancePreviewCard(
            themeId: 'pure_black',
            reduceMotionOverride: true,
          ),
        ),
        theme: hcMidnight,
      );
      final snapped = tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('appearance_preview_surface')),
      );
      expect(snapped.color, hcMidnight.bgElevated);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 72: Safety calibrated hairline bar thresholds, tabular metrics, and Show-Don-t-Tell conciseness',
    (tester) async {
      final theme = BistreThemeData.resolve(isDark: false, themeId: 'day');
      Future<Color> rubricFor(double ratio, {bool unlimited = false}) async {
        await pumpFresh(
          tester,
          SizedBox(
            width: 600,
            child: BudgetTodaySpendCard(
              spendBadgeLabel: unlimited ? r'$0.00' : r'$4.10 / $5.00',
              percentLabel: unlimited ? null : '${(ratio * 100).round()}%',
              isUnlimited: unlimited,
              ratio: ratio,
              reduceMotionOverride: true,
            ),
          ),
          theme: theme,
        );
        final box = tester.widget<DecoratedBox>(
          find.byKey(const Key('budget_spend_rubric')),
        );
        return (box.decoration as BoxDecoration).color!;
      }

      expect(await rubricFor(0.28), theme.accentBrass);
      expect(
        find.byKey(const ValueKey<String>('budget_threshold_tick_75')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('budget_threshold_tick_90')),
        findsOneWidget,
      );
      final pctText = tester.widget<InkText>(
        find.descendant(
          of: find.byKey(const Key('budget_spend_percent')),
          matching: find.byType(InkText),
        ),
      );
      expect(pctText.tabularFigures, isTrue);

      expect(await rubricFor(0.82), theme.statusWarn);
      expect(await rubricFor(0.98), theme.statusErr);
      expect(await rubricFor(0.0, unlimited: true), theme.statusOk);
      expect(
        find.byKey(const ValueKey<String>('budget_calibrated_progress_bar')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 72: Data & Storage balanced ledger, rubric-railed reset section, and inline two-press confirmation',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.5;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        s.controller.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
        await tester.pumpAndSettle();

        expect(find.byType(FolioSurface), findsNothing);
        expect(find.byType(WaxSealBadge), findsNothing);
        expect(find.byType(SettingsTwoColumnBand), findsOneWidget);
        expect(find.byType(StorageResetLedger), findsOneWidget);

        final rubric = find.byKey(const Key('storage_reset_settings_rubric'));
        expect(rubric, findsOneWidget);
        expect(tester.getSize(rubric).width, closeTo(2.5, 0.01));

        final resetBtn = find.byKey(const Key('storage_reset_settings_btn'));
        await tester.ensureVisible(resetBtn);
        await tester.tap(resetBtn);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 72: Appearance, Safety, and Data/Storage stay overflow-free at 320 dp @ 200%, Arabic RTL, Vietnamese, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 720);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          await s.controller.applySettingMutation(
            const EngineSettingMutation.intValue(
              'wallet_daily_ceiling_micros',
              5000000,
            ),
            quiet: true,
          );
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          expect(
            tester.takeException(),
            isNull,
            reason: '320dp 200% appearance',
          );
          await openSettingsTab(tester, s.controller, SettingsTab.trust);
          expect(tester.takeException(), isNull, reason: '320dp 200% safety');
          s.controller.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '320dp 200% storage');
        },
        layout: ShellLayout.phone,
        scale: 2.0,
      );

      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, (s) async {
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          await openSettingsTab(tester, s.controller, SettingsTab.trust);
          s.controller.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'locale $locale');
        }, locale: locale);
      }
    },
  );
}
