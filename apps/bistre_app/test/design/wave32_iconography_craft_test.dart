import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrap({
  required Widget child,
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  double textScale = 1.0,
}) => MediaQuery(
  data: MediaQueryData(
    disableAnimations: disableAnimations,
    textScaler: TextScaler.linear(textScale),
  ),
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme ?? BistreThemeData.warmSepia,
      child: Center(child: child),
    ),
  ),
);

void main() {
  testWidgets(
    'Wave 32: all 58 BistreUiIcon .vec assets exist and RTL mirrors directional glyphs',
    (tester) async {
      for (final icon in BistreUiIcon.values) {
        final file = File(icon.assetPath);
        expect(file.existsSync(), isTrue, reason: icon.assetPath);
        expect(file.lengthSync(), greaterThan(32), reason: icon.assetPath);
      }

      const directional = <BistreUiIcon>[
        BistreUiIcon.arrowBack,
        BistreUiIcon.chevronStart,
        BistreUiIcon.chevronEnd,
        BistreUiIcon.send,
        BistreUiIcon.wrap,
        BistreUiIcon.volume,
        BistreUiIcon.sidebar,
        BistreUiIcon.reply,
        BistreUiIcon.rewind,
        BistreUiIcon.exportIcon,
        BistreUiIcon.queue,
        BistreUiIcon.branchTree,
      ];
      const symmetric = <BistreUiIcon>[
        BistreUiIcon.plus,
        BistreUiIcon.search,
        BistreUiIcon.settings,
        BistreUiIcon.check,
        BistreUiIcon.close,
        BistreUiIcon.pin,
      ];

      await tester.pumpWidget(
        _wrap(
          direction: TextDirection.rtl,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final icon in <BistreUiIcon>[...directional, ...symmetric])
                BistreIcon(icon, size: 16),
            ],
          ),
        ),
      );
      await tester.pump();

      final flipped = tester
          .widgetList<Transform>(find.byType(Transform))
          .where((t) => t.transform.storage[0] == -1.0)
          .length;
      expect(flipped, directional.length);
      for (final icon in directional) {
        expect(icon.mirrorsInRtl, isTrue, reason: icon.fileStem);
      }
      for (final icon in symmetric) {
        expect(icon.mirrorsInRtl, isFalse, reason: icon.fileStem);
      }
    },
  );

  testWidgets(
    'Wave 32: BistreMorphIcon animates GPU Scale+Fade without saveLayer and snaps under reduced motion',
    (tester) async {
      await tester.pumpWidget(
        _wrap(child: const BistreMorphIcon(BistreUiIcon.pin, size: 16)),
      );
      expect(find.byType(ScaleTransition), findsNothing);
      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ColorFiltered), findsNothing);

      await tester.pumpWidget(
        _wrap(child: const BistreMorphIcon(BistreUiIcon.pinFilled, size: 16)),
      );
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.byType(ScaleTransition), findsOneWidget);
      expect(find.byType(FadeTransition), findsOneWidget);
      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ColorFiltered), findsNothing);

      await tester.pumpAndSettle();
      expect(find.byType(ScaleTransition), findsNothing);

      await tester.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: const BistreMorphIcon(BistreUiIcon.send, size: 16),
        ),
      );
      await tester.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: const BistreMorphIcon(BistreUiIcon.stop, size: 16),
        ),
      );
      expect(find.byType(ScaleTransition), findsNothing);
      expect(find.byType(FadeTransition), findsNothing);
    },
  );

  testWidgets(
    'Wave 32: FolioTopBanner and FolioToastBanner render unboxed semantic glyphs across themes, RTL, and 320 dp @ 200%',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final themes = <BistreThemeData>[
        BistreThemeData.warmSepia,
        BistreThemeData.warmDark,
        BistreThemeData.resolve(isDark: false, highContrast: true),
        BistreThemeData.resolve(isDark: true, highContrast: true),
      ];
      for (final theme in themes) {
        await tester.pumpWidget(
          _wrap(
            theme: theme,
            direction: TextDirection.rtl,
            textScale: 2.0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const FolioTopBanner(
                  visible: true,
                  icon: BistreUiIcon.download,
                  message: 'Update ready',
                  reduceMotionOverride: true,
                ),
                const SizedBox(height: 8),
                FolioToastBanner(
                  message: 'Copied',
                  dotColor: theme.statusOk,
                  reduceMotionOverride: true,
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        final topIcon = tester.widget<BistreIcon>(
          find.descendant(
            of: find.byType(FolioTopBanner),
            matching: find.byType(BistreIcon),
          ),
        );
        final toastIcon = tester.widget<BistreIcon>(
          find.descendant(
            of: find.byType(FolioToastBanner),
            matching: find.byType(BistreIcon),
          ),
        );
        expect(topIcon.size, 14);
        expect(toastIcon.size, 14);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 32: BistreStatusMarkPainter and WaxSealBadge guard non-finite sizes and render all shapes',
    (tester) async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      for (final shape in BistreStatusShape.values) {
        final painter = BistreStatusMarkPainter(
          shape: shape,
          color: BistreThemeData.warmSepia.accentWax,
          innerColor: BistreThemeData.warmSepia.onAccentWax,
        );
        painter.paint(canvas, Size.zero);
        painter.paint(canvas, const Size(double.infinity, 12));
        painter.paint(canvas, const Size(14, 14));
      }
      recorder.endRecording().dispose();

      await tester.pumpWidget(
        _wrap(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final status in WaxSealStatus.values)
                WaxSealBadge(label: status.name, status: status),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(WaxSealBadge), findsNWidgets(4));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 32: settings.vec gear and inner circle are centered at viewBox center',
    (tester) async {
      final info = await tester.runAsync(
        () => EngravedIcon.loadPicture(BistreUiIcon.settings.assetPath),
      );
      expect(info, isNotNull);
      expect(info!.size, const Size(24, 24));

      const side = 96;
      final recorder = ui.PictureRecorder();
      Canvas(recorder)
        ..scale(side / info.size.width, side / info.size.height)
        ..drawPicture(info.picture);
      final scaled = recorder.endRecording();
      addTearDown(scaled.dispose);

      final rgba = await tester.runAsync(() async {
        final image = await scaled.toImage(side, side);
        try {
          return await image.toByteData();
        } finally {
          image.dispose();
        }
      });
      expect(rgba, isNotNull);

      var sumX = 0.0;
      var sumY = 0.0;
      var weight = 0.0;
      var minX = side;
      var maxX = -1;
      var minY = side;
      var maxY = -1;
      for (var y = 0; y < side; y++) {
        for (var x = 0; x < side; x++) {
          final alpha = rgba!.getUint8((y * side + x) * 4 + 3);
          if (alpha > 16) {
            final w = alpha / 255.0;
            sumX += (x + 0.5) * w;
            sumY += (y + 0.5) * w;
            weight += w;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
          }
        }
      }
      expect(weight, greaterThan(100));
      final centroidX = sumX / weight;
      final centroidY = sumY / weight;
      final bboxCenterX = (minX + maxX + 1) / 2.0;
      final bboxCenterY = (minY + maxY + 1) / 2.0;
      expect((centroidX - side / 2).abs(), lessThan(0.5));
      expect((centroidY - side / 2).abs(), lessThan(0.5));
      expect((bboxCenterX - side / 2).abs(), lessThan(0.6));
      expect((bboxCenterY - side / 2).abs(), lessThan(0.6));
    },
  );
}
