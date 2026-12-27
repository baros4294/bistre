import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_search.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Appearance theme section exposes one searchable dropdown with swatches for all 5 themes',
    (tester) async {
      await withShell(tester, (s) async {
        configureTestView(tester, const Size(1280, 820));
        await openSettingsTab(tester, s.controller, SettingsTab.appearance);

        final themeDropdown = find.byKey(
          const ValueKey('appearance_theme_dropdown'),
        );
        expect(themeDropdown, findsOneWidget);
        expect(
          find.byKey(const ValueKey('appearance_theme_presets_dropdown')),
          findsNothing,
        );
        expect(
          settingsSearchEntryByAnchor(
            s.controller.settingsProjection,
            'appearance.theme_presets',
          ),
          isNull,
        );

        await tester.tap(themeDropdown);
        await tester.pumpAndSettle();

        for (final id in const <String>[
          'system',
          'day',
          'deep_sepia',
          'night',
          'pure_black',
        ]) {
          expect(
            find.byKey(ValueKey<String>('appearance_theme_swatch_$id')),
            findsAtLeastNWidgets(1),
            reason: 'missing swatch for $id',
          );
        }

        await tester.tap(
          find
              .byKey(
                const ValueKey<String>('appearance_theme_swatch_deep_sepia'),
              )
              .last,
        );
        await tester.pumpAndSettle();
        expect(s.controller.settings.theme, 'deep_sepia');
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Onboarding provider selector is viewport-exclusive across desktop, phone, and 200% scale',
    (tester) async {
      final cases = <(Size, double, bool)>[
        (const Size(1280, 820), 1.0, true),
        (const Size(760, 820), 1.0, true),
        (const Size(759, 820), 1.0, false),
        (const Size(1280, 820), 1.5, false),
        (const Size(390, 844), 2.0, false),
      ];
      for (final (size, scale, expectDesktopRoster) in cases) {
        final gw = RecordingStubGateway();
        await withShell(
          tester,
          gw: gw,
          layout: size.width < 720 ? ShellLayout.phone : ShellLayout.desktop,
          scale: scale,
          (s) async {
            await pumpThemed(
              tester,
              SizedBox(
                width: size.width,
                height: size.height,
                child: SingleChildScrollView(
                  child: ProviderQuickSetupCard(
                    controller: s.controller,
                    onOpenProviders: () {},
                  ),
                ),
              ),
              size: size,
              textScale: scale,
              withOverlay: false,
            );
            await tester.pumpAndSettle();

            expect(
              find.byKey(const Key('onboarding_provider_roster')),
              expectDesktopRoster ? findsOneWidget : findsNothing,
            );
            expect(
              find.byKey(const Key('quick_setup_provider_dropdown')),
              expectDesktopRoster ? findsNothing : findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'OnboardingProviderRoster renders fuzzy search filter when more than 6 providers exist',
    (tester) async {
      final many = <EngineProvider>[
        for (var i = 1; i <= 7; i++)
          EngineProvider(
            id: 'provider_$i',
            name: i == 7 ? 'Zeta Labs' : 'Provider $i',
            baseUrl: 'https://p$i.example/v1',
            defaultModel: 'test-model-$i',
            dialect: 'openai_compat',
            iconSlug: 'server',
            hasApiKey: false,
            isEnabled: true,
            isBuiltin: false,
            useServerStateCache: false,
            createdAtMs: 0,
            updatedAtMs: 0,
            keyHint: '',
          ),
      ];
      String selected = 'provider_1';
      final l10n = await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (_, setState) => SizedBox(
            width: 320,
            child: OnboardingProviderRoster(
              starters: many,
              selectedId: selected,
              customId: '__custom_local__',
              onSelected: (id) => setState(() => selected = id),
            ),
          ),
        ),
        settle: true,
      );

      final search = find.byKey(
        const ValueKey<String>('onboarding_roster_search_input'),
      );
      expect(search, findsOneWidget);

      await tester.enterText(
        find.descendant(of: search, matching: find.byType(EditableText)),
        'zeta',
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('onboarding_roster_provider_7')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('onboarding_roster_provider_1')),
        findsNothing,
      );

      await tester.enterText(
        find.descendant(of: search, matching: find.byType(EditableText)),
        'zz-no-match-zz',
      );
      await tester.pump();
      expect(find.text(l10n.t(L10nKey.settingsSearchEmpty)), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'OnboardingProgressRail renders localized stage labels and descriptive Semantics across en, vi, ar',
    (tester) async {
      for (final locale in const <String>['en', 'vi', 'ar']) {
        final l10n = await pumpFresh(
          tester,
          const SizedBox(
            width: 320,
            child: OnboardingProgressRail(
              hasCredentials: true,
              verifying: false,
              hasError: false,
              reduceMotionOverride: true,
              compact: true,
            ),
          ),
          locale: locale,
          textScale: 2.0,
          settle: true,
        );

        expect(
          find.text(l10n.t(L10nKey.providerSetupStepProvider)),
          findsOneWidget,
        );
        expect(
          find.text(l10n.t(L10nKey.providerSetupStepCredentials)),
          findsOneWidget,
        );
        expect(
          find.text(l10n.t(L10nKey.providerSetupStepVerify)),
          findsOneWidget,
        );
        final expectedLabel = l10n.t(L10nKey.providerSetupStepAnnouncement, {
          'step': 2,
          'total': 3,
          'stage': l10n.t(L10nKey.providerSetupStepCredentials),
        });
        final sem = tester.getSemantics(find.byType(OnboardingProgressRail));
        expect(sem.label, expectedLabel);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'AppearancePreviewCard keeps MoneyMicros on a single line inside horizontal ScrollEdgeFade at 200% phone width',
    (tester) async {
      for (final width in const <double>[320, 390]) {
        await pumpFresh(
          tester,
          SizedBox(width: width, child: const AppearancePreviewCard()),
          size: Size(width, 640),
          textScale: 2.0,
          theme: BistreThemeData.resolve(isDark: false, themeId: 'deep_sepia'),
          settle: true,
        );

        final codeFinder = find.textContaining('MoneyMicros');
        expect(codeFinder, findsOneWidget);
        final codeText = tester.widget<Text>(codeFinder);
        expect(codeText.softWrap, isFalse);

        final fadeFinder = find.ancestor(
          of: codeFinder,
          matching: find.byType(ScrollEdgeFade),
        );
        expect(fadeFinder, findsOneWidget);
        expect(tester.widget<ScrollEdgeFade>(fadeFinder).axis, Axis.horizontal);

        final scrollFinder = find.ancestor(
          of: codeFinder,
          matching: find.byType(SingleChildScrollView),
        );
        expect(scrollFinder, findsOneWidget);
        expect(
          tester.widget<SingleChildScrollView>(scrollFinder).scrollDirection,
          Axis.horizontal,
        );

        // Single-line height check: must not wrap onto multiple lines.
        final codeSize = tester.getSize(codeFinder);
        final inkText = tester.widget<InkText>(
          find.ancestor(of: codeFinder, matching: find.byType(InkText)),
        );
        expect(inkText.softWrap, isFalse);
        expect(codeSize.height, lessThan(60.0));
        expect(tester.takeException(), isNull);
      }
    },
  );
}
