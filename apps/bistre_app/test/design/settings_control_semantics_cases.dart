import 'dart:convert';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/agent/shell_prefix_allowlist_card.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show kStdioLocalFilesMcp, openSettingsTab;
import '../support/settings_fixtures.dart' show exerciseEscapeAndConfirm;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'labeled_semantics_cases.dart';

void _tapSemantics(WidgetTester tester, Finder finder) {
  final node = tester.getSemantics(finder);
  tester
      .renderObject(finder)
      .owner!
      .semanticsOwner!
      .performAction(node.id, SemanticsAction.tap);
}

void _assertNoNestedControls(SemanticsNode root) {
  void visit(SemanticsNode n, bool insideControl) {
    final flags = n.getSemanticsData().flagsCollection;
    final isControl = flags.isButton || flags.isToggled != Tristate.none;
    if (isControl && insideControl) {
      fail('Nested interactive control found in semantics: "${n.label}"');
    }
    n.visitChildren((c) {
      visit(c, insideControl || isControl);
      return true;
    });
  }

  visit(root, false);
}

void registerSettingsControlSemanticsTests() {
  testWidgets(
    'MemorySkillsSettingsView exposes disclosure PressableArea and BistreSwitch as independent siblings',
    (tester) async {
      await withSemantics(tester, () async {
        const skill = EngineSkillIndex(
          name: 'Code Review',
          description: 'Checks diffs for bugs',
          path: '/ws/skills/code-review/SKILL.md',
        );
        var skillEnabled = true;
        EngineSkillStateEntry skillEntry() => EngineSkillStateEntry(
          slug: 'code-review',
          name: 'Code Review',
          description: 'Checks diffs for bugs',
          source: 'workspace',
          enabledGlobal: skillEnabled,
          effectiveEnabled: skillEnabled,
          loaded: false,
          notSent: false,
          readOnly: false,
          disableModelInvocation: false,
        );
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<List<EngineSkillIndex>>(
            'discoverWorkspaceSkills',
            (_) => [skill],
          )
          ..on<String>('loadSkillBody', (_) => '# Review checklist')
          ..on<List<EngineSkillStateEntry>>(
            'listSkillsState',
            (_) => [skillEntry()],
          )
          ..on<EngineSkillStateEntry>('setSkillEnabled', (call) {
            skillEnabled = call.named['enabled']! as bool;
            return skillEntry();
          });
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');
        await ctrl.setWorkspaceRootPath('/ws');
        await ctrl.refreshMemorySkillsAndCron(workspaceRootPath: '/ws');

        await pumpFresh(
          tester,
          ListenableBuilder(
            listenable: ctrl,
            builder: (_, _) => MemorySkillsSettingsView(controller: ctrl),
          ),
          size: const Size(760, 900),
          settle: true,
        );
        await tester.scrollUntilVisible(
          find.text('Code Review'),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();

        final disclosure = find.ancestor(
          of: find.text('Code Review'),
          matching: find.byType(PressableArea),
        );
        final sw = find.byType(BistreSwitch);
        expect(disclosure, findsOneWidget);
        expect(sw, findsOneWidget);
        expect(
          find.descendant(of: disclosure, matching: find.byType(BistreSwitch)),
          findsNothing,
        );
        _assertNoNestedControls(
          tester.getSemantics(find.byType(MemorySkillsSettingsView)),
        );
        expect(labelsOf(tester, disclosure), [
          'Code Review, Checks diffs for bugs',
        ]);

        _tapSemantics(tester, disclosure);
        await tester.pumpAndSettle();
        expect(find.text('# Review checklist'), findsOneWidget);
        expect(skillEnabled, isTrue);

        _tapSemantics(
          tester,
          find.descendant(of: sw, matching: find.byType(Semantics)).first,
        );
        await tester.pumpAndSettle();
        expect(skillEnabled, isFalse);
        expect(find.text('# Review checklist'), findsOneWidget);

        Future<void> pressKey(Finder target, LogicalKeyboardKey key) async {
          Focus.of(
            tester.element(
              find.descendant(
                of: target,
                matching: find.byType(GestureDetector),
              ),
            ),
          ).requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(key);
          await tester.pumpAndSettle();
        }

        await pressKey(sw, LogicalKeyboardKey.space);
        expect(skillEnabled, isTrue);
        expect(find.text('# Review checklist'), findsOneWidget);

        await pressKey(disclosure, LogicalKeyboardKey.enter);
        expect(find.text('# Review checklist'), findsNothing);
        expect(skillEnabled, isTrue);
      });
    },
  );

  testWidgets(
    'ShellPrefixAllowlistCard exposes distinct per-prefix remove labels in en, ar, and vi',
    (tester) async {
      await withSemantics(tester, () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
            '/ws/repo': ['git status', 'cargo test'],
          });
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');

        for (final locale in const ['en', 'ar', 'vi']) {
          final l10n = await pumpFresh(
            tester,
            ShellPrefixAllowlistCard(controller: ctrl),
            locale: locale,
          );
          final expectedGit = l10n.t(
            L10nKey.settingsAgentShellAllowlistRemove,
            {'prefix': 'git status'},
          );
          final expectedCargo = l10n.t(
            L10nKey.settingsAgentShellAllowlistRemove,
            {'prefix': 'cargo test'},
          );
          expect(expectedGit, contains('git status'));
          expect(expectedCargo, contains('cargo test'));
          expect(expectedGit, isNot(equals(expectedCargo)));
          final labels = labelsOf(
            tester,
            find.byType(ShellPrefixAllowlistCard),
          );
          expect(labels, contains(expectedGit));
          expect(labels, contains(expectedCargo));
        }
      });
    },
  );

  testWidgets(
    'Inline delete confirmation protects assistants and MCP servers',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..assistants.add(
          const EngineAssistant(
            id: 'helper',
            name: 'Helper',
            roleSubtitle: '',
            systemPrompt: '',
            defaultMode: 'chat',
            badgeCode: 'HP',
            isBuiltin: false,
            createdAtMs: 2,
          ),
        );
      gw.on<void>(
        'deleteAssistant',
        (c) => gw.assistants.removeWhere((a) => a.id == c.arg(0)),
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        Finder btn(Finder root, L10nKey k) => find.descendant(
          of: root,
          matching: find.widgetWithText(EngravedButton, s.t(k)),
        );
        await c.addMcpServer(kStdioLocalFilesMcp);
        await openSettingsTab(t, c, SettingsTab.assistants);
        final n = c.assistants.length, av = find.byType(AssistantsSettingsView);
        final del = btn(av, L10nKey.settingsAssistantsDeleteAction);
        await t.ensureVisible(del);
        await t.pumpAndSettle();
        final r1 = await exerciseEscapeAndConfirm(
          t,
          del,
          btn(av, L10nKey.settingsAssistantsDeleteConfirm),
          () => expect(c.assistants.length, n),
        );
        expect((r1, c.assistants.length), ((true, false), n - 1));
        await openSettingsTab(t, c, SettingsTab.agent, sectionKey: 'mcp');
        final ag = find.byType(AgentToolsSettingsView);
        final mcpDel = find.descendant(
          of: ag,
          matching: iconButtonByLabel(
            s.l10n.t(L10nKey.settingsAgentMcpRemove, {
              'name': kStdioLocalFilesMcp.name,
            }),
          ),
        );
        await scrollSettingsTo(t, mcpDel);
        final r2 = await exerciseEscapeAndConfirm(
          t,
          mcpDel,
          btn(ag, L10nKey.settingsAgentMcpRemoveConfirm),
          () => expect(c.mcpServers.length, 1),
        );
        expect((r2, c.mcpServers.length), ((true, false), 0));
      });
    },
  );
}
