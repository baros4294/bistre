import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/settings/agent/schedule_words.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void main() {
  test(
    'ISO date-time and schedule cadence respect 24-hour and 12-hour modes',
    () {
      final l10n = loadShellCatalogs();
      final afternoon = DateTime(2026, 4, 6, 14, 30);
      expect(l10n.formatIsoDate(afternoon), '2026-04-06');
      expect(l10n.formatIsoDateTime(afternoon), '2026-04-06 14:30');
      expect(
        l10n.formatIsoDateTime(afternoon, use24Hour: false),
        '2026-04-06 2:30 ${l10n.t(L10nKey.appTimePm)}',
      );
      expect(
        scheduleInWords(l10n, '30 14 * * *'),
        l10n.t(L10nKey.automationsDailyAt, {'time': '14:30'}),
      );
      expect(
        scheduleInWords(l10n, '30 14 * * *', use24Hour: false),
        l10n.t(L10nKey.automationsDailyAt, {
          'time': '2:30 ${l10n.t(L10nKey.appTimePm)}',
        }),
      );
      expect(
        formatScheduleNextRun(l10n, afternoon.millisecondsSinceEpoch),
        '2026-04-06 14:30',
      );
      expect(formatScheduleNextRun(l10n, 0), isNull);
    },
  );

  testWidgets(
    'ThreadExportSheet renders live metadata, BistreSwitch filters, and copy confirmation',
    (t) async {
      final writes = mockClipboard(t);
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'WAL Audit', updatedAtMs: 1775467800000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Check WAL checkpoint mode',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Use synchronous FULL for durability.',
      );
      gw.on<String>('exportThread', (_) => '# WAL Audit\n\nDurable.');

      await withShell(t, gw: gw, (s) async {
        final navCtx = t.element(find.byType(Navigator).first);
        unawaited(
          pushBistreModal(
            navCtx,
            (c) => ThreadExportSheet(controller: s.controller, onClose: c),
          ),
        );
        await t.pumpAndSettle();

        final sheet = find.byKey(const ValueKey<String>('thread_export_sheet'));
        expect(sheet, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('export_metadata_summary')),
          findsOneWidget,
        );
        expect(find.text('WAL-Audit.md'), findsOneWidget);
        expect(
          find.descendant(of: sheet, matching: find.byType(BistreSwitch)),
          findsNWidgets(2),
        );
        await tapSettled(
          t,
          find.byKey(const ValueKey<String>('export_format_json')),
        );
        expect(find.text('WAL-Audit.json'), findsOneWidget);

        await tapSettled(
          t,
          find.byKey(const ValueKey<String>('thread_export_copy')),
        );
        expect(writes, isNotEmpty);
        expect(writes.last, contains('# WAL Audit'));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey<String>('thread_export_copy')),
            matching: find.text(s.t(L10nKey.chatActionCopied)),
          ),
          findsOneWidget,
        );
        await t.pump(const Duration(milliseconds: 1500));
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'PinnedRepliesModal uses hairline ledger without nested FolioSurface cards, fuzzy filters, and jumps',
    (t) async {
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'Bookmarks', updatedAtMs: 1775467800000);
      final u1 = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Explain WAL checkpoint sizing',
      );
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Keep wal_autocheckpoint at 1000 pages.',
      );
      await withShell(t, gw: gw, (s) async {
        await s.controller.threadBranchController.togglePinNode(u1.id);
        await s.controller.threadBranchController.togglePinNode(a1.id);
        s.controller.togglePinnedPanel();
        await t.pumpAndSettle();

        final modal = find.byType(PinnedRepliesModal);
        expect(modal, findsOneWidget);
        // Only the outer BistreModalDialog uses FolioSurface; zero nested card surfaces.
        expect(
          find.descendant(of: modal, matching: find.byType(FolioSurface)),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey<String>('pinned_row_${u1.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey<String>('pinned_row_${a1.id}')),
          findsOneWidget,
        );

        await t.enterText(
          find.descendant(
            of: find.byKey(const ValueKey<String>('pinned_ledger_search')),
            matching: find.byType(EditableText),
          ),
          '1000',
        );
        await t.pumpAndSettle();
        expect(
          find.byKey(ValueKey<String>('pinned_row_${a1.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey<String>('pinned_row_${u1.id}')),
          findsNothing,
        );

        await tapSettled(
          t,
          find.byKey(ValueKey<String>('pinned_row_${a1.id}')),
        );
        expect(s.controller.pinnedPanelOpen, isFalse);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'SharedScheduleList renders hairline rows and tabular next-run in Arabic RTL 320dp 200% High Contrast',
    (t) async {
      final nextMs = DateTime(2026, 4, 7, 9).millisecondsSinceEpoch;
      final gw = RecordingStubGateway()
        ..on<List<EngineCronJob>>(
          'listCronJobs',
          (_) => <EngineCronJob>[
            EngineCronJob(
              id: 'cron_1',
              name: 'Morning digest',
              scheduleExpr: '0 9 * * *',
              prompt: 'Summarize overnight commits',
              nextRunMs: nextMs,
              lastStatus: 'completed',
            ),
          ],
        );
      await withShell(t, gw: gw, layout: ShellLayout.phone, locale: 'ar', (
        s,
      ) async {
        await s.controller.memoryCronController.refreshMemorySkillsAndCron();
        await pumpFresh(
          t,
          SingleChildScrollView(
            child: SharedScheduleList(
              controller: s.controller,
              jobs: s.controller.memoryCronController.cronJobs,
              withDividers: true,
            ),
          ),
          size: const Size(320, 640),
          textScale: 2.0,
          locale: 'ar',
          theme: BistreThemeData.resolve(isDark: false, highContrast: true),
          settle: true,
        );

        expect(
          find.byKey(const ValueKey<String>('schedule_row_cron_1')),
          findsOneWidget,
        );
        expect(find.textContaining('2026-04-07'), findsOneWidget);
        expect(find.byType(BistreSwitch), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'AddScheduleDialog shows live parsed cadence preview and survives Vietnamese 200% text scale',
    (t) async {
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, locale: 'vi', scale: 2.0, (s) async {
        await openSettingsTab(
          t,
          s.controller,
          SettingsTab.agent,
          sectionKey: 'schedules',
        );
        final addBtn = find.byKey(const Key('schedule_add_open_btn'));
        await t.ensureVisible(addBtn);
        await tapSettled(t, addBtn);

        final schField = find.byWidgetPredicate(
          (w) =>
              w is QuillInput &&
              w.semanticsLabel == s.t(L10nKey.automationsScheduleLabel),
        );
        await t.enterText(
          find.descendant(of: schField, matching: find.byType(EditableText)),
          '0 9 * * *',
        );
        await t.pumpAndSettle();

        final preview = find.byKey(
          const ValueKey<String>('schedule_cadence_preview'),
        );
        expect(preview, findsOneWidget);
        expect(
          find.descendant(of: preview, matching: find.textContaining('9:00')),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      });
    },
  );
}
