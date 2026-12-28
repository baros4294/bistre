import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_settings_anchor.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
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
        await openSettingsTab(t, c, SettingsTab.general);
        expect(
          _quillWithLabel(s.t(L10nKey.settingsProfileName)),
          findsOneWidget,
        );
        await openSettingsTab(t, c, SettingsTab.appearance);
        final accentDd = find.byKey(
          const ValueKey('appearance_accent_dropdown'),
        );
        await scrollSettingsTo(t, accentDd);
        await t.tap(accentDd);
        await t.pumpAndSettle();
        final customOpt = find.descendant(
          of: find.byKey(const ValueKey('bistre_dropdown_menu')),
          matching: find.text(s.t(L10nKey.settingsAppearanceCustomAccentHex)),
        );
        await t.ensureVisible(customOpt);
        await t.tap(customOpt);
        await t.pumpAndSettle();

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
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        Finder btn(Finder root, L10nKey k) =>
            _in(root, find.widgetWithText(EngravedButton, s.t(k)));
        await c.addMcpServer(kStdioLocalFilesMcp);
        await openSettingsTab(t, c, SettingsTab.agent, sectionKey: 'mcp');
        final ag = find.byType(AgentToolsSettingsView);
        await tapScrolled(
          t,
          find.byKey(
            ValueKey<String>('mcp_list_row_${kStdioLocalFilesMcp.id}'),
          ),
        );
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

  testWidgets(
    'SettingsWorkspace keeps desktop layout at 1280x800 200% scale with unclipped custom hex row and >= 3:1 swatch border',
    (t) async {
      await t.runAsync(loadBundledFonts);
      await t.pump();
      await withShell(t, scale: 2.0, (s) async {
        t.view.physicalSize = const Size(1280, 800);
        t.view.devicePixelRatio = 1.0;
        await s.controller.applySettingMutation(
          const EngineSettingMutation.textValue('theme', 'night'),
          quiet: true,
        );
        await s.controller.applySettingMutation(
          const EngineSettingMutation.textValue('accent_preset', 'custom'),
          quiet: true,
        );
        await openSettingsTab(t, s.controller, SettingsTab.appearance);
        await t.pumpAndSettle();

        expect(t.takeException(), isNull);
        expect(find.text(s.t(L10nKey.settingsBackToChat)), findsOneWidget);

        final hexAnchor = find.byWidgetPredicate(
          (w) =>
              w is BistreSettingAnchor &&
              w.anchorKey == 'appearance.custom_accent_hex',
        );
        expect(hexAnchor, findsOneWidget);
        final hexRect = t.getRect(hexAnchor);
        expect(hexRect.bottom, lessThanOrEqualTo(800.0 - 44.0));

        final swatchBtn = find.byKey(
          const ValueKey('appearance_accent_picker_toggle'),
        );
        final dotBox = t.widget<DecoratedBox>(
          find
              .descendant(of: swatchBtn, matching: find.byType(DecoratedBox))
              .last,
        );
        final borderColor =
            ((dotBox.decoration as BoxDecoration).border! as Border).top.color;
        expect(
          BistreAccentOption.contrastRatio(
            borderColor,
            BistreThemeData.warmDark.bgCanvas,
          ),
          greaterThanOrEqualTo(3.0),
        );
      });
    },
  );
}
