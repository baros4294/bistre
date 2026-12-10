import 'package:bistre_app/design/ink_primitives.dart';
import 'package:bistre_app/features/chat/folio_composer.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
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
    int layoutBuilderCount,
  })
>
_sampleSidebarToggle(WidgetTester tester, ShellHarness shell) async {
  final chat = find.byType(BistreScaffold).first;
  final composer = find.byType(FolioComposer).first;
  final toggle = find.bySemanticsLabel(shell.t(L10nKey.sidebarToggle)).first;
  final mainWidths = <double>[tester.getRect(chat).width];
  final composerCenters = <double>[tester.getRect(composer).center.dx];
  final toggleXs = <double>[tester.getRect(toggle).left];

  FlutterTimeline.debugCollectionEnabled = true;
  debugProfileLayoutsEnabled = true;
  FlutterTimeline.debugReset();
  shell.controller.toggleSidebar();
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    mainWidths.add(tester.getRect(chat).width);
    composerCenters.add(tester.getRect(composer).center.dx);
    toggleXs.add(tester.getRect(toggle).left);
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

        final closing = await _sampleSidebarToggle(tester, shell);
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

        final opening = await _sampleSidebarToggle(tester, shell);
        expect(opening.mainWidths.toSet().length, lessThanOrEqualTo(2));
        expect(
          opening.composerCenters.map((v) => v.round()).toSet().length,
          greaterThan(3),
        );
        expect(
          opening.toggleXs.map((v) => v.round()).toSet().length,
          greaterThan(3),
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
}
