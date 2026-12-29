import 'dart:io';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/bistre_smooth_wheel_scroll.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _harness({
  required Widget child,
  BistreThemeData theme = BistreThemeData.warmSepia,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
  Size size = const Size(900, 700),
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
        initialEntries: <OverlayEntry>[
          OverlayEntry(
            builder: (context) => ColoredBox(
              color: theme.bgCanvas,
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: SizedBox(width: size.width, child: child),
              ),
            ),
          ),
        ],
      ),
    ),
  ),
);

void main() {
  group('Theme OKLCH, APCA/WCAG contrast, anti-halation, and red guard', () {
    test('all built-in presets meet WCAG, APCA, and anti-halation bounds', () {
      for (final preset in BistreThemePreset.presets) {
        for (final hc in const <bool>[false, true]) {
          final t = BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: hc,
          );
          final surfaces = <Color>[t.bgCanvas, t.bgSurface, t.bgElevated];
          for (final bg in surfaces) {
            final primaryRatio = BistreAccentOption.contrastRatio(
              t.inkPrimary,
              bg,
            );
            final secondaryRatio = BistreAccentOption.contrastRatio(
              t.inkSecondary,
              bg,
            );
            final mutedRatio = BistreAccentOption.contrastRatio(t.inkMuted, bg);
            expect(
              primaryRatio,
              greaterThanOrEqualTo(7.0),
              reason: '${preset.id} (hc=$hc) inkPrimary on $bg',
            );
            expect(
              secondaryRatio,
              greaterThanOrEqualTo(hc ? 7.0 : 4.5),
              reason: '${preset.id} (hc=$hc) inkSecondary on $bg',
            );
            expect(
              mutedRatio,
              greaterThanOrEqualTo(4.5),
              reason: '${preset.id} (hc=$hc) inkMuted on $bg',
            );
          }
          expect(
            BistreAccentOption.apcaAbsLc(t.inkPrimary, t.bgCanvas),
            greaterThanOrEqualTo(75.0),
            reason: '${preset.id} APCA |Lc| primary',
          );
          expect(
            BistreAccentOption.apcaAbsLc(t.inkSecondary, t.bgCanvas),
            greaterThanOrEqualTo(60.0),
            reason: '${preset.id} APCA |Lc| secondary',
          );
          if (t.isDark) {
            final inkL = BistreHsv.oklchFromColor(t.inkPrimary).l;
            final bgL = BistreHsv.oklchFromColor(t.bgCanvas).l;
            expect(
              inkL,
              lessThanOrEqualTo(0.93),
              reason: '${preset.id} dark ink must stay anti-halation off-white',
            );
            expect(
              bgL,
              lessThanOrEqualTo(0.25),
              reason: '${preset.id} dark canvas lightness',
            );
          }
          for (final nonErr in <Color>[
            t.accentWax,
            t.accentBrass,
            t.statusOk,
            t.statusWarn,
          ]) {
            final oklch = BistreHsv.oklchFromColor(nonErr);
            final inRedBand =
                oklch.c > 0.14 && (oklch.h >= 12.0 && oklch.h <= 34.0);
            expect(
              inRedBand,
              isFalse,
              reason: '${preset.id} non-error token $nonErr entered red band',
            );
          }
        }
      }
    });

    test('OKLCH round-trips accurately across accent presets', () {
      for (final opt in BistreAccentOption.presets) {
        for (final color in <Color>[
          opt.dayPrimary,
          opt.dayBrass,
          opt.nightPrimary,
          opt.nightBrass,
        ]) {
          final rt = BistreHsv.oklchToColor(BistreHsv.oklchFromColor(color));
          expect(
            (rt.toARGB32() & 0xFF) - (color.toARGB32() & 0xFF),
            inInclusiveRange(-2, 2),
          );
        }
      }
    });
  });

  group('Sibling control vertical centering and uniform column widths', () {
    testWidgets(
      'BistreActionRow centers leading, label, and trailing <= 1.5dp',
      (tester) async {
        await tester.pumpWidget(
          _harness(
            child: BistreActionRow(
              builder: (context, hovered, focused) => Row(
                children: <Widget>[
                  BistreUiIcon.settings.glyph(
                    16,
                    BistreTheme.of(context).inkPrimary,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: InkText.compact('Workspace Preferences'),
                  ),
                  const SizedBox(
                    key: Key('row_trailing'),
                    width: 18,
                    height: 18,
                  ),
                ],
              ),
            ),
          ),
        );
        final labelRect = tester.getRect(find.text('Workspace Preferences'));
        final trailingRect = tester.getRect(
          find.byKey(const Key('row_trailing')),
        );
        expect(
          (labelRect.center.dy - trailingRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
      },
    );

    testWidgets(
      'BistreSettingRow aligns trailing controls and uniform dropdown widths',
      (tester) async {
        var switched = true;
        var seg = 'a';
        var dd1 = 'opt_1';
        var dd2 = 'opt_2';
        await tester.pumpWidget(
          _harness(
            child: StatefulBuilder(
              builder: (context, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  BistreSettingRow(
                    label: 'Auto Save',
                    trailing: BistreSwitch(
                      key: const Key('align_switch'),
                      value: switched,
                      onChanged: (v) => setState(() => switched = v),
                      semanticsLabel: 'Auto Save',
                    ),
                  ),
                  BistreSettingRow(
                    label: 'Density',
                    trailing: BistreSegmentedControl<String>(
                      key: const Key('align_segmented'),
                      selected: seg,
                      onSelected: (v) => setState(() => seg = v),
                      options: const <BistreSegmentedOption<String>>[
                        BistreSegmentedOption(value: 'a', label: 'Compact'),
                        BistreSegmentedOption(value: 'b', label: 'Cozy'),
                      ],
                    ),
                  ),
                  BistreSettingRow(
                    label: 'Primary Model',
                    trailing: SizedBox(
                      width: 210,
                      child: BistreDropdown<String>(
                        key: const Key('align_dd_1'),
                        selected: dd1,
                        expand: true,
                        onSelected: (v) => setState(() => dd1 = v),
                        options: const <BistreDropdownOption<String>>[
                          BistreDropdownOption(value: 'opt_1', label: 'Alpha'),
                          BistreDropdownOption(value: 'opt_2', label: 'Beta'),
                        ],
                      ),
                    ),
                  ),
                  BistreSettingRow(
                    label: 'Fallback Model',
                    trailing: SizedBox(
                      width: 210,
                      child: BistreDropdown<String>(
                        key: const Key('align_dd_2'),
                        selected: dd2,
                        expand: true,
                        onSelected: (v) => setState(() => dd2 = v),
                        options: const <BistreDropdownOption<String>>[
                          BistreDropdownOption(value: 'opt_1', label: 'Alpha'),
                          BistreDropdownOption(
                            value: 'opt_2',
                            label: 'Very Long Model Display Name',
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        for (final pair in <(Finder, Finder)>[
          (find.text('Auto Save'), find.byKey(const Key('align_switch'))),
          (find.text('Density'), find.byKey(const Key('align_segmented'))),
          (find.text('Primary Model'), find.byKey(const Key('align_dd_1'))),
          (find.text('Fallback Model'), find.byKey(const Key('align_dd_2'))),
        ]) {
          final lRect = tester.getRect(pair.$1);
          final cRect = tester.getRect(pair.$2);
          expect(
            (lRect.center.dy - cRect.center.dy).abs(),
            lessThanOrEqualTo(1.5),
          );
        }

        final dd1Rect = tester.getRect(find.byKey(const Key('align_dd_1')));
        final dd2Rect = tester.getRect(find.byKey(const Key('align_dd_2')));
        expect((dd1Rect.width - dd2Rect.width).abs(), lessThanOrEqualTo(0.5));
        expect((dd1Rect.right - dd2Rect.right).abs(), lessThanOrEqualTo(0.5));
      },
    );

    testWidgets(
      'RestAccessibleActions occupies 0dp width when hidden at rest',
      (tester) async {
        await tester.pumpWidget(
          _harness(
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                InkText.compact('Title'),
                RestAccessibleActions(
                  key: Key('rest_actions'),
                  visible: false,
                  reduceMotionOverride: true,
                  child: SizedBox(width: 48, height: 24),
                ),
              ],
            ),
          ),
        );
        expect(
          tester.getSize(find.byKey(const Key('rest_actions'))).width,
          equals(0.0),
        );
      },
    );
  });

  group('Unlimited-item vertical BistreDropdown search and keyboard nav', () {
    testWidgets(
      'supports 500 vertical items, fuzzy search, PageDown/Home/End/Enter/Escape',
      (tester) async {
        final options = <BistreDropdownOption<int>>[
          for (var i = 0; i < 500; i++)
            BistreDropdownOption<int>(
              value: i,
              label: i == 342
                  ? 'Claude Opus 4.5 Archive'
                  : 'Provider Model #${i.toString().padLeft(3, '0')}',
              badge: i == 342 ? '200k' : null,
              searchTerms: i == 342
                  ? const <String>['anthropic']
                  : const <String>[],
            ),
        ];
        var selected = 0;
        await tester.pumpWidget(
          _harness(
            disableAnimations: true,
            child: StatefulBuilder(
              builder: (context, setState) => Padding(
                padding: const EdgeInsets.all(24),
                child: BistreDropdown<int>(
                  key: const Key('large_dd'),
                  selected: selected,
                  autoSearchThreshold: 12,
                  options: options,
                  onSelected: (v) => setState(() => selected = v),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('large_dd')));
        await tester.pumpAndSettle();

        final searchField = find.byType(EditableText);
        expect(searchField, findsOneWidget);
        final listView = tester.widget<ListView>(find.byType(ListView));
        expect(listView.scrollDirection, Axis.vertical);

        await tester.enterText(searchField, 'opus arch');
        await tester.pumpAndSettle();
        expect(find.text('Claude Opus 4.5 Archive'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(selected, equals(342));
        expect(find.byType(EditableText), findsNothing);

        await tester.tap(find.byKey(const Key('large_dd')));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(EditableText), findsNothing);
      },
    );
  });

  group('Pure-core SmoothWheelSpring and disableAnimations 0ms snap', () {
    test('SmoothWheelSpring converges monotonically without overshoot', () {
      var pos = 0.0;
      var vel = 0.0;
      var settled = false;
      for (var i = 0; i < 120 && !settled; i++) {
        final next = SmoothWheelSpring.step(
          position: pos,
          velocity: vel,
          target: 120.0,
          dtSec: 1.0 / 60.0,
        );
        expect(next.position, greaterThanOrEqualTo(pos));
        expect(next.position, lessThanOrEqualTo(120.0));
        pos = next.position;
        vel = next.velocity;
        settled = next.settled;
      }
      expect(pos, closeTo(120.0, 0.5));
      expect(settled, isTrue);
    });

    testWidgets(
      '200% text scale, RTL, and disableAnimations render with zero overflow',
      (tester) async {
        var sw = false;
        var seg = 'one';
        var dd = 'one';
        await tester.pumpWidget(
          _harness(
            direction: TextDirection.rtl,
            textScale: 2.0,
            disableAnimations: true,
            size: const Size(480, 700),
            child: StatefulBuilder(
              builder: (context, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const BistreSettingAnchor(
                    anchorKey: 'rtl_anchor',
                    child: BistreSettingRow(
                      label: 'RTL Anchor',
                      description: 'Secondary caption at 200% scale',
                    ),
                  ),
                  BistreSettingRow(
                    label: 'RTL Switch',
                    trailing: BistreSwitch(
                      value: sw,
                      onChanged: (v) => setState(() => sw = v),
                      semanticsLabel: 'RTL Switch',
                    ),
                  ),
                  BistreSettingRow(
                    label: 'RTL Segmented',
                    trailing: BistreSegmentedControl<String>(
                      selected: seg,
                      onSelected: (v) => setState(() => seg = v),
                      options: const <BistreSegmentedOption<String>>[
                        BistreSegmentedOption(value: 'one', label: 'One'),
                        BistreSegmentedOption(value: 'two', label: 'Two'),
                      ],
                    ),
                  ),
                  BistreSettingRow(
                    label: 'RTL Dropdown',
                    trailing: BistreDropdown<String>(
                      selected: dd,
                      onSelected: (v) => setState(() => dd = v),
                      options: const <BistreDropdownOption<String>>[
                        BistreDropdownOption(value: 'one', label: 'Alpha'),
                        BistreDropdownOption(value: 'two', label: 'Beta'),
                      ],
                    ),
                  ),
                  const BistreFocusRing(
                    focused: true,
                    borderRadius: BistreRadius.control,
                    child: Padding(
                      padding: EdgeInsets.all(6),
                      child: InkText.caption('Focused'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'BistreSegmentedControl expand: true fills allocated track slots without StackFit.loose collapse',
      (tester) async {
        await tester.pumpWidget(
          _harness(
            size: const Size(360, 120),
            child: Center(
              child: SizedBox(
                width: 300,
                child: BistreSegmentedControl<String>(
                  selected: 'act',
                  expand: true,
                  onSelected: (_) {},
                  options: const <BistreSegmentedOption<String>>[
                    BistreSegmentedOption(value: 'act', label: 'Act'),
                    BistreSegmentedOption(value: 'plan', label: 'Plan'),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final track = tester.getRect(
          find.byType(BistreSegmentedControl<String>),
        );
        final tiles = find.descendant(
          of: find.byType(BistreSegmentedControl<String>),
          matching: find.byType(BistreInteractive),
        );
        expect(tiles, findsNWidgets(2));
        final first = tester.getRect(tiles.at(0));
        final second = tester.getRect(tiles.at(1));
        expect(first.width + second.width, closeTo(track.width - 6.0, 4.0));
        expect((second.left - first.right).abs(), lessThanOrEqualTo(2.0));
        expect(first.width, greaterThan(100.0));
        expect(second.width, greaterThan(100.0));
        expect(
          (first.center.dy - second.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Wave 2K production SLOC budget', () {
    test('every owned theme and control file stays <= 450 prod SLOC', () {
      final designRoot = Directory('lib/design');
      final dirs = <Directory>[
        Directory('${designRoot.path}/theme'),
        Directory('${designRoot.path}/controls'),
      ];
      for (final dir in dirs) {
        for (final entity in dir.listSync()) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          if (entity.path.contains('bistre_color_picker')) continue;
          final sloc = entity
              .readAsLinesSync()
              .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('//'))
              .length;
          expect(
            sloc,
            lessThanOrEqualTo(450),
            reason: '${entity.path} has $sloc prod SLOC (> 450)',
          );
        }
      }
    });
  });
}
