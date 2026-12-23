import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _quillWithLabel(String label) => find.byWidgetPredicate(
  (w) => w is QuillInput && w.semanticsLabel == label,
  description: 'QuillInput(semanticsLabel: "$label")',
);
bool _hasLiveRegion(Finder textFinder) => find
    .ancestor(
      of: textFinder,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.liveRegion == true,
      ),
    )
    .evaluate()
    .isNotEmpty;

void registerSettingsDisplayA11yTests() {
  testWidgets(
    'AppearanceSettingsView and BistreColorPicker expose semantics labels and live-region hex errors',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.appearance);

        expect(
          _quillWithLabel(s.t(L10nKey.settingsAppearanceFontSize)),
          findsOneWidget,
        );
        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'profile',
        );
        expect(
          _quillWithLabel(s.t(L10nKey.settingsProfileName)),
          findsOneWidget,
        );
        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'appearance',
        );

        final hexInput = _quillWithLabel(
          s.t(L10nKey.settingsAppearanceCustomAccentHex),
        );
        final hexErr = s.t(L10nKey.settingsAppearanceInvalidHexColor);
        final applyBtn = find.widgetWithText(
          EngravedButton,
          s.t(L10nKey.settingsBudgetApplyAmount),
        );
        await scrollSettingsTo(t, hexInput);
        final editable = _in(hexInput, find.byType(EditableText));
        await t.enterText(editable, 'bad-hex');
        await t.pump();
        await tapScrolled(t, applyBtn);
        expect(t.widget<QuillInput>(hexInput).errorText, hexErr);
        expect(_hasLiveRegion(find.text(hexErr)), isTrue);

        await t.enterText(editable, '#8B5014');
        await t.pump();
        expect(t.widget<QuillInput>(hexInput).errorText, isNull);
        expect(find.text(hexErr), findsNothing);
        await tapScrolled(t, applyBtn);
        expect(c.settings.customAccentHex, equals('#8B5014'));
      });

      final l10n = loadShellCatalogs();
      String? pickedHex;
      await t.pumpWidget(
        WidgetsApp(
          color: const Color(0xFF000000),
          builder: (_, _) => BistreTheme(
            data: BistreThemeData.warmSepia,
            child: BistreLocalizations(
              controller: l10n,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => BistreColorPicker(
                      color: BistreThemeData.warmSepia.accentWax,
                      onChanged: (hex) => pickedHex = hex,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final pickerHex = _quillWithLabel(
        l10n.t(L10nKey.settingsAppearanceHexColorLabel),
      );
      final pickerErr = l10n.t(L10nKey.settingsAppearanceInvalidHexColor);
      expect(pickerHex, findsOneWidget);
      final pickerEditable = _in(pickerHex, find.byType(EditableText));
      await t.enterText(pickerEditable, '#123');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(t.widget<QuillInput>(pickerHex).hasError, isTrue);
      expect(_hasLiveRegion(find.text(pickerErr)), isTrue);

      await t.enterText(pickerEditable, '#224466');
      await t.pump();
      expect(t.widget<QuillInput>(pickerHex).hasError, isFalse);
      expect(pickedHex, equals('#224466'));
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
        Finder btn(Finder root, L10nKey k) =>
            _in(root, find.widgetWithText(EngravedButton, s.t(k)));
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
        final mcpDel = _in(
          ag,
          iconButtonByLabel(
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
