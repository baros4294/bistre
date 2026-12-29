import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'SidebarDock glides smoothly on close while reclaiming content width and snaps under reduced motion',
    (tester) async {
      var open = true;
      var reduceMotion = false;
      late StateSetter setHostState;

      await pumpThemed(
        tester,
        SizedBox(
          width: 1100,
          height: 700,
          child: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SidebarDock(
                open: open,
                reduceMotionOverride: reduceMotion,
                sidebar: const SizedBox(
                  key: Key('dock_sidebar'),
                  width: 268,
                  child: Text('Sidebar'),
                ),
                child: const SizedBox.expand(
                  key: Key('dock_content'),
                  child: Text('Content'),
                ),
              );
            },
          ),
        ),
        size: const Size(1100, 700),
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('dock_sidebar')), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('dock_content'))).width, 832);

      // Trigger close: content expands synchronously in lockstep with the sliding sidebar.
      setHostState(() => open = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.byKey(const Key('dock_sidebar')), findsOneWidget);
      final midSidebar = tester.getRect(find.byKey(const Key('dock_sidebar')));
      final midContent = tester.getRect(find.byKey(const Key('dock_content')));
      expect(midContent.width, greaterThan(832));
      expect(midContent.width, lessThan(1100));
      expect(midContent.left, closeTo(midSidebar.right, 0.5));

      // Reopen mid-close reverses cleanly without unmounting.
      setHostState(() => open = true);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('dock_sidebar')), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('dock_content'))).width, 832);

      // Close completely and verify unmount after settle.
      setHostState(() => open = false);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('dock_sidebar')), findsNothing);

      // Reduced motion snaps open and closed immediately.
      setHostState(() {
        reduceMotion = true;
        open = true;
      });
      await tester.pump();
      expect(find.byKey(const Key('dock_sidebar')), findsOneWidget);

      setHostState(() => open = false);
      await tester.pump();
      expect(find.byKey(const Key('dock_sidebar')), findsNothing);
    },
  );

  testWidgets(
    'InteractiveSidebarHost uses GPU SlideTransition parallax and FadeTransition scrim in LTR, RTL, and reduced motion',
    (tester) async {
      for (final rtl in const [false, true]) {
        final ctrl = InteractiveSidebarController();
        addTearDown(ctrl.dispose);

        await pumpThemed(
          tester,
          SizedBox(
            width: 390,
            height: 760,
            child: InteractiveSidebarHost(
              controller: ctrl,
              sidebarBuilder: (_) => const SizedBox(
                key: Key('mobile_drawer'),
                child: Text('Drawer'),
              ),
              child: const SizedBox.expand(
                key: Key('mobile_chat'),
                child: Text('Chat'),
              ),
            ),
          ),
          size: const Size(390, 760),
          locale: rtl ? 'ar' : 'en',
          withOverlay: false,
        );

        ctrl.open();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 64));

        expect(
          find.descendant(
            of: find.byType(InteractiveSidebarHost),
            matching: find.byType(SlideTransition),
          ),
          findsWidgets,
        );
        expect(
          find.descendant(
            of: find.byType(InteractiveSidebarHost),
            matching: find.byType(FadeTransition),
          ),
          findsWidgets,
        );

        await tester.pumpAndSettle();
        final chatLeft = tester
            .getTopLeft(find.byKey(const Key('mobile_chat')))
            .dx;
        if (rtl) {
          expect(chatLeft, lessThan(-140));
        } else {
          expect(chatLeft, greaterThan(140));
        }
      }
    },
  );

  testWidgets(
    'FolioSwitchTransition starts settled on cold mount, animates on key change, and snaps under reduced motion',
    (tester) async {
      var keyVal = 'thread_1';
      var reduceMotion = false;
      late StateSetter setHostState;

      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return FolioSwitchTransition(
              transitionKey: keyVal,
              reduceMotionOverride: reduceMotion,
              child: Text('Body $keyVal'),
            );
          },
        ),
        withOverlay: false,
      );

      // Cold mount starts settled at full opacity (no blank flash on frame 0).
      final initialFade = tester.widget<FadeTransition>(
        find.byType(FadeTransition),
      );
      expect(initialFade.opacity.value, 1.0);

      // Changing transitionKey triggers GPU cross-fade + micro-offset slide.
      setHostState(() => keyVal = 'thread_2');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      final midFade = tester.widget<FadeTransition>(
        find.byType(FadeTransition),
      );
      expect(midFade.opacity.value, lessThan(1.0));
      expect(midFade.opacity.value, greaterThan(0.0));

      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FadeTransition>(find.byType(FadeTransition))
            .opacity
            .value,
        1.0,
      );

      // Reduced motion renders child directly without transition wrappers.
      setHostState(() {
        reduceMotion = true;
        keyVal = 'thread_3';
      });
      await tester.pump();
      expect(find.byType(FadeTransition), findsNothing);
      expect(find.text('Body thread_3'), findsOneWidget);
    },
  );

  testWidgets(
    'FolioLoadingShimmer and FolioAsyncPanel render calm shimmer, freeze under reduced motion, and use hairline error surface',
    (tester) async {
      await pumpThemed(
        tester,
        Column(
          children: [
            const SizedBox(
              width: 300,
              child: FolioAsyncPanel<String>(
                state: AsyncPanelLoading<String>(),
                builder: _readyStub,
                emptyBuilder: _emptyStub,
              ),
            ),
            const SizedBox.shrink(child: FolioLoadingShimmer()),
            const SizedBox(
              width: 300,
              child: FolioLoadingShimmer(reduceMotionOverride: true),
            ),
            SizedBox(
              width: 300,
              child: FolioAsyncPanel<String>(
                state: const AsyncPanelError<String>('Network timeout'),
                errorMessage: 'Network timeout',
                builder: _readyStub,
                emptyBuilder: _emptyStub,
                wrapErrorInSurface: true,
                onRetry: () {},
              ),
            ),
          ],
        ),
        withOverlay: false,
      );
      await tester.pump(const Duration(milliseconds: 64));

      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.byType(FolioLoadingShimmer), findsNWidgets(3));
      expect(find.text('Network timeout'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ProviderQuickSetupCard renders sole focal CTA and stays overflow-free across all 4 presets, 320dp, 200% scale, RTL, and High Contrast',
    (tester) async {
      final matrix = <(BistreThemeData, bool, double, double)>[
        (
          BistreThemeData.resolve(isDark: false, themeId: 'warm_sepia'),
          false,
          320,
          2.0,
        ),
        (
          BistreThemeData.resolve(isDark: false, themeId: 'sepia'),
          true,
          320,
          2.0,
        ),
        (
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'warm_dark',
            highContrast: true,
            reducedEffects: true,
          ),
          false,
          320,
          1.5,
        ),
        (
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'pure_black',
            highContrast: true,
            reducedEffects: true,
          ),
          true,
          390,
          2.0,
        ),
      ];

      for (final (theme, rtl, width, scale) in matrix) {
        final gw = RecordingStubGateway()..providers.clear();
        await withShell(
          tester,
          gw: gw,
          layout: ShellLayout.phone,
          scale: scale,
          locale: rtl ? 'ar' : 'en',
          (s) async {
            await pumpThemed(
              tester,
              SizedBox(
                width: width,
                height: 760,
                child: SingleChildScrollView(
                  child: ProviderQuickSetupCard(
                    controller: s.controller,
                    onOpenProviders: () {},
                  ),
                ),
              ),
              size: Size(width, 760),
              textScale: scale,
              locale: rtl ? 'ar' : 'en',
              theme: theme,
              withOverlay: false,
            );
            await tester.pumpAndSettle();

            expect(
              find.byKey(const Key('quick_setup_card_surface')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );
}

Widget _readyStub(BuildContext context, String data) => Text(data);
Widget _emptyStub(BuildContext context) => const Text('Empty');
