import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_model.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_run_card.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:bistre_app/features/studio/studio_tool_inspector.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineRunStep _step({
  required String id,
  required String runId,
  int stepIndex = 0,
  String kind = 'tool_call',
  String toolName = 'read_file',
  String riskTier = 'tier0_read_only',
  String? idempotencyKey,
  String status = 'completed',
  String inputJson = '{"path":"lib/main.dart"}',
  String outputJson = '{"summary":"Read lib/main.dart","ok":true}',
  int durationMs = 120,
  int createdAtMs = 1000,
  int? completedAtMs = 1120,
}) => EngineRunStep(
  id: id,
  runId: runId,
  stepIndex: stepIndex,
  kind: kind,
  toolName: toolName,
  riskTier: riskTier,
  idempotencyKey: idempotencyKey ?? '$runId:tool:call-$id',
  status: status,
  inputJson: inputJson,
  outputJson: outputJson,
  durationMs: durationMs,
  createdAtMs: createdAtMs,
  completedAtMs: completedAtMs,
);

EngineAgentRun _run({
  required String id,
  required String threadId,
  EngineRunStatus status = EngineRunStatus.completed,
  int stepIndex = 1,
  int maxSteps = 4,
  int createdAtMs = 1000,
  int updatedAtMs = 2000,
  int costMicros = 5000,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  mode: 'act',
  status: status,
  stepIndex: stepIndex,
  maxSteps: maxSteps,
  unattendedPolicy: 'pause_and_notify',
  lastHeartbeatMs: updatedAtMs,
  costMicros: costMicros,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

Future<FolioController> _bootController(RecordingStubGateway gw) async {
  final l10n = loadShellCatalogs();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    onClockFormatSynced: l10n.setClockFormat,
    isDevEnvironment: true,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  group('EngineRunStep decoding', () {
    test('decodes RunStepRecord wire maps sorted by stepIndex then time', () {
      final decoded = decodeEngineRunSteps(<Object?>[
        <String, Object?>{
          'id': 's-2',
          'run_id': 'run-1',
          'step_index': 2,
          'kind': 'tool_call',
          'tool_name': 'grep',
          'risk_tier': 'tier0_read_only',
          'idempotency_key': 'run-1:tool:call-2',
          'status': 'completed',
          'input_json': '{"pattern":"TODO"}',
          'output_json': '{"summary":"3 hits","ok":true}',
          'duration_ms': 45,
          'created_at_ms': 1200,
          'completed_at_ms': 1245,
        },
        <String, Object?>{
          'id': 's-1b',
          'run_id': 'run-1',
          'step_index': 1,
          'kind': 'tool_call',
          'tool_name': 'edit_file',
          'risk_tier': 'tier1_reversible_edit',
          'idempotency_key': 'run-1:tool:call-1b',
          'status': 'completed',
          'input_json': '{"path":"a.dart"}',
          'output_json': '{"summary":"Edited a.dart","ok":true}',
          'duration_ms': 80,
          'created_at_ms': 1150,
          'completed_at_ms': 1230,
        },
        <String, Object?>{
          'id': 's-1a',
          'run_id': 'run-1',
          'step_index': 1,
          'kind': 'llm_call',
          'tool_name': kTestChatModel,
          'risk_tier': 'tier0_read_only',
          'idempotency_key': 'req-1',
          'status': 'completed',
          'input_json': '{}',
          'output_json': '{}',
          'duration_ms': 300,
          'created_at_ms': 1100,
          'completed_at_ms': null,
        },
      ]);

      expect(decoded.map((s) => s.id).toList(), <String>[
        's-1a',
        's-1b',
        's-2',
      ]);
      expect(decoded[0].isToolStep, isFalse);
      expect(decoded[0].callId, 's-1a');
      expect(decoded[1].isToolStep, isTrue);
      expect(decoded[1].callId, 'call-1b');
      expect(decoded[1].riskTier, 'tier1_reversible_edit');
      expect(decoded[2].durationMs, 45);
      expect(decoded[2].completedAtMs, 1245);
    });

    test('caps oversized input or output payloads when mapping step', () {
      final hugeArgs = '{"data":"${'a' * (kMaxToolActivityArgsChars + 512)}"}';
      final hugeOut =
          '{"output":"${'b' * (kMaxToolActivityOutputChars + 512)}"}';
      final entry = toolActivityFromRunStep(
        _step(
          id: 'big',
          runId: 'run-1',
          inputJson: hugeArgs,
          outputJson: hugeOut,
        ),
        threadId: 't-1',
      );
      expect(
        entry.argumentsJson.length,
        lessThanOrEqualTo(kMaxToolActivityArgsChars),
      );
      expect(
        entry.outputText.length,
        lessThanOrEqualTo(kMaxToolActivityOutputChars),
      );
      expect(entry.threadId, 't-1');
      expect(entry.runId, 'run-1');
    });
  });

  group('Bounded run-step cache', () {
    test(
      'evicts least recently used completed run beyond cache limit',
      () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        gw.on<List<EngineRunStep>>(
          'listRunSteps',
          (c) => <EngineRunStep>[
            _step(id: 's-${c.arg(0)}', runId: c.arg(0)! as String),
          ],
        );
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);

        ctrl.session.maxCachedRunStepRuns = 2;
        await ctrl.toolApprovalController.hydrateRunSteps('run-1');
        await ctrl.toolApprovalController.hydrateRunSteps('run-2');
        expect(
          ctrl.toolApprovalController.toolActivitiesForRun('run-1'),
          hasLength(1),
        );

        await ctrl.toolApprovalController.hydrateRunSteps('run-3');
        expect(ctrl.session.cachedRunStepRunCount, 2);
        expect(ctrl.session.hasCachedRunSteps('run-1'), isTrue);
        expect(ctrl.session.hasCachedRunSteps('run-2'), isFalse);
        expect(ctrl.session.hasCachedRunSteps('run-3'), isTrue);
      },
    );

    test('deduplicates concurrent listRunSteps RPCs for one runId', () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final gate = Completer<List<EngineRunStep>>();
      gw.on<List<EngineRunStep>>('listRunSteps', (_) => gate.future);
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);

      final f1 = ctrl.toolApprovalController.hydrateRunSteps('run-dup');
      final f2 = ctrl.toolApprovalController.hydrateRunSteps('run-dup');
      gate.complete(<EngineRunStep>[_step(id: '1', runId: 'run-dup')]);
      final (r1, r2) = await (f1, f2).wait;

      expect(r1, hasLength(1));
      expect(r2, hasLength(1));
      expect(gw.callsTo('listRunSteps'), hasLength(1));
    });

    test(
      'overlays live tool updates while active then refreshes on finish',
      () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Audit thread');
        gw.agentRuns.add(
          _run(
            id: 'run-live',
            threadId: thread.id,
            status: EngineRunStatus.running,
          ),
        );
        var persistedStatus = 'running';
        var persistedDuration = 0;
        gw.on<List<EngineRunStep>>(
          'listRunSteps',
          (_) => <EngineRunStep>[
            _step(
              id: 'step-1',
              runId: 'run-live',
              idempotencyKey: 'run-live:tool:call-1',
              status: persistedStatus,
              durationMs: persistedDuration,
              outputJson: persistedStatus == 'completed'
                  ? '{"summary":"Persisted result","ok":true}'
                  : '{}',
            ),
          ],
        );
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);

        await ctrl.agentRunController.refreshRunsAndPower();
        await ctrl.toolApprovalController.hydrateRunSteps('run-live');
        ctrl.toolApprovalController.onToolActivityEvent(
          ToolExecutionUpdatedEvent(
            threadId: thread.id,
            runId: 'run-live',
            callId: 'call-1',
            toolName: 'read_file',
            argumentsJson: '{"path":"lib/main.dart"}',
            riskTier: 'tier0_read_only',
            status: 'completed',
            summary: 'Live completed',
            outputText: 'live-output',
            durationMs: 75,
          ),
        );
        final activeRows = ctrl.toolApprovalController.toolActivitiesForRun(
          'run-live',
        );
        expect(activeRows, hasLength(1));
        expect(activeRows.first.summary, 'Live completed');
        expect(activeRows.first.durationMs, 75);

        persistedStatus = 'completed';
        persistedDuration = 90;
        gw.agentRuns[0] = _run(id: 'run-live', threadId: thread.id);
        ctrl.engineEventController.handleEngineEvent(
          RunFinishedEvent(
            threadId: thread.id,
            nodeId: 'n-1',
            cancelled: false,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final settled = ctrl.toolApprovalController.toolActivitiesForRun(
          'run-live',
        );
        expect(settled, hasLength(1));
        expect(settled.first.summary, 'Persisted result');
        expect(settled.first.durationMs, 90);
      },
    );

    test('starting a second run preserves first run tool history', () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Multi-run thread');
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);

      ctrl.toolApprovalController.recordToolActivity(
        ToolActivityEntry(
          id: 'call-r1',
          toolName: 'read_file',
          summary: 'Read a.dart',
          status: 'completed',
          durationMs: 50,
          threadId: thread.id,
          runId: 'run-1',
        ),
      );
      ctrl.agentRunController.onRunStarted(thread.id, 'node-2');

      final r1 = ctrl.toolApprovalController.toolActivitiesForRun('run-1');
      expect(r1, hasLength(1));
      expect(r1.first.id, 'call-r1');
    });
  });

  group('Studio run-step hydration UI', () {
    testWidgets(
      'hydrates persisted steps into StudioToolInspectorList on open',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Restarted thread');
        gw.agentRuns.add(_run(id: 'run-persisted', threadId: thread.id));
        gw.on<List<EngineRunStep>>(
          'listRunSteps',
          (c) => c.arg(0) == 'run-persisted'
              ? <EngineRunStep>[
                  _step(
                    id: 's1',
                    runId: 'run-persisted',
                    inputJson: '{"path":"pubspec.yaml"}',
                    outputJson: '{"summary":"Read pubspec.yaml","ok":true}',
                    durationMs: 140,
                  ),
                ]
              : const <EngineRunStep>[],
        );
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);

        expect(gw.callsTo('listRunSteps'), isEmpty);

        await pumpFresh(
          tester,
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 360,
              height: 700,
              child: RunsDockPanel(controller: ctrl),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(gw.callsTo('listRunSteps'), hasLength(1));
        expect(find.byType(StudioToolInspectorList), findsOneWidget);
        expect(find.text('read_file'), findsOneWidget);
        expect(find.text('Read pubspec.yaml'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('studio_tool_call_call-s1')),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('pubspec.yaml'), findsWidgets);

        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      },
    );

    testWidgets('expanding StudioRunLedgerRow uses cache without extra RPC', (
      tester,
    ) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Ledger thread');
      final run = _run(id: 'run-ledger', threadId: thread.id);
      gw.agentRuns.add(run);
      gw.on<List<EngineRunStep>>(
        'listRunSteps',
        (_) => <EngineRunStep>[
          _step(id: 'a', runId: 'run-ledger', toolName: 'grep', durationMs: 40),
          _step(
            id: 'b',
            runId: 'run-ledger',
            stepIndex: 1,
            toolName: 'edit_file',
            durationMs: 90,
          ),
        ],
      );
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);

      await ctrl.toolApprovalController.hydrateRunSteps('run-ledger');
      expect(gw.callsTo('listRunSteps'), hasLength(1));

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            height: 700,
            child: StudioRunLedgerRow(run: run, controller: ctrl),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_expand_run-ledger')),
      );
      await tester.pumpAndSettle();

      expect(gw.callsTo('listRunSteps'), hasLength(1));
      expect(
        find.byKey(const ValueKey<String>('studio_run_tool_count_run-ledger')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('studio_run_tools_run-ledger')),
        findsOneWidget,
      );
      expect(find.text('grep'), findsOneWidget);
      expect(find.text('edit_file'), findsOneWidget);

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });

    testWidgets(
      'StudioRunComparisonLedger reports per-run tool count latency',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Compare thread');
        final runA = _run(id: 'run-a', threadId: thread.id);
        final runB = _run(
          id: 'run-b',
          threadId: thread.id,
          createdAtMs: 3000,
          updatedAtMs: 4500,
        );
        gw.agentRuns.addAll(<EngineAgentRun>[runA, runB]);
        gw.on<List<EngineRunStep>>('listRunSteps', (c) {
          return switch (c.arg(0)) {
            'run-a' => <EngineRunStep>[
              _step(id: 'a1', runId: 'run-a', durationMs: 100),
              _step(id: 'a2', runId: 'run-a', stepIndex: 1, durationMs: 300),
            ],
            'run-b' => <EngineRunStep>[
              _step(id: 'b1', runId: 'run-b', durationMs: 500),
            ],
            _ => const <EngineRunStep>[],
          };
        });
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);

        await pumpFresh(
          tester,
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 560,
              height: 700,
              child: StudioRunComparisonLedger(
                runs: <EngineAgentRun>[runA, runB],
                controller: ctrl,
                initialBaselineId: 'run-a',
                initialCandidateId: 'run-b',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('200 ms (2)'), findsOneWidget);
        expect(find.text('500 ms (1)'), findsOneWidget);

        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      },
    );

    testWidgets(
      'renders and expands spawn_subagent output inline in ToolTimelineRow on desktop and mobile',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Subagent tool card thread');
        gw.agentRuns.add(_run(id: 'run-sub-tool', threadId: thread.id));
        gw.on<List<EngineRunStep>>(
          'listRunSteps',
          (c) => c.arg(0) == 'run-sub-tool'
              ? <EngineRunStep>[
                  _step(
                    id: 'sub-1',
                    runId: 'run-sub-tool',
                    toolName: 'spawn_subagent',
                    inputJson: '{"task":"Summarize WAL durability guarantees","role":"Explore"}',
                    outputJson: '{"summary":"WAL uses FULL sync with 1000-page autocheckpoint.","ok":true}',
                    durationMs: 420,
                  ),
                ]
              : const <EngineRunStep>[],
        );
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);

        final entries = await ctrl.toolApprovalController.hydrateRunSteps(
          'run-sub-tool',
        );
        expect(entries, hasLength(1));
        final entry = entries.single;
        expect(entry.toolName, 'spawn_subagent');

        for (final width in <double>[720, 360]) {
          await pumpFresh(
            tester,
            Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: ToolTimelineRow(
                  entry: entry,
                  reduceMotionOverride: true,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('Explore'), findsOneWidget);
          expect(
            find.text('Summarize WAL durability guarantees'),
            findsOneWidget,
          );

          await tester.tap(find.text('Explore'));
          await tester.pumpAndSettle();

          expect(
            find.textContaining('WAL uses FULL sync with 1000-page'),
            findsOneWidget,
          );
        }

        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      },
    );
  });
}
