import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/folio_overlay.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

Widget _harness({
  required Widget child,
  bool disableAnimations = false,
  bool reducedEffects = false,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1.0,
  Size size = const Size(1280, 720),
}) {
  final theme = BistreThemeData.resolve(
    isDark: true,
    reducedEffects: reducedEffects,
  );
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      disableAnimations: disableAnimations,
      textScaler: TextScaler.linear(textScale),
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreTheme(
        data: theme,
        child: Overlay(initialEntries: [OverlayEntry(builder: (_) => child)]),
      ),
    ),
  );
}

class _StatefulProbe extends StatefulWidget {
  const _StatefulProbe({super.key});

  @override
  State<_StatefulProbe> createState() => _StatefulProbeState();
}

class _StatefulProbeState extends State<_StatefulProbe> {
  final int token = identityHashCode(Object());

  @override
  Widget build(BuildContext context) =>
      const SizedBox(height: 48, child: Text('Probe'));
}

void main() {
  testWidgets(
    'DisclosureReveal preserves child state across settlement, stretches width, and disposes cleanly',
    (t) async {
      final probeKey = GlobalKey<_StatefulProbeState>();
      var open = false;
      late StateSetter setHostState;
      await t.pumpWidget(
        _harness(
          child: StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 420,
                  child: DisclosureReveal(
                    open: open,
                    child: _StatefulProbe(key: probeKey),
                  ),
                ),
              );
            },
          ),
        ),
      );
      setHostState(() => open = true);
      await t.pump();
      await t.pump(const Duration(milliseconds: 60));
      final midToken = probeKey.currentState!.token;
      await t.pumpAndSettle();
      expect(probeKey.currentState!.token, midToken);
      expect(t.getRect(find.byKey(probeKey)).width, closeTo(420.0, 0.5));
      expect(t.getRect(find.byKey(probeKey)).height, closeTo(48.0, 0.5));

      // Dispose mid-close to verify zero ticker leaks.
      setHostState(() => open = false);
      await t.pump();
      await t.pump(const Duration(milliseconds: 40));
      await t.pumpWidget(const SizedBox.shrink());
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'DisclosureReveal snaps immediately under disableAnimations and reducedEffects',
    (t) async {
      for (final mode in const [
        (disable: true, reduced: false),
        (disable: false, reduced: true),
      ]) {
        await t.pumpWidget(const SizedBox.shrink());
        var open = false;
        late StateSetter setHostState;
        await t.pumpWidget(
          _harness(
            disableAnimations: mode.disable,
            reducedEffects: mode.reduced,
            child: StatefulBuilder(
              builder: (_, setState) {
                setHostState = setState;
                return Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 300,
                    child: DisclosureReveal(
                      open: open,
                      child: const SizedBox(
                        key: ValueKey('panel'),
                        height: 64,
                        child: Text('Body'),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        expect(find.byKey(const ValueKey('panel')), findsNothing);
        setHostState(() => open = true);
        await t.pump();
        final rect = t.getRect(find.byKey(const ValueKey('panel')));
        expect(rect.height, closeTo(64.0, 0.5));
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'FolioOverlay completes pending hide if reduced motion enables mid-exit',
    (t) async {
      final ctrl = FolioOverlayController();
      var reduced = false;
      late StateSetter setHostState;
      await t.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) {
            setHostState = setState;
            return _harness(
              reducedEffects: reduced,
              child: FolioOverlay(
                controller: ctrl,
                overlayBuilder: (_) =>
                    const Text('Popup', key: ValueKey('popup_text')),
                child: const Text('Anchor'),
              ),
            );
          },
        ),
      );
      ctrl.show();
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('popup_text')), findsOneWidget);

      ctrl.hide();
      await t.pump();
      await t.pump(const Duration(milliseconds: 30));
      setHostState(() => reduced = true);
      await t.pump();
      await t.pump();
      expect(find.byKey(const ValueKey('popup_text')), findsNothing);
      expect(ctrl.isShowing, isFalse);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ContextMenuRegion drives menu surface from FolioOverlay without scaling backdrop',
    (t) async {
      await t.pumpWidget(
        _harness(
          child: Center(
            child: ContextMenuRegion(
              entriesBuilder: () => [
                ContextMenuEntry(
                  label: 'Copy',
                  icon: BistreUiIcon.copy,
                  onSelected: () {},
                ),
              ],
              child: const SizedBox(
                key: ValueKey('ctx_target'),
                width: 120,
                height: 40,
                child: Text('Target'),
              ),
            ),
          ),
        ),
      );
      await t.tap(
        find.byKey(const ValueKey('ctx_target')),
        buttons: kSecondaryMouseButton,
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(find.byType(FolioFadeSlide), findsNothing);
      expect(find.text('Copy'), findsOneWidget);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioModalBackdrop bypasses motion wrappers under reduced motion and isolates scrim',
    (t) async {
      await t.pumpWidget(
        _harness(
          reducedEffects: true,
          child: FolioModalBackdrop(
            onDismiss: () {},
            child: const SizedBox(
              key: ValueKey('modal_box'),
              width: 320,
              height: 200,
            ),
          ),
        ),
      );
      await t.pump();
      final modalFinder = find.byKey(const ValueKey('modal_box'));
      expect(
        find.ancestor(
          of: modalFinder,
          matching: find.byType(FractionalTranslation),
        ),
        findsNothing,
      );
      final fade = t.widget<FadeTransition>(
        find.ancestor(of: modalFinder, matching: find.byType(FadeTransition)),
      );
      expect(fade.opacity.value, 1.0);
      expect(t.getRect(modalFinder).size, const Size(320, 200));

      // Non-reduced mode isolates animated scrim in a RepaintBoundary.
      await t.pumpWidget(
        _harness(
          child: FolioModalBackdrop(
            onDismiss: () {},
            child: const SizedBox(
              key: ValueKey('modal_box'),
              width: 320,
              height: 200,
            ),
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 60));
      expect(
        find.ancestor(
          of: find.byType(ColoredBox).first,
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'InteractiveSidebarHost snaps mid-flight on reduceMotionOverride and aligns across Desktop, Mobile, 320dp 200%, and RTL',
    (t) async {
      const scenarios = [
        (size: Size(1920, 1080), dpr: 1.5, scale: 1.0, dir: TextDirection.ltr),
        (size: Size(1080, 2340), dpr: 3.0, scale: 1.0, dir: TextDirection.ltr),
        (size: Size(320, 640), dpr: 1.0, scale: 2.0, dir: TextDirection.ltr),
        (size: Size(390, 844), dpr: 1.0, scale: 1.0, dir: TextDirection.rtl),
      ];
      for (final sc in scenarios) {
        await t.pumpWidget(const SizedBox.shrink());
        t.view.physicalSize = sc.size;
        t.view.devicePixelRatio = sc.dpr;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final logicalSize = Size(
          sc.size.width / sc.dpr,
          sc.size.height / sc.dpr,
        );
        final ctrl = InteractiveSidebarController();
        addTearDown(ctrl.dispose);
        var reduceOverride = false;
        late StateSetter setHostState;
        await t.pumpWidget(
          _harness(
            size: logicalSize,
            direction: sc.dir,
            textScale: sc.scale,
            child: StatefulBuilder(
              builder: (_, setState) {
                setHostState = setState;
                return InteractiveSidebarHost(
                  controller: ctrl,
                  reduceMotionOverride: reduceOverride,
                  sidebarBuilder: (_) => const SizedBox(
                    key: ValueKey('drawer_panel'),
                    child: Text('Nav'),
                  ),
                  child: const SizedBox(
                    key: ValueKey('main_canvas'),
                    child: Text('Canvas'),
                  ),
                );
              },
            ),
          ),
        );
        ctrl.open();
        await t.pump();
        await t.pump(const Duration(milliseconds: 40));
        setHostState(() => reduceOverride = true);
        await t.pump();
        expect(ctrl.progress == 0.0 || ctrl.progress == 1.0, isTrue);
        ctrl.open();
        await t.pump();
        expect(ctrl.progress, 1.0);
        final drawerRect = t.getRect(
          find.byKey(const ValueKey('drawer_panel')),
        );
        if (sc.dir == TextDirection.ltr) {
          expect(drawerRect.left, closeTo(0.0, 0.5));
        } else {
          expect(drawerRect.right, closeTo(logicalSize.width, 0.5));
        }
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'RestAccessibleActions, BistreDropdown, and ContextGaugeRing respect reduced motion with zero ticker leaks',
    (t) async {
      var visible = false;
      var tokens = 1000;
      late StateSetter setHostState;
      final theme = BistreThemeData.resolve(isDark: true, reducedEffects: true);
      await pumpFresh(
        t,
        StatefulBuilder(
          builder: (_, setState) {
            setHostState = setState;
            return Column(
              children: [
                RestAccessibleActions(
                  visible: visible,
                  collapseWhenHidden: false,
                  child: const Text('Act', key: ValueKey('act_label')),
                ),
                BistreDropdown<String>(
                  selected: 'a',
                  options: const [
                    BistreDropdownOption(value: 'a', label: 'Alpha'),
                    BistreDropdownOption(value: 'b', label: 'Beta'),
                  ],
                  onSelected: (_) {},
                  reduceMotionOverride: true,
                ),
                ContextGaugeRing(
                  usage: EngineContextBreakdown(
                    totalSent: tokens,
                    limitTokens: 10000,
                  ),
                ),
              ],
            );
          },
        ),
        theme: theme,
      );
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('act_label')),
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );
      setHostState(() {
        visible = true;
        tokens = 5000;
      });
      await t.pump();
      await t.pumpWidget(const SizedBox.shrink());
      expect(t.takeException(), isNull);
    },
  );
}
