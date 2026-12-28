import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void _noLive(WidgetTester t, Finder finder) {
  for (SemanticsNode? n = t.getSemantics(finder); n != null; n = n.parent) {
    expect(
      n.getSemanticsData().flagsCollection.isLiveRegion,
      isFalse,
      reason: 'Unexpected liveRegion ancestor "${n.label}" over $finder',
    );
  }
}

void _live(WidgetTester t, Finder f, Object label) {
  final n = t.getSemantics(f);
  expect(n.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
  expect(n.label, label);
}

Finder _announcerIn(Type parent) => find.descendant(
  of: find.byType(parent),
  matching: find.byType(BistreLiveStatus),
);

Finder _btn(BistreLocalizationController l10n, L10nKey key) =>
    find.widgetWithText(EngravedButton, l10n.t(key));

List<SemanticsNode> _collectLiveRegions(SemanticsNode node) {
  var root = node;
  while (root.parent != null) root = root.parent!;
  final nodes = <SemanticsNode>[];
  void visit(SemanticsNode n) {
    if (n.getSemanticsData().flagsCollection.isLiveRegion) nodes.add(n);
    n.visitChildren((c) {
      visit(c);
      return true;
    });
  }

  visit(root);
  return nodes;
}

Future<void> _withSemantics(
  WidgetTester t,
  Future<void> Function() body,
) async {
  final handle = t.ensureSemantics();
  try {
    await body();
  } finally {
    handle.dispose();
  }
}

EngineAgentRun _subRun({
  required String id,
  required String threadId,
  EngineRunStatus status = EngineRunStatus.running,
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
  stepIndex: 1,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 16000,
  costMicros: 100000,
  spawnDepth: 1,
  heldBy: 'user',
  partialThinkingBuffer: partialThinkingBuffer,
  partialTextBuffer: partialTextBuffer,
  createdAtMs: 1000,
  updatedAtMs: 16000,
);

Future<FolioController> _bootController(
  RecordingStubGateway gw, {
  List<EngineAgentRun> runs = const <EngineAgentRun>[],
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
    'BistreLiveStatus.announcer mounts zero-size live region, debounces, deduplicates, and disposes cleanly',
    (tester) async {
      await _withSemantics(tester, () async {
        const debounce = BistreLiveStatus.defaultDebounce;
        Future<void> pump(String msg, {Duration d = Duration.zero}) =>
            pumpThemed(
              tester,
              Center(
                child: BistreLiveStatus.announcer(
                  announcement: msg,
                  debounce: d,
                ),
              ),
              withOverlay: false,
            );
        final finder = find.byType(BistreLiveStatus);
        await pump('');
        expect(tester.getSize(finder), Size.zero);
        _live(tester, finder, isEmpty);

        await pump('1 item', d: debounce);
        await tester.pump(const Duration(milliseconds: 120));
        expect(tester.getSemantics(finder).label, isEmpty);
        await pump('2 items', d: debounce);
        await tester.pump(debounce);
        expect(tester.getSemantics(finder).label, '2 items');

        // Bounce-back cancels pending timer and keeps deduplicated announcement.
        await pump('3 items', d: debounce);
        await tester.pump(const Duration(milliseconds: 100));
        await pump('2 items', d: debounce);
        await tester.pump(debounce);
        expect(tester.getSemantics(finder).label, '2 items');

        // Unmounting with an active timer disposes cleanly.
        await pump('Pending', d: debounce);
        await pumpThemed(tester, const SizedBox.shrink(), withOverlay: false);
        await tester.pump(debounce);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'FolioAsyncPanel keeps ready, refreshing, and error retry controls outside live regions and announces errors once',
    (tester) async {
      await _withSemantics(tester, () async {
        AsyncPanelState<String> state = const AsyncPanelState<String>.loading();
        late StateSetter rebuild;
        final l10n = await pumpThemed(
          tester,
          StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return FolioAsyncPanel<String>(
                state: state,
                reduceMotionOverride: true,
                emptyAnnouncement: 'No records',
                onRetry: () {},
                emptyBuilder: (_) => const InkText('No records'),
                builder: (_, data) => EngravedButton(
                  key: const ValueKey<String>('ready_action_btn'),
                  label: data,
                  onPressed: () {},
                ),
              );
            },
          ),
          withOverlay: false,
        );

        final announcer = find.byType(BistreLiveStatus);
        expect(announcer, findsOneWidget);
        _live(tester, announcer, l10n.t(L10nKey.asyncPanelLoading));

        rebuild(
          () => state = const AsyncPanelState<String>.refreshing('Refresh'),
        );
        await tester.pump();
        expect(
          tester.getSemantics(announcer).label,
          l10n.t(L10nKey.asyncPanelLoading),
        );
        const readyBtn = ValueKey<String>('ready_action_btn');
        _noLive(tester, find.byKey(readyBtn));

        rebuild(() => state = const AsyncPanelState<String>.ready('Open item'));
        await tester.pump();
        expect(tester.getSemantics(announcer).label, isEmpty);
        _noLive(tester, find.byKey(readyBtn));

        rebuild(() => state = const AsyncPanelState<String>.empty());
        await tester.pump();
        expect(tester.getSemantics(announcer).label, 'No records');

        rebuild(
          () => state = AsyncPanelState<String>.error(
            StateError('boom'),
            message: 'Backend unavailable',
          ),
        );
        await tester.pump();
        final liveRegions = _collectLiveRegions(tester.getSemantics(announcer));
        expect(liveRegions.length, 1);
        expect(liveRegions.single.label, 'Backend unavailable');
        _noLive(
          tester,
          find.byKey(const ValueKey<String>('async_panel_retry_button')),
        );
        _noLive(tester, find.text('Backend unavailable'));
      });
    },
  );

  testWidgets(
    'SubagentInspectorSection approval card announces banner via sibling live region while keeping buttons outside',
    (tester) async {
      await _withSemantics(tester, () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
        final run = _subRun(
          id: 'sub-approval-1',
          threadId: thread.id,
          status: EngineRunStatus.waitingApproval,
        );
        final ctrl = await _bootController(gw, runs: [run]);
        addTearDown(ctrl.dispose);
        gw.emit(
          ToolApprovalRequestedEvent(
            threadId: thread.id,
            runId: 'sub-approval-1',
            callId: 'call-1',
            toolName: 'exec',
            argumentsJson: '{"cmd":"ls"}',
            riskTier: 'tier2_destructive',
          ),
        );
        await pumpFrames(tester, 4);

        final l10n = await pumpThemed(
          tester,
          SingleChildScrollView(child: ChatInlineHelperStrip(controller: ctrl)),
          size: const Size(520, 760),
        );
        await pumpFrames(tester, 4);

        final expectedBanner = l10n.t(L10nKey.subagentApprovalBanner, {
          'name': l10n.t(L10nKey.subagentProfileWorker),
          'tool': bidiIsolateLtr('exec'),
        });
        final announcer = _announcerIn(ChatInlineHelperStrip);
        expect(announcer, findsOneWidget);
        _live(tester, announcer, expectedBanner);

        _noLive(tester, find.byKey(const Key('tool_approval_primary_btn')));
        for (final key in const [L10nKey.toolDeny, L10nKey.toolStop]) {
          _noLive(tester, _btn(l10n, key));
        }
      });
    },
  );

  testWidgets(
    'SubagentConflictSheet announces apply failure via mounted sibling live region without moving focus',
    (tester) async {
      await _withSemantics(tester, () async {
        const details = SubagentConflictDetails(
          subRunId: 'sub-conflict-1',
          unifiedDiff: '+++ b/lib/app.dart\n@@ -1 +1 @@\n-old\n+new\n',
          filesChanged: ['lib/app.dart'],
          testStatus: 'failed',
        );
        final l10n = await pumpThemed(
          tester,
          SubagentConflictSheet(
            details: details,
            onApply: () async => const EngineWorktreeConflictResult(
              subRunId: 'sub-conflict-1',
              status: 'conflict',
              applied: false,
              discarded: false,
              message: 'Patch conflict in lib/app.dart',
            ),
            onInspect: () {},
            onContinueToResolve: () async {},
            onDiscardAndGc: () async {},
            onClose: () {},
          ),
          size: const Size(760, 760),
        );
        await pumpFrames(tester, 4);

        final announcer = _announcerIn(SubagentConflictSheet).first;
        _live(tester, announcer, isEmpty);

        final applyBtn = _btn(l10n, L10nKey.subagentConflictApply);
        final focusBefore = FocusManager.instance.primaryFocus;
        await tester.tap(applyBtn);
        await pumpFrames(tester, 4);

        expect(
          tester.getSemantics(announcer).label,
          l10n.t(L10nKey.subagentConflictApplyFailed),
        );
        expect(FocusManager.instance.primaryFocus, focusBefore);
        _noLive(tester, applyBtn);
        _noLive(tester, _btn(l10n, L10nKey.commonRetry));
      });
    },
  );

  testWidgets(
    'SubagentLiveDrawer announces empty steps and control errors without streaming buffers or wrapping controls',
    (tester) async {
      await _withSemantics(tester, () async {
        final indexCompleter = Completer<EngineSubagentTranscriptSlice>();
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<EngineSubagentTranscriptSlice>(
            'listSubagentTranscript',
            (_) => indexCompleter.future,
          )
          ..on<EngineSubagentControlResult>(
            'controlSubagent',
            (_) => const EngineSubagentControlResult(
              subRunId: 'sub-drawer-1',
              action: 'stop',
              status: 'running',
              ok: false,
              message: 'Helper stop failed',
            ),
          );
        final thread = gw.seedThread(title: 'Main', updatedAtMs: 2000);
        final run = _subRun(
          id: 'sub-drawer-1',
          threadId: thread.id,
          partialThinkingBuffer: 'Thinking token stream...',
          partialTextBuffer: 'Partial output stream...',
        );
        final ctrl = await _bootController(gw, runs: [run]);
        addTearDown(ctrl.dispose);

        final l10n = await pumpThemed(
          tester,
          SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
          size: const Size(640, 760),
        );
        await pumpFrames(tester, 2);

        final drawerAnnouncers = _announcerIn(SubagentLiveDrawer);
        expect(drawerAnnouncers, findsNWidgets(2));
        final controlAnnouncer = drawerAnnouncers.first;
        final panelAnnouncer = _announcerIn(
          FolioAsyncPanel<List<EngineSubagentTranscriptIndexRow>>,
        );
        _live(tester, controlAnnouncer, isEmpty);
        _live(tester, panelAnnouncer, l10n.t(L10nKey.asyncPanelLoading));
        _noLive(tester, find.text('Thinking token stream...'));
        _noLive(tester, find.text('Partial output stream...'));

        indexCompleter.complete(
          const EngineSubagentTranscriptSlice(
            subRunId: 'sub-drawer-1',
            mode: 'index',
            totalEntries: 0,
          ),
        );
        await pumpFrames(tester, 4);
        expect(
          tester.getSemantics(panelAnnouncer).label,
          l10n.t(L10nKey.subagentDrawerEmptySteps),
        );

        final stopBtn = _btn(l10n, L10nKey.subagentActionStop);
        await tester.tap(stopBtn);
        await pumpFrames(tester, 4);
        expect(
          tester.getSemantics(controlAnnouncer).label,
          l10n.t(L10nKey.asyncPanelLoadFailed),
        );
        _noLive(tester, stopBtn);
        _noLive(tester, find.byType(EditableText));
        _noLive(
          tester,
          find.descendant(
            of: find.byType(SubagentInlineErrorBanner),
            matching: find.bySemanticsLabel(l10n.t(L10nKey.shellDismiss)),
          ),
        );
      });
    },
  );

  testWidgets(
    'TurnRewindOverlay announces active-run warning and preview transitions without wrapping Stop button or file cards',
    (tester) async {
      await _withSemantics(tester, () async {
        final firstPreview = Completer<EngineRewindPreview>();
        final secondPreview = Completer<EngineRewindPreview>();
        var previewCalls = 0;
        final gw = seedTripGateway(twoTurns: true)
          ..on<EngineRewindPreview>(
            'previewRewind',
            (_) => ++previewCalls == 1
                ? firstPreview.future
                : secondPreview.future,
          );
        final ctrl = await _bootController(gw);
        addTearDown(ctrl.dispose);
        await ctrl.selectThread(gw.threads.first.id);

        final l10n = await pumpThemed(
          tester,
          TurnRewindOverlay(controller: ctrl, onClose: () {}),
          size: const Size(820, 720),
        );
        await pumpFrames(tester, 2);

        final announcer = _announcerIn(TurnRewindOverlay);
        expect(announcer, findsOneWidget);
        _live(tester, announcer, l10n.t(L10nKey.asyncPanelLoading));

        final focusBefore = FocusManager.instance.primaryFocus;
        firstPreview.complete(const EngineRewindPreview());
        await pumpFrames(tester, 4);
        expect(
          tester.getSemantics(announcer).label,
          l10n.t(L10nKey.rewindNoFileChanges),
        );
        expect(FocusManager.instance.primaryFocus, focusBefore);

        final turnRows = find.descendant(
          of: find.byType(TurnRewindOverlay),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.selected == false,
          ),
        );
        await tester.tap(turnRows.first);
        await pumpFrames(tester, 2);
        expect(
          tester.getSemantics(announcer).label,
          l10n.t(L10nKey.asyncPanelLoading),
        );

        secondPreview.complete(
          const EngineRewindPreview(
            activeRunBlocking: true,
            files: <EngineRewindFilePreview>[
              EngineRewindFilePreview(
                filePath: 'lib/main.dart',
                action: EngineRewindFileAction.restore,
                diffText: '@@ -1 +1 @@\n-a\n+b\n',
              ),
            ],
          ),
        );
        await pumpFrames(tester, 4);

        final label = tester.getSemantics(announcer).label;
        expect(label, contains(l10n.t(L10nKey.rewindActiveRunWarning)));
        expect(
          label,
          contains(l10n.t(L10nKey.rewindFilesCount, {'count': '1'})),
        );
        _noLive(tester, _btn(l10n, L10nKey.toolStop));
        _noLive(tester, find.text('lib/main.dart'));
      });
    },
  );
}
