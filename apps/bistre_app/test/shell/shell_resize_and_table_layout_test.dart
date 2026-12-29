import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
  });

  testWidgets(
    'intra-breakpoint desktop resize triggers zero rebuilds of sidebar, composer, and scaffold header',
    (t) async {
      await withShell(t, (s) async {
        var sidebarRebuilds = 0;
        var composerRebuilds = 0;
        var scaffoldRebuilds = 0;
        var headerTitleRebuilds = 0;
        final prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (element, builtOnce) {
          final w = element.widget;
          if (w is FolioSidebar) sidebarRebuilds++;
          if (w is FolioComposer) composerRebuilds++;
          if (w is BistreScaffold) scaffoldRebuilds++;
          if (w is HeaderTitleRow) headerTitleRebuilds++;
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
        expect(headerTitleRebuilds, 0);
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

  testWidgets(
    'CommandPalette rows never clip mid-row at rest across desktop, compact, RTL Arabic, and 200% scale',
    (t) async {
      for (final cfg in const [
        (size: Size(1280, 800), locale: 'en', scale: 1.0),
        (size: Size(1280, 800), locale: 'ar', scale: 1.0),
        (size: Size(640, 520), locale: 'en', scale: 1.0),
        (size: Size(1280, 800), locale: 'en', scale: 2.0),
        (size: Size(640, 520), locale: 'en', scale: 2.0),
      ]) {
        t.platformDispatcher.textScaleFactorTestValue = cfg.scale;
        try {
          await withShell(t, (s) async {
            t.view.physicalSize = cfg.size;
            t.view.devicePixelRatio = 1.0;
            s.controller.toggleCommandPalette();
            await t.pumpAndSettle();

            final palette = find.byType(CommandPalette);
            expect(palette, findsOneWidget);
            final fade = find.descendant(
              of: palette,
              matching: find.byType(ScrollEdgeFade),
            );
            expect(fade, findsOneWidget);
            final viewport = t.getRect(fade);
            final rows = find.descendant(
              of: fade,
              matching: find.byType(BistreInteractive),
            );
            expect(rows, findsAtLeastNWidgets(2));

            var fullyVisible = 0;
            for (final el in rows.evaluate()) {
              final box = el.renderObject! as RenderBox;
              final rect = box.localToGlobal(Offset.zero) & box.size;
              final straddlesBottom =
                  rect.top < viewport.bottom - 1.0 &&
                  rect.bottom > viewport.bottom + 1.0;
              expect(
                straddlesBottom,
                isFalse,
                reason:
                    'Row $rect clipped mid-row against viewport $viewport '
                    '(${cfg.locale} ${cfg.size} ${cfg.scale}x)',
              );
              if (rect.top >= viewport.top - 1.0 &&
                  rect.bottom <= viewport.bottom + 1.0) {
                fullyVisible++;
              }
            }
            expect(fullyVisible, greaterThanOrEqualTo(2));
            expect(t.takeException(), isNull);
          }, locale: cfg.locale);
        } finally {
          t.platformDispatcher.clearTextScaleFactorTestValue();
        }
      }
    },
  );

  testWidgets(
    'MarkdownTableCard renders localized Table title and dimensions in EN, VI, and RTL AR',
    (t) async {
      const tableMd =
          '| Layer | Implementation | Budget |\n'
          '| --- | --- | --- |\n'
          '| UI | Pure Widgets | 10 primitives |\n'
          '| Daemon | Rust Tokio | <= 30 MB |\n'
          '| Storage | SQLite WAL | p95 <= 15 ms |\n';

      for (final (locale, expectedTitle, expectedDims) in const [
        ('en', 'Table', '3 rows × 3 cols'),
        ('vi', 'Bảng', '3 hàng × 3 cột'),
        ('ar', 'جدول', '3 صفوف × 3 أعمدة'),
      ]) {
        final l10n = await pumpFresh(
          t,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: tableMd, onCopyCode: (_) {}),
          ),
          size: const Size(720, 480),
          locale: locale,
          settle: true,
        );
        final expected = l10n.joinMeta([expectedTitle, expectedDims]);
        expect(find.text(expected), findsOneWidget);
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ProviderQuickSetupCard chips and full provider settings control meet contrast, reduced-effects, and touch-target contracts',
    (t) async {
      for (final theme in [
        BistreThemeData.warmSepia,
        BistreThemeData.resolve(isDark: false, highContrast: true),
      ]) {
        var openedProviders = false;
        await withShell(t, (s) async {
          await pumpFresh(
            t,
            Center(
              child: SizedBox(
                width: 620,
                child: ProviderQuickSetupCard(
                  controller: s.controller,
                  onOpenProviders: () => openedProviders = true,
                ),
              ),
            ),
            size: const Size(960, 720),
            theme: theme,
            settle: true,
          );

          final openSettings = find.byKey(
            const Key('quick_setup_open_settings'),
          );
          expect(openSettings, findsOneWidget);
          final settingsExpander = t.widget<TapTargetExpander>(
            find.ancestor(
              of: openSettings,
              matching: find.byType(TapTargetExpander),
            ),
          );
          expect(settingsExpander.minSize, greaterThanOrEqualTo(44.0));
          final settingsIcon = find.descendant(
            of: openSettings,
            matching: find.byType(BistreIcon),
          );
          expect(settingsIcon, findsOneWidget);
          expect(
            t.widget<BistreIcon>(settingsIcon).icon,
            BistreUiIcon.chevronEnd,
          );

          final providerDropdown = find.byKey(
            const Key('quick_setup_provider_dropdown'),
          );
          expect(providerDropdown, findsOneWidget);
          final dropdownExpander = t.widget<TapTargetExpander>(
            find.descendant(
              of: providerDropdown,
              matching: find.byType(TapTargetExpander),
            ),
          );
          expect(dropdownExpander.minSize, greaterThanOrEqualTo(44.0));

          final dropdownDec =
              t
                      .widget<EaseDecoration>(
                        find.descendant(
                          of: providerDropdown,
                          matching: find.byType(EaseDecoration),
                        ),
                      )
                      .decoration
                  as BoxDecoration;
          final dropdownBg = dropdownDec.color!;
          expect(
            BistreContrast.contrastRatio(
              theme.inkPrimary.toARGB32(),
              dropdownBg.toARGB32(),
            ),
            greaterThanOrEqualTo(4.5),
          );
          if (theme.reducedEffects) {
            expect(dropdownDec.boxShadow, isNull);
            expect(
              (dropdownDec.border! as Border).top.color,
              theme.borderControl,
            );
          }

          await t.tap(openSettings);
          await t.pump();
          expect(openedProviders, isTrue);
          expect(t.takeException(), isNull);
        });
      }
    },
  );
}
