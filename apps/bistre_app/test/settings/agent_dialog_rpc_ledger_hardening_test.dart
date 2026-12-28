import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_loading_shimmer.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/assistants/assistant_editor_dialog.dart';
import 'package:bistre_app/features/settings/agent/mcp_add_dialog.dart';
import 'package:bistre_app/features/settings/agent/mcp_import_dialog.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/agent/schedule_create_dialog.dart';
import 'package:bistre_app/features/settings/agent/schedule_words.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_run_card.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<(RecordingStubGateway, FolioController)> _bootController(
  WidgetTester tester, {
  RecordingStubGateway? gw,
}) async {
  final gateway = gw ?? RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(gateway: gateway, defaultThreadTitle: 'Chat');
  addTearDown(() async {
    ctrl.dispose();
    await gateway.shutdown();
  });
  await ctrl.lifecycleController.bootstrap('memory');
  return (gateway, ctrl);
}

void main() {
  test(
    'ScheduleRunStatus parses wire values and ScheduleLedgerFilter is closed',
    () {
      final l10n = loadShellCatalogs();
      expect(ScheduleRunStatus.fromWire(''), ScheduleRunStatus.idle);
      expect(ScheduleRunStatus.fromWire('idle'), ScheduleRunStatus.idle);
      expect(
        ScheduleRunStatus.fromWire('triggered'),
        ScheduleRunStatus.started,
      );
      expect(ScheduleRunStatus.fromWire('started'), ScheduleRunStatus.started);
      expect(ScheduleRunStatus.fromWire('ok'), ScheduleRunStatus.completed);
      expect(
        ScheduleRunStatus.fromWire('succeeded'),
        ScheduleRunStatus.completed,
      );
      expect(
        ScheduleRunStatus.fromWire('invalid_schedule'),
        ScheduleRunStatus.invalidSchedule,
      );
      expect(
        ScheduleRunStatus.fromWire('diag.provider.auth_failed'),
        ScheduleRunStatus.failed,
      );
      expect(ScheduleRunStatus.idle.isFailure, isFalse);
      expect(ScheduleRunStatus.completed.isFailure, isFalse);
      expect(ScheduleRunStatus.invalidSchedule.isFailure, isTrue);
      expect(ScheduleRunStatus.failed.isFailure, isTrue);
      expect(scheduleRunStatusLabel(l10n, ScheduleRunStatus.idle), isNull);
      expect(
        scheduleRunStatusLabel(l10n, ScheduleRunStatus.completed),
        l10n.t(L10nKey.automationsLastCompleted),
      );
      expect(ScheduleLedgerFilter.values.length, 9);
    },
  );

  testWidgets(
    'McpRegistryBrowser shows shimmer while loading and recovers via Retry on initial and paginated failures',
    (tester) async {
      final firstLoad = Completer<EngineMcpRegistryPage>();
      var calls = 0;
      var failInitial = true;
      var failPage2 = true;
      const entry1 = EngineMcpRegistryEntry(
        name: 'Alpha Server',
        version: '1.0.0',
        server: EngineMcpServerConfig(
          id: 'reg_1',
          name: 'Alpha Server',
          transport: 'http',
          url: 'https://alpha.example.com/mcp',
        ),
        description: 'Alpha tools',
      );
      const entry2 = EngineMcpRegistryEntry(
        name: 'Beta Server',
        version: '1.0.0',
        server: EngineMcpServerConfig(
          id: 'reg_2',
          name: 'Beta Server',
          transport: 'http',
          url: 'https://beta.example.com/mcp',
        ),
        description: 'Beta tools',
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineMcpRegistryPage>('searchMcpRegistry', (call) async {
          calls++;
          final cursor = call.named['cursor'] as String?;
          if (calls == 1) return firstLoad.future;
          if (cursor == null) {
            if (failInitial) throw StateError('diag.network.unreachable');
            return const EngineMcpRegistryPage(
              entries: [entry1],
              nextCursor: 'p2',
            );
          }
          if (failPage2) throw StateError('diag.network.unreachable');
          return const EngineMcpRegistryPage(entries: [entry2]);
        });
      final (_, ctrl) = await _bootController(tester, gw: gw);
      final l10n = await pumpFresh(
        tester,
        Center(
          child: SizedBox(
            width: 480,
            child: McpRegistryBrowser(controller: ctrl),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const Key('mcp_registry_loading_shimmer')),
        findsOneWidget,
      );
      final shimmer = tester.widget<FolioLoadingShimmer>(
        find.byKey(const Key('mcp_registry_loading_shimmer')),
      );
      expect(shimmer.variant, FolioSkeletonVariant.listRows);

      firstLoad.completeError(StateError('diag.network.unreachable'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mcp_registry_retry_btn')), findsOneWidget);

      failInitial = false;
      await tester.tap(find.byKey(const Key('mcp_registry_retry_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Alpha Server'), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsAgentMcpRegistryMore)),
        findsOneWidget,
      );

      await tester.tap(find.text(l10n.t(L10nKey.settingsAgentMcpRegistryMore)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mcp_registry_retry_btn')), findsOneWidget);
      expect(find.text('Alpha Server'), findsOneWidget);

      failPage2 = false;
      await tester.tap(find.byKey(const Key('mcp_registry_retry_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Beta Server'), findsOneWidget);
      expect(find.byKey(const Key('mcp_registry_retry_btn')), findsNothing);
    },
  );

  testWidgets(
    'McpAddDialog blocks duplicate submits and keeps dialog open with error on failure',
    (tester) async {
      final firstSave = Completer<void>();
      var kvCalls = 0;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<void>('setKvMeta', (call) async {
          if (call.arg(0) == 'agent.mcp_servers') {
            kvCalls++;
            if (kvCalls == 1) await firstSave.future;
          }
        });
      final (_, ctrl) = await _bootController(tester, gw: gw);
      late BuildContext hostCtx;
      await pumpFresh(
        tester,
        Builder(
          builder: (ctx) {
            hostCtx = ctx;
            return const SizedBox.shrink();
          },
        ),
      );
      unawaited(showAddMcpServerDialog(hostCtx, controller: ctrl));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey<String>('mcp_name_input')),
          matching: find.byType(EditableText),
        ),
        'Docs MCP',
      );
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey<String>('mcp_endpoint_input')),
          matching: find.byType(EditableText),
        ),
        'https://docs.example.com/mcp',
      );
      await tester.pump();

      final submitBtn = find.byKey(const Key('mcp_add_submit_btn'));
      await tester.tap(submitBtn);
      await tester.pump();
      await tester.tap(submitBtn);
      await tester.pump();
      expect(kvCalls, 1);

      firstSave.completeError(StateError('diag.storage.write_failed'));
      await tester.pumpAndSettle();
      expect(submitBtn, findsOneWidget);
      expect(find.byKey(const Key('mcp_add_error_banner')), findsOneWidget);
      expect(find.text('Docs MCP'), findsOneWidget);

      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(kvCalls, 2);
      expect(submitBtn, findsNothing);
    },
  );

  testWidgets(
    'McpImportDialog focuses JSON input on the next frame after open',
    (tester) async {
      final (_, ctrl) = await _bootController(tester);
      late BuildContext hostCtx;
      await pumpFresh(
        tester,
        Builder(
          builder: (ctx) {
            hostCtx = ctx;
            return const SizedBox.shrink();
          },
        ),
      );
      unawaited(showMcpImportDialog(hostCtx, controller: ctrl));
      await tester.pump();
      await tester.pump();
      final jsonInput = tester.widget<QuillInput>(
        find.byKey(const ValueKey('mcp_import_json_input')),
      );
      expect(jsonInput.focusNode.hasFocus, isTrue);
    },
  );

  testWidgets(
    'AddScheduleDialog blocks duplicate submits and distinguishes invalid input from RPC diagnostics',
    (tester) async {
      final pending = Completer<EngineCronJob>();
      var upsertCalls = 0;
      String? failKey;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineCronJob>('upsertCronJob', (call) async {
          upsertCalls++;
          if (upsertCalls == 1) return pending.future;
          if (failKey != null) throw StateError(failKey);
          return call.arg(0) as EngineCronJob;
        });
      final (_, ctrl) = await _bootController(tester, gw: gw);
      var closed = false;
      final l10n = await pumpFresh(
        tester,
        AddScheduleDialog(
          controller: ctrl,
          workspaceId: 'default',
          onClose: () => closed = true,
        ),
      );
      await tester.pumpAndSettle();

      final inputs = find.byType(EditableText);
      await tester.enterText(inputs.at(1), 'every 1h');
      await tester.enterText(inputs.at(2), 'Summarize notes');
      await tester.pump();

      final submitBtn = find.byKey(const Key('schedule_add_btn'));
      await tester.tap(submitBtn);
      await tester.pump();
      await tester.tap(submitBtn);
      await tester.pump();
      expect(upsertCalls, 1);

      pending.completeError(StateError('diag.daemon.unavailable'));
      await tester.pumpAndSettle();
      expect(closed, isFalse);
      expect(find.byKey(const Key('schedule_error_banner')), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.diagDaemonUnavailable)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.automationsInvalidSchedule)),
        findsNothing,
      );

      failKey = 'diag.validation.invalid_input';
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(closed, isFalse);
      expect(
        find.text(l10n.t(L10nKey.automationsInvalidSchedule)),
        findsOneWidget,
      );
      expect(find.byKey(const Key('schedule_error_banner')), findsNothing);

      failKey = null;
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'ScheduleLedgerRow gates saved pulse on RPC success and ignores overlapping clicks',
    (tester) async {
      final pendingRun = Completer<String>();
      var runCalls = 0;
      const job = EngineCronJob(
        id: 'cron_guard_1',
        name: 'Morning Digest',
        scheduleExpr: '0 9 * * *',
        prompt: 'Digest',
        lastStatus: 'ok',
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<String>('startScheduledRun', (_) {
          runCalls++;
          return pendingRun.future;
        })
        ..on<EngineCronJob>('upsertCronJob', (_) {
          throw StateError('diag.daemon.unavailable');
        });
      final (_, ctrl) = await _bootController(tester, gw: gw);
      await pumpFresh(
        tester,
        Center(
          child: SizedBox(
            width: 560,
            child: ScheduleLedgerRow(
              controller: ctrl,
              job: job,
              rowPadding: const EdgeInsetsDirectional.all(8),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final pulseFinder = find.byKey(
        const ValueKey<String>('schedule_saved_pulse_cron_guard_1'),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('schedule_toggle_cron_guard_1')),
      );
      await tester.pumpAndSettle();
      expect(pulseFinder, findsNothing);

      final runBtn = find.byKey(
        const ValueKey<String>('schedule_run_now_cron_guard_1'),
      );
      await tester.tap(runBtn);
      await tester.pump();
      await tester.tap(runBtn);
      await tester.pump();
      expect(runCalls, 1);
      expect(pulseFinder, findsNothing);

      pendingRun.complete('run_1');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(pulseFinder, findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'AssistantEditorDialog confirms discard on Cancel, header close, backdrop tap, and Escape',
    (tester) async {
      final (_, ctrl) = await _bootController(tester);
      var closed = false;
      final l10n = await pumpFresh(
        tester,
        Navigator(
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            pageBuilder: (_, _, _) => AssistantEditorDialog(
              controller: ctrl,
              onClose: () => closed = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('assistant_editor_name_input')),
          matching: find.byType(EditableText),
        ),
        'Draft Researcher',
      );
      await tester.pump();

      // 1. Cancel button opens confirm dialog; canceling keeps editor open.
      await tester.tap(find.byKey(const Key('assistant_editor_cancel_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bistre_confirm_accept')), findsOneWidget);
      await tester.tap(find.byKey(const Key('bistre_confirm_cancel')));
      await tester.pumpAndSettle();
      expect(closed, isFalse);
      expect(find.text('Draft Researcher'), findsOneWidget);

      // 2. Header close opens confirm dialog; canceling keeps editor open.
      await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.shellClose)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bistre_confirm_accept')), findsOneWidget);
      await tester.tap(find.byKey(const Key('bistre_confirm_cancel')));
      await tester.pumpAndSettle();
      expect(closed, isFalse);

      // 3. Backdrop tap opens confirm dialog; canceling keeps editor open.
      await tester.tapAt(const Offset(6, 6));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bistre_confirm_accept')), findsOneWidget);
      await tester.tap(find.byKey(const Key('bistre_confirm_cancel')));
      await tester.pumpAndSettle();
      expect(closed, isFalse);

      // 4. Escape opens confirm dialog; confirming closes editor.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bistre_confirm_accept')), findsOneWidget);
      await tester.tap(find.byKey(const Key('bistre_confirm_accept')));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'StudioRunLedgerRow localizes known errorKey and hides unknown diag keys',
    (tester) async {
      final (_, ctrl) = await _bootController(tester);
      const knownRun = EngineAgentRun(
        id: 'run_known',
        threadId: 'thread_1',
        status: EngineRunStatus.failed,
        mode: 'act',
        unattendedPolicy: 'ask',
        stepIndex: 1,
        maxSteps: 4,
        lastHeartbeatMs: 1000,
        costMicros: 0,
        createdAtMs: 1000,
        updatedAtMs: 2000,
        errorKey: 'diag.provider.rate_limited',
      );
      const unknownRun = EngineAgentRun(
        id: 'run_unknown',
        threadId: 'thread_1',
        status: EngineRunStatus.failed,
        mode: 'act',
        unattendedPolicy: 'ask',
        stepIndex: 1,
        maxSteps: 4,
        lastHeartbeatMs: 1000,
        costMicros: 0,
        createdAtMs: 1000,
        updatedAtMs: 2000,
        errorKey: 'diag.custom.unmapped_code',
      );
      final l10n = await pumpFresh(
        tester,
        SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              StudioRunLedgerRow(run: knownRun, controller: ctrl),
              StudioRunLedgerRow(run: unknownRun, controller: ctrl),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_expand_run_known')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_expand_run_unknown')),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.t(L10nKey.diagProviderRateLimited)),
        findsOneWidget,
      );
      expect(find.text('diag.provider.rate_limited'), findsNothing);
      expect(find.text(l10n.t(L10nKey.diagInternalError)), findsOneWidget);
      expect(find.text('diag.custom.unmapped_code'), findsNothing);
    },
  );
}
