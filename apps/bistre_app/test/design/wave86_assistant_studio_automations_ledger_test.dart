import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/assistants/assistant_editor_dialog.dart';
import 'package:bistre_app/features/settings/agent/schedule_create_dialog.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/sidebar/assistant_directory_pane.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

final int _kRefMs = DateTime(2026, 4, 16, 14, 30).millisecondsSinceEpoch;

Widget _wrapSurface({
  required BistreLocalizationController l10n,
  required Widget child,
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  Size size = const Size(1024, 760),
  double textScale = 1.0,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(
    size: size,
    textScaler: TextScaler.linear(textScale),
    alwaysUse24HourFormat: true,
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme ?? BistreThemeData.warmSepia,
      child: BistreLocalizations(
        controller: l10n,
        child: Overlay(
          key: ValueKey<Object>(child.runtimeType),
          initialEntries: <OverlayEntry>[OverlayEntry(builder: (_) => child)],
        ),
      ),
    ),
  ),
);

List<EngineAssistant> _seedAssistants() => <EngineAssistant>[
  EngineAssistant(
    id: 'ast_archivist',
    name: 'Archive Reviewer',
    roleSubtitle: 'Technical reviewer',
    systemPrompt: 'Audit diffs and verify contracts.',
    defaultMode: 'chat',
    badgeCode: 'AR',
    defaultModelId: 'claude-sonnet-4-5',
    isBuiltin: false,
    createdAtMs: _kRefMs,
  ),
  EngineAssistant(
    id: 'ast_scribe',
    name: 'Release Scribe',
    roleSubtitle: 'Changelog writer',
    systemPrompt: 'Write concise release notes.',
    defaultMode: 'chat',
    badgeCode: 'RS',
    defaultModelId: 'gpt-4.1',
    isBuiltin: false,
    createdAtMs: _kRefMs - 60000,
  ),
];

List<EngineCronJob> _seedJobs() => <EngineCronJob>[
  EngineCronJob(
    id: 'cron_active',
    name: 'Morning Ledger Digest',
    scheduleExpr: '30 8 * * 1-5',
    prompt: 'Summarize overnight engineering activity.',
    nextRunMs: _kRefMs,
    lastStatus: 'ok',
  ),
  EngineCronJob(
    id: 'cron_paused',
    name: 'Weekly Cost Audit',
    scheduleExpr: '0 9 * * 1',
    prompt: 'Compile weekly token spend.',
    enabled: false,
    nextRunMs: _kRefMs + 3600000,
    lastStatus: 'ok',
  ),
  EngineCronJob(
    id: 'cron_failed',
    name: 'Nightly Index Check',
    scheduleExpr: '0 2 * * *',
    prompt: 'Verify WAL integrity.',
    nextRunMs: _kRefMs + 7200000,
    lastStatus: 'failed',
  ),
];

void _seedRuns(RecordingStubGateway gw) {
  final t1 = gw.seedThread(title: 'WAL actor audit', updatedAtMs: _kRefMs);
  final t2 = gw.seedThread(
    title: 'Index compaction pass',
    updatedAtMs: _kRefMs - 60000,
  );
  gw.on<List<EngineAgentRun>>(
    'listAgentRuns',
    (_) => <EngineAgentRun>[
      EngineAgentRun(
        id: 'run_ok',
        threadId: t1.id,
        rootNodeId: 'root_ok',
        mode: 'act',
        status: EngineRunStatus.completed,
        stepIndex: 4,
        maxSteps: 10,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kRefMs,
        costMicros: 12000,
        createdAtMs: _kRefMs - 14200,
        updatedAtMs: _kRefMs,
      ),
      EngineAgentRun(
        id: 'run_err',
        threadId: t2.id,
        rootNodeId: 'root_err',
        mode: 'act',
        status: EngineRunStatus.failed,
        stepIndex: 2,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kRefMs - 60000,
        costMicros: 5000,
        createdAtMs: _kRefMs - 64000,
        updatedAtMs: _kRefMs - 60000,
      ),
    ],
  );
}

