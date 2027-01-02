import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_diagram_model.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_diagram_painter.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import 'ui_guard_helpers.dart';

/// Minimal [Canvas] proxy delegating to a real [ui.Canvas] while counting draw
/// operations and catching expensive `MaskFilter.blur` or `RSuperellipse` calls.
class _CountingCanvas implements Canvas {
  _CountingCanvas(this._inner);

  final Canvas _inner;
  int totalOps = 0;
  int drawLineOps = 0;
  int drawPointsOps = 0;
  int maskFilterBlurOps = 0;
  int rSuperellipseOps = 0;

  void _inspectPaint(Paint paint) {
    if (paint.maskFilter != null) maskFilterBlurOps++;
  }

  @override
  void drawRect(Rect rect, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawRect(rect, paint);
  }

  @override
  void drawRRect(RRect rrect, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawRRect(rrect, paint);
  }

  @override
  void drawDRRect(RRect outer, RRect inner, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawDRRect(outer, inner, paint);
  }

  @override
  void drawRSuperellipse(RSuperellipse rsuperellipse, Paint paint) {
    totalOps++;
    rSuperellipseOps++;
    _inspectPaint(paint);
    _inner.drawRSuperellipse(rsuperellipse, paint);
  }

  @override
  void drawCircle(Offset c, double radius, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawCircle(c, radius, paint);
  }

  @override
  void drawOval(Rect rect, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawOval(rect, paint);
  }

  @override
  void drawLine(Offset p1, Offset p2, Paint paint) {
    totalOps++;
    drawLineOps++;
    _inspectPaint(paint);
    _inner.drawLine(p1, p2, paint);
  }

  @override
  void drawPath(Path path, Paint paint) {
    totalOps++;
    _inspectPaint(paint);
    _inner.drawPath(path, paint);
  }

  @override
  void drawRawPoints(ui.PointMode pointMode, Float32List points, Paint paint) {
    totalOps++;
    drawPointsOps++;
    _inspectPaint(paint);
    _inner.drawRawPoints(pointMode, points, paint);
  }

  @override
  void drawPoints(ui.PointMode pointMode, List<Offset> points, Paint paint) {
    totalOps++;
    drawPointsOps++;
    _inspectPaint(paint);
    _inner.drawPoints(pointMode, points, paint);
  }

  @override
  void clipRSuperellipse(
    RSuperellipse rsuperellipse, {
    bool doAntiAlias = true,
  }) {
    rSuperellipseOps++;
    _inner.clipRSuperellipse(rsuperellipse, doAntiAlias: doAntiAlias);
  }

  @override
  void save() {
    totalOps++;
    _inner.save();
  }

  @override
  void restore() {
    totalOps++;
    _inner.restore();
  }

