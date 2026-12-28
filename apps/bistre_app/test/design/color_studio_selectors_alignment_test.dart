import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_section_header.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

BistreThemeData _presetTheme(String preset, {bool highContrast = false}) =>
    BistreThemeData.resolve(
      isDark: preset == 'night' || preset == 'pure_black',
      themeId: preset,
      highContrast: highContrast,
    );

void main() {
  testWidgets(
    'Extensible 30-item searchable BistreDropdown filters cleanly across Desktop, Mobile, 320dp@200%, and Arabic RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final options = <BistreDropdownOption<int>>[
        for (var i = 1; i <= 30; i++)
          BistreDropdownOption<int>(value: i, label: 'Option Item $i'),
      ];
      int selected = 1;

      final configs = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 1.0, 'en'),
        (const Size(320, 640), 2.0, 'en'),
        (const Size(360, 780), 1.0, 'ar'),
      ];

      for (final (size, scale, locale) in configs) {
        selected = 1;
        await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: 240,
              child: BistreDropdown<int>(
                key: const ValueKey('extensible_30_dropdown'),
                semanticsLabel: 'Extensible selector',
                expand: true,
                searchable: true,
                selected: selected,
                options: options,
                onSelected: (v) => selected = v,
              ),
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );

        await tester.tap(find.byKey(const ValueKey('extensible_30_dropdown')));
        await tester.pumpAndSettle();
        final searchField = find.byType(EditableText);
        expect(searchField, findsOneWidget);
        await tester.enterText(searchField, '27');
        await tester.pumpAndSettle();
        expect(find.text('Option Item 27'), findsOneWidget);
        await tester.tap(find.text('Option Item 27'));
        await tester.pumpAndSettle();
        expect(selected, 27);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Color Studio OKLCH lightness slider updates perceptual L and renders live OKLCH readout and separated reset row',
    (tester) async {
      Color current = BistreThemeData.warmSepia.accentBrass;
      final beforeL = BistreHsv.oklchFromColor(current).l;

      await pumpFresh(
        tester,
        Center(
          child: BistreColorPicker(
            color: current,
            contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
            onChanged: (hex) {
              final cleaned = hex.replaceFirst('#', '');
              if (cleaned.length == 6) {
                current = Color(int.parse(cleaned, radix: 16) | 0xFF000000);
              }
            },
          ),
        ),
        size: const Size(420, 480),
        settle: true,
      );

      final sliderFinder = find.byKey(
        const ValueKey('color_picker_oklch_lightness'),
      );
      final readoutFinder = find.byKey(
        const ValueKey('color_picker_oklch_readout'),
      );
      expect(sliderFinder, findsOneWidget);
      expect(readoutFinder, findsOneWidget);

      final rect = tester.getRect(sliderFinder);
      await tester.tapAt(Offset(rect.left + rect.width * 0.85, rect.center.dy));
      await tester.pumpAndSettle();
      final afterL = BistreHsv.oklchFromColor(current).l;
      expect(afterL, greaterThan(beforeL));
      expect(tester.takeException(), isNull);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.previewCustomThemeOverrides(
        const BistreCustomThemeOverrides(accentWax: '#9C4221'),
      );

      for (final (preset, hc) in <(String, bool)>[
        ('day', false),
        ('deep_sepia', false),
        ('night', false),
        ('pure_black', false),
        ('day', true),
      ]) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: AppearanceThemeCustomizer(controller: ctrl),
          ),
          theme: _presetTheme(preset, highContrast: hc),
          size: const Size(820, 760),
          settle: true,
        );
        final resetBtn = find.byKey(
          const ValueKey('appearance_reset_all_colors'),
        );
        expect(resetBtn, findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Settings trailing dropdowns share uniform width and fit viewport across Desktop, Mobile, 320dp@200%, and Arabic RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      await tester.runAsync(LazyFontGate.mono.ensureLoaded);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      final viewports = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 1.0, 'en'),
        (const Size(320, 640), 2.0, 'en'),
        (const Size(360, 780), 1.0, 'ar'),
      ];

      for (final (size, scale, locale) in viewports) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: AppearanceSettingsView(controller: ctrl),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );

        final dropdowns = find.byType(BistreDropdown<String>);
        final rects = <Rect>[
          for (var i = 0; i < dropdowns.evaluate().length; i++)
            tester.getRect(dropdowns.at(i)),
        ];
        expect(rects.length, greaterThanOrEqualTo(2));
        final firstWidth = rects.first.width;
        for (final r in rects) {
          expect((r.width - firstWidth).abs(), lessThanOrEqualTo(0.5));
          expect(r.right, lessThanOrEqualTo(size.width + 0.5));
          expect(r.left, greaterThanOrEqualTo(-0.5));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Collapsible Studio section header places disclosure chevron on trailing edge with <= 1.5 dp vertical center alignment in LTR and RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      for (final locale in <String>['en', 'ar']) {
        await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: 340,
              child: buildCollapsibleStudioSection(
                BistreThemeData.warmSepia,
                title: 'Recent Runs',
                count: 4,
                open: true,
                onToggle: () {},
                child: const SizedBox(height: 24),
              ),
            ),
          ),
          size: const Size(420, 200),
          locale: locale,
          settle: true,
        );

        final titleRect = tester.getRect(find.text('Recent Runs'));
        final chevronRect = tester.getRect(find.byType(VSyncDisclosureChevron));
        expect(
          (titleRect.center.dy - chevronRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        if (locale == 'en') {
          expect(chevronRect.left, greaterThan(titleRect.center.dx));
        } else {
          expect(chevronRect.right, lessThan(titleRect.center.dx));
        }
        expect(tester.takeException(), isNull);
      }
    },
  );
}
