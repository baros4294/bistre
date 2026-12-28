import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineAgentRun _subRun(String id, String threadId) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: 'parent-run',
  subRunId: id,
  mode: 'worker',
  status: EngineRunStatus.running,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 16000,
  costMicros: 250000,
  spawnDepth: 1,
  createdAtMs: 1000,
  updatedAtMs: 16000,
);

Future<FolioController> _boot(
  RecordingStubGateway gw,
  List<EngineAgentRun> runs,
) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final onlyActive = c.named['onlyActive'] == true;
    return onlyActive ? runs.where((r) => r.isActive).toList() : runs;
  });
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void registerSubagentLabelTests() {
  testWidgets(
    'SubagentLiveDrawer localizes control notes and step event types',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _subRun('sub-labels', thread.id);
      gw
        ..on<EngineSubagentTranscriptSlice>(
          'listSubagentTranscript',
          (_) => const EngineSubagentTranscriptSlice(
            subRunId: 'sub-labels',
            mode: 'index',
            totalEntries: 3,
            indexRows: [
              EngineSubagentTranscriptIndexRow(
                step: 1,
                eventType: 'tool_result',
                status: 'ok',
                charLen: 120,
                errorFlag: false,
              ),
              EngineSubagentTranscriptIndexRow(
                step: 2,
                eventType: 'compaction_summary',
                status: 'ok',
                charLen: 80,
                errorFlag: false,
              ),
              EngineSubagentTranscriptIndexRow(
                step: 3,
                eventType: 'future_unknown_event',
                status: 'ok',
                charLen: 40,
                errorFlag: false,
              ),
            ],
          ),
        )
        ..on<EngineSubagentControlResult>(
          'controlSubagent',
          (_) => const EngineSubagentControlResult(
            subRunId: 'sub-labels',
            action: 'stop',
            ok: true,
            status: 'stopped',
            message: 'stopped_by_user',
          ),
        );
      final ctrl = await _boot(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 6);

      expect(
        find.textContaining(l10n.t(L10nKey.subagentEventToolResult)),
        findsOneWidget,
      );
      expect(
        find.textContaining(l10n.t(L10nKey.subagentEventCompactionSummary)),
        findsOneWidget,
      );
      expect(
        find.textContaining(l10n.t(L10nKey.subagentEventStep)),
        findsOneWidget,
      );
      expect(find.textContaining('tool_result'), findsNothing);
      expect(find.textContaining('compaction_summary'), findsNothing);
      expect(find.textContaining('future_unknown_event'), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionStop)));
      await pumpFrames(t, 6);
      expect(
        find.text(l10n.t(L10nKey.subagentControlStoppedByUser)),
        findsOneWidget,
      );
      expect(find.textContaining('stopped_by_user'), findsNothing);
    },
  );

  testWidgets(
    'SubagentLiveDrawer resolves caught diag keys without rendering raw diag.*',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Diag', updatedAtMs: 2000);
      final run = _subRun('sub-diag', thread.id);
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => throw StateError('diag.storage.io_error'),
      );
      final ctrl = await _boot(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 6);

      expect(find.text(l10n.t(L10nKey.diagStorageIoError)), findsOneWidget);
      expect(find.textContaining('diag.'), findsNothing);

      gw.on<EngineSubagentControlResult>(
        'controlSubagent',
        (_) => throw StateError('diag.future.unmapped_code'),
      );
      await t.tap(find.text(l10n.t(L10nKey.subagentActionStop)));
      await pumpFrames(t, 6);
      expect(find.text(l10n.t(L10nKey.diagInternalError)), findsOneWidget);
      expect(find.textContaining('diag.'), findsNothing);
    },
  );

  testWidgets(
    'SubagentConflictSheet localizes raw check status and apply-failure messages',
    (t) async {
      const details = SubagentConflictDetails(
        subRunId: 'sub-conflict-raw',
        unifiedDiff: '+++ b/lib/app.dart\n@@ -1 +1 @@\n-old\n+new\n',
        filesChanged: ['lib/app.dart'],
        testStatus: 'stopped_by_user',
        worktreePath: '/tmp/wt-raw',
      );
      final l10n = await pumpThemed(
        t,
        SubagentConflictSheet(
          details: details,
          onApply: () async => const EngineWorktreeConflictResult(
            subRunId: 'sub-conflict-raw',
            status: 'conflict_preserved',
            applied: false,
            discarded: false,
            message: 'error: patch failed: lib/app.dart:1',
          ),
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async {},
          onClose: () {},
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      expect(
        find.text(
          l10n.t(L10nKey.subagentConflictTestStatus, <String, Object?>{
            'status': l10n.t(L10nKey.subagentControlStoppedByUser),
          }),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('stopped_by_user'), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictApply)));
      await pumpFrames(t, 4);
      expect(
        find.text(l10n.t(L10nKey.subagentConflictApplyFailed)),
        findsOneWidget,
      );
      expect(find.textContaining('patch failed'), findsNothing);
    },
  );
}
