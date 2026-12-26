import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_two_press_confirm.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_prompts_control.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/agent/shell_prefix_allowlist_card.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

final Duration _armExpiry =
    BistreTwoPressConfirmButton.defaultArmTimeout +
    const Duration(milliseconds: 50);

Future<void> _sendEscape(WidgetTester t) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.escape);
  await t.sendKeyUpEvent(LogicalKeyboardKey.escape);
  await t.pump();
}

Future<FolioController> _bootCtrl(RecordingStubGateway gw) async {
  final c = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await c.lifecycleController.bootstrap('memory');
  return c;
}

void main() {
  testWidgets(
    'SubagentConflictSheet separates Discard on leading edge and requires two presses',
    (t) async {
      var discarded = 0;
      var closed = 0;
      const details = SubagentConflictDetails(
        subRunId: 'sub-1',
        unifiedDiff: '+++ b/lib/a.dart\n@@ -1 +1 @@\n-old\n+new\n',
        filesChanged: ['lib/a.dart'],
        testStatus: 'passed',
        worktreePath: '/tmp/wt-1',
      );
      final l10n = await pumpThemed(
        t,
        SubagentConflictSheet(
          details: details,
          onApply: () async => const EngineWorktreeConflictResult(
            subRunId: 'sub-1',
            status: 'applied',
            applied: true,
            discarded: false,
            message: 'ok',
          ),
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async => discarded++,
          onClose: () => closed++,
        ),
        size: const Size(760, 720),
      );
      await pumpFrames(t, 4);

      final discardKey = find.byKey(const Key('subagent_conflict_discard'));
      final confirmText = l10n.t(L10nKey.subagentConflictDiscardConfirm);
      final discardRect = t.getRect(discardKey);
      final inspectRect = t.getRect(
        find.text(l10n.t(L10nKey.subagentActionInspect)),
      );
      final applyRect = t.getRect(
        find.text(l10n.t(L10nKey.subagentConflictApply)),
      );
      final separated =
          discardRect.right < inspectRect.left ||
          discardRect.bottom <= inspectRect.top;
      expect(separated, isTrue);
      expect(discardRect.left, lessThan(applyRect.left));

      await t.tap(discardKey);
      await t.pump();
      expect(discarded, 0);
      expect(find.text(confirmText), findsOneWidget);
      final armedBtn = t.widget<EngravedButton>(
        find.descendant(of: discardKey, matching: find.byType(EngravedButton)),
      );
      expect(armedBtn.destructive, isTrue);
      final live = t.widget<BistreLiveStatus>(
        find.descendant(
          of: discardKey,
          matching: find.byType(BistreLiveStatus),
        ),
      );
      expect(live.announcement, confirmText);

      await _sendEscape(t);
      expect(find.text(confirmText), findsNothing);
      expect(closed, 0);

      await t.tap(discardKey);
      await t.pump();
      expect(find.text(confirmText), findsOneWidget);
      await t.pump(_armExpiry);
      expect(find.text(confirmText), findsNothing);
      expect(discarded, 0);

      await t.tap(discardKey);
      await t.pump();
      await t.tap(find.text(confirmText));
      await pumpFrames(t, 4);
      expect(discarded, 1);
      expect(closed, 1);
    },
  );

  testWidgets(
    'ComposerPromptsControl guards template deletion with two-press confirmation',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.promptTemplates.add(
        const EnginePromptTemplate(
          id: 'p-1',
          title: 'Code review checklist',
          body: 'Review this diff carefully for regressions.',
          tags: <String>['review'],
        ),
      );
      final c = await _bootCtrl(gw);
      addTearDown(c.dispose);

      final l10n = await pumpThemed(
        t,
        Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => Align(
                alignment: Alignment.bottomLeft,
                child: ComposerPromptsControl(
                  controller: c,
                  currentDraftText: () => '',
                  onSelectPrompt: (_) {},
                  onOpenEditor: ({editing, initialBody = ''}) {},
                ),
              ),
            ),
          ],
        ),
        size: const Size(480, 640),
      );
      await t.tap(find.byKey(const Key('composer_prompts_button')));
      await pumpFrames(t, 6);

      final delKey = find.byKey(const ValueKey<String>('prompt_delete_p-1'));
      final confirmText = l10n.t(L10nKey.composerPromptsDeleteConfirm);
      await t.tap(delKey);
      await t.pump();
      expect(gw.callsTo('deletePromptTemplate'), isEmpty);
      expect(find.text(confirmText), findsOneWidget);
      final live = t.widget<BistreLiveStatus>(
        find.descendant(of: delKey, matching: find.byType(BistreLiveStatus)),
      );
      expect(live.announcement, confirmText);
      expect(t.takeException(), isNull);

      await _sendEscape(t);
      expect(find.text(confirmText), findsNothing);
      expect(gw.callsTo('deletePromptTemplate'), isEmpty);

      await t.tap(delKey);
      await t.pump();
      await t.pump(_armExpiry);
      expect(find.text(confirmText), findsNothing);
      expect(gw.callsTo('deletePromptTemplate'), isEmpty);

      await t.tap(delKey);
      await t.pump();
      await t.tap(find.text(confirmText));
      await pumpFrames(t, 6);
      expect(gw.callsTo('deletePromptTemplate').length, 1);
    },
  );

  testWidgets(
    'ShellPrefixAllowlistCard guards Clear all with two-press confirmation',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
          '/repo/one': ['cargo test'],
        });
      final c = await _bootCtrl(gw);
      addTearDown(c.dispose);

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(child: ShellPrefixAllowlistCard(controller: c)),
        size: const Size(520, 640),
      );
      await pumpFrames(t, 4);

      final clearKey = find.byKey(const Key('shell_allowlist_clear_all'));
      final confirmText = l10n.t(
        L10nKey.settingsAgentShellAllowlistClearConfirm,
      );
      await t.tap(clearKey);
      await t.pump();
      expect(gw.kvMeta['agent.shell_prefix_allowlist'], isNot('{}'));
      expect(find.text(confirmText), findsOneWidget);
      final live = t.widget<BistreLiveStatus>(
        find.descendant(of: clearKey, matching: find.byType(BistreLiveStatus)),
      );
      expect(live.announcement, confirmText);

      await _sendEscape(t);
      expect(find.text(confirmText), findsNothing);

      await t.tap(clearKey);
      await t.pump();
      await t.pump(_armExpiry);
      expect(find.text(confirmText), findsNothing);
      expect(gw.kvMeta['agent.shell_prefix_allowlist'], isNot('{}'));

      await t.tap(clearKey);
      await t.pump();
      await t.tap(find.text(confirmText));
      await pumpFrames(t, 6);
      expect(gw.kvMeta['agent.shell_prefix_allowlist'], '{}');
    },
  );

  testWidgets(
    'McpEnvEditor guards secret deletion with two-press confirmation',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      const srv = EngineMcpServerConfig(
        id: 'srv-1',
        name: 'Local MCP',
        transport: 'stdio',
        command: 'npx',
        envSecretKeys: <String>['API_TOKEN'],
      );
      final c = await _bootCtrl(gw);
      addTearDown(c.dispose);
      c.catalog.mcpServers = const <EngineMcpServerConfig>[srv];

      final l10n = await pumpThemed(
        t,
        SizedBox(
          width: 340,
          child: SingleChildScrollView(
            child: McpEnvEditor(controller: c, server: srv),
          ),
        ),
        size: const Size(390, 640),
        textScale: 2.0,
      );
      await t.tap(find.text(l10n.t(L10nKey.settingsAgentMcpEnvEdit)));
      await pumpFrames(t, 4);

      final rmKey = find.byKey(
        const ValueKey<String>('mcp_env_remove_srv-1_API_TOKEN'),
      );
      final confirmText = l10n.t(L10nKey.settingsAgentMcpEnvRemoveConfirm);
      Iterable<StubCall> mcpSaves() => gw
          .callsTo('setKvMeta')
          .where((call) => call.arg(0) == 'agent.mcp_servers');
      await t.tap(rmKey);
      await t.pump();
      expect(mcpSaves(), isEmpty);
      expect(find.text(confirmText), findsOneWidget);
      final live = t.widget<BistreLiveStatus>(
        find.descendant(of: rmKey, matching: find.byType(BistreLiveStatus)),
      );
      expect(live.announcement, confirmText);
      expect(t.takeException(), isNull);

      await _sendEscape(t);
      expect(find.text(confirmText), findsNothing);

      await t.tap(rmKey);
      await t.pump();
      await t.pump(_armExpiry);
      expect(find.text(confirmText), findsNothing);
      expect(mcpSaves(), isEmpty);

      await t.tap(rmKey);
      await t.pump();
      await t.tap(find.text(confirmText));
      await pumpFrames(t, 6);
      expect(mcpSaves().length, 1);
      expect(c.catalog.mcpServers.single.envSecretKeys, isEmpty);
    },
  );

  testWidgets(
    'Converted Settings two-press buttons arm without overflow at 200% scale, RTL, and light/dark sepia',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<bool>('hasMcpToken', (_) => true);
      final c = await _bootCtrl(gw);
      addTearDown(c.dispose);

      for (final (locale, theme) in <(String, BistreThemeData)>[
        ('en', BistreThemeData.warmSepia),
        ('ar', BistreThemeData.warmDark),
      ]) {
        final l10n = await pumpFresh(
          t,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                McpTokenRow(controller: c, serverId: 'srv-http'),
                DiagnosticLogCard(controller: c),
                ShortcutsSettingsView(controller: c, embedded: true),
              ],
            ),
          ),
          size: const Size(390, 844),
          textScale: 2.0,
          locale: locale,
          theme: theme,
          settle: true,
        );

        await t.tap(find.text(l10n.t(L10nKey.settingsAgentMcpTokenChange)));
        await t.pumpAndSettle();
        final tokenRm = find.byKey(
          const ValueKey<String>('mcp_token_remove_srv-http'),
        );
        await t.ensureVisible(tokenRm);
        await t.tap(tokenRm);
        await t.pump();
        expect(
          find.text(l10n.t(L10nKey.settingsAgentMcpEnvRemoveConfirm)),
          findsOneWidget,
        );
        await _sendEscape(t);

        final showLog = find.text(l10n.t(L10nKey.settingsStorageAppLogShow));
        await t.ensureVisible(showLog);
        await t.tap(showLog);
        await t.pumpAndSettle();
        final logClear = find.byKey(const Key('diagnostic_log_clear_btn'));
        await t.ensureVisible(logClear);
        await t.tap(logClear);
        await t.pump();
        expect(
          find.text(l10n.t(L10nKey.settingsAgentShellAllowlistClearConfirm)),
          findsOneWidget,
        );
        await _sendEscape(t);

        final resetBtn = find.byKey(const Key('shortcuts_reset_defaults'));
        await t.ensureVisible(resetBtn);
        await t.tap(resetBtn);
        await t.pump();
        expect(
          find.text(l10n.t(L10nKey.settingsStorageResetSettingsConfirm)),
          findsOneWidget,
        );
        await _sendEscape(t);
        expect(t.takeException(), isNull);
      }
    },
  );
}
