import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'showcase_capture_helper.dart';
import 'showcase_chat_workspace.dart';
import 'showcase_directions.dart';
import 'showcase_specimens.dart';

void main() {
  test('style directions satisfy OKLCH hue and APCA Lc floors', () {
    final specs = <StyleDirectionSpec>[
      direction0BaselineDark(),
      direction1UmberPrecision(isDark: true),
      direction1UmberPrecision(isDark: false),
      direction2SepiaReadingRoom(isDark: true),
      direction2SepiaReadingRoom(isDark: false),
      direction3DraftingWorkbench(isDark: true),
      direction3DraftingWorkbench(isDark: false),
    ];

    for (final spec in specs) {
      final t = spec.theme;
      final bodyLc = spec.bodyApcaLc.abs();
      expect(bodyLc, greaterThanOrEqualTo(75.0), reason: '${spec.id} body Lc');
      final secondaryLc = BistreContrast.apcaAbsLc(
        t.inkSecondary.toARGB32(),
        t.bgCanvas.toARGB32(),
      );
      expect(
        secondaryLc,
        greaterThanOrEqualTo(60.0),
        reason: '${spec.id} secondary Lc',
      );
      if (t.isDark) {
        expect(bodyLc, lessThanOrEqualTo(90.0), reason: '${spec.id} halation');
      }
      final errHue = BistreOklch.fromArgb(t.statusErr.toARGB32()).h;
      expect(errHue, inInclusiveRange(18.0, 34.0), reason: '${spec.id} red H');
      final waxHue = BistreOklch.fromArgb(t.accentWax.toARGB32()).h;
      expect(waxHue, inInclusiveRange(48.0, 74.0), reason: '${spec.id} wax H');
    }

    final d2Dark = direction2SepiaReadingRoom(isDark: true);
    expect(d2Dark.bodyApcaLc.abs(), lessThanOrEqualTo(82.0));
  });

  testWidgets('render desktop dark and light showcase screenshots', (
    tester,
  ) async {
    await ensureShowcaseFontsLoaded();
    const desktop = Size(1440, 900);
    final cases = <(StyleDirectionSpec, String)>[
      (direction0BaselineDark(), 'desktop_dark_d0_baseline.png'),
      (
        direction1UmberPrecision(isDark: true),
        'desktop_dark_d1_umber_precision.png',
      ),
      (
        direction2SepiaReadingRoom(isDark: true),
        'desktop_dark_d2_sepia_reading_room.png',
      ),
      (
        direction3DraftingWorkbench(isDark: true),
        'desktop_dark_d3_drafting_workbench.png',
      ),
      (
        direction1UmberPrecision(isDark: false),
        'desktop_light_d1_umber_precision.png',
      ),
      (
        direction2SepiaReadingRoom(isDark: false),
        'desktop_light_d2_sepia_reading_room.png',
      ),
      (
        direction3DraftingWorkbench(isDark: false),
        'desktop_light_d3_drafting_workbench.png',
      ),
    ];

    for (final (spec, fileName) in cases) {
      await renderAndCaptureShowcase(
        tester,
        theme: spec.theme,
        logicalSize: desktop,
        fileName: fileName,
        child: ShowcaseDesktopWorkspace(spec: spec),
      );
    }
  });

  testWidgets('render mobile showcase screenshots with >= 44 dp targets', (
    tester,
  ) async {
    await ensureShowcaseFontsLoaded();
    const mobile = Size(390, 844);
    final cases = <(StyleDirectionSpec, String)>[
      (direction1UmberPrecision(isDark: true), 'mobile_d1_umber_precision.png'),
      (
        direction2SepiaReadingRoom(isDark: false),
        'mobile_d2_sepia_reading_room.png',
      ),
      (
        direction3DraftingWorkbench(isDark: true),
        'mobile_d3_drafting_workbench.png',
      ),
    ];

    for (final (spec, fileName) in cases) {
      await renderAndCaptureShowcase(
        tester,
        theme: spec.theme,
        logicalSize: mobile,
        fileName: fileName,
        child: ShowcaseMobileWorkspace(spec: spec),
      );
      for (final prefix in const <String>[
        'mobile_menu_',
        'mobile_new_',
        'mobile_add_',
        'mobile_mic_',
        'mobile_send_',
      ]) {
        final size = tester.getSize(
          find.byKey(ValueKey<String>('$prefix${spec.id}')),
        );
        expect(size.width, greaterThanOrEqualTo(44.0));
        expect(size.height, greaterThanOrEqualTo(44.0));
      }
    }
  });

  testWidgets('render component, token, and motion specimen sheets', (
    tester,
  ) async {
    await ensureShowcaseFontsLoaded();
    const sheetSize = Size(1440, 900);
    final d1 = direction1UmberPrecision(isDark: true);

    await renderAndCaptureShowcase(
      tester,
      theme: d1.theme,
      logicalSize: sheetSize,
      fileName: 'specimen_overlays_and_controls.png',
      child: SpecimenOverlaysAndControlsSheet(spec: d1),
    );

    final saveCenter = tester
        .getCenter(find.byKey(const ValueKey<String>('specimen_action_save')))
        .dy;
    final resetCenter = tester
        .getCenter(find.byKey(const ValueKey<String>('specimen_action_reset')))
        .dy;
    final deleteCenter = tester
        .getCenter(find.byKey(const ValueKey<String>('specimen_action_delete')))
        .dy;
    expect((saveCenter - resetCenter).abs(), lessThanOrEqualTo(1.5));
    expect((saveCenter - deleteCenter).abs(), lessThanOrEqualTo(1.5));

    await renderAndCaptureShowcase(
      tester,
      theme: d1.theme,
      logicalSize: sheetSize,
      fileName: 'specimen_tokens_and_motion.png',
      child: SpecimenTokensAndMotionSheet(
        directions: <StyleDirectionSpec>[
          direction0BaselineDark(),
          d1,
          direction2SepiaReadingRoom(isDark: false),
          direction3DraftingWorkbench(isDark: true),
        ],
      ),
    );
  });
}
