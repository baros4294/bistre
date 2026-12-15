import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

/// Pumps frame by frame through a sidebar toggle and records main width, composer center X,
/// and header toggle X to verify compositor-driven monotonic glide with zero per-frame reflow.
Future<
  ({
    List<double> mainWidths,
    List<double> composerCenters,
    List<double> toggleXs,
    List<double> sidebarInnerEdges,
    int layoutBuilderCount,
  })
>
_sampleSidebarToggle(
  WidgetTester tester,
  ShellHarness shell, {
  bool rtl = false,
}) async {
  final chat = find.byType(BistreScaffold).first;
  final composer = find.byType(FolioComposer).first;
  final toggle = find.bySemanticsLabel(shell.t(L10nKey.sidebarToggle)).first;
  final sidebar = find.byType(FolioSidebar, skipOffstage: false).first;
  double sidebarInnerEdge() {
    final r = tester.getRect(sidebar);
    return rtl ? r.left : r.right;
  }

  double toggleOuterEdge() {
    final r = tester.getRect(toggle);
    return rtl ? r.right : r.left;
  }

  final mainWidths = <double>[tester.getRect(chat).width];
  final composerCenters = <double>[tester.getRect(composer).center.dx];
  final toggleXs = <double>[toggleOuterEdge()];
  final sidebarInnerEdges = <double>[sidebarInnerEdge()];

  FlutterTimeline.debugCollectionEnabled = true;
  debugProfileLayoutsEnabled = true;
  FlutterTimeline.debugReset();
  shell.controller.toggleSidebar();
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    mainWidths.add(tester.getRect(chat).width);
    composerCenters.add(tester.getRect(composer).center.dx);
    toggleXs.add(toggleOuterEdge());
    sidebarInnerEdges.add(sidebarInnerEdge());
  }
  final blocks = FlutterTimeline.debugCollect().aggregatedBlocks;
  debugProfileLayoutsEnabled = false;
  FlutterTimeline.debugCollectionEnabled = false;
  final layoutBuilderCount = blocks
      .where((b) => b.name == '_RenderLayoutBuilder')
      .fold<int>(0, (sum, b) => sum + b.count);
  return (
    mainWidths: mainWidths,
    composerCenters: composerCenters,
    toggleXs: toggleXs,
    sidebarInnerEdges: sidebarInnerEdges,
    layoutBuilderCount: layoutBuilderCount,
  );
}

