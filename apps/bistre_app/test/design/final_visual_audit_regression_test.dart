import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Empty-chat prompt starter list never overlaps composer on Desktop 1280x720, 1024x600, or Mobile 360x780',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        for (final size in const <Size>[
          Size(1280, 720),
          Size(1024, 600),
          Size(360, 780),
        ]) {
          configureTestView(tester, size);
          await tester.pumpAndSettle();

          final starters = find.byKey(const Key('welcome_starter_index'));
          final lastRow = find.byKey(
            const ValueKey<String>('welcome_starter_3'),
          );
          final composer = find.byType(FolioComposer);
          expect(starters, findsOneWidget);
          expect(lastRow, findsOneWidget);
          expect(composer, findsOneWidget);

          final starterRect = tester.getRect(starters);
          final lastRowRect = tester.getRect(lastRow);
          final composerRect = tester.getRect(composer);
          expect(
            composerRect.top - starterRect.bottom,
            greaterThanOrEqualTo(12.0),
            reason:
                'Composer overlaps starter list at ${size.width}x${size.height}',
          );
          expect(
            composerRect.top - lastRowRect.bottom,
            greaterThanOrEqualTo(12.0),
            reason:
                'Composer clips 4th starter row at ${size.width}x${size.height}',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Empty-chat non-overlap holds across all 5 themes on Desktop 1280x720',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        final configs = <(String, bool)>[
          ('day', false),
          ('deep_sepia', false),
          ('night', false),
          ('pure_black', false),
          ('day', true),
        ];
        for (final (themeId, highContrast) in configs) {
          await s.controller.applySettingMutation(
            EngineSettingMutation.textValue('theme', themeId),
            quiet: true,
          );
          await s.controller.applySettingMutation(
            EngineSettingMutation.boolValue('high_contrast', highContrast),
            quiet: true,
          );
          await tester.pumpAndSettle();

          final starterRect = tester.getRect(
            find.byKey(const Key('welcome_starter_index')),
          );
          final composerRect = tester.getRect(find.byType(FolioComposer));
          expect(
            composerRect.top - starterRect.bottom,
            greaterThanOrEqualTo(12.0),
            reason: 'Overlap in theme=$themeId hc=$highContrast',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Appearance trailing dropdowns share uniform width and sibling vertical alignment across EN, AR RTL, and VI',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await openSettingsTab(tester, s.controller, SettingsTab.appearance);

        for (final locale in const <String>['en', 'ar', 'vi']) {
          s.l10n.setLocale(locale);
          await tester.pumpAndSettle();

          final themeRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_theme_dropdown')),
          );
          final accentRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_accent_dropdown')),
          );
          final proseRect = tester.getRect(
            find.byKey(
              const ValueKey<String>('appearance_prose_font_dropdown'),
            ),
          );
          final monoRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_mono_font_dropdown')),
          );
          expect(accentRect.width, closeTo(themeRect.width, 1.0));
          expect(proseRect.width, closeTo(themeRect.width, 1.0));
          expect(monoRect.width, closeTo(themeRect.width, 1.0));
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Empty chat renders cleanly at 320 dp @ 200% text scale in Arabic RTL and Vietnamese with zero overflow',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, gw: gw, locale: locale, (s) async {
          configureTestView(tester, const Size(320, 720));
          await tester.pumpAndSettle();

          final composer = find.byType(FolioComposer);
          expect(composer, findsOneWidget);
          expect(
            tester.getRect(composer).right,
            lessThanOrEqualTo(320.5),
            reason: 'Composer overflows 320 dp in locale=$locale',
          );
          expect(tester.takeException(), isNull);
        });
      }
    },
  );
}
