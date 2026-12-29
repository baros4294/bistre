import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/test_helpers.dart';

const _kStep = Duration(milliseconds: 16);
const _kDividerSeamPx = 1.0;

Future<void> _assertLockstepTransition(
  WidgetTester tester, {
  required VoidCallback trigger,
  required Finder sidebarFinder,
  required Finder chatFinder,
  required bool panelOnRight,
  required bool opening,
}) async {
  final startWidth = tester.getRect(chatFinder).width;
  trigger();
  await tester.pump();

  final widths = <double>[tester.getRect(chatFinder).width];
  var lockedFrames = 0;

  for (var i = 0; i < 40; i++) {
    await tester.pump(_kStep);
    final chatRect = tester.getRect(chatFinder);
    widths.add(chatRect.width);
    if (sidebarFinder.evaluate().isEmpty) continue;

    final sideRect = tester.getRect(sidebarFinder);
    final expectedChatEdge = panelOnRight
        ? sideRect.left - _kDividerSeamPx
        : sideRect.right + _kDividerSeamPx;
    final actualChatEdge = panelOnRight ? chatRect.right : chatRect.left;
    expect(actualChatEdge, closeTo(expectedChatEdge, 0.5));
    lockedFrames++;
  }

  await tester.pumpAndSettle();
  final settledRect = tester.getRect(chatFinder);

  // Confirm multiple intermediate frames animated monotonically without a 1-frame snap.
  expect(lockedFrames, greaterThanOrEqualTo(6));
  var intermediateMoves = 0;
  for (var i = 1; i < widths.length; i++) {
    final delta = widths[i] - widths[i - 1];
    if (opening) {
      expect(delta, lessThanOrEqualTo(0.25));
      if (delta < -1.0) intermediateMoves++;
    } else {
      expect(delta, greaterThanOrEqualTo(-0.25));
      if (delta > 1.0) intermediateMoves++;
    }
  }
  expect(intermediateMoves, greaterThanOrEqualTo(4));
  expect((settledRect.width - startWidth).abs(), greaterThan(150.0));

  // Verify zero delayed jump after the transition settles.
  for (var i = 0; i < 5; i++) {
    await tester.pump(_kStep);
    expect(tester.getRect(chatFinder), settledRect);
  }
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'main sidebar open and close track chat pane geometry in lockstep on every 16ms frame in LTR and RTL',
    (tester) async {
      for (final rtl in const [false, true]) {
        await withShell(tester, locale: rtl ? 'ar' : 'en', (s) async {
          final sidebar = find.byType(FolioSidebar);
          final chat = find.byType(FolioMessageFeed);
          expect(s.controller.sidebarOpen, isTrue);

          await _assertLockstepTransition(
            tester,
            trigger: s.controller.toggleSidebar,
            sidebarFinder: sidebar,
            chatFinder: chat,
            panelOnRight: rtl,
            opening: false,
          );
          expect(sidebar, findsNothing);

          await _assertLockstepTransition(
            tester,
            trigger: s.controller.toggleSidebar,
            sidebarFinder: sidebar,
            chatFinder: chat,
            panelOnRight: rtl,
            opening: true,
          );
          expect(sidebar, findsOneWidget);
        });
      }
    },
  );

  testWidgets(
    'studio sidebar open and close track chat pane geometry in lockstep on every 16ms frame in LTR and RTL',
    (tester) async {
      for (final rtl in const [false, true]) {
        await withShell(tester, locale: rtl ? 'ar' : 'en', (s) async {
          final studio = find.byType(RunsDockPanel);
          final chat = find.byType(FolioMessageFeed);
          expect(s.controller.studioPaneOpen, isFalse);

          await _assertLockstepTransition(
            tester,
            trigger: s.controller.toggleStudioPane,
            sidebarFinder: studio,
            chatFinder: chat,
            panelOnRight: !rtl,
            opening: true,
          );
          expect(studio, findsOneWidget);

          await _assertLockstepTransition(
            tester,
            trigger: s.controller.toggleStudioPane,
            sidebarFinder: studio,
            chatFinder: chat,
            panelOnRight: !rtl,
            opening: false,
          );
          expect(studio, findsNothing);
        });
      }
    },
  );

  testWidgets(
    'main and studio sidebars snap chat pane geometry in 0ms under disableAnimations',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      await withShell(tester, (s) async {
        final chat = find.byType(FolioMessageFeed);
        final openMainWidth = tester.getRect(chat).width;

        s.controller.toggleSidebar();
        await tester.pump();
        final closedMainWidth = tester.getRect(chat).width;
        expect(closedMainWidth, greaterThan(openMainWidth + 150.0));
        expect(find.byType(FolioSidebar), findsNothing);
        await tester.pump(_kStep);
        expect(tester.getRect(chat).width, closedMainWidth);

        s.controller.toggleStudioPane();
        await tester.pump();
        final openStudioRect = tester.getRect(chat);
        final studioRect = tester.getRect(find.byType(RunsDockPanel));
        expect(openStudioRect.right, closeTo(studioRect.left - 1.0, 0.5));
        await tester.pump(_kStep);
        expect(tester.getRect(chat), openStudioRect);

        s.controller.toggleStudioPane();
        await tester.pump();
        expect(tester.getRect(chat).width, closeTo(closedMainWidth, 0.5));
        expect(find.byType(RunsDockPanel), findsNothing);
        await tester.pump(_kStep);
        expect(tester.getRect(chat).width, closeTo(closedMainWidth, 0.5));
      });
    },
  );
}
