import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

bool _hasCardShadow(WidgetTester t, Finder root) {
  final theme = BistreTheme.of(t.element(root));
  return t
      .widgetList<DecoratedBox>(
        find.descendant(of: root, matching: find.byType(DecoratedBox)),
      )
      .any((d) {
        final dec = d.decoration;
        return dec is BoxDecoration && dec.boxShadow == theme.cardShadow;
      });
}

EngineAgentRun _agentRun({
  required String id,
  required String threadId,
  EngineRunStatus status = EngineRunStatus.running,
  String mode = 'act',
  String? parentRunId,
  String? subRunId,
  String? heldBy,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: parentRunId,
  subRunId: subRunId,
  mode: mode,
  status: status,
  stepIndex: 2,
  maxSteps: 10,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 2000,
  costMicros: 15000,
  spawnDepth: subRunId == null ? 0 : 1,
  heldBy: heldBy,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

Future<FolioController> _bootController(
  RecordingStubGateway gw, {
  List<EngineAgentRun> runs = const <EngineAgentRun>[],
}) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => runs);
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  testWidgets(
    'RunsDockPanel renders empty, active run, indeterminate halt, background tasks, and sources without card shadows or wax badges',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Editorial check', updatedAtMs: 3000);
      final thread2 = gw.seedThread(title: 'Halted check', updatedAtMs: 2500);
      final activeRun = _agentRun(id: 'run-1', threadId: thread.id);
      final haltedRun = _agentRun(
        id: 'run-2',
        threadId: thread2.id,
        status: EngineRunStatus.indeterminateHalt,
      );
      final ctrl = await _bootController(gw, runs: [activeRun, haltedRun]);
      addTearDown(ctrl.dispose);

      final bgTasks = <EngineBackgroundTask>[
        EngineBackgroundTask(
          id: 'bg-1',
          threadId: thread.id,
          command: 'cargo test -p bistre-core',
          label: 'Core tests',
          status: 'running',
          isDaemon: true,
          outputTail: 'running 42 tests',
          startedAtMs: 1000,
        ),
      ];
      gw.on<List<EngineBackgroundTask>>('listBackgroundTasks', (_) => bgTasks);
      ctrl.session.chatState.backgroundTasks = bgTasks;
      ctrl.threadStore.threadGrounding = const <EngineGroundingSource>[
        EngineGroundingSource(
          nodeId: 'n-1',
          url: 'https://sqlite.org/wal.html',
          title: 'SQLite WAL',
          citedText: 'Readers do not block writers.',
        ),
      ];

      final l10n = await pumpThemed(
        t,
        RunsDockPanel(controller: ctrl),
        size: const Size(360, 820),
      );
      await pumpFrames(t, 6);

      final dock = find.byType(RunsDockPanel);
      expect(
        find.descendant(of: dock, matching: find.byType(FolioSurface)),
        findsNothing,
      );
      expect(
        find.descendant(of: dock, matching: find.byType(WaxSealBadge)),
        findsNothing,
      );
      expect(find.text('SQLite WAL'), findsOneWidget);
      expect(find.text('Core tests'), findsOneWidget);
      expect(find.text('Editorial check'), findsOneWidget);
      expect(find.text('Halted check'), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.studioConfirmCompleted)), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.studioRetryStep)), findsOneWidget);
      expect(
        find.descendant(of: dock, matching: find.byType(BistreStatusMark)),
        findsNWidgets(3),
      );

      await t.tap(find.text(l10n.t(L10nKey.studioConfirmCompleted)));
      await pumpFrames(t, 4);
      expect(gw.callsTo('resolveIndeterminateRun').length, 1);

      ctrl.session.agentRuns = const <EngineAgentRun>[];
      ctrl.session.chatState.backgroundTasks = const <EngineBackgroundTask>[];
      ctrl.threadStore.threadGrounding = const <EngineGroundingSource>[];
      ctrl.notify(StoreMask.session | StoreMask.thread);
      await pumpFrames(t, 4);
      expect(find.text(l10n.t(L10nKey.studioRunsEmpty)), findsOneWidget);
    },
  );

  testWidgets(
    'ChatFilesTab handles loading, error, empty, and ready changesets with zero card shadows',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Files check', updatedAtMs: 3000);
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);

      final loadingCompleter = Completer<List<EngineChatFile>>();
      var failFiles = false;
      gw.on<List<EngineChatFile>>('listChatFiles', (_) {
        if (!loadingCompleter.isCompleted) return loadingCompleter.future;
        if (failFiles) throw StateError('diag.io.permission_denied');
        return const <EngineChatFile>[];
      });

      final l10n = await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatFilesTab(controller: ctrl),
        ),
        size: const Size(320, 720),
      );
      await pumpFrames(t, 4);
      expect(ctrl.libraryController.chatFilesLoading, isTrue);

      failFiles = true;
      loadingCompleter.completeError(StateError('diag.io.permission_denied'));
      await pumpFrames(t, 6);
      expect(find.text(l10n.t(L10nKey.commonRetry)), findsOneWidget);

      failFiles = false;
      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await pumpFrames(t, 6);
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsOneWidget);

      ctrl.threadStore.checkpoints = <EngineCheckpoint>[
        EngineCheckpoint(
          id: 'cp-edit',
          threadId: thread.id,
          filePath: 'lib/editorial.dart',
          preHashBlake3: 'aaaa',
          postHashBlake3: 'bbbb',
          createdAtMs: 1700000000000,
        ),
      ];
      ctrl.session.toolActivitiesByThread[thread.id] = <ToolActivityEntry>[
        ToolActivityEntry(
          id: 'tool-1',
          threadId: thread.id,
          toolName: 'edit',
          summary: 'edit lib/editorial.dart',
          status: 'completed',
          checkpointId: 'cp-edit',
          diffText: '@@ -1,2 +1,3 @@\n-old\n+new1\n+new2\n',
        ),
      ];
      ctrl.notify(StoreMask.thread | StoreMask.session);
      await pumpFrames(t, 6);

      final tab = find.byType(ChatFilesTab);
      expect(
        find.descendant(of: tab, matching: find.byType(FolioSurface)),
        findsNothing,
      );
      expect(find.text('lib/editorial.dart'), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.toolDiffAdded, {'count': 2})),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.toolDiffRemoved, {'count': 1})),
        findsOneWidget,
      );

      await t.tap(
        find.byKey(const ValueKey<String>('checkpoint_diff_toggle_cp-edit')),
      );
      await pumpFrames(t, 6);
      expect(find.byType(ToolDiffViewer), findsOneWidget);
    },
  );

  testWidgets(
    'SubagentLiveDrawer expands steps with You vs Orchestrator attribution, controls run, and omits card shadows and wax badges',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Subagent check', updatedAtMs: 3000);
      final run = _agentRun(
        id: 'sub-ed',
        threadId: thread.id,
        mode: 'worker',
        parentRunId: 'parent-1',
        subRunId: 'sub-ed',
        heldBy: 'user',
      );
      gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (c) {
        if (c.named['mode'] == 'slice') {
          return const EngineSubagentTranscriptSlice(
            subRunId: 'sub-ed',
            mode: 'slice',
            totalEntries: 2,
            entries: [
              EngineSubagentTranscriptEntry(
                id: 'e-1',
                step: 1,
                role: 'user',
                content: 'Focus on the hairline divider.',
                status: 'ok',
                createdAtMs: 1000,
                truncated: false,
              ),
              EngineSubagentTranscriptEntry(
                id: 'e-2',
                step: 1,
                role: 'orchestrator',
                toolName: 'read_file',
                content: 'fn main() {}',
                status: 'ok',
                createdAtMs: 1100,
                truncated: false,
              ),
            ],
          );
        }
        return const EngineSubagentTranscriptSlice(
          subRunId: 'sub-ed',
          mode: 'index',
          totalEntries: 1,
          indexRows: [
            EngineSubagentTranscriptIndexRow(
              step: 1,
              eventType: 'tool_call',
              toolName: 'read_file',
              status: 'ok',
              charLen: 64,
              errorFlag: false,
              targetSummary: 'src/main.rs',
            ),
          ],
        );
      });
      final ctrl = await _bootController(gw, runs: [run]);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        SubagentLiveDrawer(
          controller: ctrl,
          run: run,
          docked: true,
          onClose: () {},
        ),
        size: const Size(420, 760),
      );
      await pumpFrames(t, 6);

      final drawer = find.byType(SubagentLiveDrawer);
      expect(
        find.descendant(of: drawer, matching: find.byType(FolioSurface)),
        findsNothing,
      );
      expect(_hasCardShadow(t, find.byType(SubagentStepRow)), isFalse);
      expect(
        find.descendant(of: drawer, matching: find.byType(WaxSealBadge)),
        findsNothing,
      );
      expect(find.byType(SubagentStepRow), findsOneWidget);

      await t.tap(find.byType(PressableArea).first);
      await pumpFrames(t, 6);
      expect(find.text(l10n.t(L10nKey.subagentActorYou)), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SubagentStepRow),
          matching: find.text(l10n.t(L10nKey.subagentHeldByOrchestrator)),
        ),
        findsOneWidget,
      );
      expect(find.text('Focus on the hairline divider.'), findsOneWidget);

      await t.tap(find.text(l10n.t(L10nKey.subagentActionStop)));
      await pumpFrames(t, 4);
      expect(gw.callsTo('controlSubagent').length, 1);
    },
  );

  testWidgets(
    'RunsDockPanel and SubagentLiveDrawer render overflow-free across light, dark, and sepia themes at RTL 200% text scale',
    (t) async {
      final themes = <BistreThemeData>[
        BistreThemePreset.tryById('day')!.theme,
        BistreThemePreset.tryById('night')!.theme,
        BistreThemePreset.tryById('deep_sepia')!.theme,
      ];
      for (final theme in themes) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Theme matrix', updatedAtMs: 3000);
        final mainRun = _agentRun(
          id: 'r-${theme.hashCode}',
          threadId: thread.id,
        );
        final subRun = _agentRun(
          id: 's-${theme.hashCode}',
          threadId: thread.id,
          mode: 'worker',
          parentRunId: mainRun.id,
          subRunId: 's-${theme.hashCode}',
          heldBy: 'orchestrator',
        );
        gw.on<EngineSubagentTranscriptSlice>(
          'listSubagentTranscript',
          (_) => const EngineSubagentTranscriptSlice(
            subRunId: 's',
            mode: 'index',
            totalEntries: 1,
            indexRows: [
              EngineSubagentTranscriptIndexRow(
                step: 1,
                eventType: 'tool_call',
                toolName: 'edit',
                status: 'ok',
                charLen: 80,
                errorFlag: false,
                targetSummary: 'lib/app.dart',
              ),
            ],
          ),
        );
        final ctrl = await _bootController(gw, runs: [mainRun, subRun]);
        addTearDown(ctrl.dispose);

        await pumpThemed(
          t,
          RunsDockPanel(controller: ctrl),
          theme: theme,
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 820),
        );
        await pumpFrames(t, 4);
        expect(t.takeException(), isNull);

        await pumpThemed(
          t,
          SubagentLiveDrawer(
            controller: ctrl,
            run: subRun,
            docked: true,
            onClose: () {},
          ),
          theme: theme,
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 820),
        );
        await pumpFrames(t, 4);
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'onboarding, chat workflow asides, and inline helper strip render editorial hairline surfaces without FolioSurface, WaxSealBadge, or card shadows',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Workflow check', updatedAtMs: 3000);
      final mainRun = _agentRun(id: 'm-1', threadId: thread.id);
      final subRun = _agentRun(
        id: 's-1',
        threadId: thread.id,
        mode: 'worker',
        parentRunId: mainRun.id,
        subRunId: 'sub-1',
      );
      final ctrl = await _bootController(gw, runs: [mainRun, subRun]);
      addTearDown(ctrl.dispose);
      await ctrl.sessionOpsController.enqueueSteeringMessage(
        'Keep WAL reads lock-free',
      );
      ctrl.session.chatState.sideQuestion = 'Why WAL?';
      ctrl.session.chatState.sideAnswer = 'Readers stay lock-free.';

      const todos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: 'todo-1',
          threadId: 't-1',
          title: 'Verify editorial hairline cards',
          status: 'in_progress',
        ),
      ];

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: Column(
            key: const Key('editorial_surfaces_root'),
            children: [
              ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
              PlanApprovalCard(
                plan: (title: 'WAL plan', summary: 'Isolate writer actor.'),
                onApprove: () {},
                onRevise: () {},
              ),
              AskUserCard(
                question: (question: 'Proceed?', options: const ['Yes', 'No']),
                onAnswer: (_) {},
              ),
              Builder(
                builder: (ctx) =>
                    buildComposerSteeringBanner(ctx, ctrl, (_) {}),
              ),
              ComposerAsides(controller: ctrl),
              const SharedTodoLedgerBar(todos: todos),
              ChatInlineHelperStrip(controller: ctrl),
            ],
          ),
        ),
        size: const Size(760, 1200),
      );
      await pumpFrames(t, 6);

      final root = find.byKey(const Key('editorial_surfaces_root'));
      expect(
        find.descendant(of: root, matching: find.byType(FolioSurface)),
        findsNothing,
      );
      expect(
        find.descendant(of: root, matching: find.byType(WaxSealBadge)),
        findsNothing,
      );
      final quickSetupBox =
          t
                  .widget<DecoratedBox>(
                    find.byKey(const Key('quick_setup_card_surface')),
                  )
                  .decoration
              as BoxDecoration;
      expect(quickSetupBox.boxShadow, isNull);
      expect(_hasCardShadow(t, find.byType(ComposerAsides)), isFalse);
      expect(_hasCardShadow(t, find.byType(SharedTodoLedgerBar)), isFalse);
      expect(_hasCardShadow(t, find.byType(ChatInlineHelperStrip)), isFalse);
      expect(t.takeException(), isNull);
    },
  );
}
