import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_switch.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/overlays/popover_geometry.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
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

  test('Theme presets enforce WCAG 1.4.11 on contextRingTrack, switches, and muted cards', () {
    for (final preset in BistreThemePreset.presets) {
      for (final hc in <bool>[false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: hc,
          reducedEffects: hc,
        );
        final surfaces = <int>[
          theme.bgCanvas.toARGB32(),
          theme.bgSurface.toARGB32(),
          theme.bgElevated.toARGB32(),
          theme.codeBg!.toARGB32(),
        ];
        final trackMin = BistreContrast.minContrastAcross(
          theme.contextRingTrack.toARGB32(),
          surfaces,
        );
        final trackLc = BistreContrast.apcaAbsLc(
          theme.contextRingTrack.toARGB32(),
          theme.bgElevated.toARGB32(),
        );
        expect(
          trackMin,
          greaterThanOrEqualTo(3.0),
          reason: '${preset.id} (hc=$hc) contextRingTrack ratio=$trackMin',
        );
        expect(
          trackLc,
          greaterThanOrEqualTo(20.0),
          reason: '${preset.id} (hc=$hc) contextRingTrack Lc=$trackLc',
        );

        final switchOffBorder = ArchitecturalSwitchPainter(
          progress: 0.0,
          press: 0.0,
          theme: theme,
          enabled: true,
          hovered: false,
          isRtl: false,
        ).resolveOffBorder();
        expect(switchOffBorder, theme.borderControl);
        expect(
          BistreContrast.minContrastAcross(
            switchOffBorder.toARGB32(),
            surfaces,
          ),
          greaterThanOrEqualTo(3.0),
          reason: '${preset.id} (hc=$hc) off-state switch border',
        );

        final muted = excludedMutedTheme(theme);
        expect(muted.borderControl, theme.borderControl);
        expect(muted.codeBg, theme.codeBg);
        expect(
          BistreContrast.minContrastAcross(
            muted.borderControl.toARGB32(),
            surfaces,
          ),
          greaterThanOrEqualTo(3.0),
          reason: '${preset.id} (hc=$hc) excludedMutedTheme borderControl',
        );
      }
    }
  });

  test(
    'Dark syntax palettes obey WCAG 1.4.3 and APCA -Lc 90 anti-halation',
    () {
      final palettes = <BistreSyntaxPalette>[
        BistreSyntaxPalette.slateDark,
        BistreSyntaxPalette.espressoAmber,
      ];
      for (final palette in palettes) {
        final bg = palette.background.toARGB32();
        for (final minRatio in <double>[4.5, 7.0]) {
          final solved = palette.resolvedOn(
            palette.background,
            minRatio: minRatio,
          );
          for (final token in <Color>[
            solved.base,
            solved.comment,
            solved.string,
            solved.keyword,
            solved.typeOrNumber,
            solved.function,
          ]) {
            final fg = token.toARGB32();
            expect(
              BistreContrast.contrastRatio(fg, bg),
              greaterThanOrEqualTo(minRatio),
              reason: '${palette.id} (min=$minRatio) token WCAG contrast',
            );
            expect(
              BistreContrast.apcaAbsLc(fg, bg),
              lessThanOrEqualTo(90.0 + 1e-6),
              reason: '${palette.id} (min=$minRatio) token APCA |Lc| <= 90',
            );
          }
        }
      }
      final cappedSlateBase = BistreContrast.solveSyntaxToken(
        0xFF141820,
        0xFFE6EDF3,
      );
      expect(
        BistreContrast.apcaAbsLc(cappedSlateBase, 0xFF141820),
        lessThanOrEqualTo(90.0 + 1e-6),
      );
      expect(
        BistreContrast.contrastRatio(cappedSlateBase, 0xFF141820),
        greaterThanOrEqualTo(4.5),
      );
    },
  );

  testWidgets(
    'Model picker badges and selected provider prefixes meet WCAG 1.4.3',
    (tester) async {
      final l10n = BistreLocalizationController();
      const provider = EngineProvider(
        id: 'prov_test',
        name: 'TestLab',
        dialect: 'openai_compatible',
        baseUrl: 'https://example.invalid/v1',
        defaultModel: 'acme/alpha-model',
        keyHint: '****',
        hasApiKey: true,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: 0,
        updatedAtMs: 0,
      );
      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
        );
        expect(
          BistreContrast.minContrastAcross(theme.inkMuted.toARGB32(), <int>[
            theme.bgElevated.toARGB32(),
            theme.bgSurface.toARGB32(),
          ]),
          greaterThanOrEqualTo(4.5),
          reason: '${preset.id} zero-count badge inkMuted contrast',
        );
        await pumpFresh(
          tester,
          BistreTheme(
            data: theme,
            child: buildModelPickerOptionRow(
              theme,
              l10n,
              (
                provider: provider,
                modelId: 'acme/alpha-model',
                vendorGroup: 'acme',
                catalog: null,
              ),
              selected: true,
              showProviderBadge: false,
              onSelect: () {},
            ),
          ),
          size: const Size(420, 120),
          settle: true,
        );
        final richText = tester.widget<Text>(
          find.byWidgetPredicate((w) => w is Text && w.textSpan != null),
        );
        final spans = (richText.textSpan! as TextSpan).children!;
        final prefixColor = (spans.first as TextSpan).style!.color!;
        expect(prefixColor.a, closeTo(1.0, 1e-6));
        final selBg = theme.activeSelectionFill(theme.bgElevated);
        expect(
          BistreContrast.contrastRatio(
            prefixColor.toARGB32(),
            selBg.toARGB32(),
          ),
          greaterThanOrEqualTo(4.5),
          reason: '${preset.id} selected provider prefix over selection fill',
        );
      }
    },
  );

  testWidgets(
    'FolioTopBanner wraps full message without clipping at 320dp 200% LTR/RTL',
    (tester) async {
      const alertText =
          'Connection interrupted while syncing workspace. Retry to reconnect safely.';
      for (final dir in <TextDirection>[TextDirection.ltr, TextDirection.rtl]) {
        await pumpFresh(
          tester,
          Directionality(
            textDirection: dir,
            child: Align(
              alignment: Alignment.topCenter,
              child: FolioTopBanner(
                visible: true,
                icon: BistreUiIcon.shield,
                message: alertText,
                actionLabel: 'Reconnect',
                onAction: () {},
                dismissLabel: 'Dismiss',
                onDismiss: () {},
                reduceMotionOverride: true,
              ),
            ),
          ),
          size: const Size(320, 844),
          textScale: 2.0,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        final textFinder = find.text(alertText);
        expect(textFinder, findsOneWidget);
        final textWidget = tester.widget<Text>(textFinder);
        expect(textWidget.maxLines, isNull);
        expect(textWidget.overflow, isNot(TextOverflow.ellipsis));

        final bannerRect = tester.getRect(find.byType(FolioTopBanner));
        expect(bannerRect.left, greaterThanOrEqualTo(0.0));
        expect(bannerRect.right, lessThanOrEqualTo(320.5));

        final layoutRender = tester.renderObject<RenderLabelControlLayout>(
          find.byType(LabelControlLayout),
        );
        expect(layoutRender.isStacked, isTrue);
        final textRect = tester.getRect(textFinder);
        final actionRect = tester.getRect(find.text('Reconnect'));
        expect(actionRect.top, greaterThanOrEqualTo(textRect.bottom - 1.0));
      }
    },
  );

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
