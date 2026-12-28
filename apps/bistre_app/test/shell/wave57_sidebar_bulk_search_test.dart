import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/fuzzy_search.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

RecordingStubGateway _seedBulkGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final now = DateTime.now().millisecondsSinceEpoch;
  gw.seedThread(title: 'Rust WAL Compaction', updatedAtMs: now - 60000);
  gw.seedThread(title: 'Design System Audit', updatedAtMs: now - 120000);
  gw.seedThread(title: 'Release Checklist Q4', updatedAtMs: now - 180000);
  gw.seedThread(title: 'Tokenizer Benchmarks', updatedAtMs: now - 240000);
  return gw;
}

Finder _sidebarText(String text, {bool findRichText = false}) =>
    find.descendant(
      of: find.byType(FolioSidebar),
      matching: find.text(text, findRichText: findRichText),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'bulk selection toggle, Shift range, Cmd/Ctrl toggle, wax rail, and Escape clear',
    (tester) async {
      final gw = _seedBulkGateway();
      await withShell(tester, gw: gw, (s) async {
        await tester.pumpAndSettle();
        final toggleBtn = find.byKey(
          const ValueKey<String>('sidebar_bulk_toggle_btn'),
        );
        expect(toggleBtn, findsOneWidget);
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();
        expect(find.byType(SidebarBulkCheckbox), findsAtLeastNWidgets(4));

        // Select first row, then Shift+click third row for range selection.
        await tester.tap(_sidebarText('Rust WAL Compaction'));
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.tap(_sidebarText('Release Checklist Q4'));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();

        final bar = find.byKey(
          const ValueKey<String>('sidebar_bulk_action_bar'),
        );
        expect(bar, findsOneWidget);
        final countText = tester.widget<InkText>(
          find.descendant(of: bar, matching: find.byType(InkText)).first,
        );
        expect(countText.textDirection, TextDirection.ltr);
        expect(countText.tabularFigures, isTrue);
        expect(countText.data, contains('3'));

        int bulkSelectedCount() => tester
            .widgetList<ThreadListTile>(find.byType(ThreadListTile))
            .where((tile) => tile.isBulkSelected)
            .length;

        // Verify zero vertical wax rails and 3 bulk-selected tiles.
        expect(
          find.byKey(const ValueKey<String>('bulk_selected_thread_rail')),
          findsNothing,
        );
        expect(bulkSelectedCount(), 3);

        // Escape clears selection and exits bulk selection mode.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(bulkSelectedCount(), 0);
        expect(bar, findsNothing);

        // Ctrl+click enters selection mode directly without hitting toggle button.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.tap(_sidebarText('Design System Audit'));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(bulkSelectedCount(), 1);
        expect(bar, findsOneWidget);
      });
    },
  );

  testWidgets(
    'flush bulk action bar supports pin, archive, inline confirm delete, and zero nested boxes',
    (tester) async {
      final gw = _seedBulkGateway();
      await withShell(tester, gw: gw, (s) async {
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_toggle_btn')),
        );
        await tester.pumpAndSettle();
        await tester.tap(_sidebarText('Rust WAL Compaction'));
        await tester.tap(_sidebarText('Design System Audit'));
        await tester.pumpAndSettle();

        // Anti-slop check: flush bar has zero nested rounded pill badges.
        final bar = find.byKey(
          const ValueKey<String>('sidebar_bulk_action_bar'),
        );
        expect(bar, findsOneWidget);
        expect(
          find.descendant(of: bar, matching: find.byType(WaxSealBadge)),
          findsNothing,
        );

        // Bulk pin both selected threads.
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_pin_btn')),
        );
        await tester.pumpAndSettle();
        expect(s.controller.threads.where((t) => t.isPinned).length, 2);

        // Bulk archive both selected threads and verify they leave Active scope.
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_archive_btn')),
        );
        await tester.pumpAndSettle();
        expect(s.controller.archivedThreadCount, 2);
        expect(_sidebarText('Rust WAL Compaction'), findsNothing);

        // Switch scope via vertical dropdown to Archived and bulk delete with inline confirm.
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_scope_filter_btn')),
        );
        await tester.pumpAndSettle();
        final popover = find.byType(BistreAnchoredPopover);
        expect(popover, findsOneWidget);
        await tester.tap(
          find.descendant(
            of: popover,
            matching: find.text(s.t(L10nKey.sidebarScopeArchived)),
          ),
        );
        await tester.pumpAndSettle();
        expect(_sidebarText('Rust WAL Compaction'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_toggle_btn')),
        );
        await tester.pumpAndSettle();
        await tester.tap(_sidebarText('Rust WAL Compaction'));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_delete_btn')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('sidebar_bulk_confirm_delete_btn')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('sidebar_bulk_confirm_delete_btn')),
        );
        await tester.pumpAndSettle();
        expect(
          s.controller.threads.any((t) => t.title == 'Rust WAL Compaction'),
          isFalse,
        );
      });
    },
  );

  testWidgets(
    'fuzzy search matches titles and snippets, highlights matches, and clears on Escape',
    (tester) async {
      final gw = _seedBulkGateway();
      await withShell(tester, gw: gw, (s) async {
        await tester.pumpAndSettle();
        final bench = s.controller.threads.firstWhere(
          (t) => t.title == 'Tokenizer Benchmarks',
        );
        gw.seedNode(
          threadId: bench.id,
          role: 'user',
          content: 'BPE throughput latency profile on ARM64',
        );
        await s.controller.selectThread(bench.id);
        await tester.pumpAndSettle();

        // Fuzzy subsequence query against title.
        final searchField = find.descendant(
          of: find.byType(FolioSidebar),
          matching: find.byType(EditableText),
        );
        await tester.tap(searchField);
        await tester.enterText(searchField, 'rwc');
        await tester.pumpAndSettle();
        expect(
          _sidebarText('Rust WAL Compaction', findRichText: true),
          findsOneWidget,
        );
        expect(_sidebarText('Design System Audit'), findsNothing);
        expect(
          findFuzzyHighlightRanges('Rust WAL Compaction', 'rwc'),
          isNotEmpty,
        );

        // Snippet-based fuzzy match surfaces thread whose title does not contain the term.
        await tester.enterText(searchField, 'arm64 latency');
        await tester.pumpAndSettle();
        expect(_sidebarText('Tokenizer Benchmarks'), findsOneWidget);

        // Zero-match state renders quiet hairline-ruled empty state.
        await tester.enterText(searchField, 'zzznomatch999');
        await tester.pumpAndSettle();
        expect(find.byType(SidebarEmptyListState), findsOneWidget);

        // Escape clears search and restores all active threads.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_sidebarText('Design System Audit'), findsOneWidget);
      });
    },
  );

  test('buildSidebarDateEntries groups archived threads below chronological buckets', () {
    final now = DateTime(2026, 4, 15, 14);
    final todayMs = now
        .subtract(const Duration(hours: 1))
        .millisecondsSinceEpoch;
    final threads = [
      EngineThread(
        id: 'p1',
        workspaceId: 'w1',
        title: 'Pinned',
        mode: 'chat',
        createdAtMs: todayMs,
        updatedAtMs: todayMs,
        isPinned: true,
      ),
      EngineThread(
        id: 'a1',
        workspaceId: 'w1',
        title: 'Active',
        mode: 'chat',
        createdAtMs: todayMs,
        updatedAtMs: todayMs,
      ),
      EngineThread(
        id: 'ar1',
        workspaceId: 'w1',
        title: 'Archived',
        mode: 'chat',
        createdAtMs: todayMs,
        updatedAtMs: todayMs,
      ),
    ];
    final entries = buildSidebarDateEntries(
      threads,
      now: now,
      archivedThreadIds: const {'ar1'},
    );
    final headers = entries.whereType<ChatListHeader>().toList();
    expect(headers.map((h) => h.labelKey).toList(), [
      L10nKey.sidebarTabPinned,
      L10nKey.sidebarGroupToday,
      L10nKey.sidebarGroupArchived,
    ]);
    expect(headers.last.count, 1);
  });

  testWidgets(
    'reduced motion snaps bulk bar and checkboxes in 0 ms across presets, 320 dp, 200% scale, and Arabic RTL',
    (tester) async {
      final gw = _seedBulkGateway();
      await withShell(
        tester,
        gw: gw,
        layout: ShellLayout.phone,
        scale: 2.0,
        locale: 'ar',
        (s) async {
          await s.controller.applySettingMutation(
            const EngineSettingMutation.boolValue('reduced_effects', true),
            quiet: true,
          );
          await tester.pump();
          await tester.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)));
          await tester.pumpAndSettle();

          await tester.tap(
            find.byKey(const ValueKey<String>('sidebar_bulk_toggle_btn')),
          );
          await tester.pump();
          expect(find.byType(SidebarBulkCheckbox), findsAtLeastNWidgets(1));

          await tester.tap(_sidebarText('Rust WAL Compaction'));
          await tester.pump();
          expect(
            find.byKey(const ValueKey<String>('sidebar_bulk_action_bar')),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        },
      );

      // Verify WCAG 2.2 AA contrast for bulk selection accent across all 4 presets + High Contrast.
      for (final preset in BistreThemePreset.presets) {
        final normal = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
        );
        final hc = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: true,
        );
        expect(
          BistreAccentOption.contrastRatio(normal.accentWax, normal.bgSurface),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          BistreAccentOption.contrastRatio(hc.borderControl, hc.bgSurface),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          BistreAccentOption.contrastRatio(hc.inkPrimary, hc.bgSurface),
          greaterThanOrEqualTo(4.5),
        );
      }
      expect(SidebarThreadScope.values.length, 4);
    },
  );
}
