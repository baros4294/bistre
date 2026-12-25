import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/features/chat/composer/composer_context_mentions.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/folio_test_support.dart';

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
        const <(String, String?)>[
          ('file', 'src/main.rs'),
          ('diff', null),
          ('diff', 'staged'),
          ('memory', null),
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
              truncated: false,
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
      final sendCalls = gw.callsTo('sendUserMessageAndStream');
      expect(sendCalls, hasLength(1));
      final sentContent = sendCalls.single.arg(2) as String;
      expect(sentContent, contains('<context kind="file" label="src/lib.rs">'));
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
      final items = buildComposerTriggerItems(
        kind: ComposerTriggerKind.slash,
        query: '',
        ctrl: ctrl,
        l10n: l10n,
      );
      final triggers = items.map((e) => e.insertText.trim()).toSet();
      expect(
        triggers,
        containsAll(<String>['/tree', '/diff', '/clear', '/rewind', '/goal']),
      );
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
          status: 'done',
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
          status: 'pending',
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

      // 1. Reset shortcuts to defaults
      await ctrl.setShortcut('new_chat', 'Ctrl+Alt+N');
      await pumpFresh(
        tester,
        SizedBox(
          width: 680,
          height: 600,
          child: ShortcutsSettingsView(controller: ctrl),
        ),
        settle: true,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('shortcuts_reset_defaults')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_cancel')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.shortcutFor('new_chat'), 'Ctrl+Alt+N');

      await tester.tap(
        find.byKey(const ValueKey<String>('shortcuts_reset_defaults')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_accept')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.shortcutFor('new_chat'), isNot('Ctrl+Alt+N'));

      // 2. Clear diagnostic log
      await pumpFresh(
        tester,
        SizedBox(width: 520, child: DiagnosticLogCard(controller: ctrl)),
        settle: true,
      );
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
      await ctrl.updateSettings(
        ctrl.settings.copyWith(
          workspaceAllowedDirs: const <String>['/tmp/ws-alpha'],
        ),
      );
      await pumpFresh(
        tester,
        SizedBox(
          width: 720,
          height: 800,
          child: AgentToolsSettingsView(controller: ctrl),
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
      expect(ctrl.settings.workspaceAllowedDirs, contains('/tmp/ws-alpha'));

      await tester.tap(clearWs);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bistre_confirm_accept')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.settings.workspaceAllowedDirs, isEmpty);
    },
  );
}