  @override
  void translate(double dx, double dy) {
    totalOps++;
    _inner.translate(dx, dy);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Function.apply(
    _delegate(invocation),
    invocation.positionalArguments,
    invocation.namedArguments,
  );

  Function _delegate(Invocation inv) {
    final name = inv.memberName;
    if (name == #clipRect) return _inner.clipRect;
    if (name == #clipRRect) return _inner.clipRRect;
    if (name == #clipPath) return _inner.clipPath;
    if (name == #drawParagraph) return _inner.drawParagraph;
    if (name == #drawImage) return _inner.drawImage;
    if (name == #drawImageRect) return _inner.drawImageRect;
    if (name == #drawArc) return _inner.drawArc;
    if (name == #scale) return _inner.scale;
    if (name == #rotate) return _inner.rotate;
    if (name == #transform) return _inner.transform;
    if (name == #drawColor) return _inner.drawColor;
    if (name == #drawPaint) return _inner.drawPaint;
    throw UnsupportedError('Unhandled Canvas method: $name');
  }
}

_CountingCanvas _recordPainter(CustomPainter painter, Size size) {
  final recorder = ui.PictureRecorder();
  final spy = _CountingCanvas(Canvas(recorder));
  painter.paint(spy, size);
  recorder.endRecording().dispose();
  return spy;
}

void main() {
  testWidgets(
    'Render Guard 1: BistrePaperAtmosphere uses <= 10 Canvas ops at 1080p with zero RepaintBoundary',
    (tester) async {
      await pumpThemed(
        tester,
        const SizedBox(
          width: 1920,
          height: 1080,
          child: BistrePaperAtmosphere(child: SizedBox.expand()),
        ),
        size: const Size(1920, 1080),
        settle: true,
      );

      expect(
        find.descendant(
          of: find.byType(BistrePaperAtmosphere),
          matching: find.byType(RepaintBoundary),
        ),
        findsNothing,
        reason: 'BistrePaperAtmosphere must paint via 1-call ImageShader without allocating a full-viewport RepaintBoundary.',
      );

      final customPaint = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(BistrePaperAtmosphere),
          matching: find.byType(CustomPaint),
        ),
      );
      final spy = _recordPainter(customPaint.painter!, const Size(1920, 1080));
      expect(
        spy.totalOps,
        lessThanOrEqualTo(10),
        reason:
            'Paper grain must tile via ImageShader in O(1) ops, never a per-tile point/line loop (got ${spy.totalOps}).',
      );
      expect(spy.drawPointsOps, 0);
      expect(spy.drawLineOps, 0);
    },
  );

  testWidgets(
    'Render Guard 2: FolioCarvedWell, BistreSwitch, BistreSlider, and MermaidDiagramPainter use zero MaskFilter.blur and zero RSuperellipse',
    (tester) async {
      await pumpThemed(
        tester,
        Column(
          children: [
            const SizedBox(
              width: 320,
              height: 44,
              child: FolioCarvedWell(child: SizedBox.expand()),
            ),
            BistreSwitch(
              value: true,
              semanticsLabel: 'Switch',
              onChanged: (_) {},
            ),
            BistreSlider(
              value: 0.5,
              min: 0,
              max: 1,
              tickCount: 4,
              semanticsLabel: 'Slider',
              onChanged: (_) {},
            ),
          ],
        ),
        size: const Size(480, 300),
        settle: true,
      );

      for (final finder in <Finder>[
        find.descendant(
          of: find.byType(FolioCarvedWell),
          matching: find.byType(CustomPaint),
        ),
        find.descendant(
          of: find.byType(BistreSwitch),
          matching: find.byType(CustomPaint),
        ),
        find.descendant(
          of: find.byType(BistreSlider),
          matching: find.byType(CustomPaint),
        ),
      ]) {
        final cp = tester.widget<CustomPaint>(finder.first);
        if (cp.painter != null) {
          final spy = _recordPainter(cp.painter!, const Size(320, 44));
          expect(
            spy.maskFilterBlurOps,
            0,
            reason: '${cp.painter.runtimeType} must not use MaskFilter.blur',
          );
          expect(
            spy.rSuperellipseOps,
            0,
            reason: '${cp.painter.runtimeType} must not use RSuperellipse',
          );
        }
        if (cp.foregroundPainter != null) {
          final spy = _recordPainter(
            cp.foregroundPainter!,
            const Size(320, 44),
          );
          expect(
            spy.maskFilterBlurOps,
            0,
            reason:
                '${cp.foregroundPainter.runtimeType} must not use MaskFilter.blur',
          );
          expect(
            spy.rSuperellipseOps,
            0,
            reason:
                '${cp.foregroundPainter.runtimeType} must not use RSuperellipse',
          );
        }
      }

      const diagram = ParsedMermaidDiagram(
        kind: 'flowchart',
        horizontal: true,
        nodes: <MermaidDiagramNode>[
          MermaidDiagramNode(id: 'A', label: 'Start'),
          MermaidDiagramNode(id: 'B', label: 'End'),
        ],
        edges: <MermaidDiagramEdge>[
          MermaidDiagramEdge(from: 'A', to: 'B', label: 'next'),
        ],
      );
      final mermaidSpy = _recordPainter(
        const MermaidDiagramPainter(
          source: 'graph LR; A-->B',
          diagram: diagram,
          theme: BistreThemeData.warmDark,
          layout: (
            seqBoxHeight: 36.0,
            graphNodeHeight: 44.0,
            edgeLabelHeight: 18.0,
            textScale: 1.0,
            canvasSize: Size(420, 180),
          ),
          canvasBg: Color(0xFF1B1713),
        ),
        const Size(420, 180),
      );
      expect(mermaidSpy.maskFilterBlurOps, 0);
      expect(mermaidSpy.rSuperellipseOps, 0);
    },
  );

  testWidgets(
    'Render Guard 3: Desktop Chat and Settings have zero ClipRSuperellipse, zero RoundedSuperellipseBorder, and <= 2 blurred BoxShadows per box',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        gateway: seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      configureTestView(tester, const Size(1440, 900));
      await tester.pumpAndSettle();

      void auditTree(String label) {
        expect(
          find.byType(ClipRSuperellipse),
          findsNothing,
          reason:
              '$label must use Skia-fast ClipRRect instead of ClipRSuperellipse',
        );
        for (final element in find.byType(DecoratedBox).evaluate()) {
          final dec = (element.widget as DecoratedBox).decoration;
          List<BoxShadow>? shadows;
          if (dec is ShapeDecoration) {
            expect(
              dec.shape,
              isNot(isA<RoundedSuperellipseBorder>()),
              reason:
                  '$label must not use RoundedSuperellipseBorder (forces SkPath blur on Skia)',
            );
            shadows = dec.shadows;
          } else if (dec is BoxDecoration) {
            shadows = dec.boxShadow;
          }
          if (shadows != null) {
            final blurred = shadows.where((s) => s.blurRadius > 0).toList();
            expect(
              blurred.length,
              lessThanOrEqualTo(2),
              reason:
                  '$label has ${blurred.length} blurred BoxShadows on one box (max 2)',
            );
            for (final s in blurred) {
              expect(
                s.blurRadius,
                lessThanOrEqualTo(22.0),
                reason:
                    '$label BoxShadow blurRadius ${s.blurRadius} exceeds 22 px cap',
              );
            }
          }
        }
      }

      auditTree('Desktop Chat');
      harness.controller.settingsController.openSettings(SettingsTab.general);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsWorkspace), findsOneWidget);
      auditTree('Desktop Settings General');
    },
  );

  test('Render Guard 4: BistreAccentOption.presets are distinct and match warmDark accentBrass', () {
    final seen = <(int, int)>{};
    for (final preset in BistreAccentOption.presets) {
      final pair = (
        preset.dayPrimary.toARGB32(),
        preset.nightPrimary.toARGB32(),
      );
      expect(
        seen.add(pair),
        isTrue,
        reason:
            'Accent preset ${preset.id} duplicates another preset primary pair.',
      );
    }
    expect(
      BistreAccentOption.byId('brass').nightBrass.toARGB32(),
      BistreThemeData.warmDark.accentBrass.toARGB32(),
      reason: 'Burnished Brass nightBrass must match warmDark.accentBrass (#E8B876).',
    );
  });

  testWidgets(
    'Render Guard 5: Composer tray is carved in at rest, pops out on hover or focus, and houses a raised ComposerModelPill keycap',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        gateway: seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      configureTestView(tester, const Size(1440, 900));
      await tester.pumpAndSettle();

      // Unfocus composer so it rests idle.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      final deckFinder = find.byType(BistreComposerDeck);
      expect(
        deckFinder,
        findsOneWidget,
        reason: 'bistreComposerSheet must render stateful BistreComposerDeck.',
      );
      // At rest: carved into the canvas (zero outer BoxShadows on deck shell).
      List<BoxShadow> deckShadows() {
        final boxes = find.descendant(
          of: deckFinder,
          matching: find.byType(DecoratedBox),
        );
        final dec = tester.widget<DecoratedBox>(boxes.first).decoration;
        return dec is BoxDecoration
            ? (dec.boxShadow ?? const <BoxShadow>[])
            : const <BoxShadow>[];
      }

      expect(
        deckShadows().where((s) => s.blurRadius > 0),
        isEmpty,
        reason: 'Idle composer must sit carved in with zero outer drop shadow.',
      );

      // Desktop ComposerModelPill sits inside the carved tray as a raised pushable keycap.
      final pillFinder = find.byType(ComposerModelPill);
      expect(pillFinder, findsOneWidget);
      expect(
        find.descendant(of: pillFinder, matching: find.byType(FolioCarvedWell)),
        findsNothing,
        reason: 'Desktop ComposerModelPill must sit raised inside the carved composer tray, not double-carved.',
      );

      // Hover over composer: smoothly pops out with outer elevation shadows.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(deckFinder));
      await tester.pumpAndSettle();
      expect(
        deckShadows().where((s) => s.blurRadius > 0),
        isNotEmpty,
        reason: 'Hovered composer must pop out with lifted elevation shadows.',
      );

      // Move pointer away: settles back carved in.
      await mouse.moveTo(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(
        deckShadows().where((s) => s.blurRadius > 0),
        isEmpty,
        reason: 'Unhovered, unfocused composer must return carved in.',
      );
    },
  );

  testWidgets(
    'Render Guard 6: Welcome desk never renders duplicate assistant title and subtitle',
    (tester) async {
      final gw = seedBranchedGateway();
      await gw.updateAssistant(
        assistantId: 'default_assistant',
        name: 'General',
        roleSubtitle: '',
      );
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);
      configureTestView(tester, const Size(1440, 900));
      await harness.controller.threadController.createNewFolio();
      await tester.pumpAndSettle();

      final welcome = find.byKey(const Key('folio_welcome_canvas'));
      expect(welcome, findsOneWidget);
      expect(
        find.descendant(of: welcome, matching: find.text('General')),
        findsOneWidget,
        reason: 'Welcome desk must not repeat "General" as both display title and colophon subtitle.',
      );
    },
  );

  testWidgets(
    'Render Guard 7: BistreSettingsSection keeps subtle raised cardstock without per-section RepaintBoundary or double ClipRRect',
    (tester) async {
      await pumpThemed(
        tester,
        const BistreSettingsSection(
          title: 'Appearance',
          children: [SizedBox(height: 40), SizedBox(height: 40)],
        ),
        size: const Size(640, 300),
        settle: true,
      );

      final section = find.byType(BistreSettingsSection);
      expect(
        find.descendant(of: section, matching: find.byType(RepaintBoundary)),
        findsNothing,
      );
      expect(
        find.descendant(of: section, matching: find.byType(ClipRRect)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Render Guard 8: Sidebar tab and scope switches never notify chat feed, composer, or header stores',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        gateway: seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      final ctrl = harness.controller;
      var feedHits = 0, composerHits = 0, headerHits = 0, sidebarHits = 0;
      void onFeed() => feedHits++;
      void onComposer() => composerHits++;
      void onHeader() => headerHits++;
      void onSidebar() => sidebarHits++;
      ctrl.stores.feed.addListener(onFeed);
      ctrl.stores.composer.addListener(onComposer);
      ctrl.stores.header.addListener(onHeader);
      ctrl.stores.sidebar.addListener(onSidebar);
      addTearDown(() {
        ctrl.stores.feed.removeListener(onFeed);
        ctrl.stores.composer.removeListener(onComposer);
        ctrl.stores.header.removeListener(onHeader);
        ctrl.stores.sidebar.removeListener(onSidebar);
      });

      ctrl.settingsController.setSidebarTab(SidebarTab.assistant);
      ctrl.settingsController.setSidebarTab(SidebarTab.pinned);
      ctrl.settingsController.setSidebarTab(SidebarTab.chat);
      ctrl.settingsController.setSidebarThreadScope(
        SidebarThreadScope.archived,
      );
      ctrl.settingsController.setSidebarThreadScope(SidebarThreadScope.active);
      await tester.pumpAndSettle();

      expect(sidebarHits, greaterThanOrEqualTo(5));
      expect(feedHits, 0, reason: 'Sidebar tab switch must not rebuild feed.');
      expect(
        composerHits,
        0,
        reason: 'Sidebar tab switch must not rebuild composer.',
      );
      expect(
        headerHits,
        0,
        reason: 'Sidebar tab switch must not rebuild header.',
      );
    },
  );

  testWidgets(
    'Render Guard 9: Overlay SidebarDock slide performs zero mid-flight content relayouts while docked resizes 1:1',
    (tester) async {
      var open = false;
      var contentLayouts = 0;
      late StateSetter setHostState;

      await pumpThemed(
        tester,
        SizedBox(
          width: 600,
          height: 700,
          child: StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return SidebarDock(
                open: open,
                minDockedContentWidth: 480,
                sidebar: const SizedBox(width: 260, child: SizedBox.expand()),
                child: LayoutBuilder(
                  builder: (_, constraints) {
                    contentLayouts++;
                    return SizedBox.expand(
                      child: Text('${constraints.maxWidth.round()}'),
                    );
                  },
                ),
              );
            },
          ),
        ),
        size: const Size(600, 700),
        settle: true,
      );

      contentLayouts = 0;
      setHostState(() => open = true);
      await tester.pump();
      // Step across 6 intermediate 16 ms animation frames while opening overlay.
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(
        contentLayouts,
        lessThanOrEqualTo(1),
        reason:
            'Overlay sidebar slide must translate GPU layers without per-frame content relayout (saw $contentLayouts).',
      );
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Render Guard 10: CriticallyDampedMotionDriver clamps a 120 ms first-frame mount stall',
    (tester) async {
      late CriticallyDampedMotionDriver driver;
      await tester.pumpWidget(
        _DriverHost(
          onCreated: (vsync) {
            driver = CriticallyDampedMotionDriver(
              vsync: vsync,
              openSpring: CriticallyDampedMotionDriver.springForDuration(
                BistreMotion.open,
              ),
            );
          },
        ),
      );
      addTearDown(() => driver.dispose());

      driver.animateTo(1.0, reduced: false);
      await tester.pump(); // t = 0
      // Simulate a heavy 120 ms Frame-0 mount stall (normally eats 90%+ of 180 ms spring).
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        driver.value,
        lessThan(0.55),
        reason:
            'First-frame mount stall must be clamped so spring plays smoothly (got ${driver.value}).',
      );
      await tester.pumpAndSettle();
      expect(driver.value, 1.0);
    },
  );

  testWidgets(
    'Render Guard 11: SettingsWorkspace unmounts inactive tabs and GPU cache caps stay >= 16/24 MiB',
    (tester) async {
      expect(
        kGpuResourceCacheNormalBytes,
        greaterThanOrEqualTo(24 * 1024 * 1024),
      );
      expect(
        kGpuResourceCacheLowMemoryBytes,
        greaterThanOrEqualTo(16 * 1024 * 1024),
      );
      final harness = await ShellHarness.pump(
        tester,
        gateway: seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      configureTestView(tester, const Size(1440, 900));
      harness.controller.settingsController.openSettings(SettingsTab.general);
      await tester.pumpAndSettle();

      final deck = tester.widget<FolioSurfaceDeck>(
        find.descendant(
          of: find.byType(SettingsWorkspace),
          matching: find.byType(FolioSurfaceDeck),
        ),
      );
      expect(
        deck.keepAlive,
        isFalse,
        reason: 'SettingsWorkspace must not retain all visited tabs Offstage.',
      );
    },
  );
}

class _DriverHost extends StatefulWidget {
  const _DriverHost({required this.onCreated});
  final void Function(TickerProvider vsync) onCreated;

  @override
  State<_DriverHost> createState() => _DriverHostState();
}

class _DriverHostState extends State<_DriverHost>
    with SingleTickerProviderStateMixin {
  @override
  void initState() {
    super.initState();
    widget.onCreated(this);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
