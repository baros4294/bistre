import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/bistre_safe_area.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_inspector_section.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineAgentRun _drawerSubRun({
  required String id,
  String threadId = 'thread-1',
  String status = 'running',
  String? heldBy,
  String? worktreePath,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: 'parent-run',
  subRunId: id,
  mode: 'worker',
  status: status,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 16000,
  costMicros: 250000,
  spawnDepth: 1,
  heldBy: heldBy,
  worktreePath: worktreePath,
  createdAtMs: 1000,
  updatedAtMs: 16000,
);

EngineSubagentTranscriptSlice _singleStepSlice(
  String subRunId,
  int step,
  String tool,
) => EngineSubagentTranscriptSlice(
  subRunId: subRunId,
  mode: 'index',
  totalEntries: 1,
  indexRows: [
    EngineSubagentTranscriptIndexRow(
      step: step,
      eventType: 'tool_call',
      toolName: tool,
      status: 'ok',
      charLen: 64,
      errorFlag: false,
    ),
  ],
);

Future<FolioController> _bootDrawerController(
  RecordingStubGateway gw,
  List<EngineAgentRun> runs,
) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final onlyActive = c.named['onlyActive'] == true;
    return onlyActive ? runs.where((r) => r.isActive).toList() : runs;
  });
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.bootstrap('memory');
  return ctrl;
}

