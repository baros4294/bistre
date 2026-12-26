import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'intra-breakpoint desktop resize triggers zero rebuilds of sidebar, composer, and scaffold header',
    (t) async {
      await withShell(t, (s) async {
        var sidebarRebuilds = 0;
        var composerRebuilds = 0;
        var scaffoldRebuilds = 0;
        final prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (element, builtOnce) {
          final w = element.widget;
          if (w is FolioSidebar) sidebarRebuilds++;
          if (w is FolioComposer) composerRebuilds++;
          if (w is BistreScaffold) scaffoldRebuilds++;
          prevHook?.call(element, builtOnce);
        };
        try {
          for (final width in const [1280.0, 1200.0, 1120.0, 1260.0]) {
            t.view.physicalSize = Size(width, 820);
            await t.pump();
          }
        } finally {
          debugOnRebuildDirtyWidget = prevHook;
        }
        expect(sidebarRebuilds, 0);
        expect(composerRebuilds, 0);
        expect(scaffoldRebuilds, 0);
      });
    },
  );

  testWidgets(
    'SidebarDock preserves FolioSidebar state, filter text, and scroll offset across docked and overlay crossings',
    (t) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final extraThreads = <EngineThread>[
        for (var i = 0; i < 40; i++)
          EngineThread(
            id: 'dock-thread-$i',
            workspaceId: 'ws-1',
            title: 'Docked thread $i',
            mode: 'act',
            createdAtMs: now - i * 3600000,
            updatedAtMs: now - i * 3600000,
          ),
      ];
      final gw = RecordingStubGateway()..threads.addAll(extraThreads);
      await withShell(t, gw: gw, (s) async {
        t.view.physicalSize = const Size(1200, 820);
        await t.pumpAndSettle();

        final sidebarFinder = find.byType(FolioSidebar);
        final stateDocked = t.state(sidebarFinder);
        final filterField = find.descendant(
          of: sidebarFinder,
          matching: find.byType(EditableText),
        );
        await t.enterText(filterField, 'Docked thread');
        await t.pumpAndSettle();

        final listScrollable = find.descendant(
          of: find.descendant(
            of: sidebarFinder,
            matching: find.byType(ListView),
          ),
          matching: find.byType(Scrollable),
        );
        final scrollState = t.state<ScrollableState>(listScrollable);
        scrollState.position.jumpTo(180.0);
        await t.pump();
        final offsetBefore = scrollState.position.pixels;
        expect(offsetBefore, greaterThan(100.0));

        // Cross docked -> overlay threshold (< readingWidth + 240).
        t.view.physicalSize = const Size(860, 820);
        await t.pumpAndSettle();
        expect(identical(t.state(sidebarFinder), stateDocked), isTrue);
        expect(
          t.widget<EditableText>(filterField).controller.text,
          'Docked thread',
        );
        expect(
          t.state<ScrollableState>(listScrollable).position.pixels,
          closeTo(offsetBefore, 1.0),
        );

        // Cross overlay -> docked threshold.
        t.view.physicalSize = const Size(1200, 820);
        await t.pumpAndSettle();
        expect(identical(t.state(sidebarFinder), stateDocked), isTrue);
        expect(
          t.widget<EditableText>(filterField).controller.text,
          'Docked thread',
        );

        // Cross back to overlay and verify Escape dismisses the overlay.
        t.view.physicalSize = const Size(860, 820);
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(s.controller.sidebarOpen, isFalse);
      });
    },
  );

  testWidgets(
    'MarkdownFolioView renders aligned tables with FixedColumnWidth, horizontal scroll, and copy actions',
    (t) async {
      final copied = <String>[];
      const tableMd = '''
| Layer | Implementation | Budget |
| :--- | :---: | ---: |
| UI Shell | Pure Widgets | 10 primitives |
| Storage | SQLite WAL | p95 <= 15 ms |
''';
      await t.pumpWidget(
        BistreTheme(
          data: BistreThemeData.warmSepia,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(1200, 820)),
              child: ViewportLayoutScope(
                child: SingleChildScrollView(
                  child: MarkdownFolioView(
                    markdown: tableMd,
                    onCopyCode: copied.add,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      final tableFinder = find.byType(Table);
      expect(tableFinder, findsOneWidget);
      final table = t.widget<Table>(tableFinder);
      expect(table.columnWidths, isNotNull);
      expect(table.columnWidths!.length, 3);
      for (final colWidth in table.columnWidths!.values) {
        expect(colWidth, isA<FixedColumnWidth>());
        expect(colWidth, isNot(isA<IntrinsicColumnWidth>()));
      }
      expect(
        find.ancestor(
          of: tableFinder,
          matching: find.byType(FocusableHorizontalScroller),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(of: tableFinder, matching: find.byType(LayoutBuilder)),
        findsNothing,
      );

      await t.tap(find.bySemanticsLabel('Copy CSV'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('Copy Markdown'));
      await t.pump();
      expect(copied, hasLength(2));
      expect(copied[0], contains('Layer,Implementation,Budget'));
      expect(copied[1], contains('| Layer | Implementation | Budget |'));
    },
  );
}
