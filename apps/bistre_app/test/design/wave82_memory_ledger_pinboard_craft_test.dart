import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/overlays/pinned_replies_ledger.dart';
import 'package:bistre_app/features/settings/agent/memory_detail_pane.dart';
import 'package:bistre_app/features/settings/agent/memory_ledger_facets.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

final DateTime _kNow = DateTime(2026, 12, 27, 14, 30);

List<EngineMemoryEntry> _seedMemories({int extraTags = 0}) {
  final nowMs = _kNow.millisecondsSinceEpoch;
  final list = <EngineMemoryEntry>[
    EngineMemoryEntry(
      id: 'm1',
      scope: 'global',
      scopeId: 'default',
      key: 'pref_typography',
      content:
          'Keep Inter across editorial headings and prose #typography #design',
      pinned: true,
      updatedAtMs: nowMs - 15 * Duration.millisecondsPerMinute,
    ),
    EngineMemoryEntry(
      id: 'm2',
      scope: 'workspace',
      scopeId: 'bistre',
      key: 'arch_sqlite_wal',
      content:
          'Single-writer SQLite WAL actor owns Schema v1 #architecture #sqlite',
      updatedAtMs: nowMs - 12 * Duration.millisecondsPerDay,
    ),
    EngineMemoryEntry(
      id: 'm3',
      scope: 'thread',
      scopeId: 'th1',
      key: 'note_1700000000',
      content: 'Wallet Shield tracks spending in integer MoneyMicros #security',
      updatedAtMs: nowMs - 2 * Duration.millisecondsPerDay,
    ),
  ];
  for (var i = 0; i < extraTags; i++) {
    list.add(
      EngineMemoryEntry(
        id: 'mt_$i',
        scope: 'workspace',
        scopeId: 'bistre',
        key: 'fact_item_$i',
        content: 'Synthetic editorial fact $i tagged #topic$i @entity$i',
        updatedAtMs: nowMs - (i + 1) * Duration.millisecondsPerHour,
      ),
    );
  }
  return list;
}

BistreThemeData _presetTheme(String preset, {bool highContrast = false}) =>
    BistreThemeData.resolve(
      isDark: preset == 'night' || preset == 'pure_black',
      themeId: preset,
      highContrast: highContrast,
    );