void registerSubagentLiveDrawerTests() {
  testWidgets(
    'SubagentLiveDrawer ignores unrelated notifications and resyncs on reconnect or lag',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-live', threadId: thread.id);
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => _singleStepSlice('sub-live', 1, 'read_file'),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 6);
      expect(gw.callsTo('listSubagentTranscript').length, 1);

      var drawerRebuilds = 0;
      final prevRebuild = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (e, builtOnce) {
        if (e.widget is SubagentLiveDrawer) drawerRebuilds++;
        prevRebuild?.call(e, builtOnce);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = prevRebuild);

      ctrl.notify(StoreMask.prefs);
      ctrl.notify(StoreMask.catalog);
      ctrl.notify(StoreMask.thread);
      ctrl.notify(StoreMask.session);
      gw.emit(
        SubagentTranscriptUpdatedEvent(
          threadId: thread.id,
          parentRunId: 'parent-run',
          subRunId: 'sub-other',
          role: 'assistant',
          content: 'other',
          stepIndex: 1,
        ),
      );
      gw.emit(
        SubagentMailboxUpdatedEvent(
          threadId: thread.id,
          subRunId: 'sub-other',
          seq: 1,
          sender: 'user',
          deliveryMode: 'steer',
          consumed: false,
        ),
      );
      await pumpFrames(t, 4);
      expect(drawerRebuilds, 0);
      expect(gw.callsTo('listSubagentTranscript').length, 1);

      ctrl.session.agentRuns = [
        _drawerSubRun(id: 'sub-live', threadId: thread.id, status: 'stopped'),
      ];
      ctrl.notify(StoreMask.session);
      await pumpFrames(t, 4);
      expect(drawerRebuilds, 1);
      expect(find.text(l10n.t(L10nKey.subagentActionContinue)), findsOneWidget);
      expect(gw.callsTo('listSubagentTranscript').length, 1);

      gw.emit(const EventStreamRestoredEvent());
      await pumpFrames(t, 4);
      expect(gw.callsTo('listSubagentTranscript').length, 2);

      gw.emit(const EventsLaggedEvent());
      await pumpFrames(t, 4);
      expect(gw.callsTo('listSubagentTranscript').length, 3);
    },
  );

  testWidgets(
    'SubagentLiveDrawer coalesces burst events to one in-flight call and one trailing refresh',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-burst', threadId: thread.id);
      final pending = <Completer<EngineSubagentTranscriptSlice>>[];
      var inFlight = 0;
      var maxInFlight = 0;
      gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (_) {
        final c = Completer<EngineSubagentTranscriptSlice>();
        pending.add(c);
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        return c.future.whenComplete(() => inFlight--);
      });
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 2);
      expect(pending.length, 1);

      pending[0].complete(_singleStepSlice('sub-burst', 1, 'init_tool'));
      await pumpFrames(t, 4);

      for (var i = 0; i < 5; i++) {
        gw.emit(
          SubagentTranscriptUpdatedEvent(
            threadId: thread.id,
            parentRunId: 'parent-run',
            subRunId: 'sub-burst',
            role: 'assistant',
            content: 'step $i',
            stepIndex: i + 2,
          ),
        );
      }
      await pumpFrames(t, 2);
      expect(pending.length, 2);
      expect(maxInFlight, 1);

      pending[1].complete(_singleStepSlice('sub-burst', 2, 'burst_first'));
      await t.pump(const Duration(milliseconds: 120));
      await pumpFrames(t, 2);
      expect(pending.length, 3);
      expect(maxInFlight, 1);

      pending[2].complete(_singleStepSlice('sub-burst', 3, 'burst_trailing'));
      await t.pump(const Duration(milliseconds: 120));
      await pumpFrames(t, 2);
      expect(pending.length, 3);
      expect(find.textContaining('burst_trailing'), findsOneWidget);
    },
  );

  testWidgets(
    'SubagentLiveDrawer discards stale out-of-order listSubagentTranscript responses',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-seq', threadId: thread.id);
      final pending = <Completer<EngineSubagentTranscriptSlice>>[];
      gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (_) {
        final c = Completer<EngineSubagentTranscriptSlice>();
        pending.add(c);
        return c.future;
      });
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 2);
      pending[0].complete(_singleStepSlice('sub-seq', 1, 'initial_tool'));
      await pumpFrames(t, 4);

      gw.emit(
        SubagentTranscriptUpdatedEvent(
          threadId: thread.id,
          parentRunId: 'parent-run',
          subRunId: 'sub-seq',
          role: 'assistant',
          content: 'older',
          stepIndex: 2,
        ),
      );
      await pumpFrames(t, 2);
      expect(pending.length, 2);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionStop)));
      await pumpFrames(t, 4);
      expect(pending.length, 3);

      pending[2].complete(_singleStepSlice('sub-seq', 3, 'fresh_tool'));
      await pumpFrames(t, 4);
      expect(find.textContaining('fresh_tool'), findsOneWidget);

      pending[1].complete(_singleStepSlice('sub-seq', 2, 'stale_tool'));
      await pumpFrames(t, 4);
      expect(find.textContaining('fresh_tool'), findsOneWidget);
      expect(find.textContaining('stale_tool'), findsNothing);
    },
  );

  testWidgets(
    'SubagentLiveDrawer virtualizes long transcripts with ListView.builder',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-long', threadId: thread.id);
      final rows = List<EngineSubagentTranscriptIndexRow>.generate(
        240,
        (i) => EngineSubagentTranscriptIndexRow(
          step: i + 1,
          eventType: 'tool_call',
          toolName: 'tool_$i',
          status: 'ok',
          charLen: 100,
          errorFlag: false,
        ),
      );
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => EngineSubagentTranscriptSlice(
          subRunId: 'sub-long',
          mode: 'index',
          totalEntries: rows.length,
          indexRows: rows,
        ),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 520),
      );
      await pumpFrames(t, 6);

      expect(find.byType(ListView), findsOneWidget);
      final builtRows = find.byType(SubagentStepRow).evaluate().length;
      expect(builtRows, greaterThan(0));
      expect(builtRows, lessThan(40));
      expect(find.textContaining('tool_0'), findsOneWidget);
      expect(find.textContaining('tool_239'), findsNothing);
    },
  );

  testWidgets(
    'Subagent approval card renders shell/diff previews and forwards feedback + saveAllowlist',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'SubagentPreview', updatedAtMs: 2000);
      final run = _drawerSubRun(
        id: 'sub-shell',
        threadId: thread.id,
        status: 'awaiting_approval',
        heldBy: 'user',
      );
      final ctrl = await _bootDrawerController(gw, [run]);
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

  testWidgets(
    'SubagentLiveDrawer and SubagentConflictSheet mount via FolioOverlay, FolioModalBackdrop, BistreSafeArea(includeKeyboard: true), and BistreMotion.travelling',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Overlay', updatedAtMs: 2000);
      final run = _drawerSubRun(
        id: 'sub-overlay',
        threadId: thread.id,
        status: 'conflict_preserved',
        worktreePath: '/tmp/wt-ov',
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(
          child: SubagentInspectorSection(controller: ctrl, subagents: [run]),
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);
      expect(find.byType(FolioOverlay), findsNWidgets(2));

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await pumpFrames(t, 4);
      final drawerBackdrop = t.widget<FolioModalBackdrop>(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.byType(FolioModalBackdrop),
        ),
      );
      expect(drawerBackdrop.duration, BistreMotion.travelling);
      expect(drawerBackdrop.slideBeginOffset, const Offset(1, 0));
      final drawerSafe = t.widget<BistreSafeArea>(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.byType(BistreSafeArea),
        ),
      );
      expect(drawerSafe.includeKeyboard, isTrue);

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);
      expect(
        find.descendant(
          of: find.byType(SubagentConflictSheet),
          matching: find.byType(FolioModalBackdrop),
        ),
        findsOneWidget,
      );
      final conflictSafe = t.widget<BistreSafeArea>(
        find.descendant(
          of: find.byType(SubagentConflictSheet),
          matching: find.byType(BistreSafeArea),
        ),
      );
      expect(conflictSafe.includeKeyboard, isTrue);
    },
  );
}
