import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_inspector_section.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import 'subagent_live_drawer_suite.dart';

EngineAgentRun _subRun({
  required String id,
  String threadId = 'thread-1',
  String parentRunId = 'parent-run',
  String status = 'running',
  String mode = 'worker',
  String? heldBy,
  String? worktreePath,
  int spawnDepth = 1,
  int costMicros = 250000,
  int createdAtMs = 1000,
  int updatedAtMs = 16000,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: parentRunId,
  subRunId: id,
  mode: mode,
  status: status,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: updatedAtMs,
  costMicros: costMicros,
  spawnDepth: spawnDepth,
  heldBy: heldBy,
  worktreePath: worktreePath,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

Future<FolioController> _bootController(
  RecordingStubGateway gw, {
  List<EngineAgentRun> runs = const [],
}) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final onlyActive = c.named['onlyActive'] == true;
    return onlyActive ? runs.where((r) => r.isActive).toList() : runs;
  });
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.bootstrap('memory');
  return ctrl;
}

void main() {
  test('buildSubagentTree orders hierarchy and maps lifecycle states', () {
    final childA = _subRun(id: 'sub-a', mode: 'explore');
    final grandChild = _subRun(
      id: 'sub-a1',
      parentRunId: 'sub-a',
      createdAtMs: 2000,
      mode: 'verifier',
      status: 'completed',
    );
    final conflict = _subRun(
      id: 'sub-b',
      createdAtMs: 1500,
      status: 'conflict_preserved',
      worktreePath: '/tmp/wt-b',
    );

    final roots = buildSubagentTree([grandChild, conflict, childA]);
    expect(roots.length, 2);
    expect(roots[0].effectiveSubRunId, 'sub-a');
    expect(roots[0].depth, 0);
    expect(roots[0].children.single.effectiveSubRunId, 'sub-a1');
    expect(roots[0].children.single.depth, 1);
    expect(subagentProfileKey(childA), L10nKey.subagentProfileExplore);
    expect(subagentProfileKey(grandChild), L10nKey.subagentProfileVerifier);
    expect(subagentProfileKey(conflict), L10nKey.subagentProfileWorker);

    expect(subagentStatusKey('running'), L10nKey.subagentStatusRunning);
    expect(
      subagentStatusKey('awaiting_approval'),
      L10nKey.subagentStatusAwaitingApproval,
    );
    expect(subagentStatusKey('stopped'), L10nKey.subagentStatusStopped);
    expect(subagentStatusKey('interrupted'), L10nKey.subagentStatusInterrupted);
    expect(subagentStatusKey('completed'), L10nKey.subagentStatusCompleted);
    expect(
      subagentStatusKey('conflict_preserved'),
      L10nKey.subagentStatusConflictPreserved,
    );
    expect(subagentStatusKey('failed'), L10nKey.subagentStatusFailed);
    expect(subagentHeldByKey('user'), L10nKey.subagentHeldByUser);
    expect(
      subagentHeldByKey('orchestrator'),
      L10nKey.subagentHeldByOrchestrator,
    );

    const diff =
        'diff --git a/lib/foo.dart b/lib/foo.dart\n'
        '+++ b/lib/foo.dart\n'
        '@@ -1 +1 @@\n+ok\n';
    expect(parseChangedFilesFromDiff(diff), ['lib/foo.dart']);
  });

  testWidgets(
    'SubagentInspectorSection renders lifecycle badges and scoped Tier-2 approval',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final runs = [
        _subRun(
          id: 'sub-run-1',
          threadId: thread.id,
          status: 'awaiting_approval',
          heldBy: 'user',
        ),
        _subRun(
          id: 'sub-run-2',
          threadId: thread.id,
          status: 'conflict_preserved',
          worktreePath: '/tmp/wt-2',
          heldBy: 'orchestrator',
        ),
      ];
      final ctrl = await _bootController(gw, runs: runs);
      addTearDown(ctrl.dispose);
      gw.emit(
        ToolApprovalRequestedEvent(
          threadId: thread.id,
          runId: 'sub-run-1',
          callId: 'call-99',
          toolName: 'exec',
          argumentsJson: '{"cmd":"cargo test"}',
          riskTier: 'tier2_destructive',
        ),
      );
      await pumpFrames(t, 4);

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(
          child: SubagentInspectorSection(controller: ctrl, subagents: runs),
        ),
        size: const Size(520, 760),
      );
      await pumpFrames(t, 4);

      expect(
        find.text(l10n.t(L10nKey.subagentStatusAwaitingApproval)),
        findsOneWidget,
      );
      expect(find.text(l10n.t(L10nKey.subagentHeldByUser)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.subagentHeldByOrchestrator)),
        findsOneWidget,
      );

      final approveBtn = find.text(l10n.t(L10nKey.toolApproveOnce));
      expect(approveBtn, findsOneWidget);
      await t.tap(approveBtn);
      await pumpFrames(t, 4);
      final scopedCalls = gw.callsTo('respondToolApprovalScoped');
      expect(scopedCalls.length, 1);
      expect(scopedCalls.single.named['runId'], 'sub-run-1');
      expect(scopedCalls.single.named['callId'], 'call-99');

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)).first);
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsNothing);
    },
  );

  testWidgets(
    'SubagentLiveDrawer loads index then expands slice and guards IME Enter',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _subRun(
        id: 'sub-live',
        threadId: thread.id,
        heldBy: 'orchestrator',
      );
      gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (c) {
        final mode = c.named['mode'] as String? ?? 'index';
        if (mode == 'index') {
          return const EngineSubagentTranscriptSlice(
            subRunId: 'sub-live',
            mode: 'index',
            totalEntries: 1,
            indexRows: [
              EngineSubagentTranscriptIndexRow(
                step: 1,
                eventType: 'tool_call',
                toolName: 'read_file',
                status: 'ok',
                charLen: 420,
                errorFlag: false,
              ),
            ],
          );
        }
        return const EngineSubagentTranscriptSlice(
          subRunId: 'sub-live',
          mode: 'slice',
          totalEntries: 1,
          entries: [
            EngineSubagentTranscriptEntry(
              id: 'e-1',
              step: 1,
              role: 'assistant',
              content: 'Read file lib/main.dart cleanly',
              toolName: 'read_file',
              status: 'ok',
              createdAtMs: 1200,
              truncated: true,
            ),
          ],
        );
      });
      final ctrl = await _bootController(gw, runs: [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 6);

      final stepRow = find.textContaining('read_file');
      expect(stepRow, findsOneWidget);
      await t.tap(stepRow);
      await pumpFrames(t, 6);
      expect(find.textContaining('Read file lib/main.dart'), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.subagentDrawerTruncated)),
        findsOneWidget,
      );

      final inputFinder = find.byType(EditableText);
      await t.tap(inputFinder);
      await pumpFrames(t, 2);
      final editable = t.widget<EditableText>(inputFinder);
      editable.controller.value = const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFrames(t, 2);
      expect(gw.callsTo('controlSubagent'), isEmpty);

      editable.controller.value = const TextEditingValue(
        text: 'Focus on tests first',
        selection: TextSelection.collapsed(offset: 20),
      );
      await t.tap(find.text(l10n.t(L10nKey.subagentActionSteer)));
      await pumpFrames(t, 4);
      final controls = gw.callsTo('controlSubagent');
      expect(controls.length, 1);
      final req = controls.single.arg(0)! as EngineSubagentControlRequest;
      expect(req.action, 'steer');
      expect(req.message, 'Focus on tests first');
    },
  );

  testWidgets('SubagentConflictSheet handles Apply, Continue, and Discard+GC', (
    t,
  ) async {
    var applied = 0;
    var continued = 0;
    var discarded = 0;
    var closed = 0;
    const details = SubagentConflictDetails(
      subRunId: 'sub-conflict',
      unifiedDiff: '+++ b/lib/app.dart\n@@ -1 +1 @@\n-old\n+new\n',
      filesChanged: ['lib/app.dart'],
      testStatus: 'failed (1 test)',
      worktreePath: '/tmp/bistre-wt-conflict',
    );
    final l10n = await pumpThemed(
      t,
      SubagentConflictSheet(
        details: details,
        onApply: () async {
          applied++;
          return const EngineWorktreeConflictResult(
            subRunId: 'sub-conflict',
            status: 'applied',
            applied: true,
            discarded: false,
            message: 'Applied cleanly',
          );
        },
        onInspect: () {},
        onContinueToResolve: () async => continued++,
        onDiscardAndGc: () async => discarded++,
        onClose: () => closed++,
      ),
      size: const Size(760, 760),
    );
    await pumpFrames(t, 4);

    expect(find.textContaining('lib/app.dart'), findsWidgets);
    await t.tap(find.text(l10n.t(L10nKey.subagentConflictContinueResolve)));
    await pumpFrames(t, 4);
    expect(continued, 1);

    await t.tap(find.text(l10n.t(L10nKey.subagentConflictDiscard)));
    await pumpFrames(t, 4);
    expect(discarded, 1);

    await t.tap(find.text(l10n.t(L10nKey.subagentConflictApply)));
    await pumpFrames(t, 4);
    expect(applied, 1);
    expect(closed, greaterThanOrEqualTo(1));
  });

  testWidgets(
    'Subagent surfaces render overflow-free under Arabic RTL and 200% zoom',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'RTL', updatedAtMs: 2000);
      final run = _subRun(
        id: 'sub-rtl',
        threadId: thread.id,
        status: 'conflict_preserved',
        heldBy: 'user',
        worktreePath: '/tmp/wt-rtl',
      );
      final ctrl = await _bootController(gw, runs: [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SubagentInspectorSection(controller: ctrl, subagents: [run]),
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(390, 844),
      );
      await pumpFrames(t, 4);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'SubagentInspectorSection sends localized conflict resolve prompt',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Conflict', updatedAtMs: 2000);
      final run = _subRun(
        id: 'sub-conflict-ar',
        threadId: thread.id,
        status: 'conflict_preserved',
        worktreePath: '/tmp/wt-ar',
      );
      final ctrl = await _bootController(gw, runs: [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => SingleChildScrollView(
                child: SubagentInspectorSection(
                  controller: ctrl,
                  subagents: [run],
                ),
              ),
            ),
          ],
        ),
        locale: 'ar',
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);
      await t.tap(find.text(l10n.t(L10nKey.subagentConflictContinueResolve)));
      await pumpFrames(t, 4);

      final controls = gw.callsTo('controlSubagent');
      expect(controls.length, 1);
      final req = controls.single.arg(0)! as EngineSubagentControlRequest;
      expect(req.action, 'continue');
      expect(req.message, l10n.t(L10nKey.subagentConflictResolvePrompt));
      expect(
        req.message,
        isNot('Resolve merge conflict in preserved worktree.'),
      );
    },
  );

  testWidgets(
    'Subagent approval card renders shell/diff previews and forwards feedback + saveAllowlist',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'SubagentPreview', updatedAtMs: 2000);
      final run = _subRun(
        id: 'sub-shell',
        threadId: thread.id,
        status: 'awaiting_approval',
        heldBy: 'user',
      );
      final ctrl = await _bootController(gw, runs: [run]);
      addTearDown(ctrl.dispose);
      gw
        ..emit(
          ToolApprovalRequestedEvent(
            threadId: thread.id,
            runId: 'sub-shell',
            callId: 'call-shell-sub',
            toolName: 'shell',
            argumentsJson: '{"command":"cargo test -p bistre-core tool_batch"}',
            riskTier: 'tier2_destructive',
            allowlistPrefix: 'cargo test',
          ),
        )
        ..emit(
          ToolApprovalRequestedEvent(
            threadId: thread.id,
            runId: 'sub-shell',
            callId: 'call-edit-sub',
            toolName: 'edit',
            argumentsJson: '{"path":"lib/main.dart","old_text":"oldLine","new_text":"newLine"}',
            riskTier: 'tier1_workspace_write',
          ),
        );
      await pumpFrames(t, 4);

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(
          child: SubagentInspectorSection(controller: ctrl, subagents: [run]),
        ),
        size: const Size(520, 900),
      );
      await pumpFrames(t, 4);

      expect(find.text('cargo test -p bistre-core tool_batch'), findsOneWidget);
      expect(find.byType(ToolDiffViewer), findsOneWidget);
      final allowLbl = l10n.t(L10nKey.toolAlwaysAllowPrefix, {
        'prefix': 'cargo test',
      });
      expect(find.text(allowLbl), findsOneWidget);

      await t.tap(find.text(l10n.t(L10nKey.toolComment)).first);
      await pumpFrames(t, 4);
      final input = find.byWidgetPredicate(
        (w) =>
            w is QuillInput &&
            w.placeholder == l10n.t(L10nKey.toolFeedbackPlaceholder),
      );
      await t.enterText(input, '  Run unit tests only  ');
      await pumpFrames(t, 4);
      await t.tap(find.text(allowLbl));
      await pumpFrames(t, 4);

      final calls = gw.callsTo('respondToolApprovalScoped');
      expect(calls.length, 1);
      expect(calls.single.named['callId'], 'call-shell-sub');
      expect(calls.single.named['decision'], 'approve_once');
      expect(calls.single.named['feedback'], 'Run unit tests only');
      expect(calls.single.named['saveAllowlist'], true);
    },
  );

  registerSubagentLiveDrawerTests();
}
