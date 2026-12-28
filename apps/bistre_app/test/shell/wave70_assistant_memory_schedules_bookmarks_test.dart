import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/sidebar/assistant_directory_pane.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Widget _wrapLedger({
  required BistreLocalizationController l10n,
  required Widget child,
  BistreThemeData? theme,
  TextDirection direction = TextDirection.rtl,
  MediaQueryData mediaQuery = const MediaQueryData(
    size: Size(720, 900),
    alwaysUse24HourFormat: true,
  ),
}) => MediaQuery(
  data: mediaQuery,
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme ?? BistreThemeData.warmSepia,
      child: BistreLocalizations(
        controller: l10n,
        child: Overlay(
          initialEntries: <OverlayEntry>[OverlayEntry(builder: (_) => child)],
        ),
      ),
    ),
  ),
);

List<EngineMemoryEntry> _seedMemories(int count) =>
    List<EngineMemoryEntry>.generate(
      count,
      (i) => EngineMemoryEntry(
        id: 'm$i',
        scope: 'global',
        scopeId: 'default',
        key: 'pref_$i',
        content: i == 0
            ? 'Prefer 24-hour ISO timestamps across audit ledgers'
            : 'Archival memory entry $i for typography ledger',
        pinned: i == 0,
        updatedAtMs: DateTime(2026, 4, 15, 14, 30).millisecondsSinceEpoch,
      ),
    );

List<EngineCronJob> _seedSchedules(int count) => List<EngineCronJob>.generate(
  count,
  (i) => EngineCronJob(
    id: 'cron_$i',
    name: i == 0 ? 'Morning Ledger Digest' : 'Scheduled Audit Task $i',
    scheduleExpr: i.isEven ? '30 14 * * 1-5' : '0 9 * * *',
    prompt: 'Summarize open engineering changes for batch $i.',
    enabled: i != 1,
    nextRunMs: DateTime(2026, 4, 16, 14, 30).millisecondsSinceEpoch,
    lastStatus: i == 0 ? 'ok' : '',
  ),
);

