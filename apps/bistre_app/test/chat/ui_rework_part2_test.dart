import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_context_mentions.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _composerInput() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

void main() {
  testWidgets(
    '2A: failed/empty /skill load preserves composer text and surfaces notice',
    (t) async {
      final gw = seedTripGateway()
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'broken-skill',
              description: 'Fails to load',
              path: '/ws/.agents/skills/broken-skill/SKILL.md',
            ),
          ],
        )
        ..on<String>('loadSkillBody', (_) => '');
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        await s.controller.setWorkspaceRootPath('/ws');
        await s.controller.refreshMemorySkillsAndCron();
        await t.tap(_composerInput());
        await t.enterText(_composerInput(), '/broken-skill');
        await t.pump();
        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == s.t(L10nKey.shellComposerSend),
        );
        await t.tap(sendBtn.first);
        await pumpFrames(t, 4);

        expect(
          t.widget<EditableText>(_composerInput()).controller.text,
          '/broken-skill',
        );
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
        expect(s.controller.lastDiagnosticKey, isNotNull);
      });
    },
  );

  testWidgets(
    '2B: @ mentions send structured context_mentions, render chips, keep prose clean, and warn on failures',
    (t) async {
      final gw = seedTripGateway()
        ..on<EngineResolveContextResponse>(
          'resolveContextMentions',
          (_) => const EngineResolveContextResponse(
            items: <EngineResolvedContextItem>[
              EngineResolvedContextItem(
                kind: 'file',
                target: 'src/app.rs',
                label: 'src/app.rs',
                content: 'fn main() {}',
              ),
              EngineResolvedContextItem(
                kind: 'file',
                target: 'missing.rs',
                label: 'missing.rs',
                content: '',
                ok: false,
                errorDetail: 'not_found',
              ),
            ],
          ),
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        s.controller.threadStore.workspaceRootPath = '/ws';
        s.controller.threadStore.workspaceEntries = const <(String, bool)>[
          ('src/', true),
          ('src/app.rs', false),
        ];
        await t.tap(_composerInput());
        await t.enterText(_composerInput(), '@');
        await pumpFrames(t, 4);
        expect(find.byType(ComposerTriggerMenu), findsOne);

        await sendComposerText(
          t,
          '@file:src/app.rs @file:missing.rs Explain main',
        );

        final sendCalls = gw.callsTo('sendAndStreamReplyWithContext');
        expect(sendCalls, hasLength(1));
        final sent = sendCalls.single.named['userContent'] as String;
        expect(sent, contains('Explain main'));
        expect(sent, isNot(contains('<context')));
        final mentions =
            sendCalls.single.named['contextMentions']
                as List<EngineResolvedContextItem>;
        expect(mentions.single.label, 'src/app.rs');
        expect(
          formatFailedContextMentionsWarning(const <EngineResolvedContextItem>[
            EngineResolvedContextItem(
              kind: 'file',
              target: 'missing.rs',
              label: 'missing.rs',
              content: '',
              ok: false,
              errorDetail: 'not_found',
            ),
          ]),
          contains('missing.rs'),
        );
      });

      final structured = extractTurnContextPresentation(
        const EngineNode(
          id: 'n1',
          threadId: 't1',
          role: 'user',
          content: 'Explain main',
          createdAtMs: 1,
          providerMetaJson: '{"context_mentions":[{"kind":"file","target":"src/app.rs","label":"src/app.rs","content":"fn main() {}","ok":true}]}',
        ),
      );
      expect(structured.cleanProse, 'Explain main');
      expect(structured.labels.single, 'src/app.rs');

      final legacy = extractTurnContextPresentation(
        const EngineNode(
          id: 'n2',
          threadId: 't1',
          role: 'user',
          content: '<context kind="file" label="README.md">\nhello\n</context>\n\nSummarize this',
          createdAtMs: 2,
        ),
      );
      expect(legacy.cleanProse, 'Summarize this');
      expect(legacy.labels.single, 'README.md');
    },
  );

  testWidgets(
    '2C: todo_write completion and branch switches refresh SharedTodoLedgerBar live; /goal is retired',
    (t) async {
      var todoList = const <EngineTodoItemRecord>[];
      final gw = seedTripGateway()
        ..on<List<EngineTodoItemRecord>>('listTodosForBranch', (_) => todoList);
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final tid = s.controller.activeThread!.id;
        expect(find.byType(SharedTodoLedgerBar), findsNothing);

        todoList = <EngineTodoItemRecord>[
          EngineTodoItemRecord(
            id: 'td-1',
            threadId: tid,
            title: 'Ship Part 2',
            status: 'in_progress',
            updatedAtMs: 10,
          ),
        ];
        gw.emit(
          ToolExecutionUpdatedEvent(
            runId: 'r1',
            threadId: tid,
            callId: 'c1',
            toolName: 'todo_write',
            status: 'completed',
            riskTier: 'low',
            summary: 'Updated 1 item',
            outputText: 'ok',
          ),
        );
        await pumpFrames(t, 4);
        expect(find.byType(SharedTodoLedgerBar), findsOne);
        expect(find.textContaining('Ship Part 2'), findsOne);

        final beforeCalls = gw.callsTo('listTodosForBranch').length;
        await s.controller.clearActiveMessages();
        await pumpFrames(t);
        expect(
          gw.callsTo('listTodosForBranch').length,
          greaterThan(beforeCalls),
        );
        expect(find.byType(ComposerAsides), findsNothing);
      });
    },
  );

  testWidgets(
    '2D: CompactionSummaryCard is read-only; compactActiveThread prunes or hands off; overflow clears only on success',
    (t) async {
      var prunedNodes = 2;
      final gw = seedTripGateway()
        ..on<EnginePruneThreadResult>(
          'pruneThreadContext',
          (_) => EnginePruneThreadResult(
            prunedNodes: prunedNodes,
            freedTokens: prunedNodes * 200,
            withinBudget: prunedNodes > 0,
          ),
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        const summaryNode = EngineNode(
          id: 'sum-1',
          threadId: 't1',
          role: 'compaction_summary',
          content: 'Earlier discussion summarized cleanly.',
          createdAtMs: 1,
        );
        await pumpThemed(
          t,
          CompactionSummaryCard(node: summaryNode, ctrl: s.controller),
        );
        expect(find.text('Earlier discussion summarized cleanly.'), findsOne);
        expect(find.text(s.t(L10nKey.chatActionEdit)), findsNothing);
        expect(find.text(s.t(L10nKey.toastUndo)), findsNothing);

        final ok = await s.controller.compactActiveThread();
        expect(ok, isTrue);
        expect(gw.callsTo('pruneThreadContext'), hasLength(1));

        prunedNodes = 0;
        final handoffOk = await s.controller.compactActiveThread();
        expect(handoffOk, isTrue);
        expect(gw.callsTo('createThread'), isNotEmpty);
        expect(
          gw.callsTo('appendNode').any((c) => c.named['role'] == 'compaction'),
          isTrue,
        );

        final failGw = seedTripGateway()
          ..on<EnginePruneThreadResult>(
            'pruneThreadContext',
            (_) => throw StateError('prune_failed'),
          );
        await openChatShell(t, failGw, layout: ShellLayout.desktop, (s2) async {
          s2.controller.session.setDiagnosticFor(
            s2.controller.activeThread!.id,
            'diag.provider.context_overflow',
          );
          await pumpThemed(t, ComposerNotice(controller: s2.controller));
          expect(find.byType(ComposerNotice), findsOne);
          await t.tap(find.text(s2.t(L10nKey.chatFixShorten)));
          await pumpFrames(t, 4);
          expect(
            s2.controller.lastDiagnosticKey,
            'diag.provider.context_overflow',
          );
        });
      });
    },
  );

  testWidgets(
    'UI rework: whisper-quiet top bar omits model subtitle and ComposerModelPill opens ModelPickerPopover with reasoning effort',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        expect(find.byType(HeaderModelSubtitle), findsNothing);
        expect(find.textContaining(' on OpenAI'), findsNothing);

        final pill = find.byKey(const Key('composer_model_switcher'));
        expect(pill, findsOne);
        await t.tap(pill);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOne);
        expect(find.byKey(const Key('model_picker_reasoning_row')), findsOne);
        expect(
          jsonEncode(
            const EngineResolvedContextItem(
              kind: 'file',
              target: 'a.dart',
              label: 'a.dart',
              content: 'x',
            ).toJson(),
          ),
          contains('"a.dart"'),
        );
      });
    },
  );
}