void main() {
  testWidgets(
    'Wave 82 SharedMemoryList renders desktop master-detail split, 2.5px rail, vertical searchable filter, and zero AI-slop chrome',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      final entries = _seedMemories(extraTags: 18);

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SharedMemoryList(
            controller: ctrl,
            entries: entries,
            placeholder: 'Add memory',
            emptyMessage: 'No saved memory yet.',
            withDividers: true,
            divideInput: true,
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      expect(
        find.byKey(const Key('memory_master_detail_split')),
        findsOneWidget,
      );
      expect(find.byType(MemoryDetailPane), findsOneWidget);
      expect(find.byType(FolioSwitchTransition), findsWidgets);
      expect(find.byKey(const Key('memory_filter_dropdown')), findsOneWidget);
      expect(find.byType(WaxSealBadge), findsNothing);
      expect(find.byType(FolioSurface), findsNothing);
      expect(find.byType(AdaptiveTapTarget), findsWidgets);

      final railRect = tester.getRect(
        find.byKey(const ValueKey<String>('memory_rail_m1')),
      );
      expect(railRect.width, closeTo(2.5, 0.1));

      // Unlimited vertical searchable dropdown filters by scope/tag cleanly.
      final options = buildMemoryFilterOptions(
        entries,
        allLabel: 'All',
        pinnedLabel: 'Pinned',
      );
      expect(options.length, greaterThan(20));
      await tester.tap(find.byKey(const Key('memory_filter_dropdown')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('memory_filter_search_input')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('memory_filter_search_input')),
        'sqlite',
      );
      await tester.pumpAndSettle();
      expect(find.text('#sqlite'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 82 SharedMemoryList uses FolioEmptyState with recovery actions and stacks single-column on narrow mobile',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SharedMemoryList(
            controller: ctrl,
            entries: const <EngineMemoryEntry>[],
            placeholder: 'Add memory',
            emptyMessage: 'No saved memory yet.',
            withDividers: true,
          ),
        ),
        size: const Size(360, 780),
        settle: true,
      );
      expect(find.byType(FolioEmptyState), findsOneWidget);
      expect(find.byKey(const Key('memory_empty_add_action')), findsOneWidget);

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SharedMemoryList(
            controller: ctrl,
            entries: _seedMemories(),
            placeholder: 'Add memory',
            emptyMessage: 'No saved memory yet.',
            withDividers: true,
          ),
        ),
        size: const Size(360, 780),
        settle: true,
      );
      expect(find.byKey(const Key('memory_master_detail_split')), findsNothing);
      for (final id in const <String>['m1', 'm2', 'm3']) {
        final tsRect = tester.getRect(
          find.byKey(ValueKey<String>('memory_ts_$id')),
        );
        final pinRect = tester.getRect(
          find.byKey(ValueKey<String>('memory_pin_$id')),
        );
        expect(pinRect.top, greaterThanOrEqualTo(tsRect.bottom));
      }

      await tester.enterText(
        find.byKey(const Key('memory_search_input')),
        'zzzz_no_match',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('memory_search_empty')), findsOneWidget);
      expect(
        find.byKey(const Key('memory_clear_filters_action')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('memory_clear_filters_action')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('memory_search_empty')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 82 PinnedRepliesModal renders recessed header, vertical filter, desktop split, and DisclosureReveal',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Pinboard Thread');
      final n1 = gw.seedNode(
        threadId: th.id,
        role: 'assistant',
        content: 'Long archival reply covering WAL checkpoints and deterministic replay #sqlite\nSecond line for disclosure verification.',
      );
      final n2 = gw.seedNode(
        threadId: th.id,
        parentId: n1.id,
        role: 'user',
        content: 'Confirm WCAG 2.2 AA contrast across all 4 presets #a11y',
      );
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.selectThread(th.id);
      await ctrl.threadBranchController.togglePinNode(n1.id);
      await ctrl.threadBranchController.togglePinNode(n2.id);

      await pumpFresh(
        tester,
        PinnedRepliesModal(controller: ctrl, onClose: () {}),
        size: const Size(1280, 720),
        settle: true,
      );

      expect(
        find.byKey(const Key('pinned_master_detail_split')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('pinned_detail_pane')), findsOneWidget);
      expect(find.byKey(const Key('pinned_filter_dropdown')), findsOneWidget);
      expect(find.byType(FolioSurface), findsOneWidget);
      expect(find.byType(DisclosureReveal), findsWidgets);
      expect(find.byType(VSyncDisclosureChevron), findsWidgets);
      expect(find.byType(AdaptiveTapTarget), findsWidgets);

      final tsText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(ValueKey<String>('pinned_ts_${n1.id}')),
          matching: find.byType(Text),
        ),
      );
      expect(tsText.data, isNot(contains('AM')));
      expect(tsText.data, isNot(contains('PM')));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 82 ledgers hold WCAG 2.2 AA contrast across all 4 presets, High Contrast, Arabic RTL, Vietnamese, 320dp, 200% scale, and 0ms reduced motion',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      final entries = _seedMemories();

      for (final preset in <String>[
        'day',
        'deep_sepia',
        'night',
        'pure_black',
      ]) {
        for (final hc in <bool>[false, true]) {
          final theme = _presetTheme(preset, highContrast: hc);
          expect(
            BistreContrast.contrastRatio(
              theme.inkPrimary.toARGB32(),
              theme.bgCanvas.toARGB32(),
            ),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            BistreContrast.contrastRatio(
              theme.inkSecondary.toARGB32(),
              theme.bgCanvas.toARGB32(),
            ),
            greaterThanOrEqualTo(4.5),
          );
        }
      }

      final cases = <(Size, double, String, bool)>[
        (const Size(320, 780), 2.0, 'en', true),
        (const Size(360, 780), 1.5, 'ar', false),
        (const Size(360, 780), 1.5, 'vi', true),
      ];
      for (final (size, scale, locale, hc) in cases) {
        final theme = _presetTheme('day', highContrast: hc);
        await pumpFresh(
          tester,
          Builder(
            builder: (ctx) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
              child: SingleChildScrollView(
                child: SharedMemoryList(
                  controller: ctrl,
                  entries: entries,
                  placeholder: 'Add memory',
                  emptyMessage: 'Empty',
                  withDividers: true,
                ),
              ),
            ),
          ),
          theme: theme,
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(find.byType(BistreDropdown<String>), findsOneWidget);
        if (locale == 'ar') {
          final rowRect = tester.getRect(
            find.byKey(const ValueKey<String>('memory_pinned_row_m1')),
          );
          final railRect = tester.getRect(
            find.byKey(const ValueKey<String>('memory_rail_m1')),
          );
          expect(railRect.right, closeTo(rowRect.right, 1.0));
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('Wave 82 preserves Context Ring and Assistant tab intact', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final th = gw.seedThread(title: 'Active Context Thread');
    gw.seedNode(
      threadId: th.id,
      role: 'user',
      content: 'Check context ring visibility',
    );
    await withShell(tester, gw: gw, (s) async {
      expect(find.byType(ContextGaugeRing), findsOneWidget);
      expect(find.text('Assistant'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