void main() {
  testWidgets(
    'Assistant directory scales to 60+ assistants with LTR match count and 2px rail',
    (t) async {
      final gw = RecordingStubGateway();
      final assistants = List<EngineAssistant>.generate(
        65,
        (i) => EngineAssistant(
          id: 'ast_$i',
          name: i == 42 ? 'Editorial Archivist' : 'Profile $i',
          roleSubtitle: 'Helper $i',
          systemPrompt: 'Prompt $i',
          defaultMode: 'chat',
          badgeCode: 'AR',
          defaultModelId: 'claude-sonnet-4-5',
          isBuiltin: false,
          createdAtMs: DateTime(2026, 4, 15, 14, 30).millisecondsSinceEpoch,
        ),
      );
      gw.assistants
        ..clear()
        ..addAll(assistants);
      await t.runAsync(LazyFontGate.arabic.ensureLoaded);
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        await t.pumpWidget(
          _wrapLedger(
            l10n: s.l10n,
            child: SizedBox(
              width: 320,
              height: 600,
              child: AssistantDirectoryPane(
                controller: s.controller,
                onSelectAssistant: (_) {},
                onCreateAssistant: () {},
                onEditAssistant: (_) {},
                onDeleteAssistant: (_) {},
              ),
            ),
          ),
        );
        await t.pumpAndSettle();

        expect(
          find.byKey(const Key('sidebar_assistant_search')),
          findsOneWidget,
        );
        final countFinder = find.byKey(const Key('sidebar_assistant_count'));
        expect(countFinder, findsOneWidget);
        final countDir = t.widget<Directionality>(
          find
              .ancestor(of: countFinder, matching: find.byType(Directionality))
              .first,
        );
        expect(countDir.textDirection, TextDirection.ltr);

        final search = find.descendant(
          of: find.byKey(const Key('sidebar_assistant_search')),
          matching: find.byType(EditableText),
        );
        await t.enterText(search, 'Editorial Archivist');
        await t.pumpAndSettle();
        expect(find.text('1 / 65'), findsOneWidget);
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(t.getCenter(find.text('Editorial Archivist').last));
        await t.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('assistant_rail_ast_42')),
          findsOneWidget,
        );
        await mouse.removePointer();
        await t.pump();
      });
    },
  );

  testWidgets(
    'SharedMemoryList virtualizes 60+ entries, isolates LTR count/timestamp, and copies with feedback',
    (t) async {
      final writes = mockClipboard(t);
      final entries = _seedMemories(62);
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        await t.pumpWidget(
          _wrapLedger(
            l10n: s.l10n,
            child: SingleChildScrollView(
              child: SharedMemoryList(
                controller: s.controller,
                entries: entries,
                placeholder: 'Add memory',
                emptyMessage: 'Empty',
                withDividers: true,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();

        expect(
          find.byKey(const Key('memory_virtualized_list')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('memory_rail_m0')),
          findsOneWidget,
        );

        await t.enterText(
          find.byKey(const Key('memory_search_input')),
          '24-hour ISO',
        );
        await t.pumpAndSettle();
        final matchCount = find.byKey(const Key('memory_match_count'));
        expect(matchCount, findsOneWidget);
        expect(find.text('1 / 62'), findsOneWidget);
        final matchDir = t.widget<Directionality>(
          find
              .ancestor(of: matchCount, matching: find.byType(Directionality))
              .first,
        );
        expect(matchDir.textDirection, TextDirection.ltr);

        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(
          t.getCenter(
            find.byKey(const ValueKey<String>('memory_pinned_row_m0')),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey<String>('memory_copy_m0')));
        await t.pump(const Duration(milliseconds: 50));
        expect(
          writes,
          contains('Prefer 24-hour ISO timestamps across audit ledgers'),
        );
        await mouse.removePointer();
      });
    },
  );

  testWidgets(
    'SharedScheduleList virtualizes 40+ jobs, discloses prompt via VSyncDisclosureChevron, and isolates LTR timestamps',
    (t) async {
      final writes = mockClipboard(t);
      final jobs = _seedSchedules(42);
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        await t.pumpWidget(
          _wrapLedger(
            l10n: s.l10n,
            child: SingleChildScrollView(
              child: SharedScheduleList(
                controller: s.controller,
                jobs: jobs,
                withDividers: true,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();

        expect(
          find.byKey(const Key('schedules_virtualized_list')),
          findsOneWidget,
        );
        await t.enterText(
          find.byKey(const Key('schedule_search_input')),
          'Morning Ledger',
        );
        await t.pumpAndSettle();
        expect(find.text('1 / 42'), findsOneWidget);

        final nextRun = find.byKey(
          const ValueKey<String>('schedule_next_run_cron_0'),
        );
        expect(nextRun, findsOneWidget);
        final nextRunDir = t.widget<Directionality>(
          find
              .ancestor(of: nextRun, matching: find.byType(Directionality))
              .first,
        );
        expect(nextRunDir.textDirection, TextDirection.ltr);
        expect(find.text('\u00B7'), findsWidgets);

        expect(
          find.descendant(
            of: find.byKey(const ValueKey<String>('schedule_expand_cron_0')),
            matching: find.byType(VSyncDisclosureChevron),
          ),
          findsOneWidget,
        );
        await t.tap(
          find.byKey(const ValueKey<String>('schedule_expand_cron_0')),
        );
        await t.pumpAndSettle();
        expect(
          find.text('Summarize open engineering changes for batch 0.'),
          findsOneWidget,
        );

        await t.tap(find.byKey(const ValueKey<String>('schedule_copy_cron_0')));
        await t.pump(const Duration(milliseconds: 50));
        expect(
          writes,
          contains('Summarize open engineering changes for batch 0.'),
        );
      });
    },
  );

  testWidgets(
    'PinnedRepliesModal filters 40+ bookmarks with LTR timestamps, VSyncDisclosureChevron, and copy feedback',
    (t) async {
      final writes = mockClipboard(t);
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'Bookmarks Thread');
      final nodeIds = <String>[];
      String? prevId;
      for (var i = 0; i < 44; i++) {
        final node = gw.seedNode(
          threadId: th.id,
          parentId: prevId,
          role: i.isEven ? 'assistant' : 'user',
          content: i == 0
              ? 'Long archival passage about WAL checkpoints, deterministic replay, '
                    'hairline ledger contrast, and multi-line disclosure expansion.\n'
                    'Second line verifies collapsible preview behavior.'
              : 'Saved passage number $i for bookmark ledger verification.',
        );
        prevId = node.id;
        nodeIds.add(node.id);
      }
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        for (final id in nodeIds) {
          await s.controller.threadBranchController.togglePinNode(id);
        }
        s.controller.togglePinnedPanel();
        await t.pumpAndSettle();

        await t.enterText(
          find.byKey(const ValueKey<String>('pinned_ledger_search')),
          'WAL checkpoints',
        );
        await t.pumpAndSettle();
        expect(find.byKey(const Key('pinned_match_count')), findsOneWidget);
        expect(find.text('1 / 44'), findsOneWidget);

        final firstId = nodeIds.first;
        final tsFinder = find.byKey(ValueKey<String>('pinned_ts_$firstId'));
        expect(tsFinder, findsOneWidget);
        final tsDir = t.widget<Directionality>(
          find
              .ancestor(of: tsFinder, matching: find.byType(Directionality))
              .first,
        );
        expect(tsDir.textDirection, TextDirection.ltr);

        expect(
          find.byKey(ValueKey<String>('pinned_expand_$firstId')),
          findsOneWidget,
        );
        await t.tap(find.byKey(ValueKey<String>('pinned_expand_$firstId')));
        await t.pumpAndSettle();

        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(
          t.getCenter(find.byKey(ValueKey<String>('pinned_row_$firstId'))),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(ValueKey<String>('pinned_copy_$firstId')));
        await t.pump(const Duration(milliseconds: 50));
        expect(writes.first, contains('WAL checkpoints'));
        await mouse.removePointer();
      });
    },
  );

  testWidgets(
    'Wave 70 ledgers render cleanly at 320 dp, 200% text scale, Vietnamese, High Contrast, and 0 ms reduced motion',
    (t) async {
      final memories = _seedMemories(3);
      final schedules = _seedSchedules(3);
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, locale: 'vi', (s) async {
        for (final preset in BistreThemePreset.presets) {
          final hcTheme = BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: true,
          );
          await t.pumpWidget(
            _wrapLedger(
              l10n: s.l10n,
              theme: hcTheme,
              direction: TextDirection.ltr,
              mediaQuery: const MediaQueryData(
                size: Size(320, 780),
                textScaler: TextScaler.linear(2.0),
                disableAnimations: true,
                alwaysUse24HourFormat: true,
              ),
              child: SingleChildScrollView(
                child: bistreColumn([
                  SharedMemoryList(
                    controller: s.controller,
                    entries: memories,
                    placeholder: 'Add memory',
                    emptyMessage: 'Empty',
                    withDividers: true,
                  ),
                  SharedScheduleList(
                    controller: s.controller,
                    jobs: schedules,
                    withDividers: true,
                  ),
                ]),
              ),
            ),
          );
          await t.pump();
          expect(t.takeException(), isNull);
        }
      });
    },
  );
}
