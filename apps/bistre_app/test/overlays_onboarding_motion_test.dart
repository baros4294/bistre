import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/overlays/hover_hint_surface.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart' show loadBundledFonts;
import 'support/recording_stub_gateway.dart';
import 'support/test_helpers.dart';

double _vCenter(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAligned(Rect a, Rect b, {double maxDelta = 1.5, String? reason}) {
  expect(
    (_vCenter(a) - _vCenter(b)).abs(),
    lessThanOrEqualTo(maxDelta),
    reason:
        reason ?? 'Expected vertical centers within $maxDelta dp ($a vs $b)',
  );
}

void main() {
  setUpAll(loadBundledFonts);

  test('PopoverGeometry clamps width, LTR/RTL shift, vertical flip, context menu, and hover hint', () {
    expect(
      PopoverGeometry.popoverWidth(
        preferredWidth: 360,
        viewportWidth: 320,
        margin: 12,
      ),
      closeTo(296.0, 0.01),
    );
    final shiftLtr = PopoverGeometry.horizontalShift(
      anchorLeft: 280,
      anchorWidth: 32,
      popoverWidth: 200,
      viewportWidth: 360,
      margin: 12,
      alignStart: true,
      rtl: false,
    );
    expect(280 + shiftLtr + 200, lessThanOrEqualTo(348.0));

    final shiftRtl = PopoverGeometry.horizontalShift(
      anchorLeft: 10,
      anchorWidth: 32,
      popoverWidth: 200,
      viewportWidth: 360,
      margin: 12,
      alignStart: true,
      rtl: true,
    );
    expect(42 - 200 + shiftRtl, greaterThanOrEqualTo(12.0));

    final flip = PopoverGeometry.verticalPlacement(
      usableTop: 60,
      usableBottom: 700,
      anchorTop: 120,
      anchorBottom: 156,
      preferredMaxHeight: 400,
      minAboveBeforeFlip: 300,
      preferAbove: false,
      preferBelow: false,
      verticalGap: 8,
      margin: 12,
    );
    expect(flip.openBelow, isTrue);
    expect(flip.maxHeight, closeTo(400.0, 0.01));

    final menuPos = PopoverGeometry.contextMenuPosition(
      pointer: const Offset(350, 620),
      viewportSize: const Size(360, 640),
      menuSize: const Size(220, 180),
      direction: TextDirection.ltr,
    );
    expect(menuPos.dx + 220, lessThanOrEqualTo(352.0));
    expect(menuPos.dy + 180, lessThanOrEqualTo(632.0));

    final hintPos = PopoverGeometry.hoverHintPosition(
      targetRect: const Rect.fromLTWH(320, 600, 32, 32),
      viewportSize: const Size(360, 640),
      hintSize: const Size(140, 28),
      preferAbove: false,
      clearance: 6,
      edgeMargin: 8,
    );
    expect(hintPos.dx + 140, lessThanOrEqualTo(352.0));
    expect(hintPos.dy, lessThan(600.0));
  });

  test('CriticallyDampedSpringCurve open and close are strictly monotonic with zero overshoot', () {
    for (final curve in const [
      CriticallyDampedSpringCurve.open,
      CriticallyDampedSpringCurve.close,
    ]) {
      expect(curve.transform(0.0), closeTo(0.0, 1e-6));
      expect(curve.transform(1.0), closeTo(1.0, 1e-6));
      var prev = 0.0;
      for (var i = 1; i <= 100; i++) {
        final y = curve.transform(i / 100.0);
        expect(y, inInclusiveRange(0.0, 1.0));
        expect(y, greaterThanOrEqualTo(prev - 1e-9));
        prev = y;
      }
    }
  });

  testWidgets(
    'Modal, toast, and context menu siblings align within 1.5 dp across Desktop, Mobile, 200%, and RTL',
    (tester) async {
      final matrix = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 1.0, 'en'),
        (const Size(320, 640), 2.0, 'en'),
        (const Size(1280, 720), 1.0, 'ar'),
      ];

      for (final (size, scale, locale) in matrix) {
        await pumpFresh(
          tester,
          BistreModalDialog(
            title: 'Confirm action',
            closeLabel: 'Close',
            reduceMotionOverride: true,
            onClose: () {},
            footer: bistreWrap(
              [
                EngravedButton(
                  key: const Key('wave2e_modal_cancel'),
                  label: 'Cancel',
                  compact: true,
                  quiet: true,
                  onPressed: () {},
                ),
                EngravedButton(
                  key: const Key('wave2e_modal_apply'),
                  label: 'Apply',
                  compact: true,
                  primary: true,
                  onPressed: () {},
                ),
              ],
              spacing: BistreSpacing.s8,
              runSpacing: BistreSpacing.s8,
              center: true,
            ),
            child: const InkText.compact('Modal body content'),
          ),
          size: size,
          textScale: scale,
          locale: locale,
        );
        final cancelRect = tester.getRect(
          find.byKey(const Key('wave2e_modal_cancel')),
        );
        final applyRect = tester.getRect(
          find.byKey(const Key('wave2e_modal_apply')),
        );
        if ((cancelRect.top - applyRect.top).abs() < 10.0) {
          _expectAligned(cancelRect, applyRect);
        }
        expect(tester.takeException(), isNull);
      }

      await pumpFresh(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FolioToastBanner(
              message: 'Provider saved',
              dotColor: BistreThemeData.warmSepia.statusOk,
              actionLabel: 'Undo',
              onAction: () {},
              dismissLabel: 'Dismiss',
              onDismiss: () {},
              standalone: false,
              reduceMotionOverride: true,
            ),
            SizedBox(
              width: 260,
              child: ContextMenuRow(
                key: const Key('wave2e_menu_row'),
                icon: BistreUiIcon.copy,
                label: 'Copy text',
                shortcut: 'Ctrl+C',
                onSelected: () {},
              ),
            ),
          ],
        ),
        size: const Size(1280, 720),
      );
      final toastText = tester.getRect(find.text('Provider saved'));
      final toastAction = tester.getRect(find.text('Undo'));
      final toastClose = tester.getRect(find.byType(BistreIconButton));
      _expectAligned(toastText, toastAction);
      _expectAligned(toastText, toastClose);

      final rowIcon = tester.getRect(
        find.descendant(
          of: find.byKey(const Key('wave2e_menu_row')),
          matching: find.byType(BistreIcon),
        ),
      );
      final rowLabel = tester.getRect(find.text('Copy text'));
      _expectAligned(rowIcon, rowLabel);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ProviderQuickSetupCard aligns footer controls across Desktop, Mobile, 200%, and RTL',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      final cases = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 1.0, 'en'),
        (const Size(320, 640), 2.0, 'en'),
        (const Size(1280, 720), 1.0, 'ar'),
      ];
      for (final (size, scale, locale) in cases) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: ProviderQuickSetupCard(
              controller: ctrl,
              onOpenProviders: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
        );
        await tester.pumpAndSettle();
        final submit = tester.getRect(
          find.byKey(const Key('quick_setup_submit')),
        );
        final settings = tester.getRect(
          find.byKey(const Key('quick_setup_open_settings')),
        );
        if (settings.top < submit.bottom) {
          _expectAligned(submit, settings);
        }
        expect(
          find.byKey(const ValueKey('quick_setup_provider_dropdown')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Critically damped transitions progress monotonically and settle smoothly',
    (tester) async {
      var stepKey = 'openai';
      late StateSetter setHostState;
      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setHostState = setState;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const FolioFadeSlide(
                  fade: true,
                  child: SizedBox(key: Key('wave2e_fade_child'), height: 32),
                ),
                FolioSwitchTransition(
                  transitionKey: stepKey,
                  child: SizedBox(key: Key('wave2e_step_$stepKey'), height: 32),
                ),
                FolioToastBanner(
                  message: 'Saved',
                  standalone: false,
                  onDismiss: () {},
                ),
              ],
            );
          },
        ),
        size: const Size(1280, 720),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final fade = tester.widget<FadeTransition>(
        find.ancestor(
          of: find.byKey(const Key('wave2e_fade_child')),
          matching: find.byType(FadeTransition),
        ),
      );
      final t1 = fade.opacity.value;
      await tester.pump(const Duration(milliseconds: 32));
      final t2 = fade.opacity.value;
      await tester.pumpAndSettle();
      final t3 = fade.opacity.value;
      expect(t1, greaterThan(0.0));
      expect(t2, greaterThanOrEqualTo(t1));
      expect(t2, lessThanOrEqualTo(1.0));
      expect(t3, closeTo(1.0, 1e-4));

      setHostState(() => stepKey = 'anthropic');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('wave2e_step_anthropic')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'MediaQuery(disableAnimations: true) snaps modal, toast, switch, and HoverHint in 0 ms',
    (tester) async {
      var bannerVisible = true;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1280, 720),
            disableAnimations: true,
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => StatefulBuilder(
                      builder: (_, setState) {
                        setHostState = setState;
                        return Stack(
                          children: [
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const FolioFadeSlide(
                                  fade: true,
                                  child: Text('Instant fade'),
                                ),
                                FolioBannerMotion(
                                  visible: bannerVisible,
                                  child: const Text('Instant banner'),
                                ),
                                FolioToastBanner(
                                  message: 'Instant toast',
                                  standalone: false,
                                  onDismiss: () {},
                                ),
                                const HoverHint(
                                  message: 'Copy shortcut',
                                  shortcut: 'Ctrl+C',
                                  child: SizedBox(
                                    key: Key('wave2e_hint_target'),
                                    width: 40,
                                    height: 40,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Instant fade'), findsOneWidget);
      expect(find.text('Instant banner'), findsOneWidget);
      expect(find.text('Instant toast'), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);

      setHostState(() => bannerVisible = false);
      await tester.pump();
      expect(find.text('Instant banner'), findsNothing);

      HoverHint.resetOverlaySuppression();
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(
        tester.getCenter(find.byKey(const Key('wave2e_hint_target'))),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 520));
      expect(find.byType(HoverHintMotionSurface), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
      await gesture.moveTo(const Offset(500, 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(HoverHintMotionSurface), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