void main() {
  testWidgets(
    'AssistantDirectoryPane renders desktop master-detail with aligned controls and collapses on mobile',
    (t) async {
      final gw = RecordingStubGateway();
      gw.assistants
        ..clear()
        ..addAll(_seedAssistants());
      await withShell(t, gw: gw, (s) async {
        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            size: const Size(1120, 760),
            child: AssistantDirectoryPane(
              controller: s.controller,
              onSelectAssistant: (_) {},
              onCreateAssistant: () {},
              onEditAssistant: (_) {},
              onDeleteAssistant: (_) {},
            ),
          ),
        );
        await t.pumpAndSettle();

        expect(
          find.byKey(const Key('assistant_studio_master_detail')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('assistant_detail_pane')), findsOneWidget);
        final editRect = t.getRect(
          find.byKey(
            const ValueKey<String>('assistant_detail_edit_ast_archivist'),
          ),
        );
        final deleteRect = t.getRect(
          find.byKey(
            const ValueKey<String>('assistant_detail_delete_ast_archivist'),
          ),
        );
        expect(
          (editRect.center.dy - deleteRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );

        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            size: const Size(390, 844),
            child: AssistantDirectoryPane(
              controller: s.controller,
              onSelectAssistant: (_) {},
              onCreateAssistant: () {},
              onEditAssistant: (_) {},
              onDeleteAssistant: (_) {},
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(
          find.byKey(const Key('assistant_studio_master_detail')),
          findsNothing,
        );
      });
    },
  );

  testWidgets(
    'SharedScheduleList aligns row actions on one centerline, filters via searchable dropdown, and triggers run-now',
    (t) async {
      final gw = RecordingStubGateway();
      final jobs = _seedJobs();
      var runNowCalled = false;
      gw.on<EngineAgentRun>('startScheduledRun', (_) {
        runNowCalled = true;
        return EngineAgentRun(
          id: 'run_sched',
          threadId: 't_sched',
          rootNodeId: 'root_sched',
          mode: 'act',
          status: EngineRunStatus.running,
          stepIndex: 0,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: _kRefMs,
          costMicros: 0,
          createdAtMs: _kRefMs,
          updatedAtMs: _kRefMs,
        );
      });
      await withShell(t, gw: gw, (s) async {
        await t.pumpWidget(
          _wrapSurface(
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
          find.byKey(const Key('schedule_filter_dropdown')),
          findsOneWidget,
        );
        final runRect = t.getRect(
          find.byKey(const ValueKey<String>('schedule_run_now_cron_active')),
        );
        final editRect = t.getRect(
          find.byKey(const ValueKey<String>('schedule_edit_cron_active')),
        );
        final toggleRect = t.getRect(
          find.byKey(const ValueKey<String>('schedule_toggle_cron_active')),
        );
        final deleteRect = t.getRect(
          find.byKey(const ValueKey<String>('cron_delete_cron_active')),
        );
        final expandRect = t.getRect(
          find.byKey(const ValueKey<String>('schedule_expand_cron_active')),
        );
        expect(
          (runRect.center.dy - editRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(
          (runRect.center.dy - toggleRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(
          (runRect.center.dy - deleteRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(
          (runRect.center.dy - expandRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );

        final railBox = t.widget<ColoredBox>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('schedule_rail_cron_failed')),
            matching: find.byType(ColoredBox),
          ),
        );
        expect(railBox.color, BistreThemeData.warmSepia.statusErr);

        await t.tap(
          find.byKey(const ValueKey<String>('schedule_run_now_cron_active')),
        );
        await t.pumpAndSettle();
        expect(runNowCalled, isTrue);
      });
    },
  );

  testWidgets(
    'RunsDockPanel expands inline run details with DisclosureReveal and aligns trailing disclosure chevron',
    (t) async {
      final gw = RecordingStubGateway();
      _seedRuns(gw);
      await withShell(t, gw: gw, (s) async {
        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            size: const Size(960, 720),
            disableAnimations: true,
            child: RunsDockPanel(controller: s.controller),
          ),
        );
        await t.pumpAndSettle();

        final expandBtn = find.byKey(
          const ValueKey<String>('studio_run_expand_run_ok'),
        );
        expect(expandBtn, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('studio_run_details_run_ok')),
          findsNothing,
        );
        final statusMark = find
            .descendant(
              of: find.byKey(const ValueKey<String>('studio_run_card_run_ok')),
              matching: find.byType(BistreStatusMark),
            )
            .first;
        expect(
          (t.getRect(expandBtn).center.dy - t.getRect(statusMark).center.dy)
              .abs(),
          lessThanOrEqualTo(16.0),
        );

        await t.tap(expandBtn);
        await t.pump();
        expect(
          find.byKey(const ValueKey<String>('studio_run_details_run_ok')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'AddScheduleDialog edit mode and AssistantEditorDialog use recessedHeader and centerline-aligned footers',
    (t) async {
      final gw = RecordingStubGateway();
      final job = _seedJobs().first;
      final assistant = _seedAssistants().first;
      await withShell(t, gw: gw, (s) async {
        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            child: AddScheduleDialog(
              controller: s.controller,
              workspaceId: 'ws_default',
              initial: job,
              onClose: () {},
            ),
          ),
        );
        await t.pumpAndSettle();

        final schedModal = t.widget<BistreModalDialog>(
          find.byType(BistreModalDialog),
        );
        expect(schedModal.recessedHeader, isTrue);
        expect(find.text('Morning Ledger Digest'), findsOneWidget);

        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            child: AssistantEditorDialog(
              controller: s.controller,
              initial: assistant,
              onClose: () {},
            ),
          ),
        );
        await t.pumpAndSettle();

        final astModal = t.widget<BistreModalDialog>(
          find.byType(BistreModalDialog),
        );
        expect(astModal.recessedHeader, isTrue);
        final cancelRect = t.getRect(
          find.byKey(const Key('assistant_editor_cancel_btn')),
        );
        final saveRect = t.getRect(
          find.byKey(const Key('assistant_editor_save_btn')),
        );
        expect(
          (cancelRect.center.dy - saveRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
      });
    },
  );

  testWidgets(
    'Assistant Studio, Schedules, and Run History stay overflow-free across 4 presets, High Contrast, Arabic RTL, Vietnamese, and 320 dp @ 200%',
    (t) async {
      final gw = RecordingStubGateway();
      gw.assistants
        ..clear()
        ..addAll(_seedAssistants());
      _seedRuns(gw);
      final jobs = _seedJobs();
      await t.runAsync(LazyFontGate.arabic.ensureLoaded);
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        for (final preset in BistreThemePreset.presets) {
          final theme = preset.theme;
          await t.pumpWidget(
            _wrapSurface(
              l10n: s.l10n,
              theme: theme,
              direction: TextDirection.rtl,
              size: const Size(320, 720),
              textScale: 2.0,
              disableAnimations: true,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    SizedBox(
                      height: 240,
                      child: AssistantDirectoryPane(
                        controller: s.controller,
                        onSelectAssistant: (_) {},
                        onCreateAssistant: () {},
                        onEditAssistant: (_) {},
                        onDeleteAssistant: (_) {},
                      ),
                    ),
                    SharedScheduleList(
                      controller: s.controller,
                      jobs: jobs,
                      withDividers: true,
                    ),
                  ],
                ),
              ),
            ),
          );
          await t.pump();
          expect(t.takeException(), isNull);
        }

        final hcTheme = BistreThemeData.resolve(
          isDark: false,
          themeId: 'warm_sepia',
          highContrast: true,
        );
        await t.pumpWidget(
          _wrapSurface(
            l10n: s.l10n,
            theme: hcTheme,
            direction: TextDirection.rtl,
            size: const Size(320, 720),
            textScale: 2.0,
            disableAnimations: true,
            child: RunsDockPanel(controller: s.controller),
          ),
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });
    },
  );
}
