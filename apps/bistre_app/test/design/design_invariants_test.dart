import 'dart:math' as math;

import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';

void main() {
  test('dark theme code surface and localized duration formatting', () {
    final dark = BistreThemeData.resolve(isDark: true);
    expect(dark.syntaxThemeId, isEmpty);
    expect(
      dark.codeCardSurface,
      isNot(BistreSyntaxPalette.espressoAmber.background),
    );
    final cat = loadShellCatalogs();
    expect(
      const [
        0,
        59000,
        60000,
        61000,
        281000,
        3600000,
        3660000,
        90000000,
      ].map(cat.formatDuration).toList(),
      const ['0s', '59s', '1m', '1m 1s', '4m 41s', '1h', '1h 1m', '1d 1h'],
    );
    expect(cat.formatDuration(450, subSecondDecimals: true), '0.5s');
    cat.setLocale('vi');
    expect(cat.formatDuration(61000), isNot('1m 1s'));
    expect(cat.formatDuration(3600000), isNotEmpty);
    cat.setLocale('ar');
    expect(cat.formatDuration(61000), isNotEmpty);
    expect(cat.formatDuration(90000000), isNotEmpty);
  });

  testWidgets(
    'ModelPickerPopover vertically centers single-line model label with LabIcon within 1.5 px',
    (tester) async {
      final app = await ShellHarness.pump(tester);
      final link = LayerLink();
      await pumpThemed(
        tester,
        Stack(
          children: [
            CompositedTransformTarget(
              link: link,
              child: const SizedBox(width: 240, height: 40),
            ),
            ModelPickerPopover(
              controller: app.controller,
              link: link,
              onDismiss: () {},
            ),
          ],
        ),
        settle: true,
      );

      final modelText = find.text(kTestChatModel).first;
      expect(modelText, findsOneWidget);
      final rowFinder = find.ancestor(
        of: modelText,
        matching: find.byType(Row),
      );
      final iconFinder = find.descendant(
        of: rowFinder.first,
        matching: find.byType(LabIcon),
      );
      expect(iconFinder, findsOneWidget);
      expect(
        (tester.getCenter(iconFinder).dy - tester.getCenter(modelText).dy)
            .abs(),
        lessThanOrEqualTo(1.5),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await app.dispose();
    },
  );

  testWidgets(
    'BistreIconButton, EngravedButton, and ScrollEdgeFade render zero Opacity, ColorFiltered, or ShaderMask saveLayers',
    (tester) async {
      await pumpThemed(
        tester,
        Column(
          children: [
            const BistreIconButton(
              icon: BistreUiIcon.settings,
              semanticsLabel: 'Settings',
              onPressed: null,
            ),
            EngravedButton(
              label: 'Active',
              primary: true,
              leading: const BistreIcon(BistreUiIcon.send, size: 14),
              onPressed: () {},
            ),
            const EngravedButton(
              label: 'Disabled',
              leading: BistreIcon(BistreUiIcon.send, size: 14),
              onPressed: null,
            ),
            SizedBox(
              height: 60,
              child: ScrollEdgeFade(
                child: ListView(children: const [SizedBox(height: 200)]),
              ),
            ),
          ],
        ),
        settle: true,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(find.text('Active')));
      addTearDown(mouse.removePointer);
      await tester.pump();

      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ColorFiltered), findsNothing);
      expect(find.byType(ShaderMask), findsNothing);
    },
  );

  testWidgets(
    'BistreSegmentedControl fits narrow phone, 200% text, and RTL without overflow or truncation',
    (tester) async {
      const options = <BistreSegmentedOption<String>>[
        BistreSegmentedOption(value: 'none', label: 'No tools'),
        BistreSegmentedOption(value: 'ask', label: 'Ask'),
        BistreSegmentedOption(value: 'balanced', label: 'Balanced'),
        BistreSegmentedOption(value: 'all', label: 'Allow all'),
      ];
      for (final (width, scale, locale) in const <(double, double, String)>[
        (340, 1.0, 'en'),
        (340, 2.0, 'en'),
        (340, 1.5, 'ar'),
        (328, 1.0, 'en'),
        (328, 2.0, 'en'),
      ]) {
        await pumpThemed(
          tester,
          Align(
            alignment: AlignmentDirectional.topStart,
            child: SizedBox(
              width: width - 32,
              child: BistreSegmentedControl<String>(
                selected: 'balanced',
                onSelected: (_) {},
                options: options,
              ),
            ),
          ),
          size: Size(width, 640),
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        for (final opt in options) {
          expect(find.text(opt.label), findsOneWidget);
        }
      }
    },
  );

  testWidgets(
    'BistreColorPickerButton opens a compact anchored popup across desktop, phone, 200% text, and RTL',
    (tester) async {
      final l10n = loadShellCatalogs();
      for (final (size, scale, dir) in const <(Size, double, TextDirection)>[
        (Size(1280, 820), 1.0, TextDirection.ltr),
        (Size(360, 740), 2.0, TextDirection.ltr),
        (Size(360, 740), 1.5, TextDirection.rtl),
      ]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        var committed = '';
        await tester.pumpWidget(
          BistreLocalizations(
            controller: l10n,
            child: Directionality(
              textDirection: dir,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: MediaQuery.fromView(
                  view: tester.view,
                  child: Overlay(
                    key: ValueKey<Object>((size, scale, dir)),
                    initialEntries: <OverlayEntry>[
                      OverlayEntry(
                        builder: (_) => Center(
                          child: BistreColorPickerButton(
                            key: const ValueKey<String>('test_color_btn'),
                            color: BistreThemeData.warmSepia.accentWax,
                            semanticsLabel: 'Pick color',
                            contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
                            onChanged: (_) {},
                            onChangeEnd: (hex) => committed = hex,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey<String>('test_color_btn')));
        await tester.pumpAndSettle();
        final pop = find.byKey(
          const ValueKey<String>('bistre_color_picker_popover'),
        );
        expect(pop, findsOneWidget);
        final rect = tester.getRect(pop);
        final expectedMaxW = math.min(
          268.0 * scale.clamp(1.0, kMaxTextScaledWidthFactor),
          size.width - 2 * PopoverPlacement.margin,
        );
        expect(rect.width, lessThanOrEqualTo(expectedMaxW + 0.5));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(size.width + 0.5));

        final svPad = find.bySemanticsLabel(
          l10n.t(L10nKey.settingsAppearanceColorSv),
        );
        await tester.tapAt(tester.getCenter(svPad));
        await tester.pump();
        expect(committed, startsWith('#'));

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(pop, findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'AppearanceSettingsView uses lazy CustomScrollView + SliverDisclosureReveal with zero saveLayers',
    (tester) async {
      final app = await ShellHarness.pump(tester);
      app.controller.openSettings(SettingsTab.appearance);
      await tester.pumpAndSettle();

      final appearance = find.byType(AppearanceSettingsView);
      expect(appearance, findsOneWidget);
      expect(
        find.descendant(
          of: appearance,
          matching: find.byType(CustomScrollView),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: appearance,
          matching: find.byType(SliverDisclosureReveal, skipOffstage: false),
          skipOffstage: false,
        ),
        findsOneWidget,
      );

      final moreLabel = app.t(L10nKey.settingsAppearanceMoreOptions);
      await tester.scrollUntilVisible(
        find.text(moreLabel),
        260,
        scrollable: find
            .descendant(of: appearance, matching: find.byType(Scrollable))
            .first,
      );
      await tester.tap(find.text(moreLabel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.byType(Opacity), findsNothing);
      await tester.pumpAndSettle();
      expect(
        find.text(app.t(L10nKey.settingsPrefsDisplayHeading)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await app.dispose();
    },
  );

  testWidgets('hover and press states never rebuild the parent', (
    tester,
  ) async {
    var parentBuilds = 0;
    await pumpThemed(
      tester,
      Center(
        child: Builder(
          builder: (_) {
            parentBuilds++;
            return EngravedButton(label: 'Send', onPressed: () {});
          },
        ),
      ),
      withOverlay: false,
    );
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    final center = tester.getCenter(find.byType(EngravedButton));
    await gesture.moveTo(center);
    await tester.pump();
    await gesture.down(center);
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(parentBuilds, 1);
  });

  testWidgets(
    'DisclosureReveal and SliverDisclosureReveal emit zero OpacityLayer saveLayers mid-flight',
    (tester) async {
      var open = false;
      late StateSetter setHost;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setHost = setState;
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: DisclosureReveal(
                    open: open,
                    child: const SizedBox(height: 120),
                  ),
                ),
                SliverDisclosureReveal(
                  open: open,
                  sliver: SliverList.builder(
                    itemCount: 4,
                    itemBuilder: (_, i) =>
                        SizedBox(height: 48, child: Text('row $i')),
                  ),
                ),
              ],
            );
          },
        ),
        withOverlay: false,
      );
      setHost(() => open = true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(tester.layers.whereType<OpacityLayer>(), isEmpty);
      expect(tester.layers.whereType<ShaderMaskLayer>(), isEmpty);
      await tester.pumpAndSettle();
      expect(find.text('row 0'), findsOneWidget);
    },
  );

  group('LabelControlLayout and PopoverPlacement bounds', () {
    Future<bool> stacked(
      WidgetTester tester, {
      required double controlWidth,
      double textScale = 1,
    }) async {
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 358,
            child: LabelControlLayout(
              label: const Text('Enabled'),
              control: SizedBox(width: controlWidth, height: 28),
            ),
          ),
        ),
        textScale: textScale,
        withOverlay: false,
      );
      return tester
          .renderObject<RenderLabelControlLayout>(
            find.byType(LabelControlLayout),
          )
          .isStacked;
    }

    testWidgets('a switch stays beside its label on a phone, even at 200%', (
      tester,
    ) async {
      expect(await stacked(tester, controlWidth: 48), isFalse);
      expect(await stacked(tester, controlWidth: 48, textScale: 2), isFalse);
    });

    testWidgets('a control too wide to fit drops below its label', (
      tester,
    ) async {
      expect(await stacked(tester, controlWidth: 300), isTrue);
    });

    testWidgets('a popover is never wider than the window', (tester) async {
      late double width;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(300, 600)),
          child: Builder(
            builder: (context) {
              width = PopoverPlacement.popoverWidthFor(context, 392);
              return const SizedBox();
            },
          ),
        ),
      );
      expect(width, 300 - 2 * PopoverPlacement.margin);
    });

    testWidgets('popoverWidthFor scales with textScaledWidth up to 1.6x', (
      tester,
    ) async {
      late double desktop100;
      late double desktop200;
      late double phone200;
      await tester.pumpWidget(
        Column(
          children: [
            MediaQuery(
              data: const MediaQueryData(size: Size(1280, 800)),
              child: Builder(
                builder: (context) {
                  desktop100 = PopoverPlacement.popoverWidthFor(context, 360);
                  return const SizedBox();
                },
              ),
            ),
            MediaQuery(
              data: const MediaQueryData(
                size: Size(1280, 800),
                textScaler: TextScaler.linear(2.0),
              ),
              child: Builder(
                builder: (context) {
                  desktop200 = PopoverPlacement.popoverWidthFor(context, 360);
                  return const SizedBox();
                },
              ),
            ),
            MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 740),
                textScaler: TextScaler.linear(2.0),
              ),
              child: Builder(
                builder: (context) {
                  phone200 = PopoverPlacement.popoverWidthFor(context, 360);
                  return const SizedBox();
                },
              ),
            ),
          ],
        ),
      );
      expect(desktop100, 360);
      expect(desktop200, 360 * kMaxTextScaledWidthFactor);
      expect(phone200, 360 - 2 * PopoverPlacement.margin);
    });
  });

  group('WCAG 2.2 control contrast and dual-color focus rings', () {
    bool hasDualRing(List<BoxShadow>? shadows, BistreThemeData theme) {
      if (shadows == null || shadows.length < 2) return false;
      final outer = shadows[shadows.length - 2];
      final inner = shadows[shadows.length - 1];
      return outer.color == theme.accentBrass &&
          outer.spreadRadius == kDualFocusInnerWidth + kDualFocusOuterWidth &&
          inner.color == dualFocusHaloColor(theme) &&
          inner.spreadRadius == kDualFocusInnerWidth;
    }

    Widget tabHost(Widget child) => Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
        child: FocusScope(
          autofocus: true,
          child: FocusTraversalGroup(child: Center(child: child)),
        ),
      ),
    );

    BoxDecoration firstBox(WidgetTester t, Finder of) =>
        t
                .widget<DecoratedBox>(
                  find
                      .descendant(of: of, matching: find.byType(DecoratedBox))
                      .first,
                )
                .decoration
            as BoxDecoration;

    testWidgets(
      'EngravedButton primary and BistreSwitch render opaque states, OFF thumb, and keyboard-only dual rings',
      (tester) async {
        final theme = BistreThemeData.resolve(isDark: true);
        await pumpThemed(
          tester,
          tabHost(
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                EngravedButton(label: 'Save', primary: true, onPressed: () {}),
                const SizedBox(width: 12),
                BistreSwitch(
                  key: const ValueKey<String>('sw_off'),
                  value: false,
                  semanticsLabel: 'Off',
                  onChanged: (_) {},
                ),
                const SizedBox(width: 12),
                BistreSwitch(
                  key: const ValueKey<String>('sw_on'),
                  value: true,
                  semanticsLabel: 'On',
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
          theme: theme,
          settle: true,
        );

        final btn = find.byType(EngravedButton);
        final g = await tester.startGesture(tester.getCenter(btn));
        await tester.pumpAndSettle();
        final pressed = firstBox(tester, btn);
        expect(pressed.color!.a, 1.0);
        expect(pressed.color, isNot(theme.accentWax));
        expect(
          tester.widget<Text>(find.text('Save')).style!.color,
          theme.onAccentWax,
        );
        expect(
          contrastOf(theme.onAccentWax, pressed.color!),
          greaterThanOrEqualTo(4.5),
        );
        await g.up();
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, btn).boxShadow, theme), isFalse);

        final offThumb = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: find.byKey(const ValueKey<String>('sw_off')),
                matching: find.byType(DecoratedBox),
              ),
            )
            .map((b) => b.decoration as BoxDecoration)
            .firstWhere((d) => d.shape == BoxShape.circle);
        expect(offThumb.color, theme.inkMuted);

        final swOn = find.byKey(const ValueKey<String>('sw_on'));
        await tester.tap(swOn);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, swOn).boxShadow, theme), isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, btn).boxShadow, theme), isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, swOn).boxShadow, theme), isTrue);
      },
    );

    testWidgets(
      'ContextMenuRegion and BistreDropdown show 2px accentBrass border only on keyboard focus',
      (tester) async {
        final theme = BistreThemeData.resolve(isDark: false);
        await pumpThemed(
          tester,
          Center(
            child: ContextMenuRegion(
              entries: [
                ContextMenuEntry(
                  label: 'Copy',
                  icon: BistreUiIcon.copy,
                  onSelected: () {},
                ),
                ContextMenuEntry(
                  label: 'Delete',
                  icon: BistreUiIcon.trash,
                  onSelected: () {},
                ),
              ],
              child: const SizedBox(width: 120, height: 48),
            ),
          ),
          theme: theme,
          settle: true,
        );

        await secondaryClickCenter(tester, find.byType(ContextMenuRegion));
        await tester.pumpAndSettle();
        final copyRow = find.ancestor(
          of: find.text('Copy'),
          matching: find.byType(EaseDecoration),
        );
        expect((firstBox(tester, copyRow).border! as Border).top.color.a, 0.0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final copyBox = firstBox(tester, copyRow);
        expect((copyBox.border! as Border).top.color, theme.accentBrass);
        expect((copyBox.border! as Border).top.width, 2.0);
        expect(copyBox.color, theme.hoverTint);

        await tester.pumpWidget(const SizedBox.shrink());
        await pumpThemed(
          tester,
          Center(
            child: BistreDropdown<String>(
              selected: 'a',
              onSelected: (_) {},
              options: const [
                BistreDropdownOption(value: 'a', label: 'Alpha'),
                BistreDropdownOption(value: 'b', label: 'Beta'),
              ],
            ),
          ),
          theme: theme,
          settle: true,
        );
        await tester.tap(find.byType(BistreDropdown<String>));
        await tester.pumpAndSettle();
        BoxDecoration optBox(String label) =>
            tester
                    .widget<DecoratedBox>(
                      find
                          .ancestor(
                            of: find.text(label).last,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect((optBox('Alpha').border! as Border).top.color.a, 0.0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final beta = optBox('Beta');
        expect((beta.border! as Border).top.color, theme.accentBrass);
        expect((beta.border! as Border).top.width, 2.0);
        expect(beta.color, theme.hoverTint);
      },
    );
  });

  group('automatic syntax theme preset matching', () {
    test(
      'UiDisplayPrefs defaults to automatic and migrates legacy defaults',
      () {
        const fresh = UiDisplayPrefs();
        expect(
          (fresh.codeSyntaxThemeLight, fresh.codeSyntaxThemeDark),
          ('', ''),
        );

        final emptyJson = UiDisplayPrefs.fromJson(const <String, Object?>{});
        expect(
          (emptyJson.codeSyntaxThemeLight, emptyJson.codeSyntaxThemeDark),
          ('', ''),
        );

        final legacyUnmodified = UiDisplayPrefs.fromJson(
          const <String, Object?>{
            'codeSyntaxThemeLight': 'sepia_warm',
            'codeSyntaxThemeDark': 'espresso_amber',
            'showUserTimestamp': true,
          },
        );
        expect(
          (
            legacyUnmodified.codeSyntaxThemeLight,
            legacyUnmodified.codeSyntaxThemeDark,
            legacyUnmodified.showUserTimestamp,
          ),
          ('', '', true),
        );

        final legacyCustom = UiDisplayPrefs.fromJson(const <String, Object?>{
          'codeSyntaxThemeLight': 'github_light',
          'codeSyntaxThemeDark': 'espresso_amber',
        });
        expect(
          (legacyCustom.codeSyntaxThemeLight, legacyCustom.codeSyntaxThemeDark),
          ('github_light', 'espresso_amber'),
        );

        const explicitWarm = UiDisplayPrefs(
          codeSyntaxThemeLight: 'sepia_warm',
          codeSyntaxThemeDark: 'espresso_amber',
        );
        final roundTrip = UiDisplayPrefs.fromJson(explicitWarm.toJson());
        expect(
          (roundTrip.codeSyntaxThemeLight, roundTrip.codeSyntaxThemeDark),
          ('sepia_warm', 'espresso_amber'),
        );
      },
    );

    test(
      'cool and warm presets resolve harmonized code surfaces and palettes',
      () {
        const cases = <(String, bool, String, int)>[
          ('dark_slate', true, 'slate_dark', 0xFF151619),
          ('night_blue', true, 'slate_dark', 0xFF151820),
          ('clean_paper', false, 'github_light', 0xFFECECEA),
          ('blue_cream', false, 'github_light', 0xFFE4E3D9),
          ('day', false, '', 0xFFEBE4D8),
          ('night', true, '', 0xFF201914),
          ('pure_black', true, '', 0xFF11100F),
        ];
        for (final (id, isDark, expectedSyntax, expectedSurface) in cases) {
          final resolved = BistreThemeData.resolve(isDark: isDark, themeId: id);
          expect(
            (
              resolved.effectiveSyntaxThemeId,
              resolved.codeCardSurface.toARGB32(),
            ),
            (expectedSyntax, expectedSurface),
          );
        }

        final explicit = BistreThemeData.resolve(
          isDark: true,
          themeId: 'dark_slate',
          syntaxThemeId: 'espresso_amber',
        );
        expect(
          (explicit.effectiveSyntaxThemeId, explicit.codeCardSurface),
          ('espresso_amber', BistreSyntaxPalette.espressoAmber.background),
        );
      },
    );

    test('highlightCodeSpans resolves empty override to preset palette on codeCardSurface', () {
      final nightBlue = BistreThemeData.resolve(
        isDark: true,
        themeId: 'night_blue',
      );
      final autoSpan = highlightCodeSpans(
        'fn main() {}',
        nightBlue,
        syntaxThemeIdOverride: '',
        cacheResult: false,
      );
      final expectedAuto = BistreSyntaxPalette.slateDark.resolvedOn(
        nightBlue.codeCardSurface,
      );
      expect(autoSpan.style?.color, expectedAuto.base);

      final explicitSpan = highlightCodeSpans(
        'fn main() {}',
        nightBlue,
        syntaxThemeIdOverride: 'espresso_amber',
        cacheResult: false,
      );
      final expectedExplicit = BistreSyntaxPalette.espressoAmber.resolvedOn(
        BistreSyntaxPalette.espressoAmber.background,
      );
      expect(explicitSpan.style?.color, expectedExplicit.base);
    });
  });

  group('BistreLiveStatus', () {
    testWidgets(
      'coalesces debounced updates, deduplicates, and cancels bounce',
      (tester) async {
        final sem = tester.ensureSemantics();
        try {
          Future<void> pumpStatus(String msg, {Duration? debounce}) =>
              pumpThemed(
                tester,
                BistreLiveStatus.text(
                  msg,
                  debounce: debounce ?? BistreLiveStatus.defaultDebounce,
                ),
                withOverlay: false,
              );
          final finder = find.byType(BistreLiveStatus);
          await pumpStatus('1 match');
          expect(
            tester
                .getSemantics(finder)
                .getSemanticsData()
                .flagsCollection
                .isLiveRegion,
            isTrue,
          );
          expect(tester.getSemantics(finder).label, '1 match');

          // Rapid updates coalesce; only final value commits after 300ms.
          await pumpStatus('2 matches');
          await tester.pump(const Duration(milliseconds: 150));
          expect(tester.getSemantics(finder).label, '1 match');
          await pumpStatus('3 matches');
          await tester.pump(const Duration(milliseconds: 200));
          expect(tester.getSemantics(finder).label, '1 match');
          await tester.pump(const Duration(milliseconds: 110));
          expect(tester.getSemantics(finder).label, '3 matches');

          // Identical announcement is a no-op; bounce-back cancels pending timer.
          await pumpStatus('3 matches');
          await pumpStatus('4 matches');
          await tester.pump(const Duration(milliseconds: 100));
          await pumpStatus('3 matches');
          await tester.pump(BistreLiveStatus.defaultDebounce);
          expect(tester.getSemantics(finder).label, '3 matches');
        } finally {
          sem.dispose();
        }
      },
    );

    testWidgets(
      'emits zero-debounce immediately and disposes pending timer cleanly',
      (tester) async {
        final sem = tester.ensureSemantics();
        try {
          Future<void> pumpStatus(String msg, Duration debounce) => pumpThemed(
            tester,
            BistreLiveStatus.text(msg, debounce: debounce),
            withOverlay: false,
          );
          final finder = find.byType(BistreLiveStatus);
          await pumpStatus('', Duration.zero);
          expect(
            tester
                .getSemantics(finder)
                .getSemanticsData()
                .flagsCollection
                .isLiveRegion,
            isTrue,
          );
          expect(tester.getSemantics(finder).label, isEmpty);

          // Zero-debounce updates commit immediately on the same frame.
          await pumpStatus('Copied', Duration.zero);
          expect(tester.getSemantics(finder).label, 'Copied');

          // Transitioning from debounced to immediate preempts pending timer.
          await pumpStatus('Listening', BistreLiveStatus.defaultDebounce);
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.getSemantics(finder).label, 'Copied');
          await pumpStatus('Mic unavailable', Duration.zero);
          expect(tester.getSemantics(finder).label, 'Mic unavailable');

          // Unmounting with an active debounce timer leaves no pending timers.
          await pumpStatus('Reconnecting', BistreLiveStatus.defaultDebounce);
          await pumpThemed(tester, const SizedBox.shrink(), withOverlay: false);
          await tester.pump(BistreLiveStatus.defaultDebounce);
          expect(tester.takeException(), isNull);
        } finally {
          sem.dispose();
        }
      },
    );
  });
}