void main() {
  for (final rtl in [false, true]) {
    testWidgets(
      'opening or closing the sidebar glides monotonically on GPU without per-frame main reflow (3a, rtl: $rtl)',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        final chat = gateway.seedThread(title: 'Chat', updatedAtMs: 1000);
        await gateway.appendNode(
          threadId: chat.id,
          role: 'user',
          content: 'hello',
        );
        final shell = await ShellHarness.pump(
          tester,
          gateway: gateway,
          locale: rtl ? 'ar' : 'en',
        );
        expect(shell.controller.sidebarOpen, isTrue);

        final closing = await _sampleSidebarToggle(tester, shell, rtl: rtl);
        // Zero per-frame main-pane width thrashing: width only takes settled open vs full.
        expect(closing.mainWidths.toSet().length, lessThanOrEqualTo(2));
        // Centered composer and header toggle glide smoothly across multiple frames.
        expect(
          closing.composerCenters.map((v) => v.round()).toSet().length,
          greaterThan(3),
        );
        expect(
          closing.toggleXs.map((v) => v.round()).toSet().length,
          greaterThan(3),
        );
        for (var i = 1; i < closing.composerCenters.length; i++) {
          if (rtl) {
            expect(
              closing.composerCenters[i],
              greaterThanOrEqualTo(closing.composerCenters[i - 1] - 0.5),
            );
          } else {
            expect(
              closing.composerCenters[i],
              lessThanOrEqualTo(closing.composerCenters[i - 1] + 0.5),
            );
          }
        }

        final opening = await _sampleSidebarToggle(tester, shell, rtl: rtl);
        expect(opening.mainWidths.toSet().length, lessThanOrEqualTo(2));
        expect(
          opening.composerCenters.map((v) => v.round()).toSet().length,
          greaterThan(3),
        );
        expect(
          opening.toggleXs.map((v) => v.round()).toSet().length,
          greaterThan(3),
        );
        // On every animated frame of opening, the sliding sidebar never overlaps the header
        // toggle button (zero Frame-1 lag from stale Offstage width).
        for (var i = 2; i < opening.toggleXs.length; i++) {
          if (rtl) {
            expect(
              opening.toggleXs[i],
              lessThanOrEqualTo(opening.sidebarInnerEdges[i] + 0.5),
              reason:
                  'sidebar must not overlap header toggle on frame $i (RTL)',
            );
          } else {
            expect(
              opening.toggleXs[i],
              greaterThanOrEqualTo(opening.sidebarInnerEdges[i] - 0.5),
              reason:
                  'sidebar must not overlap header toggle on frame $i (LTR)',
            );
          }
        }
        // First tick after _moveDock starts must already advance the header toggle.
        expect(
          (opening.toggleXs[2] - opening.toggleXs[1]).abs(),
          greaterThan(1.0),
          reason:
              'header toggle must glide on first animated tick when opening',
        );
        for (var i = 1; i < opening.composerCenters.length; i++) {
          if (rtl) {
            expect(
              opening.composerCenters[i],
              lessThanOrEqualTo(opening.composerCenters[i - 1] + 0.5),
            );
          } else {
            expect(
              opening.composerCenters[i],
              greaterThanOrEqualTo(opening.composerCenters[i - 1] - 0.5),
            );
          }
        }
      },
    );
  }

  testWidgets('a closed sidebar stays mounted and keeps its state (3a)', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    final before = tester.element(
      find.byType(FolioSidebar, skipOffstage: false),
    );
    shell.controller.toggleSidebar();
    await tester.pumpAndSettle();
    expect(
      find.byType(FolioSidebar),
      findsNothing,
      reason: 'hidden when closed',
    );
    shell.controller.toggleSidebar();
    await tester.pumpAndSettle();
    expect(
      identical(tester.element(find.byType(FolioSidebar)), before),
      isTrue,
      reason: 'reopening does not rebuild the sidebar from scratch',
    );
  });

  testWidgets(
    'one sidebar toggle, and the settings button never disappears (3b)',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      final toggles = find.bySemanticsLabel(shell.t(L10nKey.sidebarToggle));
      final settings = find.bySemanticsLabel(shell.t(L10nKey.sidebarSettings));
      final semantics = tester.ensureSemantics();
      await tester.pumpAndSettle();
      expect(toggles, findsOneWidget, reason: 'open');
      final settingsOpen = tester.widgetList(settings).length;
      shell.controller.toggleSidebar();
      await tester.pumpAndSettle();
      expect(toggles, findsOneWidget, reason: 'closed');
      expect(
        tester.widgetList(settings).length,
        greaterThanOrEqualTo(1),
        reason: 'settings stays reachable from the header',
      );
      expect(settingsOpen, greaterThanOrEqualTo(1));
      semantics.dispose();
    },
  );

  for (final rtl in [false, true]) {
    testWidgets(
      'opening or closing Studio glides the composer smoothly without a settle pop (rtl: $rtl)',
      (tester) async {
        final shell = await ShellHarness.pump(
          tester,
          locale: rtl ? 'ar' : 'en',
        );
        expect(shell.controller.studioPaneOpen, isFalse);

        final composer = find.byType(FolioComposer).first;

        Future<List<double>> sampleStudioToggle() async {
          final centers = <double>[tester.getRect(composer).center.dx];
          shell.controller.toggleStudioPane();
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            centers.add(tester.getRect(composer).center.dx);
          }
          return centers;
        }

        final opening = await sampleStudioToggle();
        expect(shell.controller.studioPaneOpen, isTrue);
        expect(
          opening.map((v) => v.round()).toSet().length,
          greaterThan(3),
          reason: 'composer must glide across frames while Studio opens',
        );
        final openTotalShift = (opening.last - opening.first).abs();
        expect(openTotalShift, greaterThan(50));
        // No single-frame pop at animation completion: max step stays well below total shift.
        var maxOpenStep = 0.0;
        for (var i = 1; i < opening.length; i++) {
          final step = (opening[i] - opening[i - 1]).abs();
          if (step > maxOpenStep) maxOpenStep = step;
          if (rtl) {
            expect(opening[i], greaterThanOrEqualTo(opening[i - 1] - 0.5));
          } else {
            expect(opening[i], lessThanOrEqualTo(opening[i - 1] + 0.5));
          }
        }
        expect(maxOpenStep, lessThan(openTotalShift * 0.6));

        final closing = await sampleStudioToggle();
        expect(shell.controller.studioPaneOpen, isFalse);
        expect(
          closing.map((v) => v.round()).toSet().length,
          greaterThan(3),
          reason: 'composer must glide across frames while Studio closes',
        );
        final closeTotalShift = (closing.last - closing.first).abs();
        expect(closeTotalShift, greaterThan(50));
        var maxCloseStep = 0.0;
        for (var i = 1; i < closing.length; i++) {
          final step = (closing[i] - closing[i - 1]).abs();
          if (step > maxCloseStep) maxCloseStep = step;
          if (rtl) {
            expect(closing[i], lessThanOrEqualTo(closing[i - 1] + 0.5));
          } else {
            expect(closing[i], greaterThanOrEqualTo(closing[i - 1] - 0.5));
          }
        }
        expect(maxCloseStep, lessThan(closeTotalShift * 0.6));
      },
    );
  }
}
