import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _rich(String x) => find.textContaining(x, findRichText: true);
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _inFeed(Finder f) => _in(find.byType(FolioMessageFeed), f);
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
    'QuillInput enforces non-empty semanticsLabel and renders live-region errorText',
    (t) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      expect(
        () => QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: 'Type here',
          semanticsLabel: '',
          onSubmitted: () {},
        ),
        throwsAssertionError,
      );

      final handle = t.ensureSemantics();
      try {
        await t.pumpWidget(
          motionHost(
            QuillInput(
              controller: ctrl,
              focusNode: focus,
              placeholder: 'Enter key',
              semanticsLabel: 'API key',
              errorText: 'Invalid key format',
              onSubmitted: () {},
            ),
          ),
        );

        final input = _quillWithLabel('API key');
        expect(input, findsOneWidget);
        final box = t.widget<DecoratedBox>(
          _in(input, find.byType(DecoratedBox)).first,
        );
        expect(
          (box.decoration as BoxDecoration).border?.top.color,
          equals(BistreThemeData.warmSepia.statusErr),
        );
        final errText = find.text('Invalid key format');
        expect(errText, findsOneWidget);
        expect(_hasLiveRegion(errText), isTrue);
        expect(find.bySemanticsLabel('API key'), findsOneWidget);
      } finally {
        handle.dispose();
      }
    },
  );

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
        expect(
          _quillWithLabel(s.t(L10nKey.settingsProfileName)),
          findsOneWidget,
        );

        final hexInput = _quillWithLabel(
          s.t(L10nKey.settingsAppearanceCustomAccentHex),
        );
        final hexErr = s.t(L10nKey.settingsAppearanceInvalidHexColor);
        await scrollSettingsTo(t, hexInput);
        final editable = _in(hexInput, find.byType(EditableText));
        await t.enterText(editable, 'bad-hex');
        await t.pump();
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsBudgetApplyAmount),
          ),
        );
        expect(t.widget<QuillInput>(hexInput).hasError, isTrue);
        expect(_hasLiveRegion(find.text(hexErr)), isTrue);

        await t.enterText(editable, '#8B5014');
        await t.pump();
        expect(t.widget<QuillInput>(hexInput).hasError, isFalse);
        expect(find.text(hexErr), findsNothing);
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsBudgetApplyAmount),
          ),
        );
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
}
