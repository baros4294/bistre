import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/layout/bistre_safe_area.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_feed_nav_rail.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart'
    show ReadingColumn;
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/diff_review_workbench.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_screen.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/features/subagents/subagent_overlay_coordinator.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart' show bidiIsolateLtr;
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import 'chat_inline_helper_strip_suite.dart' as strip_suite;

EngineAgentRun _drawerSubRun({
  required String id,
  String threadId = 'thread-1',
  EngineRunStatus status = EngineRunStatus.running,
  String? heldBy,
  String? worktreePath,
  String partialThinkingBuffer = '',
  String partialTextBuffer = '',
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
  partialThinkingBuffer: partialThinkingBuffer,
  partialTextBuffer: partialTextBuffer,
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
  await ctrl.lifecycleController.bootstrap('memory');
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
        _drawerSubRun(
          id: 'sub-live',
          threadId: thread.id,
          status: EngineRunStatus.stopped,
        ),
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
  strip_suite.main();

  testWidgets(
    'SubagentLiveDrawer composer semantics, focus border, and step status under RTL 200%',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final run = _drawerSubRun(
        id: 'sub-a11y',
        threadId: gw.seedThread(title: 'A11y', updatedAtMs: 2000).id,
      );
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => const EngineSubagentTranscriptSlice(
          subRunId: 'sub-a11y',
          mode: 'index',
          totalEntries: 2,
          indexRows: [
            EngineSubagentTranscriptIndexRow(
              step: 1,
              eventType: 'tool_result',
              toolName: 'read_file',
              status: 'ok',
              charLen: 120,
              errorFlag: false,
            ),
            EngineSubagentTranscriptIndexRow(
              step: 2,
              eventType: 'tool_result',
              toolName: 'run_tests',
              status: 'error',
              charLen: 120,
              errorFlag: true,
            ),
          ],
        ),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      final semantics = t.ensureSemantics();
      try {
        final l10n = await pumpThemed(
          t,
          SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
          locale: 'ar',
          textScale: 2.0,
          size: const Size(390, 844),
        );
        await pumpFrames(t, 6);
        expect(t.takeException(), isNull);

        final placeholder = l10n.t(L10nKey.subagentComposerPlaceholderRunning);
        final quill = find.byType(QuillInput);
        final editable = find.byType(EditableText);
        expect(t.widget<QuillInput>(quill).semanticsLabel, placeholder);
        final foci = t.widgetList<Focus>(
          find.descendant(of: quill, matching: find.byType(Focus)),
        );
        expect(
          foci.where((f) => f.canRequestFocus != false && !f.skipTraversal),
          hasLength(1),
        );
        expect(t.getSemantics(editable).label, contains(placeholder));

        final theme = BistreTheme.of(t.element(quill));
        expect(
          subagentStepStatusKey(false, 'tool_use'),
          L10nKey.subagentStatusRunning,
        );
        expect(
          subagentStepStatusColor(theme, false, 'tool_use'),
          theme.accentBrass,
        );
        expect(subagentStepStatusColor(theme, true, 'ok'), theme.statusErr);

        final panel = find
            .descendant(of: quill, matching: find.byType(DecoratedBox))
            .first;
        Border panelBorder() =>
            (t.widget<DecoratedBox>(panel).decoration as BoxDecoration).border!
                as Border;
        expect(panelBorder().top.color, theme.borderControl);
        t.widget<EditableText>(editable).focusNode.requestFocus();
        await pumpFrames(t, 4);
        expect(panelBorder().top.color, theme.accentBrass);

        final okText = l10n.t(L10nKey.subagentStatusCompleted);
        final failText = l10n.t(L10nKey.subagentStatusFailed);
        expect(find.text(okText), findsOneWidget);
        expect(find.text(failText), findsOneWidget);
        final areas = t.widgetList<PressableArea>(find.byType(PressableArea));
        expect(areas.first.label, contains(okText));
        expect(areas.last.label, contains(failText));
      } finally {
        semantics.dispose();
      }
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
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-ov',
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(child: ChatInlineHelperStrip(controller: ctrl)),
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

  testWidgets(
    'SubagentLiveDrawer stays open when the only active helper completes and hides the strip',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Complete', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-complete', threadId: thread.id);
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final l10n = await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await pumpFrames(t, 4);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);

      ctrl.session.agentRuns = [
        _drawerSubRun(
          id: 'sub-complete',
          threadId: thread.id,
          status: EngineRunStatus.completed,
        ),
      ];
      ctrl.notify(StoreMask.session);
      await pumpFrames(t, 4);

      expect(
        find.byKey(const ValueKey('chat_inline_helper_strip')),
        findsNothing,
      );
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentActionContinue)), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentActionRedirect)), findsOneWidget);
    },
  );

  testWidgets(
    'SubagentLiveDrawer reveals Review and Conflict actions live and opens SubagentConflictSheet with live run state',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'LiveConflict', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-live-wt', threadId: thread.id);
      gw.on<EngineWorktreePreviewResult>(
        'previewSubagentWorktree',
        (_) => const EngineWorktreePreviewResult(
          subRunId: 'sub-live-wt',
          status: 'review_pending',
          unifiedDiff:
              '--- a/lib/x.dart\n+++ b/lib/x.dart\n@@ -1 +1 @@\n-a\n+b\n',
          filesChanged: <String>['lib/x.dart'],
          worktreePath: '/tmp/wt-live',
        ),
      );
      gw.on<String>(
        'getSubagentConflictDiff',
        (_) => '--- a/lib/y.dart\n+++ b/lib/y.dart\n@@ -1 +1 @@\n-c\n+d\n',
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final l10n = await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
        ),
        size: const Size(800, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await pumpFrames(t, 4);
      final drawer = find.byType(SubagentLiveDrawer);
      expect(
        find.descendant(
          of: drawer,
          matching: find.text(l10n.t(L10nKey.subagentReviewOpen)),
        ),
        findsNothing,
      );

      ctrl.session.agentRuns = [
        _drawerSubRun(
          id: 'sub-live-wt',
          threadId: thread.id,
          status: EngineRunStatus.reviewPending,
          worktreePath: '/tmp/wt-live',
        ),
      ];
      ctrl.notify(StoreMask.session);
      await pumpFrames(t, 4);

      final reviewBtn = find.descendant(
        of: drawer,
        matching: find.text(l10n.t(L10nKey.subagentReviewOpen)),
      );
      expect(reviewBtn, findsOneWidget);
      await t.tap(reviewBtn);
      await pumpFrames(t, 6);
      expect(find.byType(SubagentConflictSheet), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentReviewTitle)), findsOneWidget);
      expect(gw.callsTo('previewSubagentWorktree').length, 1);

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);

      ctrl.session.agentRuns = [
        _drawerSubRun(
          id: 'sub-live-wt',
          threadId: thread.id,
          status: EngineRunStatus.conflictPreserved,
          worktreePath: '/tmp/wt-live',
        ),
      ];
      ctrl.notify(StoreMask.session);
      await pumpFrames(t, 4);

      final conflictBtn = find.descendant(
        of: drawer,
        matching: find.text(l10n.t(L10nKey.subagentConflictOpen)),
      );
      expect(conflictBtn, findsOneWidget);
      await t.tap(conflictBtn);
      await pumpFrames(t, 6);
      expect(find.byType(SubagentConflictSheet), findsOneWidget);
      expect(gw.callsTo('getSubagentConflictDiff').length, 1);
    },
  );

  testWidgets(
    'SubagentLiveDrawer scrolls long streaming thinking and text buffers without overflow',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Stream', updatedAtMs: 2000);
      final longThinking = List<String>.generate(
        24,
        (i) => 'Thinking paragraph $i inspecting workspace dependencies.',
      ).join('\n\n');
      final longText = List<String>.generate(
        24,
        (i) => 'Draft output paragraph $i summarizing verification checks.',
      ).join('\n\n');
      final run = _drawerSubRun(
        id: 'sub-stream',
        threadId: thread.id,
        partialThinkingBuffer: longThinking,
        partialTextBuffer: longText,
      );
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => _singleStepSlice('sub-stream', 1, 'read_file'),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(460, 320),
      );
      await pumpFrames(t, 6);
      expect(t.takeException(), isNull);
      expect(find.byType(ListView), findsOneWidget);
      expect(find.textContaining('Thinking paragraph 0'), findsOneWidget);

      await t.drag(find.byType(ListView), const Offset(0, -1200));
      await pumpFrames(t, 4);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'SubagentLiveDrawer and SubagentConflictSheet forward reduceMotionOverride to modal motion hosts',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Motion', updatedAtMs: 2000);
      final run = _drawerSubRun(
        id: 'sub-motion',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-motion',
      );
      gw.on<String>(
        'getSubagentConflictDiff',
        (_) => '+++ b/lib/m.dart\n@@ -1 +1 @@\n-a\n+b\n',
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);
      ctrl.prefs.settings = ctrl.prefs.settings.copyWith(
        reduceMotionOverride: true,
      );

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(child: ChatInlineHelperStrip(controller: ctrl)),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await pumpFrames(t, 4);
      final drawerBackdrop = t.widget<FolioModalBackdrop>(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.byType(FolioModalBackdrop),
        ),
      );
      expect(drawerBackdrop.reduceMotionOverride, isTrue);

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);
      final conflictWorkbench = t.widget<DiffReviewWorkbench>(
        find.descendant(
          of: find.byType(SubagentConflictSheet),
          matching: find.byType(DiffReviewWorkbench),
        ),
      );
      final conflictBackdrop = t.widget<FolioModalBackdrop>(
        find.descendant(
          of: find.byType(SubagentConflictSheet),
          matching: find.byType(FolioModalBackdrop),
        ),
      );
      expect(conflictWorkbench.reduceMotionOverride, isTrue);
      expect(conflictBackdrop.reduceMotionOverride, isTrue);
    },
  );

  test(
    'EngineSubagentTranscriptIndexRow preserves optional targetSummary cleanly',
    () {
      const withTarget = EngineSubagentTranscriptIndexRow(
        step: 1,
        eventType: 'tool_call',
        toolName: 'read',
        status: 'completed',
        charLen: 120,
        errorFlag: false,
        targetSummary: 'crates/bistre-storage/src/wal.rs',
      );
      const omitted = EngineSubagentTranscriptIndexRow(
        step: 2,
        eventType: 'tool_call',
        toolName: 'edit',
        status: 'completed',
        charLen: 260,
        errorFlag: false,
      );
      const explicitNull = EngineSubagentTranscriptIndexRow(
        step: 3,
        eventType: 'tool_call',
        status: 'ok',
        charLen: 10,
        errorFlag: false,
      );
      expect(withTarget.targetSummary, 'crates/bistre-storage/src/wal.rs');
      expect(omitted.targetSummary, isNull);
      expect(explicitNull.targetSummary, isNull);
    },
  );

  testWidgets(
    'SubagentStepRow renders targetSummary with bidiIsolateLtr and semantics at RTL 200%',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final run = _drawerSubRun(
        id: 'sub-target',
        threadId: gw.seedThread(title: 'Target', updatedAtMs: 2000).id,
      );
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => const EngineSubagentTranscriptSlice(
          subRunId: 'sub-target',
          mode: 'index',
          totalEntries: 1,
          indexRows: [
            EngineSubagentTranscriptIndexRow(
              step: 1,
              eventType: 'tool_call',
              toolName: 'read',
              status: 'completed',
              charLen: 120,
              errorFlag: false,
              targetSummary: 'crates/bistre-storage/src/wal.rs',
            ),
          ],
        ),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(390, 844),
      );
      await pumpFrames(t, 6);
      expect(t.takeException(), isNull);
      final isolated = bidiIsolateLtr('crates/bistre-storage/src/wal.rs');
      expect(find.text(isolated), findsOneWidget);
      final area = t.widget<PressableArea>(find.byType(PressableArea).first);
      expect(area.label, contains(isolated));
    },
  );

  testWidgets(
    'FolioShellScreen docks SubagentLiveDrawer on wide viewports, switches with RunsDockPanel, and uses modal on narrow viewports',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Docking', updatedAtMs: 2000);
      final run = _drawerSubRun(id: 'sub-dock', threadId: thread.id);
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => _singleStepSlice('sub-dock', 1, 'read'),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);
      await ctrl.agentRunController.ensureAgentRunsLoaded();

      final l10n = await pumpThemed(
        t,
        FolioShellScreen(controller: ctrl),
        size: const Size(1440, 900),
      );
      await pumpFrames(t, 6);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionInspect)));
      await pumpFrames(t, 6);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.byType(FolioModalBackdrop),
        ),
        findsNothing,
      );
      final drawerRect = t.getRect(find.byType(SubagentLiveDrawer));
      final readingRect = t.getRect(find.byType(ReadingColumn).first);
      expect(readingRect.right, lessThanOrEqualTo(drawerRect.left));

      ctrl.openStudioPane();
      await pumpFrames(t, 6);
      expect(find.byType(RunsDockPanel), findsOneWidget);
      expect(find.byType(SubagentLiveDrawer), findsNothing);

      ctrl.openSubagentDrawer(run);
      await pumpFrames(t, 6);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(find.byType(RunsDockPanel), findsNothing);

      await pumpThemed(
        t,
        FolioShellScreen(controller: ctrl),
        size: const Size(760, 844),
      );
      await pumpFrames(t, 6);
      expect(
        find.descendant(
          of: find.byType(SubagentLiveDrawer),
          matching: find.byType(FolioModalBackdrop),
        ),
        findsOneWidget,
      );

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 6);
      expect(find.byType(SubagentLiveDrawer), findsNothing);
    },
  );

  testWidgets(
    'docked SubagentLiveDrawer slides and fades via GPU-composited SlideTransition + FadeTransition and honors reduced motion',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Motion', updatedAtMs: 5000);
      final run = _drawerSubRun(id: 'sub-motion', threadId: thread.id);
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        FolioShellScreen(controller: ctrl),
        size: const Size(1440, 900),
      );
      await pumpFrames(t, 4);

      ctrl.openSubagentDrawer(run);
      await t.pump();
      await t.pump(const Duration(milliseconds: 32));
      final dock = find
          .ancestor(
            of: find.byType(SubagentLiveDrawer),
            matching: find.byType(SidebarDock),
          )
          .first;
      final slide = t.widget<SlideTransition>(
        find
            .ancestor(
              of: find.byType(SubagentLiveDrawer),
              matching: find.byType(SlideTransition),
            )
            .first,
      );
      final fade = t.widget<FadeTransition>(
        find
            .ancestor(
              of: find.byType(SubagentLiveDrawer),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      expect(slide.position.value.dx, greaterThan(0.0));
      expect(slide.position.value.dx, lessThan(1.0));
      expect(fade.opacity.value, greaterThan(0.0));
      expect(fade.opacity.value, lessThan(1.0));
      expect(
        find.descendant(of: dock, matching: find.byType(Opacity)),
        findsNothing,
      );

      await t.pump(const Duration(milliseconds: 600));
      await t.pump();
      expect(slide.position.value.dx, 0.0);
      expect(fade.opacity.value, 1.0);
    },
  );

  testWidgets(
    'hidden MessageNavRail omits painting and never bleeds into docked SubagentLiveDrawer during or after slide-in',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'NoBleed', updatedAtMs: 5000);
      final u = gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'First prompt',
      );
      gw.seedNode(
        threadId: thread.id,
        parentId: u.id,
        role: 'assistant',
        content: 'First reply',
      );
      final run = _drawerSubRun(id: 'sub-no-bleed', threadId: thread.id);
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (_) => _singleStepSlice('sub-no-bleed', 1, 'read'),
      );
      final ctrl = await _bootDrawerController(gw, [run]);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        FolioShellScreen(controller: ctrl),
        size: const Size(1680, 960),
      );
      await pumpFrames(t, 6);

      void expectRailOmitsPaint() {
        final rails = find.byType(MessageNavRail);
        if (rails.evaluate().isEmpty) return;
        final ro = t.renderObject<RenderBox>(rails);
        final layer = OffsetLayer();
        final ctx = _TestPaintingContext(
          layer,
          const Rect.fromLTWH(0, 0, 1680, 960),
        );
        ro.paint(ctx, Offset.zero);
        ctx.finish();
        expect(layer.firstChild, isNull);
        expect(
          find.descendant(of: rails, matching: find.byType(FadeTransition)),
          findsNothing,
        );
      }

      ctrl.openSubagentDrawer(run);
      await t.pump();
      await t.pump(const Duration(milliseconds: 64));
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(FolioFeedNavRail),
          matching: find.byType(ClipRect),
        ),
        findsWidgets,
      );
      expectRailOmitsPaint();

      await t.pump(const Duration(milliseconds: 350));
      await t.pump();
      expectRailOmitsPaint();

      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue(
          'message_nav_visibility',
          'hidden',
        ),
        quiet: true,
      );
      await t.pump(const Duration(milliseconds: 350));
      await t.pump();
      expectRailOmitsPaint();
    },
  );

  testWidgets(
    'always-visible MessageNavRail stays strictly inside feed pane without overlapping docked SubagentLiveDrawer in LTR and RTL',
    (t) async {
      for (final (locale, isRtl) in const [('en', false), ('ar', true)]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Inset-$locale', updatedAtMs: 5000);
        final u = gw.seedNode(
          threadId: thread.id,
          role: 'user',
          content: 'Turn one',
        );
        gw.seedNode(
          threadId: thread.id,
          parentId: u.id,
          role: 'assistant',
          content: 'Turn two',
        );
        final run = _drawerSubRun(id: 'sub-inset-$locale', threadId: thread.id);
        gw.on<EngineSubagentTranscriptSlice>(
          'listSubagentTranscript',
          (_) => _singleStepSlice('sub-inset-$locale', 1, 'read'),
        );
        final ctrl = await _bootDrawerController(gw, [run]);
        addTearDown(ctrl.dispose);
        await ctrl.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'always',
          ),
          quiet: true,
        );

        await pumpThemed(
          t,
          FolioShellScreen(controller: ctrl),
          locale: locale,
          size: const Size(1440, 900),
        );
        await pumpFrames(t, 6);

        ctrl.openSubagentDrawer(run);
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();

        final feedRect = t.getRect(find.byType(FolioMessageFeed));
        final railRect = t.getRect(find.byType(MessageNavRail));
        final drawerRect = t.getRect(find.byType(SubagentLiveDrawer));

        expect(railRect.left, greaterThanOrEqualTo(feedRect.left));
        expect(railRect.right, lessThanOrEqualTo(feedRect.right));
        expect(railRect.overlaps(drawerRect), isFalse);
        if (isRtl) {
          expect(railRect.left, greaterThanOrEqualTo(drawerRect.right));
          expect(
            railRect.left - feedRect.left,
            closeTo(kFeedTrailingOverlayInset, 0.5),
          );
        } else {
          expect(railRect.right, lessThanOrEqualTo(drawerRect.left));
          expect(
            feedRect.right - railRect.right,
            closeTo(kFeedTrailingOverlayInset, 0.5),
          );
        }
      }
    },
  );
}

class _TestPaintingContext extends PaintingContext {
  _TestPaintingContext(super.containerLayer, super.estimatedBounds);

  void finish() => stopRecordingIfNeeded();
}
