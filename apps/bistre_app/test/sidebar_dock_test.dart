import 'dart:ui';

import 'package:bistre_app/design/ink_primitives.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

/// Pumps frame by frame through a sidebar toggle and records the chat area's rects.
Future<List<Rect>> _chatRectsDuringToggle(
  WidgetTester tester,
  ShellHarness shell,
) async {
  final chat = find.byType(BistreScaffold).first;
  final rects = <Rect>[tester.getRect(chat)];
  shell.controller.toggleSidebar();
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    rects.add(tester.getRect(chat));
  }
  return rects;
}

void main() {
  for (final rtl in [false, true]) {
    testWidgets(
      'opening or closing the sidebar interpolates main width smoothly with pinned trailing edge (3a, rtl: $rtl)',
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

        final closing = await _chatRectsDuringToggle(tester, shell);
        // Width expands monotonically across multiple frames from open to full viewport width.
        expect(closing.map((r) => r.width).toSet().length, greaterThan(3));
        for (var i = 1; i < closing.length; i++) {
          expect(
            closing[i].width,
            greaterThanOrEqualTo(closing[i - 1].width - 0.01),
          );
          // Opposite edge stays pinned at the viewport boundary (right in LTR, left in RTL).
          if (rtl) {
            expect(closing[i].left, closeTo(closing[0].left, 0.01));
          } else {
            expect(closing[i].right, closeTo(closing[0].right, 0.01));
          }
          // Center moves monotonically in one direction without jumping backward.
          if (rtl) {
            expect(
              closing[i].center.dx,
              greaterThanOrEqualTo(closing[i - 1].center.dx - 0.01),
            );
          } else {
            expect(
              closing[i].center.dx,
              lessThanOrEqualTo(closing[i - 1].center.dx + 0.01),
            );
          }
        }

        final opening = await _chatRectsDuringToggle(tester, shell);
        expect(opening.map((r) => r.width).toSet().length, greaterThan(3));
        for (var i = 1; i < opening.length; i++) {
          expect(
            opening[i].width,
            lessThanOrEqualTo(opening[i - 1].width + 0.01),
          );
          if (rtl) {
            expect(opening[i].left, closeTo(opening[0].left, 0.01));
          } else {
            expect(opening[i].right, closeTo(opening[0].right, 0.01));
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
