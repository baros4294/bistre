import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/quill_input.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_fixtures.dart';
import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

Future<BistreLocalizationController> _pumpWithMotion(
  WidgetTester tester,
  Widget child, {
  required Size size,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
}) => pumpFresh(
  tester,
  Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(disableAnimations: disableAnimations),
      child: child,
    ),
  ),
  size: size,
  textScale: textScale,
  locale: locale,
  settle: true,
);

void _expectSameLineAligned(Rect a, Rect b, {double maxDy = 1.5}) {
  if ((a.top - b.top).abs() < 24.0) {
    expect((a.center.dy - b.center.dy).abs(), lessThanOrEqualTo(maxDy));
  }
}

void _expectInsideWidth(Rect r, double width) {
  expect(r.left, greaterThanOrEqualTo(-0.5));
  expect(r.right, lessThanOrEqualTo(width + 0.5));
}

Future<FolioController> _bootController(RecordingStubGateway gw) async {
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  testWidgets(
    'Providers list action bar aligns add button and search field across desktop, mobile, 200%, RTL, and disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController(wireShareCodeGateway());
      const configs = <(Size, double, String, bool)>[
        (Size(1280, 800), 1.0, 'en', false),
        (Size(360, 780), 1.0, 'en', false),
        (Size(360, 780), 2.0, 'en', false),
        (Size(360, 780), 1.0, 'ar', false),
        (Size(1280, 800), 1.0, 'en', true),
      ];
      for (final (size, scale, locale, noAnim) in configs) {
        await _pumpWithMotion(
          tester,
          ProvidersSettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final addRect = tester.getRect(
          find.byKey(const ValueKey('providers_add_button')),
        );
        final searchRect = tester.getRect(
          find.byKey(const ValueKey('providers_sidebar_search')),
        );
        _expectSameLineAligned(addRect, searchRect);
        _expectInsideWidth(addRect, size.width);
        _expectInsideWidth(searchRect, size.width);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Provider detail header actions align within 1.5 dp and transitions settle in 0 ms under disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController(wireShareCodeGateway());
      final nonActive = ctrl.providers.firstWhere(
        (p) => p.id != ctrl.activeProvider?.id,
      );
      await ctrl.saveProviderApiKey(nonActive.id, 'sk-test-align-1234');

      for (final (size, scale, locale) in const <(Size, double, String)>[
        (Size(1280, 800), 1.0, 'en'),
        (Size(360, 780), 1.0, 'en'),
        (Size(360, 780), 2.0, 'en'),
        (Size(360, 780), 1.0, 'ar'),
      ]) {
        final l10n = await _pumpWithMotion(
          tester,
          ProvidersSettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: true,
        );
        await tester.tap(find.text(nonActive.name).first);
        await tester.pump();
        final testRect = tester.getRect(
          find.byKey(const ValueKey('provider_header_test')),
        );
        final advRect = tester.getRect(
          find.byKey(const ValueKey('provider_header_advanced')),
        );
        final useRect = tester.getRect(
          find.byKey(const ValueKey('provider_header_use')),
        );
        _expectSameLineAligned(testRect, advRect);
        _expectSameLineAligned(advRect, useRect);
        _expectInsideWidth(useRect, size.width);
        // Verify ProviderIconRow disclosure opens immediately under disableAnimations.
        final iconBtn = find.text(l10n.t(L10nKey.providerIconChange));
        await tester.ensureVisible(iconBtn);
        await tester.tap(iconBtn);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('provider_icon_search')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Color Studio aligns trailing chevrons and row controls across desktop, mobile, 200% text, and Arabic RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController(
        RecordingStubGateway(seedConnectedOpenAi: true),
      );
      await ctrl.applySettingMutation(
        EngineSettingMutation.textValue(
          'custom_theme_json',
          jsonEncode(
            BistreCustomThemeOverrides.empty
                .withToken('bgCanvas', '#F2ECE2')
                .toWireMap(),
          ),
        ),
        quiet: true,
      );

      for (final (size, scale, locale) in const <(Size, double, String)>[
        (Size(1280, 800), 1.0, 'en'),
        (Size(360, 780), 1.0, 'en'),
        (Size(320, 680), 2.0, 'en'),
        (Size(360, 780), 1.0, 'ar'),
      ]) {
        await _pumpWithMotion(
          tester,
          SingleChildScrollView(
            child: AppearanceThemeCustomizer(controller: ctrl),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: true,
        );
        final bgRow = tester.getRect(
          find.byKey(const ValueKey<String>('surface_token_bgCanvas')),
        );
        final bgReset = tester.getRect(
          find.byKey(const ValueKey<String>('surface_token_reset_bgCanvas')),
        );
        final bgChevron = tester.getRect(
          find.byKey(const ValueKey<String>('surface_token_chevron_bgCanvas')),
        );
        final surfChevron = tester.getRect(
          find.byKey(const ValueKey<String>('surface_token_chevron_bgSurface')),
        );
        expect(
          (bgChevron.center.dx - surfChevron.center.dx).abs(),
          lessThanOrEqualTo(0.5),
        );
        expect(
          (bgReset.center.dy - bgChevron.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        if (locale == 'en') {
          expect(bgChevron.left, greaterThan(bgRow.center.dx));
        } else {
          expect(bgChevron.right, lessThan(bgRow.center.dx));
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Color Studio popover clamps inside viewport and aligns picker controls with 0 ms under disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController(
        RecordingStubGateway(seedConnectedOpenAi: true),
      );
      for (final (size, scale, locale) in const <(Size, double, String)>[
        (Size(1280, 800), 1.0, 'en'),
        (Size(360, 780), 1.0, 'en'),
        (Size(360, 780), 1.0, 'ar'),
      ]) {
        await _pumpWithMotion(
          tester,
          SingleChildScrollView(
            child: AppearanceThemeCustomizer(controller: ctrl),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: true,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('surface_token_bgCanvas')),
        );
        await tester.pump();
        final popover = find.byKey(
          const ValueKey('bistre_color_picker_popover'),
        );
        expect(popover, findsOneWidget);
        _expectInsideWidth(tester.getRect(popover), size.width);
        final hexInput = tester.getRect(
          find.descendant(of: popover, matching: find.byType(QuillInput)),
        );
        final contrast = tester.getRect(
          find.byKey(const ValueKey<String>('color_picker_contrast_ledger')),
        );
        _expectSameLineAligned(hexInput, contrast);
        expect(
          find.byKey(const ValueKey<String>('color_picker_oklch_lightness')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('color_picker_oklch_readout')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
}
