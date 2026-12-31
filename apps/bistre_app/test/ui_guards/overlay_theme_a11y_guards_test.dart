import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/overlays/popover_geometry.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

void main() {
  test('PopoverGeometry flips tall preferBelow menu above cramped edge', () {
    final placed = PopoverGeometry.verticalPlacement(
      usableTop: 60,
      usableBottom: 900,
      anchorTop: 580,
      anchorBottom: 604,
      preferredMaxHeight: 560,
      minAboveBeforeFlip: 360,
      preferAbove: false,
      preferBelow: true,
      verticalGap: 8,
      margin: 12,
    );
    expect(placed.openBelow, isFalse);
    expect(placed.maxHeight, greaterThanOrEqualTo(500));

    for (final rtl in <bool>[false, true]) {
      for (final viewportW in <double>[1440, 390, 320]) {
        final width = PopoverGeometry.popoverWidth(
          preferredWidth: 320,
          viewportWidth: viewportW,
          margin: 12,
        );
        final shift = PopoverGeometry.horizontalShift(
          anchorLeft: viewportW - 36,
          anchorWidth: 28,
          popoverWidth: width,
          viewportWidth: viewportW,
          margin: 12,
          alignStart: true,
          rtl: rtl,
        );
        final atLeft = !rtl;
        final left = (atLeft ? viewportW - 36 : viewportW - 8 - width) + shift;
        expect(left, greaterThanOrEqualTo(12 - 1e-6));
        expect(left + width, lessThanOrEqualTo(viewportW - 12 + 1e-6));
      }
    }
  });

  test('Theme presets keep contextRingTrack legible over bgElevated', () {
    for (final preset in BistreThemePreset.presets) {
      for (final hc in <bool>[false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: hc,
          reducedEffects: hc,
        );
        final lc = BistreContrast.apcaAbsLc(
          theme.contextRingTrack.toARGB32(),
          theme.bgElevated.toARGB32(),
        );
        expect(
          lc,
          greaterThanOrEqualTo(20.0),
          reason: '${preset.id} (hc=$hc) contextRingTrack Lc=$lc',
        );
      }
    }
  });

  testWidgets('BistreModalDialog renders unboxed header icon on desktop', (
    tester,
  ) async {
    await pumpFresh(
      tester,
      BistreModalDialog(
        title: 'Edit assistant',
        icon: BistreUiIcon.shield,
        closeLabel: 'Close',
        onClose: () {},
        child: const InkText.compact('Body content'),
      ),
      size: const Size(1440, 900),
      settle: true,
    );

    final iconFinder = find.byWidgetPredicate(
      (w) => w is BistreIcon && w.icon == BistreUiIcon.shield,
    );
    expect(iconFinder, findsOneWidget);
    final iconRect = tester.getRect(iconFinder);
    expect(iconRect.width, closeTo(18.0, 0.5));
    expect(iconRect.height, closeTo(18.0, 0.5));

    final dialogFinder = find.byType(FolioSurface);
    expect(dialogFinder, findsOneWidget);
    final dialogRect = tester.getRect(dialogFinder);
    expect(dialogRect.left, greaterThanOrEqualTo(16.0));
    expect(dialogRect.right, lessThanOrEqualTo(1440.0 - 16.0));
  });

  testWidgets('BistreModalDialog adapts to BistreBottomSheet on phone', (
    tester,
  ) async {
    for (final width in <double>[390, 320]) {
      await pumpFresh(
        tester,
        BistreModalDialog(
          title: 'Confirm removal',
          icon: BistreUiIcon.shield,
          closeLabel: 'Cancel',
          onClose: () {},
          child: const SingleChildScrollView(
            child: InkText.compact(
              'Removing this provider clears stored local credentials.',
            ),
          ),
        ),
        size: Size(width, 844),
        textScale: 2.0,
        settle: true,
      );
      expect(find.byType(BistreBottomSheet), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('AppearancePreviewCard keeps code strip single-line at 200%', (
    tester,
  ) async {
    for (final dir in <TextDirection>[TextDirection.ltr, TextDirection.rtl]) {
      for (final width in <double>[390, 320]) {
        await pumpFresh(
          tester,
          Directionality(
            textDirection: dir,
            child: const SingleChildScrollView(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: AppearancePreviewCard(themeId: 'day'),
              ),
            ),
          ),
          size: Size(width, 844),
          textScale: 2.0,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        final cardRect = tester.getRect(
          find.byKey(const ValueKey<String>('appearance_preview_surface')),
        );
        expect(cardRect.left, greaterThanOrEqualTo(0));
        expect(cardRect.right, lessThanOrEqualTo(width + 0.5));
        final codeScroll = find.descendant(
          of: find.byKey(const ValueKey<String>('appearance_preview_surface')),
          matching: find.byWidgetPredicate(
            (w) =>
                w is SingleChildScrollView &&
                w.scrollDirection == Axis.horizontal,
          ),
        );
        expect(codeScroll, findsOneWidget);
        expect(
          find.ancestor(
            of: find.descendant(
              of: find.byKey(
                const ValueKey<String>('appearance_preview_surface'),
              ),
              matching: find.byType(ScrollEdgeFade),
            ),
            matching: find.byWidgetPredicate(
              (w) => w is ClipRRect && w.borderRadius == BistreRadius.control,
            ),
          ),
          findsOneWidget,
        );
      }
    }
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });

  testWidgets('Guard 2: Settings dropdown column aligns width, chevrons', (
    tester,
  ) async {
    for (final dir in <TextDirection>[TextDirection.ltr, TextDirection.rtl]) {
      await pumpFresh(
        tester,
        Directionality(
          textDirection: dir,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                settingsDropdownRow<String>(
                  dropdownKey: const ValueKey('guard_dd_one'),
                  label: 'Color mode',
                  selected: 'day',
                  options: const [
                    BistreDropdownOption(value: 'day', label: 'Light Bistre'),
                    BistreDropdownOption(value: 'night', label: 'Dark Bistre'),
                  ],
                  onSelected: (_) {},
                ),
                settingsDropdownRow<String>(
                  dropdownKey: const ValueKey('guard_dd_two'),
                  label: 'Accent color',
                  selected: 'brass',
                  options: const [
                    BistreDropdownOption(
                      value: 'brass',
                      label: 'Burnished Brass',
                    ),
                    BistreDropdownOption(value: 'pine', label: 'Pine'),
                  ],
                  onSelected: (_) {},
                ),
              ],
            ),
          ),
        ),
        size: const Size(1440, 900),
        settle: true,
      );

      final dd1 = find.byKey(const ValueKey('guard_dd_one'));
      final dd2 = find.byKey(const ValueKey('guard_dd_two'));
      expectUniformColumnControls(
        tester,
        <Finder>[dd1, dd2],
        chevrons: <Finder>[
          find.descendant(
            of: dd1,
            matching: find.byType(VSyncDisclosureChevron),
          ),
          find.descendant(
            of: dd2,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        ],
        isRtl: dir == TextDirection.rtl,
      );
    }
  });
}
