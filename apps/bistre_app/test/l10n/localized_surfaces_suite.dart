import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_prompts_control.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/markdown/math_fraction_layout.dart';
import 'package:bistre_app/features/chat/markdown/math_spoken_semantics.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/settings/agent/mcp_json_import.dart';
import 'package:bistre_app/features/settings/agent/workspace_hooks_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../subagents/subagent_labels_cases.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  group(
    'Localized math spoken semantics, diff truncation, and MCP fallback',
    () {
      const mathNodes = <MathNode>[MathTextNode('∫ Γ + Δ ≤ ∞ ⇒ ∀ x ∈ ℝ')];

      test(
        'localizes math symbol overrides and uppercase Greek in en and ar',
        () {
          final en = loadShellCatalogs()..setLocale('en');
          final ar = loadShellCatalogs()..setLocale('ar');

          expect(
            serializeMathAstToSpoken(mathNodes, en),
            'integral capital gamma plus capital delta less than or equal to infinity implies for all x element of real numbers',
          );
          final arSpoken = serializeMathAstToSpoken(mathNodes, ar);
          expect(arSpoken, contains('تكامل'));
          expect(arSpoken, contains('gamma كبير'));
          expect(arSpoken, contains('delta كبير'));
          expect(arSpoken, contains('أصغر من أو يساوي'));
          expect(arSpoken, contains('ما لا نهاية'));
          expect(arSpoken, contains('يستلزم'));
          expect(arSpoken, contains('لكل'));
          expect(arSpoken, contains('ينتمي إلى'));
          expect(arSpoken, contains('الأعداد الحقيقية'));
          expect(arSpoken, isNot(contains('capital')));
          expect(arSpoken, isNot(contains('integral')));
        },
      );

      test('localizes math symbol overrides and uppercase Greek in vi', () {
        final vi = loadShellCatalogs()..setLocale('vi');
        final viSpoken = serializeMathAstToSpoken(mathNodes, vi);
        expect(viSpoken, contains('tích phân'));
        expect(viSpoken, contains('gamma viết hoa'));
        expect(viSpoken, contains('delta viết hoa'));
        expect(viSpoken, contains('nhỏ hơn hoặc bằng'));
        expect(viSpoken, contains('vô cực'));
        expect(viSpoken, contains('suy ra'));
        expect(viSpoken, contains('với mọi'));
        expect(viSpoken, contains('thuộc'));
        expect(viSpoken, contains('số thực'));
        expect(viSpoken, isNot(contains('capital')));
        expect(viSpoken, isNot(contains('integral')));
      });

      test(
        'localizes pending edit diff truncation footers across en, ar, and vi',
        () {
          String makeLines(int n) =>
              List.generate(n, (i) => 'line $i').join('\n');
          final en = loadShellCatalogs()..setLocale('en');
          final ar = loadShellCatalogs()..setLocale('ar');
          final vi = loadShellCatalogs()..setLocale('vi');

          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(81),
            }, en),
            contains('... (1 more line)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, en),
            contains('... (5 more lines)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(82),
            }, ar),
            contains('... (سطران إضافيان)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, ar),
            contains('... (5 أسطر إضافية)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(92),
            }, ar),
            contains('... (12 سطرًا إضافيًا)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, vi),
            contains('... (5 dòng nữa)'),
          );
        },
      );

      test(
        'uses supplied localized fallbackName for unnamed MCP JSON entries',
        () {
          final unnamedEntries = parseMcpJsonEntries(
            jsonEncode(<Object?>[
              <String, Object?>{'url': 'https://mcp.example/unnamed'},
            ]),
            fallbackName: 'MCP đã nhập',
          );
          expect(unnamedEntries.length, 1);
          expect(unnamedEntries.single.server.name, 'MCP đã nhập');
        },
      );

      test(
        'maps all subagent control messages, event types, and stop reasons',
        () {
          expect(
            subagentControlMessageKey('stopped_by_user'),
            L10nKey.subagentControlStoppedByUser,
          );
          expect(
            subagentControlMessageKey('stopped_by_parent'),
            L10nKey.subagentControlStoppedByParent,
          );
          expect(
            subagentControlMessageKey('continued'),
            L10nKey.subagentControlContinued,
          );
          expect(
            subagentControlMessageKey('queued (next_step)'),
            L10nKey.subagentControlQueuedNextStep,
          );
          expect(
            subagentControlMessageKey('queued (interrupt)'),
            L10nKey.subagentControlQueuedInterrupt,
          );
          expect(
            subagentControlMessageKey('held_by_user: awaiting user continue'),
            L10nKey.subagentControlHeldByUser,
          );
          expect(
            subagentControlMessageKey('unknown_outcome'),
            L10nKey.subagentControlUpdated,
          );

          expect(
            subagentEventTypeKey('tool_result'),
            L10nKey.subagentEventToolResult,
          );
          expect(
            subagentEventTypeKey('tool_call'),
            L10nKey.subagentEventToolCall,
          );
          expect(
            subagentEventTypeKey('assistant'),
            L10nKey.subagentEventAssistant,
          );
          expect(subagentEventTypeKey('user'), L10nKey.subagentEventUser);
          expect(subagentEventTypeKey('system'), L10nKey.subagentEventSystem);
          expect(
            subagentEventTypeKey('compaction_summary'),
            L10nKey.subagentEventCompactionSummary,
          );
          expect(
            subagentEventTypeKey('custom_event'),
            L10nKey.subagentEventStep,
          );

          expect(
            subagentStopReasonKey('daemon_restart'),
            L10nKey.subagentStopReasonDaemonRestart,
          );
          expect(
            subagentStopReasonKey('worktree_discarded'),
            L10nKey.subagentStopReasonWorktreeDiscarded,
          );
          expect(
            subagentStopReasonKey('conflict_preserved'),
            L10nKey.subagentStatusConflictPreserved,
          );
          expect(
            subagentStopReasonKey('unrecognized_reason'),
            L10nKey.subagentStopReasonUnknown,
          );
        },
      );

      testWidgets(
        'WorkspaceHooksCard maps all HookEventKind triggers and fallback with LTR isolation',
        (t) async {
          const status = EngineWorkspaceHooksStatus(
            digest: 'abc123',
            approved: false,
            hooks: [
              EngineWorkspaceHook(
                event: 'PreToolUse',
                toolFilter: 'shell_exec',
                command: 'echo pre',
              ),
              EngineWorkspaceHook(event: 'post_tool_use', command: 'echo post'),
              EngineWorkspaceHook(event: 'RunFinished', command: 'echo done'),
              EngineWorkspaceHook(event: 'run_failed', command: 'echo fail'),
              EngineWorkspaceHook(event: 'CustomEvent', command: 'echo other'),
            ],
          );
          final l10n = await pumpThemed(
            t,
            SingleChildScrollView(
              child: Builder(
                builder: (ctx) => buildWorkspaceHooksCard(
                  BistreLocalizations.of(ctx),
                  hooks: status,
                  onAllow: () {},
                ),
              ),
            ),
            size: const Size(640, 760),
          );
          await pumpFrames(t, 4);

          expect(
            find.textContaining(
              l10n.t(L10nKey.settingsAgentHooksEventPreToolUse),
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining(
              l10n.t(L10nKey.settingsAgentHooksEventPostToolUse),
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining(
              l10n.t(L10nKey.settingsAgentHooksEventRunFinished),
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining(
              l10n.t(L10nKey.settingsAgentHooksEventRunFailed),
            ),
            findsOneWidget,
          );
          expect(
            find.text(
              l10n.isolate(l10n.t(L10nKey.settingsAgentHooksEventOther)),
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining(bidiIsolateLtr('shell_exec')),
            findsOneWidget,
          );
          expect(find.text(bidiIsolateLtr('echo pre')), findsOneWidget);
          expect(find.textContaining('PreToolUse'), findsNothing);
          expect(find.textContaining('post_tool_use'), findsNothing);
          expect(find.textContaining('RunFinished'), findsNothing);
          expect(find.textContaining('run_failed'), findsNothing);
          expect(find.textContaining('CustomEvent'), findsNothing);
        },
      );

      testWidgets(
        'ComposerPromptsControl uses domain-specific delete label and export/delete toasts',
        (t) async {
          final tmpDir = Directory.systemTemp.createTempSync('bistre_prompts_');
          final exportPath = '${tmpDir.path}/prompts.json';
          addTearDown(() {
            if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
          });
          mockHostChannel(
            t,
            (call) => call.method == 'saveLocalFile' ? exportPath : null,
          );

          const prompt = EnginePromptTemplate(
            id: 'p-1',
            title: 'Release notes draft',
            body: 'Draft release notes',
            tags: ['writing'],
          );
          final gw = RecordingStubGateway(seedConnectedOpenAi: true)
            ..on<List<EnginePromptTemplate>>(
              'listPromptTemplates',
              (_) => const [prompt],
            );
          final ctrl = FolioController(
            gateway: gw,
            defaultThreadTitle: 'Untitled',
          );
          addTearDown(() async {
            ctrl.dispose();
            await gw.shutdown();
          });
          await ctrl.bootstrap('memory');
          await ctrl.ensurePromptsLoaded();

          final l10n = await pumpThemed(
            t,
            Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => Center(
                    child: ComposerPromptsControl(
                      controller: ctrl,
                      currentDraftText: () => '',
                      onSelectPrompt: (_) {},
                      onOpenEditor: ({editing, initialBody = ''}) {},
                    ),
                  ),
                ),
              ],
            ),
            size: const Size(800, 760),
          );
          await pumpFrames(t, 4);

          await t.tap(
            find.bySemanticsLabel(l10n.t(L10nKey.composerPromptsButton)),
          );
          await pumpFrames(t, 4);

          expect(
            find.bySemanticsLabel(l10n.t(L10nKey.composerPromptsDelete)),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel(l10n.t(L10nKey.threadDelete)),
            findsNothing,
          );

          await t.tap(
            find.bySemanticsLabel(l10n.t(L10nKey.composerPromptsDelete)),
          );
          await t.pump();
          await t.tap(find.text(l10n.t(L10nKey.composerPromptsDeleteConfirm)));
          await pumpFrames(t, 4);
          expect(ctrl.toast.value?.key, L10nKey.toastPromptDeleted);

          await t.tap(find.byKey(const Key('composer_prompts_export_btn')));
          for (var i = 0; i < 60; i++) {
            await t.pump();
            if (ctrl.toast.value?.key == L10nKey.toastPromptsExported) break;
            await t.runAsync(() => Future<void>(() {}));
          }
          expect(ctrl.toast.value?.key, L10nKey.toastPromptsExported);
        },
      );

      test(
        'domain prompt and ledger l10n keys are translated in en, ar, and vi',
        () {
          for (final locale in const ['en', 'ar', 'vi']) {
            final l10n = loadShellCatalogs()..setLocale(locale);
            expect(
              l10n.t(L10nKey.composerPromptsDelete),
              isNot(l10n.t(L10nKey.threadDelete)),
            );
            expect(
              l10n.t(L10nKey.toastPromptDeleted),
              isNot(l10n.t(L10nKey.toastDeleted)),
            );
            expect(
              l10n.t(L10nKey.toastPromptsExported),
              isNot(l10n.t(L10nKey.toastExported)),
            );
            expect(
              l10n.t(L10nKey.toastLedgerExported),
              isNot(l10n.t(L10nKey.toastExported)),
            );
          }
        },
      );
    },
  );
  registerSubagentLabelTests();
}
