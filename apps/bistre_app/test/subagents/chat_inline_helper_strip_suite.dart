import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_overlay_coordinator.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineAgentRun _subRun({
  required String id,
  String threadId = 'thread-1',
  EngineRunStatus status = EngineRunStatus.running,
  String mode = 'worker',
  String? worktreePath,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: 'parent-run',
  subRunId: id,
  mode: mode,
  status: status,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 16000,
  costMicros: 250000,
  spawnDepth: 1,
  worktreePath: worktreePath,
  createdAtMs: 1000,
  updatedAtMs: 16000,
);

Future<FolioController> _boot(
  RecordingStubGateway gw, {
  List<EngineAgentRun> runs = const [],
}) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final onlyActive = c.named['onlyActive'] == true;
    return onlyActive ? runs.where((r) => r.isActive).toList() : runs;
  });
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  testWidgets(
    'ChatInlineHelperStrip hides when idle and surfaces inline approval/conflict/drawer while Studio is closed',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Chat', updatedAtMs: 2000);
      final ctrl = await _boot(
        gw,
        runs: [
          _subRun(
            id: 'sub-done',
            threadId: thread.id,
            status: EngineRunStatus.completed,
          ),
          _subRun(id: 'sub-other', threadId: 'thread-other'),
        ],
      );
      addTearDown(ctrl.dispose);
      expect(ctrl.studioPaneOpen, isFalse);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final l10n = await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
        ),
        size: const Size(800, 700),
      );
      expect(
        find.byKey(const ValueKey('chat_inline_helper_strip')),
        findsNothing,
      );

      final active = [
        _subRun(
          id: 'sub-ap',
          threadId: thread.id,
          status: EngineRunStatus.waitingApproval,
        ),
        _subRun(
          id: 'sub-conf',
          threadId: thread.id,
          status: EngineRunStatus.conflictPreserved,
          mode: 'verifier',
          worktreePath: '/tmp/wt-conf',
        ),
      ];
      gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => active);
      await ctrl.refreshAgentRuns();
      gw.emit(
        ToolApprovalRequestedEvent(
          threadId: thread.id,
          runId: 'sub-ap',
          callId: 'call-strip',
          toolName: 'edit_file',
          argumentsJson: '{"path":"lib/a.dart"}',
          riskTier: 'tier2_destructive',
        ),
      );
      await pumpFrames(t, 4);

      expect(
        find.byKey(const ValueKey('chat_inline_helper_strip')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.subagentStripHeader, {'count': 2})),
        findsOneWidget,
      );
      await t.tap(find.text(l10n.t(L10nKey.toolApproveOnce)));
      await pumpFrames(t, 4);
      expect(
        gw.callsTo('respondToolApprovalScoped').single.named['callId'],
        'call-strip',
      );

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);
      expect(find.byType(SubagentConflictSheet), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)).first);
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentStripHeader, {'count': 2})));
      await pumpFrames(t, 2);
      await t.pump(const Duration(milliseconds: 500));
      await pumpFrames(t, 2);
      expect(find.text(l10n.t(L10nKey.subagentConflictOpen)), findsNothing);
    },
  );

  testWidgets(
    'RunsDockPanel omits duplicate subagent sections while keeping other-chat runs clickable',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Active', updatedAtMs: 3000);
      final t2 = gw.seedThread(title: 'Other', updatedAtMs: 2000);
      final ctrl = await _boot(
        gw,
        runs: [
          _subRun(id: 'sub-t1', threadId: t1.id),
          _subRun(id: 'sub-t2', threadId: t2.id, mode: 'verifier'),
        ],
      );
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        RunsDockPanel(controller: ctrl),
        size: const Size(360, 760),
      );
      await pumpFrames(t, 6);

      expect(find.text(l10n.t(L10nKey.subagentProfileWorker)), findsNothing);
      expect(find.text(l10n.t(L10nKey.subagentProfileVerifier)), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('workbench_tab_switcher')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Timeline row and wakeup note open SubagentLiveDrawer and SubagentConflictSheet directly',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Direct', updatedAtMs: 2000);
      final conflictRun = _subRun(
        id: 'sub-c1',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-c1',
      );
      final doneRun = _subRun(
        id: 'sub-d1',
        threadId: thread.id,
        status: EngineRunStatus.completed,
        mode: 'explore',
      );
      final ctrl = await _boot(gw, runs: [conflictRun, doneRun]);
      addTearDown(ctrl.dispose);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final entry = ToolActivityEntry(
        id: 'tc-1',
        threadId: thread.id,
        runId: 'parent-run',
        toolName: 'agent_delegate',
        summary: 'Helper · Worker (isolated)',
        argumentsJson: '{"profile":"worker"}',
        outputText: 'spawned sub-c1',
        status: 'completed',
      );
      final wakeupNode = EngineNode(
        id: 'wake-1',
        threadId: thread.id,
        role: 'user',
        content: 'Helper finished sub-d1',
        createdAtMs: 3000,
        providerMetaJson:
            '{"bistre_usage":{"bg_task_wakeup":true,"task_ids":["sub-d1"]}}',
      );

      final l10n = await pumpThemed(
        t,
        Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => SubagentActionsScope(
                controller: ctrl,
                child: Column(
                  children: [
                    ToolTimelineRow(entry: entry),
                    BackgroundTaskWakeupNote(node: wakeupNode),
                  ],
                ),
              ),
            ),
          ],
        ),
        size: const Size(760, 700),
      );
      await pumpFrames(t, 4);

      expect(find.text(l10n.t(L10nKey.subagentConflictOpen)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.subagentActionInspect)),
        findsNWidgets(2),
      );
      expect(
        find.text(
          l10n.t(L10nKey.subagentWakeupFinished, {
            'name': l10n.t(L10nKey.subagentProfileExplore),
          }),
        ),
        findsOneWidget,
      );

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);
      expect(find.byType(SubagentConflictSheet), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 12);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)).last);
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
    },
  );

  testWidgets(
    'ChatHeaderActions omits Studio subagent badge on wide and narrow layouts while auto-hydrating subagents',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Hydrate', updatedAtMs: 2000);
      gw.seedNode(
        threadId: thread.id,
        role: 'tool',
        content: 'agent_delegate result',
      );
      final ctrl = await _boot(
        gw,
        runs: [
          _subRun(id: 'sub-h1', threadId: thread.id),
          _subRun(
            id: 'sub-h2',
            threadId: thread.id,
            status: EngineRunStatus.waitingApproval,
          ),
        ],
      );
      addTearDown(ctrl.dispose);

      expect(ctrl.studioPaneOpen, isFalse);
      expect(gw.callsTo('listAgentRuns'), isNotEmpty);

      final wide = ValueNotifier<bool>(true);
      addTearDown(wide.dispose);
      final l10n = await pumpThemed(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: wide,
          builder: (_, isWide, _) => Align(
            alignment: Alignment.topRight,
            child: ChatHeaderActions(
              controller: ctrl,
              isWide: isWide,
              sidebarOpen: false,
              onToggleSearch: () {},
            ),
          ),
        ),
        size: const Size(390, 700),
      );
      expect(
        find.byKey(const ValueKey('chat_header_studio_btn')),
        findsOneWidget,
      );
      expect(find.text('2'), findsNothing);

      wide.value = false;
      await pumpFrames(t, 4);
      await t.tap(find.byKey(const ValueKey<String>('chat_header_overflow')));
      await pumpFrames(t, 4);
      expect(find.text(l10n.t(L10nKey.studioTitle)), findsOneWidget);
      expect(find.text('2'), findsNothing);
    },
  );

  testWidgets(
    'Stopping the only active helper hides ChatInlineHelperStrip while keeping SubagentLiveDrawer open and interactive',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Stop', updatedAtMs: 2000);
      var currentRuns = [_subRun(id: 'sub-stop', threadId: thread.id)];
      gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
        final onlyActive = c.named['onlyActive'] == true;
        return onlyActive
            ? currentRuns.where((r) => r.isActive).toList()
            : currentRuns;
      });
      gw.on<EngineSubagentControlResult>('controlSubagent', (c) {
        final req = c.arg(0)! as EngineSubagentControlRequest;
        if (req.action == 'stop') {
          currentRuns = [
            _subRun(
              id: 'sub-stop',
              threadId: thread.id,
              status: EngineRunStatus.stopped,
            ),
          ];
          return const EngineSubagentControlResult(
            subRunId: 'sub-stop',
            action: 'stop',
            status: 'stopped',
            ok: true,
            message: 'stopped_by_user',
          );
        }
        return EngineSubagentControlResult(
          subRunId: 'sub-stop',
          action: req.action,
          status: 'running',
          ok: true,
          message: 'continued',
        );
      });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(ctrl.dispose);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final l10n = await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
        ),
        size: const Size(800, 700),
      );
      await pumpFrames(t, 4);

      expect(
        find.byKey(const ValueKey('chat_inline_helper_strip')),
        findsOneWidget,
      );
      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await t.pump();
      await t.pump(const Duration(milliseconds: 600));
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);

      await t.tap(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.text(l10n.t(L10nKey.subagentActionStop)),
        ),
      );
      await pumpFrames(t, 6);

      expect(
        find.byKey(const ValueKey('chat_inline_helper_strip')),
        findsNothing,
      );
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentActionContinue)), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentActionRedirect)), findsOneWidget);

      await t.enterText(find.byType(EditableText), 'Check edge cases');
      await t.tap(find.text(l10n.t(L10nKey.subagentActionRedirect)));
      await pumpFrames(t, 4);
      final reqs = gw
          .callsTo('controlSubagent')
          .map((c) => c.arg(0)! as EngineSubagentControlRequest)
          .toList();
      expect(reqs.length, 2);
      expect(reqs[0].action, 'stop');
      expect(reqs[1].action, 'continue');
      expect(reqs[1].message, 'Check edge cases');
    },
  );
}
