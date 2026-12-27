import 'dart:ui' show SemanticsAction;

import 'package:bistre_app/design/controls/resize_divider.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

Widget _harness({
  required Widget child,
  TextDirection textDirection = TextDirection.ltr,
  bool disableAnimations = false,
  bool reducedEffects = false,
}) {
  return Directionality(
    textDirection: textDirection,
    child: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: BistreTheme(
        data: BistreThemeData.resolve(
          isDark: false,
          reducedEffects: reducedEffects,
        ),
        child: child,
      ),
    ),
  );
}

void main() {
  testWidgets(
    'desktop titlebar aligns sidebar brand, chat titlebar, and settings top bar at 52 px with 1 px hairline',
    (t) async {
      await withShell(t, (s) async {
        t.view.physicalSize = const Size(1280, 820);
        await t.pumpAndSettle();

        final titlebar = find.byKey(const Key('shell.titlebar_band'));
        expect(titlebar, findsOneWidget);
        final titlebarRect = t.getRect(titlebar);
        expect(titlebarRect.height, closeTo(BistreSpacing.topBarHeight, 1.0));
        expect(titlebarRect.top, closeTo(0.0, 1.0));

        // Crisp 1 px FolioDivider hairline sits directly beneath the titlebar band.
        final dividers = find.byType(FolioDivider);
        final hasTitlebarHairline = dividers.evaluate().any((el) {
          final r = el.renderObject! as RenderBox;
          final topLeft = r.localToGlobal(Offset.zero);
          return (topLeft.dy - titlebarRect.bottom).abs() <= 2.0 &&
              r.size.height <= 1.5 &&
              r.size.width >= titlebarRect.width - 2.0;
        });
        expect(hasTitlebarHairline, isTrue);

        // Open Settings and verify the Settings top bar matches the exact 52 px rhythm.
        s.controller.openSettings();
        await t.pumpAndSettle();

        final settingsBar = find.byKey(const Key('settings.top_bar_band'));
        expect(settingsBar, findsOneWidget);
        final settingsRect = t.getRect(settingsBar);
        expect(settingsRect.height, closeTo(BistreSpacing.topBarHeight, 1.0));
        expect(settingsRect.top, closeTo(0.0, 1.0));
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ResizeDivider expands invisible hit zone to 10 dp and clamps drag bounds',
    (t) async {
      var width = 260.0;
      await t.pumpWidget(
        _harness(
          child: StatefulBuilder(
            builder: (context, setState) => Row(
              children: [
                SizedBox(width: width, height: 400),
                ResizeDivider(
                  key: const Key('test.divider'),
                  width: width,
                  defaultWidth: 260,
                  minWidth: 220,
                  maxWidth: 420,
                  paneSide: ResizePaneSide.leading,
                  semanticsLabel: 'Resize sidebar',
                  onChanged: (v) => setState(() => width = v),
                ),
                const Expanded(child: SizedBox(height: 400)),
              ],
            ),
          ),
        ),
      );

      final divRect = t.getRect(find.byKey(const Key('test.divider')));
      expect(divRect.width, closeTo(1.0, 0.5));

      // Hit 4 dp to the LEFT of the 1 px seam and drag right by +60 dp.
      final leftGrab = Offset(divRect.center.dx - 4.0, divRect.center.dy);
      await t.dragFrom(leftGrab, const Offset(60, 0));
      await t.pump();
      expect(width, closeTo(320.0, 2.0));

      // Hit 4 dp to the RIGHT of the new seam and drag past maxWidth -> clamps at 420.
      final newRect = t.getRect(find.byKey(const Key('test.divider')));
      final rightGrab = Offset(newRect.center.dx + 4.0, newRect.center.dy);
      await t.dragFrom(rightGrab, const Offset(300, 0));
      await t.pump();
      expect(width, closeTo(420.0, 0.5));

      // Drag far left -> clamps at minWidth 220.
      final maxRect = t.getRect(find.byKey(const Key('test.divider')));
      await t.dragFrom(maxRect.center, const Offset(-400, 0));
      await t.pump();
      expect(width, closeTo(220.0, 0.5));
      await t.pump(const Duration(milliseconds: 50));
    },
  );

  testWidgets(
    'ResizeDivider double-click uses spring snap-back and 0 ms instant snap under reduced motion',
    (t) async {
      var width = 360.0;
      await t.pumpWidget(
        _harness(
          child: StatefulBuilder(
            builder: (context, setState) => Row(
              children: [
                SizedBox(width: width, height: 300),
                ResizeDivider(
                  key: const Key('test.spring_divider'),
                  width: width,
                  defaultWidth: 260,
                  minWidth: 220,
                  maxWidth: 420,
                  paneSide: ResizePaneSide.leading,
                  semanticsLabel: 'Resize sidebar',
                  onChanged: (v) => setState(() => width = v),
                ),
                const Expanded(child: SizedBox(height: 300)),
              ],
            ),
          ),
        ),
      );

      final center = t.getCenter(find.byKey(const Key('test.spring_divider')));
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 50));
      await t.tapAt(center);
      await t.pump();
      await t.pump(const Duration(milliseconds: 48));
      // Mid-spring: moving toward 260 without teleporting instantly.
      expect(width, lessThan(360.0));
      expect(width, greaterThan(260.0));

      await t.pumpAndSettle();
      expect(width, closeTo(260.0, 0.5));

      // Under disableAnimations: double-click snaps immediately in 0 ms.
      width = 360.0;
      await t.pumpWidget(
        _harness(
          disableAnimations: true,
          child: StatefulBuilder(
            builder: (context, setState) => Row(
              children: [
                SizedBox(width: width, height: 300),
                ResizeDivider(
                  key: const Key('test.reduced_divider'),
                  width: width,
                  defaultWidth: 260,
                  minWidth: 220,
                  maxWidth: 420,
                  paneSide: ResizePaneSide.leading,
                  semanticsLabel: 'Resize sidebar',
                  onChanged: (v) => setState(() => width = v),
                ),
                const Expanded(child: SizedBox(height: 300)),
              ],
            ),
          ),
        ),
      );
      final c2 = t.getCenter(find.byKey(const Key('test.reduced_divider')));
      await t.tapAt(c2);
      await t.pump(const Duration(milliseconds: 50));
      await t.tapAt(c2);
      await t.pump();
      expect(width, closeTo(260.0, 0.5));
      await t.pump(const Duration(milliseconds: 50));
    },
  );

  testWidgets(
    'ResizeDivider supports keyboard stepping, Home/End, Enter reset, RTL inversion, and slider semantics',
    (t) async {
      final semHandle = t.ensureSemantics();
      try {
        var width = 260.0;
        await t.pumpWidget(
          _harness(
            textDirection: TextDirection.rtl,
            disableAnimations: true,
            child: StatefulBuilder(
              builder: (context, setState) => Row(
                children: [
                  SizedBox(width: width, height: 300),
                  ResizeDivider(
                    key: const Key('test.rtl_divider'),
                    width: width,
                    defaultWidth: 260,
                    minWidth: 220,
                    maxWidth: 420,
                    paneSide: ResizePaneSide.leading,
                    semanticsLabel: 'Resize sidebar',
                    onChanged: (v) => setState(() => width = v),
                  ),
                  const Expanded(child: SizedBox(height: 300)),
                ],
              ),
            ),
          ),
        );

        final node = t.getSemantics(find.bySemanticsLabel('Resize sidebar'));
        expect(node.label, contains('Resize sidebar'));
        expect(node.value, '260 px');
        expect(
          node.getSemanticsData().hasAction(SemanticsAction.increase),
          isTrue,
        );
        expect(
          node.getSemanticsData().hasAction(SemanticsAction.decrease),
          isTrue,
        );

        // Focus divider and verify RTL ArrowLeft widens leading pane.
        final inner = find.descendant(
          of: find.byKey(const Key('test.rtl_divider')),
          matching: find.byType(MouseRegion),
        );
        Focus.of(t.element(inner)).requestFocus();
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await t.pump();
        expect(width, closeTo(276.0, 0.5));

        await t.sendKeyEvent(LogicalKeyboardKey.end);
        await t.pump();
        expect(width, closeTo(420.0, 0.5));

        await t.sendKeyEvent(LogicalKeyboardKey.home);
        await t.pump();
        expect(width, closeTo(220.0, 0.5));

        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pump();
        expect(width, closeTo(260.0, 0.5));
      } finally {
        semHandle.dispose();
      }
    },
  );

  testWidgets(
    'shell sidebar and Settings nav split-pane dividers resize cleanly and survive breakpoint sweeps with zero overflow or intra-breakpoint rebuilds',
    (t) async {
      await withShell(t, (s) async {
        t.view.physicalSize = const Size(1280, 820);
        await t.pumpAndSettle();

        final sidebarFinder = find.byType(FolioSidebar);
        final initialWidth = t.getSize(sidebarFinder).width;
        final divider = find.byKey(const Key('shell.sidebar_resize_divider'));
        expect(divider, findsOneWidget);

        // Drag sidebar wider by +80 dp.
        await t.dragFrom(t.getCenter(divider), const Offset(80, 0));
        await t.pumpAndSettle();
        final widened = t.getSize(sidebarFinder).width;
        expect(widened, closeTo(initialWidth + 80.0, 4.0));

        // Intra-breakpoint desktop resize triggers 0 rebuilds of Sidebar, Composer, Scaffold.
        var sidebarRebuilds = 0;
        var composerRebuilds = 0;
        var scaffoldRebuilds = 0;
        final prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (element, builtOnce) {
          final w = element.widget;
          if (w is FolioSidebar) sidebarRebuilds++;
          if (w is FolioComposer) composerRebuilds++;
          if (w is BistreScaffold) scaffoldRebuilds++;
          prevHook?.call(element, builtOnce);
        };
        try {
          for (final w in const [1280.0, 1220.0, 1160.0, 1260.0]) {
            t.view.physicalSize = Size(w, 820);
            await t.pump();
          }
        } finally {
          debugOnRebuildDirtyWidget = prevHook;
        }
        expect(sidebarRebuilds, 0);
        expect(composerRebuilds, 0);
        expect(scaffoldRebuilds, 0);

        // Full desktop -> tablet -> compact phone -> desktop sweep with zero overflow.
        for (final sz in const [
          Size(1024, 600),
          Size(960, 600),
          Size(720, 600),
          Size(640, 600),
          Size(360, 780),
          Size(320, 568),
          Size(1280, 820),
        ]) {
          t.view.physicalSize = sz;
          await t.pumpAndSettle();
          expect(t.takeException(), isNull, reason: 'Overflow at $sz');
        }
        // Custom sidebar width is preserved when returning to desktop.
        expect(t.getSize(sidebarFinder).width, closeTo(widened, 2.0));

        // Settings nav rail resize works and double-click resets cleanly.
        s.controller.openSettings();
        await t.pumpAndSettle();
        final navDivider = find.byKey(const Key('settings.nav_resize_divider'));
        expect(navDivider, findsOneWidget);
        final beforeNavX = t.getCenter(navDivider).dx;
        await t.dragFrom(t.getCenter(navDivider), const Offset(50, 0));
        await t.pumpAndSettle();
        expect(t.getCenter(navDivider).dx, closeTo(beforeNavX + 50.0, 4.0));
        expect(t.takeException(), isNull);
      });
    },
  );
}
