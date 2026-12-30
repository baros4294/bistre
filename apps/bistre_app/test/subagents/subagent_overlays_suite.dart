import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/features/subagents/subagent_overlay_coordinator.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineAgentRun _overlaySubRun({
  required String id,
  String threadId = 'thread-1',
  EngineRunStatus status = EngineRunStatus.running,
  String? stopReason,
  String? worktreePath,
  String? heldBy,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: 'parent-run',
  subRunId: id,
  mode: 'worker',
  status: status,
  stopReason: stopReason,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 16000,
  costMicros: 250000,
  spawnDepth: 1,
  worktreePath: worktreePath,
  heldBy: heldBy,
  createdAtMs: 1000,
  updatedAtMs: 16000,
);

Future<FolioController> _bootOverlayController(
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

void registerSubagentOverlayTests() {
  testWidgets(
    'SubagentConflictSheet surfaces localized errors on failed actions, retries, and scrolls unwrapped diffs',
    (t) async {
      var applyCalls = 0;
      var continueCalls = 0;
      var discardCalls = 0;
      var closed = 0;
      final longLine = '+final longIdentifier = "${'x' * 160}";';
      final details = SubagentConflictDetails(
        subRunId: 'sub-err',
        unifiedDiff: '+++ b/lib/app.dart\n@@ -1 +1 @@\n$longLine\n',
        filesChanged: const ['lib/app.dart'],
        testStatus: 'conflict_preserved',
        worktreePath: '/tmp/wt-err',
      );
      final l10n = await pumpThemed(
        t,
        SubagentConflictSheet(
          details: details,
          onApply: () async {
            applyCalls++;
            if (applyCalls == 1) throw Exception('diag.internal.error');
            return const EngineWorktreeConflictResult(
              subRunId: 'sub-err',
              status: 'applied',
              applied: true,
              discarded: false,
              message: 'ok',
            );
          },
          onInspect: () {},
          onContinueToResolve: () async {
            continueCalls++;
            throw Exception('diag.internal.error');
          },
          onDiscardAndGc: () async {
            discardCalls++;
            throw Exception('diag.internal.error');
          },
          onClose: () => closed++,
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      expect(find.byType(FocusableHorizontalScroller), findsOneWidget);
      final diffText = t.widget<Text>(find.textContaining('longIdentifier'));
      expect(diffText.softWrap, isFalse);
      final hScroll = t.state<ScrollableState>(
        find.descendant(
          of: find.byType(FocusableHorizontalScroller),
          matching: find.byType(Scrollable),
        ),
      );
      expect(hScroll.position.maxScrollExtent, greaterThan(0));

      final localizedErr = l10n.tRawKey('diag.internal.error');
      await t.tap(find.text(l10n.t(L10nKey.subagentConflictContinueResolve)));
      await pumpFrames(t, 4);
      expect(continueCalls, 1);
      expect(closed, 0);
      expect(find.text(localizedErr), findsOneWidget);
      expect(find.text('diag.internal.error'), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictDiscard)));
      await pumpFrames(t, 2);
      await t.tap(find.text(l10n.t(L10nKey.subagentConflictDiscardConfirm)));
      await pumpFrames(t, 4);
      expect(discardCalls, 1);
      expect(closed, 0);
      expect(find.byType(SubagentInlineErrorBanner), findsOneWidget);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictApply)));
      await pumpFrames(t, 4);
      expect(applyCalls, 1);
      expect(closed, 0);
      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await pumpFrames(t, 4);
      expect(applyCalls, 2);
      expect(closed, 1);
    },
  );

  testWidgets(
    'SubagentConflictSheet parses multi-file unifiedDiff into per-file sections and hides raw /tmp path',
    (t) async {
      const multiDiff =
          'diff --git a/src/alpha.rs b/src/alpha.rs\n'
          '--- a/src/alpha.rs\n+++ b/src/alpha.rs\n@@ -1 +1 @@\n-old_alpha\n+new_alpha\n'
          'diff --git a/src/beta.rs b/src/beta.rs\n'
          '--- a/src/beta.rs\n+++ b/src/beta.rs\n@@ -1 +1 @@\n-old_beta\n+new_beta\n';
      final sections = parseUnifiedDiffSections(multiDiff);
      expect(sections.keys, containsAll(['src/alpha.rs', 'src/beta.rs']));
      expect(sections['src/beta.rs'], contains('new_beta'));

      const details = SubagentConflictDetails(
        subRunId: 'sub-multi',
        unifiedDiff: multiDiff,
        filesChanged: ['src/alpha.rs', 'src/beta.rs'],
        testStatus: 'conflict_preserved',
        worktreePath: '/tmp/bistre-wt-secret',
      );
      await pumpThemed(
        t,
        SubagentConflictSheet(
          details: details,
          onApply: () async => const EngineWorktreeConflictResult(
            subRunId: 'sub-multi',
            status: 'applied',
            applied: true,
            discarded: false,
            message: '',
          ),
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async {},
          onClose: () {},
        ),
        size: const Size(1100, 720),
      );
      await pumpFrames(t, 6);

      expect(find.textContaining('/tmp/bistre-wt-secret'), findsNothing);
      expect(find.textContaining('new_alpha'), findsOneWidget);
      expect(find.textContaining('new_beta'), findsNothing);

      await t.tap(find.text('beta.rs'));
      await pumpFrames(t, 12);
      expect(find.textContaining('new_beta'), findsOneWidget);
      expect(find.textContaining('new_alpha'), findsNothing);

      await t.tap(find.byKey(const ValueKey<String>('tool_diff_mode_toggle')));
      await pumpFrames(t, 6);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'SubagentLiveDrawer shows skeletons, inline index and step errors with retry, and pinned control errors',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Errors', updatedAtMs: 2000);
      final run = _overlaySubRun(id: 'sub-async', threadId: thread.id);
      var indexCalls = 0;
      var sliceCalls = 0;
      final indexPending = Completer<EngineSubagentTranscriptSlice>();
      final slicePending = Completer<EngineSubagentTranscriptSlice>();
      gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (c) {
        final mode = c.named['mode'] as String? ?? 'index';
        if (mode == 'index') {
          indexCalls++;
          if (indexCalls == 1) return indexPending.future;
          return const EngineSubagentTranscriptSlice(
            subRunId: 'sub-async',
            mode: 'index',
            totalEntries: 1,
            indexRows: [
              EngineSubagentTranscriptIndexRow(
                step: 1,
                eventType: 'tool_call',
                toolName: 'grep_search',
                status: 'ok',
                charLen: 120,
                errorFlag: false,
              ),
            ],
          );
        }
        sliceCalls++;
        if (sliceCalls == 1) return slicePending.future;
        return const EngineSubagentTranscriptSlice(
          subRunId: 'sub-async',
          mode: 'slice',
          totalEntries: 1,
          entries: [
            EngineSubagentTranscriptEntry(
              id: 'e-retry',
              step: 1,
              role: 'assistant',
              content: 'Recovered slice output',
              toolName: 'grep_search',
              status: 'ok',
              createdAtMs: 1300,
              truncated: false,
            ),
          ],
        );
      });
      gw.on<EngineSubagentControlResult>(
        'controlSubagent',
        (_) => throw Exception('diag.internal.error'),
      );
      final ctrl = await _bootOverlayController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 2);
      expect(find.text(l10n.t(L10nKey.commonRetry)), findsNothing);

      final localizedErr = l10n.tRawKey('diag.internal.error');
      indexPending.completeError(Exception('diag.internal.error'));
      await pumpFrames(t, 4);
      expect(find.text(localizedErr), findsOneWidget);
      expect(find.text('diag.internal.error'), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await pumpFrames(t, 4);
      final stepFinder = find.textContaining('grep_search');
      expect(stepFinder, findsOneWidget);

      await t.tap(stepFinder);
      await pumpFrames(t, 2);
      expect(find.text('Recovered slice output'), findsNothing);

      slicePending.completeError(Exception('diag.internal.error'));
      await pumpFrames(t, 4);
      expect(find.text(localizedErr), findsOneWidget);
      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await pumpFrames(t, 4);
      expect(find.text('Recovered slice output'), findsOneWidget);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionStop)));
      await pumpFrames(t, 4);
      expect(find.byType(SubagentInlineErrorBanner), findsOneWidget);
      expect(find.text(localizedErr), findsOneWidget);
    },
  );

  testWidgets(
    'SubagentConflictSheet and SubagentLiveDrawer suppress background HoverHint tooltips',
    (t) async {
      HoverHint.resetOverlaySuppression();
      addTearDown(HoverHint.resetOverlaySuppression);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Hover', updatedAtMs: 2000);
      final run = _overlaySubRun(id: 'sub-hover', threadId: thread.id);
      final ctrl = await _bootOverlayController(gw, [run]);
      addTearDown(ctrl.dispose);

      var mode = 'conflict';
      late StateSetter rebuild;
      await pumpThemed(
        t,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return Stack(
              children: [
                const Positioned(
                  left: 24,
                  top: 24,
                  child: HoverHint(
                    message: 'Background hint',
                    child: SizedBox(width: 60, height: 32),
                  ),
                ),
                if (mode == 'conflict')
                  SubagentConflictSheet(
                    details: const SubagentConflictDetails(
                      subRunId: 'sub-hover',
                      unifiedDiff: '+ok\n',
                      filesChanged: ['lib/a.dart'],
                      testStatus: 'conflict_preserved',
                    ),
                    onApply: () async => const EngineWorktreeConflictResult(
                      subRunId: 'sub-hover',
                      status: 'applied',
                      applied: true,
                      discarded: false,
                      message: '',
                    ),
                    onInspect: () {},
                    onContinueToResolve: () async {},
                    onDiscardAndGc: () async {},
                    onClose: () => setState(() => mode = 'none'),
                  ),
                if (mode == 'drawer')
                  SubagentLiveDrawer(
                    controller: ctrl,
                    run: run,
                    onClose: () => setState(() => mode = 'none'),
                  ),
              ],
            );
          },
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(40, 36));
      await t.pump(const Duration(milliseconds: 600));
      expect(find.text('Background hint'), findsNothing);

      rebuild(() => mode = 'drawer');
      await pumpFrames(t, 4);
      await mouse.moveTo(const Offset(48, 36));
      await t.pump(const Duration(milliseconds: 600));
      expect(find.text('Background hint'), findsNothing);

      rebuild(() => mode = 'none');
      await pumpFrames(t, 4);
      await mouse.moveTo(const Offset(40, 36));
      await t.pump(const Duration(milliseconds: 50));
      await mouse.moveTo(const Offset(52, 36));
      await t.pump(const Duration(milliseconds: 600));
      expect(find.text('Background hint'), findsOneWidget);
    },
  );

  testWidgets(
    'SubagentInspectorSection loads conflict diff from getSubagentConflictDiff without scraping transcript',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Conflict RPC', updatedAtMs: 2000);
      final run = _overlaySubRun(
        id: 'sub-conflict-rpc',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-rpc',
      );
      const expectedDiff =
          'diff --git a/src/direct.rs b/src/direct.rs\n'
          '--- a/src/direct.rs\n'
          '+++ b/src/direct.rs\n'
          '@@ -1 +1 @@\n-old\n+new\n';
      gw.on<String>('getSubagentConflictDiff', (_) => expectedDiff);
      final ctrl = await _bootOverlayController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentOverlayHost(
          controller: ctrl,
          child: SingleChildScrollView(
            child: ChatInlineHelperStrip(controller: ctrl),
          ),
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);

      expect(gw.callsTo('getSubagentConflictDiff').length, 1);
      expect(
        gw.callsTo('getSubagentConflictDiff').single.arg(0),
        'sub-conflict-rpc',
      );
      expect(gw.callsTo('listSubagentTranscript'), isEmpty);
      expect(find.textContaining('src/direct.rs'), findsWidgets);
    },
  );

  testWidgets(
    'Subagent approval card renders shell/diff previews and forwards feedback + saveAllowlist',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'SubagentPreview', updatedAtMs: 2000);
      final run = _overlaySubRun(
        id: 'sub-shell',
        threadId: thread.id,
        status: EngineRunStatus.waitingApproval,
        heldBy: 'user',
      );
      final ctrl = await _bootOverlayController(gw, [run]);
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
        SubagentOverlayHost(
          controller: ctrl,
          child: SingleChildScrollView(
            child: ChatInlineHelperStrip(controller: ctrl),
          ),
        ),
        size: const Size(520, 900),
      );
      await pumpFrames(t, 4);

      expect(find.text('cargo test -p bistre-core tool_batch'), findsOneWidget);
      expect(find.byType(ToolDiffViewer), findsOneWidget);
      final allowLbl = l10n.t(L10nKey.toolAlwaysAllowPrefix, {
        'prefix': 'cargo test',
      });

      await t.tap(find.text(l10n.t(L10nKey.toolComment)).first);
      await pumpFrames(t, 4);
      final input = find.byWidgetPredicate(
        (w) =>
            w is QuillInput &&
            w.placeholder == l10n.t(L10nKey.toolFeedbackPlaceholder),
      );
      await t.enterText(input, '  Run unit tests only  ');
      await pumpFrames(t, 4);
      await t.tap(find.byKey(const Key('tool_approval_scope_trigger')).first);
      await pumpFrames(t, 4);
      expect(find.text(allowLbl), findsOneWidget);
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
    'SubagentConflictSheet surfaces preview load failures with Retry recovery instead of empty diff',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'PreviewErr', updatedAtMs: 2000);
      final run = _overlaySubRun(
        id: 'sub-prev-err',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-prev-err',
      );
      var diffCalls = 0;
      gw.on<String>('getSubagentConflictDiff', (_) {
        diffCalls++;
        if (diffCalls == 1) throw Exception('diag.storage.io_error');
        return '+++ b/lib/recovered.dart\n@@ -1 +1 @@\n-old\n+new\n';
      });
      final ctrl = await _bootOverlayController(gw, [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentOverlayHost(
          controller: ctrl,
          child: SingleChildScrollView(
            child: ChatInlineHelperStrip(controller: ctrl),
          ),
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 4);

      await t.tap(find.text(l10n.t(L10nKey.subagentConflictOpen)));
      await pumpFrames(t, 6);

      expect(diffCalls, 1);
      expect(find.byType(SubagentInlineErrorBanner), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.diagStorageIoError)), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.subagentConflictNoDiff)), findsNothing);
      expect(find.byType(ToolDiffViewer), findsNothing);

      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await pumpFrames(t, 6);

      expect(diffCalls, 2);
      expect(find.byType(SubagentInlineErrorBanner), findsNothing);
      expect(find.byType(ToolDiffViewer), findsOneWidget);
      expect(find.textContaining('lib/recovered.dart'), findsWidgets);
    },
  );

  testWidgets(
    'SubagentOverlayHost cancels stale out-of-order and closed-in-flight conflict preview responses',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'ConflictSeq', updatedAtMs: 2000);
      final runA = _overlaySubRun(
        id: 'sub-seq-a',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-a',
      );
      final runB = _overlaySubRun(
        id: 'sub-seq-b',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        worktreePath: '/tmp/wt-b',
      );
      final pending = <Completer<String>>[];
      gw.on<String>('getSubagentConflictDiff', (_) {
        final c = Completer<String>();
        pending.add(c);
        return c.future;
      });
      final ctrl = await _bootOverlayController(gw, [runA, runB]);
      addTearDown(ctrl.dispose);

      late BuildContext hostCtx;
      await pumpThemed(
        t,
        SubagentOverlayHost(
          controller: ctrl,
          child: Builder(
            builder: (ctx) {
              hostCtx = ctx;
              return const SizedBox.shrink();
            },
          ),
        ),
        size: const Size(760, 760),
      );
      await pumpFrames(t, 2);

      unawaited(SubagentOverlayCoordinator.openConflictSheet(hostCtx, runA));
      unawaited(SubagentOverlayCoordinator.openConflictSheet(hostCtx, runB));
      await pumpFrames(t, 2);
      expect(pending.length, 2);

      pending[1].complete('+++ b/lib/fresh_b.dart\n@@ -1 +1 @@\n-a\n+b\n');
      await pumpFrames(t, 4);
      expect(find.textContaining('lib/fresh_b.dart'), findsWidgets);

      pending[0].complete('+++ b/lib/stale_a.dart\n@@ -1 +1 @@\n-x\n+y\n');
      await pumpFrames(t, 4);
      expect(find.textContaining('lib/fresh_b.dart'), findsWidgets);
      expect(find.textContaining('lib/stale_a.dart'), findsNothing);

      unawaited(SubagentOverlayCoordinator.openConflictSheet(hostCtx, runA));
      await pumpFrames(t, 2);
      expect(pending.length, 3);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 12);
      expect(find.byType(SubagentConflictSheet), findsNothing);

      pending[2].complete('+++ b/lib/reopened.dart\n@@ -1 +1 @@\n-m\n+n\n');
      await pumpFrames(t, 4);
      expect(find.byType(SubagentConflictSheet), findsNothing);
    },
  );

  testWidgets(
    'SubagentConflictSheet maps raw failed status to error mark and inline label under Arabic RTL 200% in light and dark sepia',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'LocaleBadge', updatedAtMs: 2000);
      final run = _overlaySubRun(
        id: 'sub-ar-fail',
        threadId: thread.id,
        status: EngineRunStatus.conflictPreserved,
        stopReason: 'failed',
        worktreePath: '/tmp/wt-ar',
      );
      gw.on<String>(
        'getSubagentConflictDiff',
        (_) => '+++ b/lib/ar.dart\n@@ -1 +1 @@\n-old\n+new\n',
      );
      final ctrl = await _bootOverlayController(gw, [run]);
      addTearDown(ctrl.dispose);

      for (final theme in [
        BistreThemeData.warmSepia,
        BistreThemeData.warmDark,
      ]) {
        await t.pumpWidget(const SizedBox.shrink());
        late BuildContext hostCtx;
        final l10n = await pumpThemed(
          t,
          SubagentOverlayHost(
            controller: ctrl,
            child: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
          locale: 'ar',
          textScale: 2.0,
          theme: theme,
          size: const Size(760, 760),
        );
        await pumpFrames(t, 2);

        unawaited(SubagentOverlayCoordinator.openConflictSheet(hostCtx, run));
        await pumpFrames(t, 6);
        expect(t.takeException(), isNull);

        final sheet = find.byType(SubagentConflictSheet);
        expect(
          find.descendant(of: sheet, matching: find.byType(WaxSealBadge)),
          findsNothing,
        );
        final statusRow = find.descendant(
          of: sheet,
          matching: find.byKey(const Key('subagent_conflict_status_label')),
        );
        final mark = t.widget<BistreStatusMark>(
          find.descendant(
            of: statusRow,
            matching: find.byType(BistreStatusMark),
          ),
        );
        final label = t.widget<InkText>(
          find.descendant(of: statusRow, matching: find.byType(InkText)),
        );
        expect(mark.shape, BistreStatusShape.triangle);
        expect(mark.color, theme.statusErr);
        expect(label.data, contains(l10n.t(L10nKey.subagentStatusFailed)));
        expect(
          label.data,
          isNot(contains(l10n.t(L10nKey.subagentStopReasonUnknown))),
        );
      }
    },
  );
}
