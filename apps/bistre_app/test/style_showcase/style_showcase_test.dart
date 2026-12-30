import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import 'concept_a_inkwell_manuscript.dart';
import 'concept_b_branching_loom.dart';
import 'concept_c_kiln_and_stone.dart';
import 'showcase_baseline_and_specimens.dart';
import 'showcase_primitives.dart';
import 'showcase_tokens.dart';

Directory _resolveOutputDir() {
  for (final candidate in const <String>[
    '../../docs/style_showcase',
    'docs/style_showcase',
  ]) {
    final parent = Directory(candidate).parent;
    if (parent.existsSync()) {
      final out = Directory(candidate);
      if (!out.existsSync()) {
        out.createSync(recursive: true);
      }
      return out;
    }
  }
  throw StateError(
    'Unable to locate docs/ directory from ${Directory.current.path}',
  );
}

Future<void> _pumpScene(
  WidgetTester tester,
  GlobalKey boundaryKey,
  Size size,
  Widget child,
) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(size: size),
        child: RepaintBoundary(
          key: boundaryKey,
          child: SizedBox(width: size.width, height: size.height, child: child),
        ),
      ),
    ),
  );
  await tester.pump();
}

void _assertBaselineFontSizes(WidgetTester tester, String sceneName) {
  final allowed = ShowcaseBaselineFonts.allowedSizes;
  var checkedCount = 0;
  for (final widget in tester.allWidgets) {
    if (widget is Text) {
      final size = widget.style?.fontSize;
      expect(
        size,
        isNotNull,
        reason:
            '$sceneName has Text("${widget.data}") without explicit baseline fontSize',
      );
      expect(
        allowed.contains(size),
        isTrue,
        reason:
            '$sceneName deviated from baseline fontSize: $size (allowed: $allowed)',
      );
      checkedCount++;
    } else if (widget is RichText) {
      void visit(InlineSpan span) {
        if (span is TextSpan) {
          final size = span.style?.fontSize;
          if (size != null) {
            expect(
              allowed.contains(size),
              isTrue,
              reason:
                  '$sceneName RichText span deviated from baseline fontSize: $size',
            );
            checkedCount++;
          }
          final children = span.children;
          if (children != null) {
            for (final child in children) {
              visit(child);
            }
          }
        }
      }

      visit(widget.text);
    }
  }
  expect(
    checkedCount,
    greaterThan(0),
    reason: '$sceneName rendered zero text nodes',
  );
}

void _assertActionBarAlignment(
  WidgetTester tester,
  String scope,
  List<String> ids,
) {
  final centers = <double>[
    for (final id in ids)
      tester.getCenter(find.byKey(actionBarItemKey(scope, id))).dy,
  ];
  final minCenter = centers.reduce((a, b) => a < b ? a : b);
  final maxCenter = centers.reduce((a, b) => a > b ? a : b);
  expect(
    maxCenter - minCenter,
    lessThanOrEqualTo(1.5),
    reason:
        'Action bar "$scope" vertical center delta exceeded 1.5 dp: $centers',
  );
}

Future<void> _captureScenePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  Directory outDir,
  String fileName,
) async {
  Uint8List? bytes;
  await tester.runAsync(() async {
    final renderObject =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final image = await renderObject.toImage();
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData != null) {
      bytes = byteData.buffer.asUint8List();
      final target = File('${outDir.path}/$fileName');
      if (!target.existsSync() ||
          !listEquals(target.readAsBytesSync(), bytes)) {
        target.writeAsBytesSync(bytes!);
      }
    }
  });
  expect(bytes, isNotNull, reason: 'Failed to rasterize $fileName');
}

