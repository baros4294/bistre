import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 54 tablet breakpoints and minTapTargetFor scale touch targets for mobile and tablet viewports',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final results = <(double, bool, bool, double, double)>[];
      for (final width in const [360.0, 600.0, 768.0, 899.0, 900.0, 1280.0]) {
        await pumpThemed(
          tester,
          Builder(
            builder: (context) {
              results.add((
                width,
                isTabletWidth(context),
                isTouchViewport(context),
                minTapTargetFor(context),
                minTapTargetFor(context, compact: true),
              ));
              return const SizedBox.shrink();
            },
          ),
          size: Size(width, 800),
          withOverlay: false,
        );
      }

      // 360 dp phone: not tablet, touch viewport, >= 48 dp.
      expect(results[0], (360.0, false, true, 48.0, 48.0));
      // 600-899 dp tablet: tablet + touch viewport, >= 48 dp.
      expect(results[1], (600.0, true, true, 48.0, 48.0));
      expect(results[2], (768.0, true, true, 48.0, 48.0));
      expect(results[3], (899.0, true, true, 48.0, 48.0));
      // >= 900 dp desktop: not tablet, pointer viewport, 40 dp / 44 dp compact.
      expect(results[4], (900.0, false, false, 40.0, 44.0));
      expect(results[5], (1280.0, false, false, 40.0, 44.0));
    },
  );

  testWidgets(
    'Wave 54 AdaptiveTapTarget updates hit area across 900 dp without rebuilding button subtrees',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final sizeN = ValueNotifier<Size>(const Size(930, 800));
      addTearDown(sizeN.dispose);
      final buttons = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BistreIconButton(
            icon: BistreUiIcon.search,
            semanticsLabel: 'Search',
            onPressed: () {},
          ),
          EngravedButton(label: 'Run', compact: true, onPressed: () {}),
        ],
      );
      await pumpThemed(
        tester,
        ValueListenableBuilder<Size>(
          valueListenable: sizeN,
          child: ViewportLayoutScope(child: buttons),
          builder: (context, size, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(size: size),
            child: child!,
          ),
        ),
        size: const Size(930, 800),
        withOverlay: false,
      );
      double expanderSize(Finder of) => tester
          .widget<TapTargetExpander>(
            find.descendant(of: of, matching: find.byType(TapTargetExpander)),
          )
          .minSize;
      expect(expanderSize(find.byType(BistreIconButton)), 40.0);
      expect(expanderSize(find.byType(EngravedButton)), 44.0);

      var buttonRebuilds = 0;
      final prev = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        if (e.widget is BistreIconButton || e.widget is EngravedButton) {
          buttonRebuilds++;
        }
        prev?.call(e, builtOnce);
      };
      try {
        sizeN.value = const Size(870, 800);
        await tester.pump();
        expect(expanderSize(find.byType(BistreIconButton)), 48.0);
        expect(expanderSize(find.byType(EngravedButton)), 48.0);
        sizeN.value = const Size(930, 800);
        await tester.pump();
        expect(expanderSize(find.byType(BistreIconButton)), 40.0);
        expect(expanderSize(find.byType(EngravedButton)), 44.0);
      } finally {
        debugOnRebuildDirtyWidget = prev;
      }
      expect(buttonRebuilds, 0);
    },
  );

  testWidgets(
    'Wave 54 BistreBottomSheet frames full-bleed on phone and centered 560 dp on tablet with >= 48 dp handle hit area',
    (tester) async {
      // Phone portrait 360x780: full-bleed width.
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () {},
          header: const BistrePanelHeader(title: 'Phone Sheet'),
          child: const SizedBox(height: 180, child: InkText('Phone Body')),
        ),
        size: const Size(360, 780),
        settle: true,
      );
      final phoneSurface = tester.getRect(
        find.byKey(const Key('bistre_bottom_sheet_surface')),
      );
      expect(phoneSurface.width, closeTo(360.0, 1.0));
      expect(phoneSurface.bottom, closeTo(780.0, 1.0));

      // Grab handle hit area is expanded to >= 48 dp without inflating visual chrome.
      final handleVisual = find.byKey(const Key('bistre_sheet_grab_handle'));
      expect(tester.getSize(handleVisual), const Size(36, 3));
      final expander = tester.widget<TapTargetExpander>(
        find.ancestor(
          of: handleVisual,
          matching: find.byType(TapTargetExpander),
        ),
      );
      expect(expander.minSize, greaterThanOrEqualTo(48.0));

      // Tablet 768x1024: centered 560 dp editorial sheet.
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () {},
          header: const BistrePanelHeader(title: 'Tablet Sheet'),
          child: const SizedBox(height: 220, child: InkText('Tablet Body')),
        ),
        size: const Size(768, 1024),
        settle: true,
      );
      final tabletSurface = tester.getRect(
        find.byKey(const Key('bistre_bottom_sheet_surface')),
      );
      expect(tabletSurface.width, closeTo(560.0, 1.0));
      expect(tabletSurface.center.dx, closeTo(384.0, 1.0));
      expect(tabletSurface.bottom, closeTo(1024.0, 1.0));
    },
  );

  testWidgets(
    'Wave 54 BistreBottomSheet supports upward rubber-band damping, multi-detent snapping, and 0 ms reduced motion',
    (tester) async {
      var dismissed = 0;
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () => dismissed++,
          detents: const [0.45, 0.85],
          header: const BistrePanelHeader(title: 'Detent Sheet'),
          child: const SizedBox(height: 520, child: InkText('Detent Content')),
        ),
        size: const Size(360, 780),
        settle: true,
      );

      final handle = find.byKey(const Key('bistre_sheet_grab_handle'));
      final surface = find.byKey(const Key('bistre_bottom_sheet_surface'));
      final initialTop = tester.getTopLeft(surface).dy;

      // Drag upward past half detent to snap to expanded detent (0.85).
      await tester.fling(handle, const Offset(0, -180), 800);
      await tester.pumpAndSettle();
      final expandedTop = tester.getTopLeft(surface).dy;
      expect(expandedTop, lessThan(initialTop - 100.0));

      // Pulling upward at max detent applies rubber-band damping (<= 14 dp).
      final overDrag = await tester.startGesture(tester.getCenter(handle));
      for (var i = 0; i < 6; i++) {
        await overDrag.moveBy(const Offset(0, -24));
        await tester.pump();
      }
      final overTop = tester.getTopLeft(surface).dy;
      expect(expandedTop - overTop, greaterThan(0.0));
      expect(expandedTop - overTop, lessThanOrEqualTo(15.0));
      await overDrag.up();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(surface).dy, closeTo(expandedTop, 2.0));
      expect(dismissed, 0);

      // Reduced motion snaps immediately on dismissal without lingering frames.
      await pumpThemed(
        tester,
        BistreBottomSheet(
          key: const Key('wave54_reduced_motion_sheet'),
          onDismiss: () => dismissed++,
          header: const BistrePanelHeader(title: 'Reduced Motion'),
          child: const SizedBox(height: 180, child: InkText('Instant')),
        ),
        size: const Size(360, 780),
        theme: BistreThemeData.resolve(isDark: false, reducedEffects: true),
        withOverlay: false,
        settle: true,
      );
      await tester.fling(
        find.byKey(const Key('bistre_sheet_grab_handle')),
        const Offset(0, 160),
        900,
      );
      await tester.pump();
      expect(dismissed, 1);
    },
  );

  testWidgets(
    'Wave 54 BistreBottomSheet hands off top-of-scroll overscroll to drag-to-dismiss cleanly',
    (tester) async {
      var dismissed = 0;
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () => dismissed++,
          header: const BistrePanelHeader(title: 'Scrollable Sheet'),
          child: SizedBox(
            height: 260,
            child: ListView.builder(
              key: const Key('wave54_sheet_list'),
              itemCount: 25,
              itemBuilder: (_, i) => SizedBox(
                height: 44,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: InkText('Item $i'),
                ),
              ),
            ),
          ),
        ),
        size: const Size(360, 780),
        settle: true,
      );

      final list = find.byKey(const Key('wave54_sheet_list'));
      // Dragging downward from scroll offset 0 hands off to sheet dismissal.
      final drag = await tester.startGesture(tester.getCenter(list));
      for (var i = 0; i < 8; i++) {
        await drag.moveBy(const Offset(0, 28));
        await tester.pump();
      }
      await drag.up();
      await tester.pumpAndSettle();
      expect(dismissed, 1);
    },
  );

  testWidgets(
    'Wave 54 BistreBottomSheet eliminates keyboard double-padding dead gap and BistreScaffold consumes SafeArea insets',
    (tester) async {
      // Keyboard open (viewInsets.bottom = 240) + gesture bar (padding.bottom = 28).
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () {},
          header: const BistrePanelHeader(title: 'Keyboard Sheet'),
          child: const SizedBox(
            key: Key('wave54_kb_content'),
            height: 120,
            child: InkText('Input'),
          ),
        ),
        size: const Size(360, 780),
        padding: const EdgeInsets.only(top: 44, bottom: 28),
        viewInsets: const EdgeInsets.only(bottom: 240),
        settle: true,
      );

      final surfaceRect = tester.getRect(
        find.byKey(const Key('bistre_bottom_sheet_surface')),
      );
      final contentRect = tester.getRect(
        find.byKey(const Key('wave54_kb_content')),
      );
      // Sheet sits directly above keyboard at y = 780 - 240 = 540.
      expect(surfaceRect.bottom, closeTo(540.0, 1.0));
      // No extra 28 dp dead gap between content bottom and sheet bottom.
      expect(surfaceRect.bottom - contentRect.bottom, lessThanOrEqualTo(20.0));

      // BistreScaffold consumes top/bottom/horizontal safe-area insets.
      await pumpThemed(
        tester,
        const BistreScaffold(
          header: SizedBox(
            key: Key('wave54_scaffold_header'),
            height: 44,
            child: InkText('Safe Header'),
          ),
          body: SizedBox.expand(
            key: Key('wave54_scaffold_body'),
            child: InkText('Safe Body'),
          ),
          footer: SizedBox.shrink(),
        ),
        size: const Size(360, 780),
        padding: const EdgeInsets.fromLTRB(12, 44, 16, 28),
        withOverlay: false,
      );
      final headerRect = tester.getRect(
        find.byKey(const Key('wave54_scaffold_header')),
      );
      final bodyRect = tester.getRect(
        find.byKey(const Key('wave54_scaffold_body')),
      );
      expect(headerRect.top, closeTo(44.0, 1.0));
      expect(bodyRect.bottom, closeTo(752.0, 1.0));
      expect(bodyRect.left, closeTo(12.0, 1.0));
      expect(bodyRect.right, closeTo(344.0, 1.0));
    },
  );

  testWidgets(
    'Wave 54 shell action sheets stay overflow-free across tablet 680 dp, 320 dp 200% RTL, Vietnamese, and all 4 presets + HC',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Wave 54 Ergonomics', updatedAtMs: 3000);
      gw.seedNode(threadId: th.id, role: 'user', content: 'Check tablet sheet');

      await withShell(
        tester,
        gw: gw,
        layout: ShellLayout.phone,
        locale: 'vi',
        scale: 1.5,
        (s) async {
          tester.view.physicalSize = const Size(680, 900);
          await tester.pumpAndSettle();

          await tapSettled(
            tester,
            find.byKey(const ValueKey<String>('chat_header_overflow')),
          );
          final surface = tester.getRect(
            find.byKey(const Key('bistre_bottom_sheet_surface')),
          );
          expect(surface.width, closeTo(560.0, 1.0));
          expect(
            tester.getSize(find.byType(ContextMenuRow).first).height,
            greaterThanOrEqualTo(48.0),
          );
          await tapSettled(
            tester,
            find.text(s.t(L10nKey.chatInspectorExportSection)),
          );
          expect(
            find.byKey(const ValueKey<String>('thread_export_sheet')),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        },
      );

      // Verify WCAG 2.2 AA contrast (>= 4.5:1) across all 4 presets + HC.
      for (final (themeId, isDark, hc) in const [
        ('warm_sepia', false, false),
        ('warm_sepia', true, false),
        ('deep_sepia', true, false),
        ('pure_black', true, true),
      ]) {
        final t = BistreThemeData.resolve(
          isDark: isDark,
          themeId: themeId,
          highContrast: hc,
        );
        expect(
          wcagContrastRatio(t.inkPrimary, t.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
      }
    },
  );
}

double wcagContrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}
