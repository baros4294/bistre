import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_context_mentions.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() => registerLivingFolioContextTodoTests();

void registerLivingFolioContextTodoTests() {
  test(
    'parseComposerContextMentions parses file, diff, memory, thread, mcp',
    () {
      final mentions = parseComposerContextMentions(
        'Check @file:src/main.rs, @diff, @diff:staged, @memory, @thread:th-9, and @mcp:docs.',
      );
      expect(mentions.length, 6);
      expect(
        mentions.map((m) => (m.kind, m.target)).toList(),
        const <(String, String)>[
          ('file', 'src/main.rs'),
          ('diff', ''),
          ('diff', 'staged'),
          ('memory', ''),
          ('thread', 'th-9'),
          ('mcp', 'docs'),
        ],
      );
    },
  );

  test(
    'submitPassage resolves @ mentions via engine and prepends context blocks',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<EngineResolveContextResponse>(
        'resolveContextMentions',
        (_) => const EngineResolveContextResponse(
          items: <EngineResolvedContextItem>[
            EngineResolvedContextItem(
              kind: 'file',
              target: 'src/lib.rs',
              label: 'src/lib.rs',
              content: 'pub fn hello() {}',
            ),
          ],
        ),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      await ctrl.submitPassage('Review @file:src/lib.rs please');

      expect(gw.callsTo('resolveContextMentions'), hasLength(1));
      final sendCalls = gw.callsTo('sendAndStreamReply');
      expect(sendCalls, hasLength(1));
      final sentContent = sendCalls.single.args['userContent'] as String;
      expect(
        sentContent,
        contains(
          '<context kind="file" target="src/lib.rs" label="src/lib.rs">',
        ),
      );
      expect(sentContent, contains('pub fn hello() {}'));
      expect(sentContent, contains('Review @file:src/lib.rs please'));
    },
  );

  test(
    'slash commands expose real session actions without removed bloat verbs',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      final l10n = loadShellCatalogs();
      final items = buildComposerTriggerItems('/', '', l10n, ctrl);
      final triggers = items.map((e) => e.token.trim()).toSet();
      expect(
        triggers,
        containsAll(<String>['/tree', '/diff', '/clear', '/draft']),
      );
      expect(triggers, isNot(contains('/goal')));
      expect(triggers, isNot(contains('/compact')));
      expect(triggers, isNot(contains('/summarize')));
      expect(triggers, isNot(contains('/settings')));
      expect(triggers, isNot(contains('/theme')));
    },
  );

  testWidgets(
    'SharedTodoLedgerBar expands Work list and renders proof-of-done badges',
    (tester) async {
      const todos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: 't1',
          threadId: 'th-1',
          title: 'Audit storage WAL locks',
          status: 'completed',
          details: 'Verified checksums',
          proofLinks: <EngineTodoProofLink>[
            EngineTodoProofLink(kind: 'file', target: 'crates/storage/wal.rs'),
          ],
        ),
        EngineTodoItemRecord(
          id: 't2',
          threadId: 'th-1',
          title: 'Wire context mentions',
          status: 'in_progress',
          details: 'Connecting FFI bridge',
        ),
        EngineTodoItemRecord(
          id: 't3',
          threadId: 'th-1',
          title: 'Run release checks',
        ),
      ];

      await pumpFresh(
        tester,
        const SizedBox(width: 560, child: SharedTodoLedgerBar(todos: todos)),
        settle: true,
      );

      expect(find.text('Work 1/3'), findsOneWidget);
      expect(find.text('Wire context mentions'), findsOneWidget);
      expect(find.text('file: crates/storage/wal.rs'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('shared_todo_ledger_toggle')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Audit storage WAL locks'), findsOneWidget);
      expect(find.text('file: crates/storage/wal.rs'), findsOneWidget);
      expect(find.text('Run release checks'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('shared_todo_ledger_toggle')),
      );
      await tester.pumpAndSettle();
      expect(find.text('file: crates/storage/wal.rs'), findsNothing);
    },
  );

  testWidgets(
    'destructive Settings actions show explicit confirmation dialogs',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');

      Widget withNav(Widget child) => Navigator(
        onGenerateRoute: (_) =>
            PageRouteBuilder<void>(pageBuilder: (_, _, _) => child),
      );

      // 1. Reset shortcuts to defaults
      await ctrl.setShortcutBinding('new_chat', 'Ctrl+Alt+N');
      await pumpFresh(
        tester,
        withNav(
          SizedBox(
            width: 680,
            height: 600,
            child: ShortcutsSettingsView(controller: ctrl),
          ),
        ),
        settle: true,
      );
      final resetShortcutsBtn = find.byKey(
        const ValueKey<String>('shortcuts_reset_defaults'),
      );
      await tester.ensureVisible(resetShortcutsBtn);
      await tester.tap(resetShortcutsBtn);
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_cancel')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.shortcutFor('new_chat'), 'Ctrl+Alt+N');

      await tester.ensureVisible(resetShortcutsBtn);
      await tester.tap(resetShortcutsBtn);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_accept')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.shortcutFor('new_chat'), isNot('Ctrl+Alt+N'));

      // 2. Clear diagnostic log
      await pumpFresh(
        tester,
        withNav(
          SizedBox(width: 520, child: DiagnosticLogCard(controller: ctrl)),
        ),
        settle: true,
      );
      final showLogBtn = find.text(
        BistreLocalizations.of(tester.element(find.byType(DiagnosticLogCard)))
            .t(L10nKey.settingsStorageAppLogShow),
      );
      await tester.tap(showLogBtn);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('diagnostic_log_clear_btn')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_cancel')),
      );
      await tester.pumpAndSettle();
      expect(gw.callsTo('clearDiagnosticLog'), isEmpty);

      await tester.tap(
        find.byKey(const ValueKey<String>('diagnostic_log_clear_btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_accept')),
      );
      await tester.pumpAndSettle();
      expect(gw.callsTo('clearDiagnosticLog'), hasLength(1));

      // 3. Clear workspace folders
      await ctrl.addWorkspaceFolder('/tmp/ws-alpha');
      ctrl.openSettingsAt(SettingsTab.agent, anchorKey: 'agent.workspace_dir');
      await pumpFresh(
        tester,
        withNav(
          SizedBox(
            width: 720,
            height: 800,
            child: AgentToolsSettingsView(controller: ctrl),
          ),
        ),
        settle: true,
      );
      final clearWs = find.byKey(
        const ValueKey<String>('agent_workspace_folders_clear'),
      );
      await tester.ensureVisible(clearWs);
      await tester.tap(clearWs);
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_cancel')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.workspaceFolders, contains('/tmp/ws-alpha'));

      await tester.tap(clearWs);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_accept')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.workspaceFolders, isEmpty);
    },
  );

  test(
    'mid-run mutating todo and todo_write completions refresh activeTodos live',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Live todos');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'Plan');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Working',
      );
      var currentTodos = const <EngineTodoItemRecord>[];
      gw.on<List<EngineTodoItemRecord>>(
        'listTodosForBranch',
        (_) => currentTodos,
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      final beforeCalls = gw.callsTo('listTodosForBranch').length;

      // Running or read-only todo calls must not trigger a refresh.
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: th.id,
          runId: 'run-1',
          callId: 'c-1',
          toolName: 'todo',
          argumentsJson: '{"action":"create","title":"Draft"}',
          riskTier: 'tier1_reversible_edit',
          status: 'running',
          summary: 'Running todo',
          outputText: '',
        ),
      );
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: th.id,
          runId: 'run-1',
          callId: 'c-2',
          toolName: 'todo',
          argumentsJson: '{"action":"list"}',
          riskTier: 'tier0_read_only',
          status: 'completed',
          summary: '0 todos',
          outputText: '',
        ),
      );
      await pumpEventQueue();
      expect(gw.callsTo('listTodosForBranch').length, beforeCalls);

      // Completed mutating `todo` refreshes mid-run without RunFinishedEvent.
      currentTodos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: 't1',
          threadId: th.id,
          title: 'Create schema',
          status: 'in_progress',
        ),
      ];
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: th.id,
          runId: 'run-1',
          callId: 'c-1',
          toolName: 'todo',
          argumentsJson: '{"action":"create","title":"Create schema"}',
          riskTier: 'tier1_reversible_edit',
          status: 'completed',
          summary: 'Created todo t1',
          outputText: '',
        ),
      );
      await pumpEventQueue();
      expect(ctrl.activeTodos.map((t) => t.title).toList(), <String>[
        'Create schema',
      ]);

      // Completed `todo_write` also refreshes live even when NodeCommittedEvent follows.
      currentTodos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: 't1',
          threadId: th.id,
          title: 'Create schema',
          status: 'completed',
        ),
      ];
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: th.id,
          runId: 'run-1',
          callId: 'c-3',
          toolName: 'todo_write',
          argumentsJson: '{}',
          riskTier: 'tier1_reversible_edit',
          status: 'completed',
          summary: 'Updated checklist',
          outputText: '',
        ),
      );
      gw.emit(
        NodeCommittedEvent(
          EngineNode(
            id: 'tool-node-1',
            threadId: th.id,
            parentId: a1.id,
            role: 'tool',
            content: 'ok',
            createdAtMs: 100,
          ),
        ),
      );
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.status, 'completed');
    },
  );

  test(
    'branch switches, focus jumps, rewinds, deletes, and clears refresh todos',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Branches');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'Root');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Branch A',
      );
      final a2 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Branch B',
      );
      final byHead = <String?, List<EngineTodoItemRecord>>{
        a1.id: <EngineTodoItemRecord>[
          EngineTodoItemRecord(id: 'ta', threadId: th.id, title: 'Task A'),
        ],
        a2.id: <EngineTodoItemRecord>[
          EngineTodoItemRecord(id: 'tb', threadId: th.id, title: 'Task B'),
        ],
        u1.id: <EngineTodoItemRecord>[
          EngineTodoItemRecord(id: 'tu', threadId: th.id, title: 'Root Task'),
        ],
        null: const <EngineTodoItemRecord>[],
      };
      gw.on<List<EngineTodoItemRecord>>(
        'listTodosForBranch',
        (c) =>
            byHead[c.args['headNodeId'] as String?] ??
            const <EngineTodoItemRecord>[],
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Task B');

      ctrl.selectSiblingBranch(u1.id, -1);
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Task A');

      ctrl.selectSiblingNodeById(u1.id, a2.id);
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Task B');

      ctrl.focusBranchNode(a1.id);
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Task A');

      gw.nodes
        ..clear()
        ..add(u1);
      await ctrl.applyRewindResult(
        const EngineRewindResult(conversationRewound: true),
      );
      expect(ctrl.activeTodos.single.title, 'Root Task');

      gw.nodes
        ..clear()
        ..addAll(<EngineNode>[u1, a1]);
      await ctrl.deleteMessageNode(a1.id);
      expect(ctrl.activeTodos.single.title, 'Root Task');

      await ctrl.clearActiveMessages();
      expect(ctrl.activeTodos, isEmpty);
    },
  );

  test(
    'stale in-flight refreshTodos response never overwrites newer branch state',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Race');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'Root');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Branch A',
      );
      final a2 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Branch B',
      );
      final slowA = Completer<List<EngineTodoItemRecord>>();
      var interceptSlowA = false;
      gw.on<List<EngineTodoItemRecord>>('listTodosForBranch', (c) {
        final head = c.args['headNodeId'] as String?;
        if (head == a1.id && interceptSlowA) return slowA.future;
        return <EngineTodoItemRecord>[
          EngineTodoItemRecord(
            id: 't-$head',
            threadId: th.id,
            title: head == a1.id ? 'Slow A' : 'Fresh B',
          ),
        ];
      });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Fresh B');

      interceptSlowA = true;
      ctrl.selectSiblingBranch(u1.id, -1);
      ctrl.selectSiblingNodeById(u1.id, a2.id);
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Fresh B');

      slowA.complete(<EngineTodoItemRecord>[
        EngineTodoItemRecord(id: 'ta-late', threadId: th.id, title: 'Slow A'),
      ]);
      await pumpEventQueue();
      expect(ctrl.activeTodos.single.title, 'Fresh B');
    },
  );

  testWidgets(
    'composer updates SharedTodoLedgerBar live, omits /goal strip, and keeps /btw',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Composer chrome');
      gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
      var todos = const <EngineTodoItemRecord>[];
      gw
        ..on<List<EngineTodoItemRecord>>('listTodosForBranch', (_) => todos)
        ..on<String>('askSideQuestion', (_) => 'Side answer body.');

      await openChatShell(tester, gw, (s) async {
        // Hidden when activeTodos is empty.
        expect(find.byType(SharedTodoLedgerBar), findsNothing);

        // Even if a GoalUpdatedEvent arrives, ComposerAsides must not render a goal strip.
        gw.emit(
          GoalUpdatedEvent(
            threadId: th.id,
            objective: 'Legacy goal',
            status: 'active',
            completed: false,
            checkCount: 0,
            maxChecks: 3,
            verification: '',
            summary: '',
          ),
        );
        await pumpFrames(tester, 4);
        expect(find.byType(ComposerAsides), findsNothing);
        expect(find.textContaining('Legacy goal'), findsNothing);

        // Mid-run mutating todo tool mounts SharedTodoLedgerBar live.
        todos = <EngineTodoItemRecord>[
          EngineTodoItemRecord(
            id: 't-live',
            threadId: th.id,
            title: 'Stream task live',
            status: 'in_progress',
          ),
        ];
        gw.emit(
          ToolExecutionUpdatedEvent(
            threadId: th.id,
            runId: 'run-live',
            callId: 'call-live',
            toolName: 'todo',
            argumentsJson: '{"action":"create","title":"Stream task live"}',
            riskTier: 'tier1_reversible_edit',
            status: 'completed',
            summary: 'Created todo t-live',
            outputText: '',
          ),
        );
        await pumpFrames(tester, 4);
        expect(find.byType(SharedTodoLedgerBar), findsOneWidget);
        expect(find.text('Stream task live'), findsOneWidget);
        expect(find.byType(ComposerAsides), findsNothing);

        // /btw side answers still render cleanly in ComposerAsides.
        await sendComposerText(tester, '/btw quick check?');
        expect(find.byType(ComposerAsides), findsOneWidget);
        expect(find.text(s.t(L10nKey.composerSideTitle)), findsOneWidget);
        expect(find.byType(SharedTodoLedgerBar), findsOneWidget);
      });
    },
  );
}