void main() {
  test('tokens verify OKLCH hue bounds and APCA contrast floors', () {
    for (final palette in <ShowcasePalette>[
      ShowcasePalette.dark,
      ShowcasePalette.sepia,
    ]) {
      final t = palette.theme;
      for (final color in palette.structuralTokens) {
        final oklch = BistreOklch.fromArgb(color.toARGB32());
        if (oklch.c >= 0.005) {
          expect(
            oklch.h,
            inInclusiveRange(52.0, 68.0),
            reason:
                'Structural token $color drifted outside soot-brown hue 52..68: $oklch',
          );
        }
      }
      final critOklch = BistreOklch.fromArgb(palette.critical.toARGB32());
      expect(critOklch.h, inInclusiveRange(22.0, 30.0));

      final bodyLc = BistreContrast.apcaContrast(
        t.inkPrimary.toARGB32(),
        palette.canvas.toARGB32(),
      );
      expect(bodyLc.abs(), greaterThanOrEqualTo(75.0));
      if (palette.isDark) {
        expect(bodyLc, greaterThan(-90.0));
      }
      final labelLc = BistreContrast.apcaAbsLc(
        t.inkSecondary.toARGB32(),
        palette.surface.toARGB32(),
      );
      expect(labelLc, greaterThanOrEqualTo(60.0));
    }
  });

  testWidgets('renders all desktop dark and sepia concepts with locked fonts', (
    tester,
  ) async {
    await loadBundledFonts();
    final outDir = _resolveOutputDir();
    final scenes = <(String, String, Widget)>[
      (
        'desktop_dark_concept_a_inkwell_manuscript.png',
        'concept_a_dark',
        ConceptAInkwellManuscriptDesktop(palette: ShowcasePalette.dark),
      ),
      (
        'desktop_dark_concept_b_branching_loom.png',
        'concept_b_dark',
        ConceptBBranchingLoomDesktop(palette: ShowcasePalette.dark),
      ),
      (
        'desktop_dark_concept_c_kiln_and_stone.png',
        'concept_c_dark',
        ConceptCKilnAndStoneDesktop(palette: ShowcasePalette.dark),
      ),
      (
        'desktop_sepia_concept_a_inkwell_manuscript.png',
        'concept_a_sepia',
        ConceptAInkwellManuscriptDesktop(palette: ShowcasePalette.sepia),
      ),
      (
        'desktop_sepia_concept_b_branching_loom.png',
        'concept_b_sepia',
        ConceptBBranchingLoomDesktop(palette: ShowcasePalette.sepia),
      ),
      (
        'desktop_sepia_concept_c_kiln_and_stone.png',
        'concept_c_sepia',
        ConceptCKilnAndStoneDesktop(palette: ShowcasePalette.sepia),
      ),
    ];

    for (final (fileName, scope, widget) in scenes) {
      final key = GlobalKey();
      await _pumpScene(tester, key, const Size(1440, 900), widget);
      _assertBaselineFontSizes(tester, fileName);
      _assertActionBarAlignment(tester, scope, const <String>[
        'add',
        'model',
        'context',
        'mic',
        'send',
      ]);
      await _captureScenePng(tester, key, outDir, fileName);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'renders hero comparison, mobile triptych, and overlay specimens',
    (tester) async {
      await loadBundledFonts();
      final outDir = _resolveOutputDir();

      final heroKey = GlobalKey();
      await _pumpScene(
        tester,
        heroKey,
        const Size(1920, 1080),
        HeroComparisonBoard(palette: ShowcasePalette.dark),
      );
      _assertBaselineFontSizes(tester, 'hero_comparison_dark.png');
      await _captureScenePng(
        tester,
        heroKey,
        outDir,
        'hero_comparison_dark.png',
      );

      final mobileKey = GlobalKey();
      await _pumpScene(
        tester,
        mobileKey,
        const Size(1440, 900),
        const MobileConceptsTriptych(),
      );
      _assertBaselineFontSizes(tester, 'mobile_concepts_triptych.png');
      for (final (scope, id, minSize) in const <(String, String, double)>[
        ('mobile_a', 'sidebar', 44.0),
        ('mobile_a', 'send', 44.0),
        ('mobile_b', 'fork_node', 48.0),
        ('mobile_b', 'branch_a', 44.0),
        ('mobile_c', 'sidebar', 44.0),
        ('mobile_c', 'send', 44.0),
      ]) {
        final rect = tester.getRect(find.byKey(touchTargetKey(scope, id)));
        expect(rect.width, greaterThanOrEqualTo(minSize));
        expect(rect.height, greaterThanOrEqualTo(minSize));
      }
      await _captureScenePng(
        tester,
        mobileKey,
        outDir,
        'mobile_concepts_triptych.png',
      );

      final specimenKey = GlobalKey();
      await _pumpScene(
        tester,
        specimenKey,
        const Size(1440, 900),
        SpecimenInteractionsAndOverlays(palette: ShowcasePalette.dark),
      );
      _assertBaselineFontSizes(
        tester,
        'specimen_interactions_and_overlays.png',
      );
      _assertActionBarAlignment(tester, 'settings_specimen', const <String>[
        'test',
        'save',
        'status',
      ]);
      final dropdownRects = <Rect>[
        for (final id in const <String>['protocol', 'default_model', 'timeout'])
          tester.getRect(find.byKey(dropdownControlKey(id))),
      ];
      for (var i = 1; i < dropdownRects.length; i++) {
        expect(
          (dropdownRects[i].width - dropdownRects[0].width).abs(),
          lessThanOrEqualTo(0.5),
        );
        expect(
          (dropdownRects[i].right - dropdownRects[0].right).abs(),
          lessThanOrEqualTo(0.5),
        );
      }
      await _captureScenePng(
        tester,
        specimenKey,
        outDir,
        'specimen_interactions_and_overlays.png',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
