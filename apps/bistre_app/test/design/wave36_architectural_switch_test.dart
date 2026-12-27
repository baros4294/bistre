import 'dart:ui' show Tristate;

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

ArchitecturalSwitchPainter _painterOf(WidgetTester tester, Finder sw) =>
    tester
            .widget<CustomPaint>(
              find.descendant(of: sw, matching: find.byType(CustomPaint)),
            )
            .painter!
        as ArchitecturalSwitchPainter;

Widget _host(
  Widget child, {
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(
    size: const Size(800, 600),
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme ?? BistreThemeData.resolve(isDark: false),
      child: Shortcuts(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
        },
        child: Actions(
          actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
          child: FocusTraversalGroup(
            policy: ReadingOrderTraversalPolicy(),
            child: FocusScope(autofocus: true, child: Center(child: child)),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUp(BistreFocusModality.reset);

  testWidgets(
    'BistreSwitch toggles via tap, Space, and Enter with spring glide',
    (tester) async {
      var value = false;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) => _host(
            BistreSwitch(
              value: value,
              semanticsLabel: 'Auto compact',
              onChanged: (next) => setState(() => value = next),
            ),
          ),
        ),
      );
      final sw = find.byType(BistreSwitch);
      final expander = tester.widget<TapTargetExpander>(
        find.descendant(of: sw, matching: find.byType(TapTargetExpander)),
      );
      expect(_painterOf(tester, sw).progress, 0.0);
      expect(expander.minSize, greaterThanOrEqualTo(44.0));

      // Tap inside the expanded 44x44 hit target (outside the 24px visual track).
      await tester.tapAt(tester.getCenter(sw) + const Offset(0, 18));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(_painterOf(tester, sw).progress, inExclusiveRange(0.0, 1.0));
      await tester.pumpAndSettle();
      expect(value, isTrue);
      expect(_painterOf(tester, sw).progress, 1.0);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(value, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(value, isTrue);
    },
  );

  testWidgets(
    'BistreSwitch disabled state blocks tap/keyboard and reports semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        var changes = 0;
        await tester.pumpWidget(
          _host(
            BistreSwitch(
              value: true,
              enabled: false,
              semanticsLabel: 'Locked switch',
              onChanged: (_) => changes++,
            ),
          ),
        );
        final sw = find.byType(BistreSwitch);
        await tester.tap(sw);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(changes, 0);
        final sem = tester.getSemantics(find.bySemanticsLabel('Locked switch'));
        expect(sem.flagsCollection.isToggled, Tristate.isTrue);
        expect(sem.flagsCollection.isEnabled, Tristate.isFalse);
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('BistreSwitch mirrors thumb geometry symmetrically in RTL', (
    tester,
  ) async {
    const track = Size(
      BistreSwitchMetrics.trackWidth,
      BistreSwitchMetrics.trackHeight,
    );
    await tester.pumpWidget(
      _host(
        BistreSwitch(
          value: false,
          semanticsLabel: 'RTL toggle',
          onChanged: (_) {},
        ),
        direction: TextDirection.rtl,
      ),
    );
    final offRtl = _painterOf(tester, find.byType(BistreSwitch));
    final offRect = offRtl.computeThumbRect(track);
    expect(offRtl.isRtl, isTrue);
    expect(
      offRect.right,
      closeTo(track.width - BistreSwitchMetrics.thumbInset, 0.01),
    );
    expect(offRect.center.dy, closeTo(track.height / 2.0, 0.01));

    await tester.pumpWidget(
      _host(
        BistreSwitch(
          value: true,
          semanticsLabel: 'RTL toggle',
          onChanged: (_) {},
        ),
        direction: TextDirection.rtl,
      ),
    );
    await tester.pumpAndSettle();
    final onRect = _painterOf(
      tester,
      find.byType(BistreSwitch),
    ).computeThumbRect(track);
    expect(onRect.left, closeTo(BistreSwitchMetrics.thumbInset, 0.01));
    expect(onRect.center.dy, closeTo(track.height / 2.0, 0.01));
  });

  testWidgets(
    'BistreSwitch snaps in 0 ms under reducedEffects and disableAnimations',
    (tester) async {
      var value = false;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) => _host(
            BistreSwitch(
              value: value,
              semanticsLabel: 'Reduced motion switch',
              onChanged: (next) => setState(() => value = next),
            ),
            theme: BistreThemeData.resolve(isDark: false, reducedEffects: true),
          ),
        ),
      );
      final sw = find.byType(BistreSwitch);
      await tester.tap(sw);
      await tester.pump();
      expect(_painterOf(tester, sw).progress, 1.0);

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) => _host(
            BistreSwitch(
              value: value,
              semanticsLabel: 'Disable animations switch',
              onChanged: (next) => setState(() => value = next),
            ),
            disableAnimations: true,
          ),
        ),
      );
      await tester.tap(sw);
      await tester.pump();
      expect(_painterOf(tester, sw).progress, 0.0);
    },
  );

  testWidgets(
    'BistreSwitch meets WCAG 2.2 AA contrast across all 4 presets and High Contrast',
    (tester) async {
      final themes = <BistreThemeData>[
        for (final p in BistreThemePreset.presets) p.theme,
        BistreThemeData.resolve(
          isDark: false,
          reducedEffects: true,
          highContrast: true,
        ),
        BistreThemeData.resolve(
          isDark: true,
          reducedEffects: true,
          highContrast: true,
        ),
      ];
      for (final theme in themes) {
        final painter = ArchitecturalSwitchPainter(
          progress: 1.0,
          press: 0.0,
          theme: theme,
          enabled: true,
          hovered: false,
          isRtl: false,
        );
        final (_, onTrack) = painter.resolveTrackFills();
        final (_, onThumb) = painter.resolveThumbFills();
        expect(
          BistreAccentOption.contrastRatio(onThumb, onTrack),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.borderControl, theme.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
      }
    },
  );

  testWidgets(
    'settingsToggleRow centers BistreSwitch cleanly at 320 dp and 200% text scale',
    (tester) async {
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 320,
            child: settingsToggleRow(
              label: 'Reduce animations',
              value: true,
              reduceMotionOverride: false,
              onChanged: (_) {},
            ),
          ),
          textScale: 2.0,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final labelRect = tester.getRect(find.text('Reduce animations'));
      final swRect = tester.getRect(find.byType(BistreSwitch));
      expect(
        (labelRect.center.dy - swRect.center.dy).abs(),
        lessThanOrEqualTo(2.0),
      );
    },
  );
}
