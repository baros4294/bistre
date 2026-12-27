import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/demo_pointer_overlay.dart';
import '../support/shell_harness.dart' show configureTestView;

void main() {
  group('DemoPointerController physics and trajectories', () {
    test(
      'moveTo eases smoothly along cubic trajectory with subtle arc',
      () async {
        final ctrl = DemoPointerController(
          initialPosition: const Offset(100, 200),
          initiallyVisible: true,
        );
        addTearDown(ctrl.dispose);

        final samples = <Offset>[];
        await ctrl.moveTo(
          const Offset(500, 200),
          frames: 20,
          arcHeight: 20.0,
          onFrame: () async => samples.add(ctrl.position),
        );

        expect(samples.length, 20);
        expect(samples.first.dx, greaterThan(100));
        expect(samples.first.dx, lessThan(140));
        expect(samples[9].dy, lessThan(200));
        expect(samples.last.dx, closeTo(500, 0.01));
        expect(samples.last.dy, closeTo(200, 0.01));
        expect(ctrl.velocity, Offset.zero);
      },
    );

    test('desktop click compresses scale to ~0.90, emits hairline ring, and recovers', () async {
      final ctrl = DemoPointerController(
        initialPosition: const Offset(320, 180),
        initiallyVisible: true,
      );
      addTearDown(ctrl.dispose);

      var minScale = 1.0;
      var sawRing = false;
      await ctrl.click(
        downFrames: 8,
        settleFrames: 24,
        onFrame: () async {
          if (ctrl.pressScale < minScale) minScale = ctrl.pressScale;
          if (ctrl.rings.isNotEmpty) sawRing = true;
        },
      );

      expect(sawRing, isTrue);
      expect(minScale, lessThan(0.95));
      expect(minScale, greaterThanOrEqualTo(0.89));
      expect(ctrl.pressScale, closeTo(1.0, 0.01));
      expect(ctrl.rings, isEmpty);
      expect(ctrl.pressed, isFalse);
    });

    test(
      'mobile tap compresses 1.08 -> 0.92 and releases with 0.92 -> 1.35 fade',
      () async {
        final ctrl = DemoPointerController();
        addTearDown(ctrl.dispose);

        ctrl.pressDown(at: const Offset(180, 420));
        expect(ctrl.touchDown, isTrue);
        expect(ctrl.touchScale, closeTo(1.08, 0.001));
        expect(ctrl.touchAlpha, closeTo(1.0, 0.001));

        for (var i = 0; i < 6; i++) {
          ctrl.advanceFrame();
        }
        expect(ctrl.touchScale, closeTo(0.92, 0.01));

        ctrl.release();
        var peakReleaseScale = 0.0;
        for (var i = 0; i < 14; i++) {
          ctrl.advanceFrame();
          if (ctrl.touchScale > peakReleaseScale) {
            peakReleaseScale = ctrl.touchScale;
          }
        }
        expect(peakReleaseScale, closeTo(1.35, 0.02));
        expect(ctrl.touchAlpha, closeTo(0.0, 0.001));
        expect(ctrl.touchDown, isFalse);
      },
    );

    test(
      'mobile swipe records velocity-aligned trail and decays cleanly to zero',
      () async {
        final ctrl = DemoPointerController();
        addTearDown(ctrl.dispose);

        var maxTrail = 0;
        var maxSpeed = 0.0;
        await ctrl.swipe(
          const Offset(180, 620),
          const Offset(180, 260),
          dragFrames: 20,
          holdStartFrames: 2,
          releaseFrames: 14,
          onFrame: () async {
            if (ctrl.trail.length > maxTrail) maxTrail = ctrl.trail.length;
            final speed = ctrl.velocity.distance;
            if (speed > maxSpeed) maxSpeed = speed;
          },
        );

        expect(maxTrail, greaterThanOrEqualTo(4));
        expect(maxSpeed, greaterThan(100.0));
        expect(ctrl.trail, isEmpty);
        expect(ctrl.touchAlpha, closeTo(0.0, 0.001));
      },
    );
  });

  group('DemoPointerOverlay and DemoTouchOverlay painters', () {
    test('painters use crisp white fills with high-contrast dark outlines and drop shadows', () {
      expect(DemoDesktopPointerPainter.kCursorFill, const Color(0xFFFFFFFF));
      expect(DemoDesktopPointerPainter.kCursorBorder, const Color(0xFF0D0D0D));
      expect(DemoDesktopPointerPainter.kCursorBorder.a, closeTo(1.0, 0.001));
      expect(
        DemoDesktopPointerPainter.kCursorBorderStrokeWidth,
        closeTo(1.5, 0.001),
      );
      expect(
        DemoDesktopPointerPainter.kCursorShadowAmbient.a,
        greaterThan(0.05),
      );
      expect(
        DemoDesktopPointerPainter.kCursorShadowContact.a,
        greaterThan(0.05),
      );

      expect(DemoMobileTouchPainter.kTouchFill, const Color(0xFFFFFFFF));
      expect(DemoMobileTouchPainter.kTouchBorder, const Color(0xFF0D0D0D));
      expect(
        DemoMobileTouchPainter.kTouchBorderStrokeWidth,
        closeTo(1.5, 0.001),
      );
      expect(
        DemoMobileTouchPainter.kTouchRingActiveOpacity,
        greaterThanOrEqualTo(0.85),
      );
      expect(
        DemoMobileTouchPainter.kRippleBorderOpacity,
        greaterThanOrEqualTo(0.75),
      );
      expect(
        DemoMobileTouchPainter.kWakeBorderOpacity,
        greaterThanOrEqualTo(0.75),
      );
      expect(DemoMobileTouchPainter.kTouchShadow, const Color(0xFF000000));
    });

    test('painters guard non-finite and empty sizes without throwing', () {
      final ctrl = DemoPointerController(
        initialPosition: const Offset(40, 40),
        initiallyVisible: true,
      );
      addTearDown(ctrl.dispose);
      ctrl.pressDown(emitClickRing: true);

      final desktop = DemoDesktopPointerPainter(
        controller: ctrl,
        isDark: false,
        accentRingColor: BistreThemeData.warmSepia.accentBrass,
        devicePixelRatio: 1.5,
      );
      final mobile = DemoMobileTouchPainter(
        controller: ctrl,
        isDark: true,
        inkColor: BistreThemeData.warmDark.inkPrimary,
        accentColor: BistreThemeData.warmDark.accentBrass,
        devicePixelRatio: 3.0,
      );

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      for (final badSize in const <Size>[
        Size.zero,
        Size.infinite,
        Size(double.nan, 100),
        Size(100, double.infinity),
      ]) {
        desktop.paint(canvas, badSize);
        mobile.paint(canvas, badSize);
      }
      final picture = recorder.endRecording();
      picture.dispose();
      expect(ctrl.visible, isTrue);
    });

    testWidgets('desktop overlay renders arrow, hand, and ibeam at 1920x1080', (
      tester,
    ) async {
      configureTestView(tester, const Size(1920, 1080));
      tester.view.devicePixelRatio = 1.0;

      final ctrl = DemoPointerController(
        initialPosition: const Offset(960, 540),
        initiallyVisible: true,
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        BistreTheme(
          data: BistreThemeData.warmSepia,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: DemoPointerOverlay(
              controller: ctrl,
              child: ColoredBox(color: BistreThemeData.warmSepia.bgCanvas),
            ),
          ),
        ),
      );

      for (final variant in DemoPointerVariant.values) {
        ctrl.setVariant(variant);
        ctrl.pressDown(emitClickRing: true);
        ctrl.advanceFrame();
        await tester.pump();
        ctrl.release();
        ctrl.advanceFrame();
        await tester.pump();
      }

      expect(find.byType(DemoPointerOverlay), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('mobile touch overlay renders cleanly at 1080x2340 (3.0 DPR)', (
      tester,
    ) async {
      configureTestView(tester, const Size(1080, 2340));
      tester.view.devicePixelRatio = 3.0;

      final ctrl = DemoPointerController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        BistreTheme(
          data: BistreThemeData.warmDark,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: DemoTouchOverlay(
              controller: ctrl,
              child: ColoredBox(color: BistreThemeData.warmDark.bgCanvas),
            ),
          ),
        ),
      );

      await ctrl.swipe(
        const Offset(180, 560),
        const Offset(180, 240),
        dragFrames: 10,
        releaseFrames: 8,
        onFrame: () => tester.pump(const Duration(milliseconds: 16)),
      );

      expect(find.byType(DemoTouchOverlay), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'overlays render cleanly across light and dark themes with press and release ripple',
      (tester) async {
        configureTestView(tester, const Size(1080, 1920));
        tester.view.devicePixelRatio = 3.0;

        for (final theme in <BistreThemeData>[
          BistreThemeData.warmSepia,
          BistreThemeData.warmDark,
          BistreThemeData.resolve(isDark: true, themeId: 'pure_black'),
        ]) {
          final ctrl = DemoPointerController(
            initialPosition: const Offset(180, 320),
            initiallyVisible: true,
          );
          await tester.pumpWidget(
            BistreTheme(
              data: theme,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: DemoPointerOverlay(
                  controller: ctrl,
                  child: DemoTouchOverlay(
                    controller: ctrl,
                    child: ColoredBox(color: theme.bgCanvas),
                  ),
                ),
              ),
            ),
          );

          await ctrl.tap(
            const Offset(180, 320),
            holdFrames: 4,
            releaseFrames: 6,
            onFrame: () => tester.pump(const Duration(milliseconds: 16)),
          );
          expect(tester.takeException(), isNull);
          ctrl.dispose();
        }
      },
    );

    testWidgets('overlays mount cleanly without an ancestor Directionality', (
      tester,
    ) async {
      final ctrl = DemoPointerController(
        initialPosition: const Offset(20, 20),
        initiallyVisible: true,
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        DemoPointerOverlay(
          controller: ctrl,
          child: DemoTouchOverlay(
            controller: ctrl,
            child: const SizedBox.expand(),
          ),
        ),
      );

      expect(find.byType(DemoPointerOverlay), findsOneWidget);
      expect(find.byType(DemoTouchOverlay), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
