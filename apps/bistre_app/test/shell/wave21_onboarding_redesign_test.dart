import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 21 desktop onboarding uses single-column setup card with provider dropdown synced to fields',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 820));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('onboarding_split_layout')), findsNothing);
        expect(
          find.byKey(const Key('onboarding_provider_roster')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('quick_setup_provider_dropdown')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('onboarding_progress_rail')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('quick_setup_provider_dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Local or custom server').last);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('quick_setup_preset_dropdown')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('quick_setup_server_url_input')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_setup_model_input')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_setup_custom_api_key_input')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('quick_setup_provider_dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('OpenAI').last);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('quick_setup_api_key_input')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 21 onboarding collapses cleanly on mobile, 320dp, 200% text scale, RTL, Vietnamese, and High Contrast',
    (tester) async {
      final cases = <(BistreThemeData, Size, double, String)>[
        (BistreThemeData.warmSepia, const Size(390, 844), 1.0, 'en'),
        (
          BistreThemeData.resolve(isDark: false, themeId: 'sepia'),
          const Size(320, 740),
          2.0,
          'ar',
        ),
        (
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'warm_dark',
            highContrast: true,
            reducedEffects: true,
          ),
          const Size(390, 844),
          2.0,
          'vi',
        ),
        (
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'pure_black',
            highContrast: true,
            reducedEffects: true,
          ),
          const Size(1280, 820),
          1.0,
          'ar',
        ),
      ];

      for (final (theme, size, scale, locale) in cases) {
        final gw = RecordingStubGateway();
        await withShell(
          tester,
          gw: gw,
          layout: size.width < 720 ? ShellLayout.phone : ShellLayout.desktop,
          scale: scale,
          locale: locale,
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
              locale: locale,
              theme: theme,
              withOverlay: false,
            );
            await tester.pumpAndSettle();

            expect(
              find.byKey(const Key('onboarding_split_layout')),
              findsNothing,
            );
            expect(
              find.byKey(const Key('quick_setup_provider_dropdown')),
              findsOneWidget,
            );
            expect(find.byType(OnboardingProgressRail), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'Wave 21 onboarding honors disableAnimations and transitions cleanly into workspace on connect',
    (tester) async {
      final gw = RecordingStubGateway();
      gw.on<List<EngineProviderModel>>(
        'fetchProviderModels',
        (_) => const <EngineProviderModel>[
          EngineProviderModel(id: 'test-chat-model', displayName: 'Test Chat'),
        ],
      );

      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 820));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.descendant(
            of: find.byKey(const Key('quick_setup_api_key_input')),
            matching: find.byType(EditableText),
          ),
          'sk-wave21-valid',
        );
        await tester.pump();
        final bar = tester.widget<FolioProgressBar>(
          find.byType(FolioProgressBar),
        );
        expect(bar.progress, greaterThan(0.5));

        await tester.tap(find.byKey(const Key('quick_setup_submit')));
        await tester.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(ProviderQuickSetupCard), findsNothing);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Configured provider enters chat directly on cold start without onboarding blocking composer',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 820));
        await tester.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(
          find.byKey(const ValueKey('first_run_setup_card')),
          findsNothing,
        );
        expect(find.byType(ProviderQuickSetupCard), findsNothing);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Vault invalidation event rehydrates providers and dismisses onboarding after locked start',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 820));
        await tester.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isFalse);
        expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
        expect(find.byType(FolioComposer), findsNothing);

        await gw.setProviderApiKey(
          providerId: 'openai',
          apiKey: 'sk-unlocked-vault-key',
        );
        gw.emit(const ContextStateInvalidatedEvent(domain: 'vault'));
        await tester.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(ProviderQuickSetupCard), findsNothing);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );
}
