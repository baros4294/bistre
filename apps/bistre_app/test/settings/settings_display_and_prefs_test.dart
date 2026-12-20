import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/settings_master_detail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _rich(String x) => find.textContaining(x, findRichText: true);
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _inFeed(Finder f) => _in(find.byType(FolioMessageFeed), f);

Future<void> _withSemantics(
  WidgetTester tester,
  Future<void> Function() body,
) async {
  final handle = tester.ensureSemantics();
  try {
    await body();
  } finally {
    handle.dispose();
  }
}

SemanticsData _buttonDataOf(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData();
}

void main() {
  testWidgets(
    'cards hide and header/footer shows model+provider across layouts',
    (t) async {
      final s = await pumpRichPrefsChat(t, const UiDisplayPrefs());
      Future<void> apply(UiDisplayPrefs d) async {
        await s.controller.saveUiPrefs(d, quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
      }

      for (final lo in ShellLayout.values) {
        t.view.physicalSize = lo.size;
        await apply(const UiDisplayPrefs());
        expect(find.byType(UnifiedThinkingToolDrawer), findsOneWidget);
        await apply(
          const UiDisplayPrefs(
            showThinkingCards: false,
            showToolCards: false,
            showModelName: false,
          ),
        );
        expect(find.byType(UnifiedThinkingToolDrawer), findsNothing);
        final wp = s.t(L10nKey.shellModelOnProvider, {
          'model': s.l10n.isolate(kTestChatModel),
          'provider': s.l10n.isolate('OpenAI'),
        });
        final base = t.widgetList(_rich(wp)).length;
        final bare = t.widgetList(_rich(kTestChatModel)).length;
        await apply(const UiDisplayPrefs());
        expect(t.widgetList(_rich(wp)).length, base + 1);
        await apply(const UiDisplayPrefs(showProviderAfterModel: false));
        expect(
          (
            t.widgetList(_rich(wp)).length,
            t.widgetList(_rich(kTestChatModel)).length,
          ),
          (base, bare + 1),
        );
        final more = iconButtonByLabel(s.t(L10nKey.chatActionMore)).last;
        if (lo == ShellLayout.desktop) {
          final hdr = find
              .ancestor(of: more, matching: find.byType(LabelControlLayout))
              .first;
          expect(t.getTopRight(more).dx, closeTo(t.getTopRight(hdr).dx, 1));
        } else {
          final lbl = find.byType(LabelControlLayout).last;
          expect(t.getTopLeft(more).dy, greaterThan(t.getBottomLeft(lbl).dy));
        }
      }
      await s.dispose();
    },
  );

  testWidgets(
    'display prefs toggle markdown, math, collapse, dates, delete confirm, Arabic RTL, files',
    (t) async {
      final s = await pumpRichPrefsChat(t, const UiDisplayPrefs());
      Future<void> apply(UiDisplayPrefs d, {String? lc}) async {
        if (lc != null) s.l10n.setLocale(lc);
        await s.controller.saveUiPrefs(d, quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
      }

      final today = s.t(L10nKey.sidebarGroupToday);
      for (final f in [
        _rich('**side**'),
        _rich(r'$x^2$'),
        _rich(kPrefsThinking),
      ]) {
        expect(f, findsNothing);
      }
      expect(_rich(kPrefsCode).hitTestable(), findsOneWidget);
      expect(find.text(today), findsOneWidget);

      await apply(
        const UiDisplayPrefs(
          renderUserMarkdown: false,
          renderMathFormulas: false,
          autoCollapseCodeBlocks: true,
          autoCollapseThinking: false,
          showChatListDates: false,
        ),
      );
      for (final f in [
        _rich('What is **side** squared?'),
        _rich(r'$x^2$'),
        _rich(kPrefsThinking),
      ]) {
        expect(f, findsOneWidget);
      }
      expect(_rich(kPrefsCode).hitTestable(), findsNothing);
      expect(find.text(today), findsNothing);

      await apply(const UiDisplayPrefs(), lc: 'ar');
      final spk = s.controller.activeAssistant!.name;
      TextBox box(String part) =>
          findRichHeaderBox(t, spk, kTestChatModel, part);
      expect(box(kTestChatModel).right, lessThan(box(spk).left));
      expect(box('OpenAI').right, lessThan(box(kTestChatModel).left));

      final mouse = await createHoverMouse(t);
      await apply(
        const UiDisplayPrefs(confirmBeforeDeletingChat: true),
        lc: 'en',
      );
      await hoverAndClickThreadDelete(t, mouse, s, 'Squares');
      expect(find.text('Squares'), findsWidgets);
      final cDel = iconButtonByLabel(s.t(L10nKey.threadConfirmDelete));
      expect(cDel, findsOneWidget);
      final s2 = await pumpRichPrefsChat(
        t,
        const UiDisplayPrefs(),
        previous: s,
      );
      await hoverAndClickThreadDelete(t, mouse, s2, 'Squares');
      expect(cDel, findsNothing);
      await s2.dispose();

      final f = await pumpFilesChat(
        t,
        const UiDisplayPrefs(),
        layout: ShellLayout.desktop,
        locale: 'en',
      );
      for (final (lo, lc) in const [
        (ShellLayout.desktop, 'en'),
        (ShellLayout.phone, 'ar'),
      ]) {
        t.view.physicalSize = lo.size;
        f.l10n.setLocale(lc);
        await f.controller.saveUiPrefs(const UiDisplayPrefs(), quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        final you = f.t(L10nKey.shellRoleUser);
        expect(_inFeed(_rich(you)), findsWidgets);
        expect(_inFeed(find.textContaining('notes.pdf')), findsOneWidget);
        await f.controller.saveUiPrefs(
          const UiDisplayPrefs(showUserName: false, showSentFiles: false),
          quiet: true,
        );
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(_inFeed(_rich(you)), findsNothing);
        expect(_inFeed(find.textContaining('notes.pdf')), findsNothing);
        expect(_inFeed(find.textContaining('summary.pdf')), findsOneWidget);
        expect(_inFeed(find.text('Sum this up')), findsOneWidget);
      }
      await f.dispose();
    },
  );

  testWidgets(
    'shortcut conflict, avatar, 9 presets, phone RTL/200%, and delete-all storage action',
    (t) async {
      final avatar = createTempAvatarPng();
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        final delAll = f(L10nKey.settingsStorageDeleteAllChats);
        expect(delAll, findsNothing);
        await c.setProfileAvatarPath(avatar.path);
        await c.submitPassage('Hello with avatar');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(
          find.byWidgetPredicate((w) => w is Image && w.image is ResizeImage),
          findsAtLeastNWidgets(2),
        );
        expect(c.uiPrefs.showUserTimestamp, isFalse);

        await openSettingsTab(t, c, SettingsTab.appearance);
        await tapScrolled(
          t,
          find.bySemanticsLabel(s.t(L10nKey.shortcutSidebar)),
        );
        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
        ], LogicalKeyboardKey.keyK);
        expect(c.shortcutFor('sidebar'), 'Ctrl+B');
        final taken = s.t(L10nKey.shortcutsTaken, {
          'action': s.t(L10nKey.shortcutPalette),
        });
        expect(find.text(taken), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.f6);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.shortcutFor('sidebar'), 'F6');

        final night = f(L10nKey.settingsAppearancePresetNightBlue);
        await scrollSettingsTo(t, night);
        for (final k in kAllAppearancePresetKeys) {
          expect(f(k), findsOneWidget);
        }
        await tapSettled(t, night);
        expect(
          (c.settings.theme, c.settings.accentPreset, c.isDark),
          ('night_blue', 'preset', true),
        );
        await tapScrolled(t, f(L10nKey.settingsAppearanceMoreOptions));
        await tapScrolled(
          t,
          switchByLabel(s.t(L10nKey.settingsPrefsShowTimestamps)),
        );
        expect(c.uiPrefs.showUserTimestamp, isTrue);

        t.view.physicalSize = const Size(390, 844);
        t.platformDispatcher.textScaleFactorTestValue = 2.0;
        s.l10n.setLocale('ar');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(t.takeException(), isNull);
        s.l10n.setLocale('en');
        t.platformDispatcher.textScaleFactorTestValue = 1.0;
        t.view.physicalSize = const Size(1280, 820);
        await openSettingsTab(t, c, SettingsTab.updates);
        await scrollSettingsTo(t, delAll);
        expect(delAll, findsOneWidget);
      });
    },
  );

  testWidgets(
    'ActivityRowTap and StudioGoalSection expose expanded instead of toggled',
    (tester) async {
      await _withSemantics(tester, () async {
        var open = false;
        await pumpFresh(
          tester,
          StatefulBuilder(
            builder: (_, setState) => Column(
              children: [
                ActivityRowTap(
                  semanticsLabel: 'Tool step',
                  expanded: open,
                  onPressed: () => setState(() => open = !open),
                  child: const Text('Tool step'),
                ),
                StudioGoalSection(
                  goal: const EngineThreadGoal(
                    objective: 'Ship semantics',
                    verification: 'flutter test',
                    completed: false,
                  ),
                  onClear: () async {},
                ),
              ],
            ),
          ),
        );

        final tapFinder = find.byType(ActivityRowTap);
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isToggled,
          Tristate.none,
        );
        await tester.tap(tapFinder);
        await tester.pumpAndSettle();
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        final goalFinder = find.descendant(
          of: find.byType(StudioGoalSection),
          matching: find.byType(BistreInteractive),
        );
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isToggled,
          Tristate.none,
        );
        await tester.tap(goalFinder);
        await tester.pumpAndSettle();
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
      });
    },
  );

  testWidgets(
    'Code fold, DiagnosticLogCard, and BistreColorPickerButton expose expanded state',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          final l10n = await pumpFresh(
            tester,
            Column(
              children: [
                FencedCodeCard(
                  language: 'dart',
                  code: 'void main() {}\n',
                  onCopy: () {},
                ),
                DiagnosticLogCard(controller: shell.controller),
                BistreColorPickerButton(
                  color: const Color(0xFF8B5014),
                  semanticsLabel: 'Accent swatch',
                  onChanged: (_) {},
                ),
              ],
            ),
          );

          final foldBtn = iconButtonByLabel(l10n.t(L10nKey.chatCodeFold));
          expect(
            _buttonDataOf(tester, foldBtn).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          await tester.tap(foldBtn);
          await tester.pumpAndSettle();
          final unfoldBtn = iconButtonByLabel(l10n.t(L10nKey.chatCodeUnfold));
          expect(
            _buttonDataOf(tester, unfoldBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final logBtn = find.descendant(
            of: find.byType(DiagnosticLogCard),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is EngravedButton &&
                  w.label == l10n.t(L10nKey.settingsStorageAppLogShow),
            ),
          );
          expect(
            _buttonDataOf(tester, logBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final swatchTrigger = find.descendant(
            of: find.byType(BistreColorPickerButton),
            matching: find.byType(PressableArea),
          );
          expect(
            _buttonDataOf(tester, swatchTrigger).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(swatchTrigger);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, swatchTrigger).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
        });
      });
    },
  );

  testWidgets(
    'SettingsEntityTile, SelectableModelRow, and VerticalFuzzyPicker expose selected semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        await pumpFresh(
          tester,
          Column(
            children: [
              SettingsEntityTile(
                label: 'Primary Provider',
                leading: const SizedBox.square(dimension: 16),
                selected: true,
                onTap: () {},
              ),
              SelectableModelRow(
                model: const EngineProviderModel(
                  id: 'test-chat-model',
                  displayName: 'Test Chat',
                ),
                selected: true,
                onTap: () {},
                onConfigure: () {},
                onHide: () {},
              ),
              SizedBox(
                height: 160,
                child: VerticalFuzzyPicker<String>(
                  items: const <String>['Alpha', 'Beta'],
                  labelOf: (s) => s,
                  searchFieldsOf: (s) => <String>[s],
                  isSelected: (s) => s == 'Alpha',
                  onSelected: (_) {},
                  searchPlaceholder: 'Search',
                ),
              ),
            ],
          ),
        );

        final entityData = _buttonDataOf(
          tester,
          find.descendant(
            of: find.byType(SettingsEntityTile),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(entityData.flagsCollection.isSelected, Tristate.isTrue);

        final modelData = _buttonDataOf(
          tester,
          find.descendant(
            of: find.byType(SelectableModelRow),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(modelData.flagsCollection.isSelected, Tristate.isTrue);

        final alphaTile = find.byWidgetPredicate(
          (w) => w is PressableArea && w.label == 'Alpha',
        );
        final betaTile = find.byWidgetPredicate(
          (w) => w is PressableArea && w.label == 'Beta',
        );
        expect(
          _buttonDataOf(tester, alphaTile).flagsCollection.isSelected,
          Tristate.isTrue,
        );
        expect(
          _buttonDataOf(tester, betaTile).flagsCollection.isSelected,
          Tristate.isFalse,
        );
      });
    },
  );
}
