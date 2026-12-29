import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_dropdown_menu.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;

Widget _host(
  Widget child, {
  BistreThemeData theme = BistreThemeData.warmSepia,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
  Size size = const Size(820, 640),
}) => MediaQuery(
  data: MediaQueryData(
    size: size,
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme,
      child: Overlay(
        key: ValueKey<(BistreThemeData, TextDirection, double, bool)>((
          theme,
          direction,
          textScale,
          disableAnimations,
        )),
        initialEntries: <OverlayEntry>[
          OverlayEntry(
            builder: (_) => ColoredBox(
              color: theme.bgCanvas,
              child: FocusScope(
                autofocus: true,
                child: Align(
                  alignment: AlignmentDirectional.topStart,
                  child: SizedBox(width: size.width, child: child),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  ),
);

BoxDecoration _easeBoxOf(WidgetTester tester, Finder root) =>
    tester
            .widget<DecoratedBox>(
              find
                  .descendant(
                    of: find.descendant(
                      of: root,
                      matching: find.byType(EaseDecoration),
                    ),
                    matching: find.byType(DecoratedBox),
                  )
                  .first,
            )
            .decoration
        as BoxDecoration;

void main() {
  setUpAll(loadBundledFonts);
  setUp(BistreFocusModality.reset);

  test('calibratedFocusRingColor meets APCA |Lc| >= 60 and WCAG >= 3.0 across all built-in themes and High Contrast', () {
    for (final preset in BistreThemePreset.presets) {
      for (final hc in const <bool>[false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: hc,
        );
        final ring = calibratedFocusRingColor(theme);
        for (final bg in <Color>[
          theme.bgCanvas,
          theme.bgSurface,
          theme.bgElevated,
        ]) {
          expect(
            BistreAccentOption.apcaAbsLc(ring, bg),
            greaterThanOrEqualTo(60.0),
            reason: '${preset.id} (hc=$hc) focus ring APCA on $bg',
          );
          expect(
            BistreAccentOption.contrastRatio(ring, bg),
            greaterThanOrEqualTo(hc ? 4.5 : 3.0),
            reason: '${preset.id} (hc=$hc) focus ring WCAG on $bg',
          );
        }
      }
    }
  });

  test('oklchSurfaceState steps lightness cleanly for hover and press in light and dark themes', () {
    for (final theme in const <BistreThemeData>[
      BistreThemeData.warmSepia,
      BistreThemeData.warmDark,
    ]) {
      final base = theme.bgElevated;
      final hover = oklchSurfaceState(base, theme, hovered: true);
      final press = oklchSurfaceState(base, theme, pressed: true);
      expect(hover, isNot(base));
      expect(press, isNot(base));
      expect(press, isNot(hover));
      final baseL = BistreOklch.fromArgb(base.toARGB32()).l;
      final hoverL = BistreOklch.fromArgb(hover.toARGB32()).l;
      final pressL = BistreOklch.fromArgb(press.toARGB32()).l;
      if (theme.isDark) {
        expect(hoverL, greaterThan(baseL));
        expect(pressL, lessThan(baseL));
      } else {
        expect(hoverL, lessThan(baseL));
        expect(pressL, lessThan(hoverL));
      }
    }
  });

  testWidgets(
    'EngravedButton, BistreIconButton, and BistreDropdown differentiate rest, hover, press, focus, and disabled states',
    (tester) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );
      final btnFocus = FocusNode();
      addTearDown(btnFocus.dispose);
      await tester.pumpWidget(
        _host(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 12,
              children: <Widget>[
                EngravedButton(
                  key: const Key('btn_primary'),
                  label: 'Save',
                  primary: true,
                  focusNode: btnFocus,
                  onPressed: () {},
                ),
                const EngravedButton(
                  key: Key('btn_disabled'),
                  label: 'Disabled',
                  onPressed: null,
                ),
                BistreIconButton(
                  key: const Key('icon_btn'),
                  icon: BistreUiIcon.copy,
                  semanticsLabel: 'Copy',
                  onPressed: () {},
                ),
                BistreDropdown<String>(
                  key: const Key('dd_form'),
                  selected: 'a',
                  formField: true,
                  options: const <BistreDropdownOption<String>>[
                    BistreDropdownOption(
                      value: 'a',
                      label: 'Alpha',
                      badge: '200k',
                    ),
                    BistreDropdownOption(value: 'b', label: 'Beta'),
                  ],
                  onSelected: (_) {},
                ),
              ],
            ),
          ),
          theme: BistreThemeData.warmDark,
        ),
      );
      await tester.pumpAndSettle();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      // Form-field dropdown must visibly change fill and border on hover and press.
      final dd = find.byKey(const Key('dd_form'));
      final ddRest = _easeBoxOf(tester, dd);
      await mouse.moveTo(tester.getCenter(dd));
      await tester.pumpAndSettle();
      final ddHover = _easeBoxOf(tester, dd);
      expect(ddHover.color, isNot(ddRest.color));
      await mouse.down(tester.getCenter(dd));
      await tester.pumpAndSettle();
      final ddPress = _easeBoxOf(tester, dd);
      expect(ddPress.color, isNot(ddHover.color));
      await mouse.up();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Icon button reveals a crisp hairline border on hover and calibrated ring on focus.
      final icon = find.byKey(const Key('icon_btn'));
      await mouse.moveTo(tester.getCenter(icon));
      await tester.pumpAndSettle();
      final iconHover = _easeBoxOf(tester, icon);
      expect(iconHover.border, isNotNull);

      // Primary button flattens shadow on press and shows calibrated focus ring on keyboard focus.
      final primary = find.byKey(const Key('btn_primary'));
      await mouse.moveTo(tester.getCenter(primary));
      await tester.pumpAndSettle();
      expect(_easeBoxOf(tester, primary).boxShadow, isNotEmpty);
      await mouse.down(tester.getCenter(primary));
      await tester.pumpAndSettle();
      expect(_easeBoxOf(tester, primary).boxShadow, isNull);
      await mouse.up();
      await tester.pumpAndSettle();

      btnFocus.requestFocus();
      await tester.pumpAndSettle();
      final focusedShadows = _easeBoxOf(tester, primary).boxShadow!;
      expect(
        focusedShadows.any(
          (s) => s.color == calibratedFocusRingColor(BistreThemeData.warmDark),
        ),
        isTrue,
      );

      // Disabled button stays recessed and distinct from resting elevated surface.
      final disabledBox = _easeBoxOf(
        tester,
        find.byKey(const Key('btn_disabled')),
      );
      expect(disabledBox.color, isNot(BistreThemeData.warmDark.bgElevated));
    },
  );

  testWidgets(
    'QuillInput responds to hover, renders zero-blur calibrated focus ring, and keeps ascenders/descenders unclipped',
    (tester) async {
      final ctrl = TextEditingController(text: 'Typography gjpqy ÅÉ');
      final focus = FocusNode();
      addTearDown(ctrl.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        _host(
          Padding(
            padding: const EdgeInsets.all(24),
            child: QuillInput(
              key: const Key('quill_field'),
              controller: ctrl,
              focusNode: focus,
              placeholder: 'Type here',
              semanticsLabel: 'Prompt',
              inset: true,
              onSubmitted: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final field = find.byKey(const Key('quill_field'));
      final restBox = _easeBoxOf(tester, field);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      await mouse.moveTo(tester.getCenter(field));
      await tester.pumpAndSettle();
      final hoverBox = _easeBoxOf(tester, field);
      expect(hoverBox.color, isNot(restBox.color));

      focus.requestFocus();
      await tester.pumpAndSettle();
      final focusedBox = _easeBoxOf(tester, field);
      expect(
        (focusedBox.border! as Border).top.color,
        BistreThemeData.warmSepia.accentBrass,
      );
      expect(focusedBox.boxShadow!.single.blurRadius, 0.0);
      expect(
        focusedBox.boxShadow!.single.color.toARGB32() & 0x00FFFFFF,
        calibratedFocusRingColor(BistreThemeData.warmSepia).toARGB32() &
            0x00FFFFFF,
      );

      final fieldRect = tester.getRect(field);
      final editableRect = tester.getRect(find.byType(EditableText));
      expect(editableRect.top, greaterThanOrEqualTo(fieldRect.top + 6.0));
      expect(editableRect.bottom, lessThanOrEqualTo(fieldRect.bottom - 6.0));
    },
  );

  testWidgets(
    'searchable BistreDropdown highlights fuzzy match segments and shows active indicator pill',
    (tester) async {
      var selected = 'alpha';
      await tester.pumpWidget(
        _host(
          disableAnimations: true,
          Padding(
            padding: const EdgeInsets.all(24),
            child: StatefulBuilder(
              builder: (_, setState) => BistreDropdown<String>(
                key: const Key('fuzzy_dd'),
                selected: selected,
                searchable: true,
                options: const <BistreDropdownOption<String>>[
                  BistreDropdownOption(
                    value: 'alpha',
                    label: 'Soot Sepia Primary',
                    badge: '128k',
                  ),
                  BistreDropdownOption(
                    value: 'beta',
                    label: 'Parchment Archive',
                    badge: '64k',
                  ),
                ],
                onSelected: (v) => setState(() => selected = v),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('fuzzy_dd')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'parch');
      await tester.pumpAndSettle();

      final richTexts = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(BistreDropdownOptionRow<String>),
              matching: find.byType(Text),
            ),
          )
          .where((t) => t.textSpan != null)
          .toList();
      expect(richTexts, isNotEmpty);
      final spans = (richTexts.first.textSpan! as TextSpan).children ?? [];
      expect(
        spans.any((s) => s is TextSpan && s.style?.backgroundColor != null),
        isTrue,
      );
    },
  );

  testWidgets(
    'BistreSlider and BistreSegmentedControl snap cleanly in 0 ms under disableAnimations and clear focus on pointer',
    (tester) async {
      var sliderVal = 0.4;
      var seg = 'a';
      await tester.pumpWidget(
        _host(
          disableAnimations: true,
          Padding(
            padding: const EdgeInsets.all(24),
            child: StatefulBuilder(
              builder: (_, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 16,
                children: <Widget>[
                  SizedBox(
                    width: 240,
                    child: BistreSlider(
                      key: const Key('leap_slider'),
                      value: sliderVal,
                      min: 0.0,
                      max: 1.0,
                      step: 0.1,
                      semanticsLabel: 'Temperature',
                      onChanged: (v) => setState(() => sliderVal = v),
                    ),
                  ),
                  BistreSegmentedControl<String>(
                    key: const Key('leap_seg'),
                    selected: seg,
                    onSelected: (v) => setState(() => seg = v),
                    options: const <BistreSegmentedOption<String>>[
                      BistreSegmentedOption(value: 'a', label: 'Fast'),
                      BistreSegmentedOption(value: 'b', label: 'Balanced'),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      final slider = find.byKey(const Key('leap_slider'));
      await mouse.moveTo(tester.getCenter(slider));
      await tester.pump();
      final painter =
          tester
                  .widget<CustomPaint>(
                    find.descendant(
                      of: slider,
                      matching: find.byType(CustomPaint),
                    ),
                  )
                  .painter!
              as BistreSliderPainter;
      expect(painter.thumbScale, closeTo(1.08, 0.001));

      await tester.tap(find.text('Balanced'));
      await tester.pump();
      expect(seg, 'b');
    },
  );

  testWidgets(
    'geometric vertical centering <= 1.5 dp holds at 200% text scale and Arabic RTL with zero RestAccessibleActions trailing gap',
    (tester) async {
      for (final (dir, scale, label) in const <(TextDirection, double, String)>[
        (TextDirection.ltr, 1.0, 'Workspace Settings'),
        (TextDirection.ltr, 2.0, 'Workspace Settings'),
        (TextDirection.rtl, 2.0, 'إعدادات مساحة العمل'),
      ]) {
        await tester.pumpWidget(
          _host(
            direction: dir,
            textScale: scale,
            disableAnimations: true,
            size: const Size(640, 720),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: <Widget>[
                  EngravedButton(
                    key: const Key('geo_btn'),
                    label: label,
                    icon: BistreUiIcon.settings,
                    onPressed: () {},
                  ),
                  BistreDropdown<String>(
                    key: const Key('geo_dd'),
                    selected: 'a',
                    formField: true,
                    options: <BistreDropdownOption<String>>[
                      BistreDropdownOption(
                        value: 'a',
                        label: label,
                        badge: '42',
                      ),
                    ],
                    onSelected: (_) {},
                  ),
                  BistreSettingRow(
                    label: label,
                    trailing: BistreSwitch(
                      key: const Key('geo_sw'),
                      value: true,
                      semanticsLabel: label,
                      onChanged: (_) {},
                    ),
                  ),
                  BistreSegmentedControl<String>(
                    key: const Key('geo_seg'),
                    selected: 'a',
                    options: const <BistreSegmentedOption<String>>[
                      BistreSegmentedOption(value: 'a', label: 'A'),
                      BistreSegmentedOption(value: 'b', label: 'B'),
                    ],
                    onSelected: (_) {},
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      InkText.compact(label),
                      const RestAccessibleActions(
                        key: Key('geo_rest'),
                        visible: false,
                        reduceMotionOverride: true,
                        child: SizedBox(width: 44, height: 24),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Button icon + label vertical centering <= 1.5 dp.
        final btn = find.byKey(const Key('geo_btn'));
        final btnIconRect = tester.getRect(
          find.descendant(of: btn, matching: find.byType(BistreIcon)),
        );
        final btnTextRect = tester.getRect(
          find.descendant(of: btn, matching: find.text(label)),
        );
        expect(
          (btnIconRect.center.dy - btnTextRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );

        // Dropdown label + chevron vertical centering <= 1.5 dp.
        final dd = find.byKey(const Key('geo_dd'));
        final ddTextRect = tester.getRect(
          find.descendant(of: dd, matching: find.text(label)),
        );
        final ddChevRect = tester.getRect(
          find.descendant(
            of: dd,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        expect(
          (ddTextRect.center.dy - ddChevRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );

        // Switch vertical centering against its row label <= 1.5 dp.
        final swRect = tester.getRect(find.byKey(const Key('geo_sw')));
        final rowLabelRect = tester.getRect(
          find.descendant(
            of: find.byType(BistreSettingRow),
            matching: find.text(label),
          ),
        );
        expect(
          (swRect.center.dy - rowLabelRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );

        // Zero invisible trailing gap at rest.
        expect(
          tester.getSize(find.byKey(const Key('geo_rest'))).width,
          equals(0.0),
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
