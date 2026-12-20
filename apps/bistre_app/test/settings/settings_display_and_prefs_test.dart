import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/providers/default_model_slot_row.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/shortcut_combo.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/calm_chime.dart';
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
Finder _k(String s) => find.byKey(ValueKey<String>(s));

void main() {
  testWidgets(
    'cards hide and header/footer shows model+provider across layouts',
    (t) async {
      final s = await pumpRichPrefsChat(
        t,
        const UiDisplayPrefs(),
        layout: ShellLayout.desktop,
      );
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
    'quick entry registers, validates, conflicts, turns off, and focuses new chat',
    (t) async {
      if (!Platform.isWindows) return;
      var combos = mockQuickEntryHost(t);
      await withShell(t, (s) async {
        s.controller.closeSettings();
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        await openSettingsTab(t, s.controller, SettingsTab.appearance);
        expect(combos.first, kDefaultQuickEntryShortcut);
        await recordQuickEntry(t, s, const [], LogicalKeyboardKey.f5);
        expect(find.text(s.t(L10nKey.shortcutsNeedsModifier)), findsWidgets);
        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
        ], LogicalKeyboardKey.keyK);
        final taken = s.t(L10nKey.shortcutsTaken, {
          'action': s.t(L10nKey.shortcutPalette),
        });
        expect(find.text(taken), findsWidgets);
        expect(combos, [kDefaultQuickEntryShortcut]);
        await recordQuickEntry(t, s, const [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.altLeft,
        ], LogicalKeyboardKey.keyK);
        expect(
          (s.controller.uiPrefs.quickEntryShortcut, combos.last),
          ('Ctrl+Alt+K', 'Ctrl+Alt+K'),
        );
      });

      combos = mockQuickEntryHost(t, registers: false);
      await withShell(t, (s) async {
        s.controller.closeSettings();
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        await openSettingsTab(t, s.controller, SettingsTab.appearance);
        final ref = find.text(s.t(L10nKey.shortcutsQuickEntryRefused));
        await scrollSettingsTo(t, ref);
        expect(ref, findsOneWidget);
        await tapScrolled(
          t,
          find.widgetWithText(EngravedButton, s.t(L10nKey.shortcutsTurnOff)),
        );
        expect(
          (s.controller.uiPrefs.quickEntryShortcut, combos.last),
          ('', ''),
        );
        expect(
          _in(
            find.byType(ShortcutsSettingsView),
            find.text(s.t(L10nKey.shortcutsOff)),
          ),
          findsOneWidget,
        );
        expect(ref, findsNothing);
        mockHostChannel(t, (_) => throw MissingPluginException());
        await s.controller.setQuickEntryShortcut('Ctrl+Alt+K');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(ref, findsNothing);
      });

      mockQuickEntryHost(t);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = gw.seedThread(title: 'Trip', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Where to?');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.appearance);
        await triggerQuickEntryHost(t);
        expect(c.settingsOpen, isFalse);
        expect(c.activeThread?.id, isNot(chat.id));
        expect(c.visibleBranchNodes, isEmpty);
        final ed = _in(find.byType(FolioComposer), find.byType(EditableText));
        expect(t.widget<EditableText>(ed).focusNode.hasFocus, isTrue);
        final n = c.threads.length;
        await triggerQuickEntryHost(t);
        expect(c.threads.length, n);
      });
    },
  );

  test('ShortcutCombo rules and CalmChime 16-bit mono PCM WAV', () {
    final f5 = ShortcutCombo.record(LogicalKeyboardKey.f5)!;
    final d2 = ShortcutCombo.record(LogicalKeyboardKey.digit2, alt: true)!;
    expect(
      (
        f5.combo,
        ShortcutCombo.parse('F5')?.trigger,
        d2.combo,
        ShortcutCombo.parse('Alt+2')?.trigger,
      ),
      ('F5', LogicalKeyboardKey.f5, 'Alt+2', LogicalKeyboardKey.digit2),
    );
    expect(
      ShortcutCombo.record(LogicalKeyboardKey.keyA, shift: true)?.refusal,
      ShortcutRefusal.needsModifier,
    );
    for (final k in const [
      LogicalKeyboardKey.keyC,
      LogicalKeyboardKey.keyV,
      LogicalKeyboardKey.keyZ,
    ]) {
      expect(
        ShortcutCombo.record(k, control: true)?.refusal,
        ShortcutRefusal.editing,
      );
    }
    expect(
      (
        ShortcutCombo.record(LogicalKeyboardKey.keyK, control: true)?.combo,
        ShortcutCombo.record(LogicalKeyboardKey.arrowUp, control: true),
        ShortcutCombo.same('ctrl+shift+f', 'Ctrl+Shift+F'),
      ),
      ('Ctrl+K', null, true),
    );
    final wav = CalmChime.wavBytes();
    const n = (CalmChime.sampleRateHz * CalmChime.durationMs) ~/ 1000;
    final h = ByteData.sublistView(wav, 0, 44);
    expect(
      [0, 8, 12, 36].map((o) => String.fromCharCodes(wav.sublist(o, o + 4))),
      ['RIFF', 'WAVE', 'fmt ', 'data'],
    );
    expect(
      (
        identical(wav, CalmChime.wavBytes()),
        wav.length,
        h.getUint16(20, Endian.little),
        h.getUint16(22, Endian.little),
        h.getUint32(24, Endian.little),
        h.getUint16(34, Endian.little),
      ),
      (true, 44 + n * 2, 1, 1, CalmChime.sampleRateHz, 16),
    );
    final pcm = ByteData.sublistView(wav, 44);
    expect(pcm.getInt16(0, Endian.little), 0);
    expect(
      pcm.getInt16((n - 1) * 2, Endian.little).abs(),
      lessThanOrEqualTo(4),
    );
    var peak = 0;
    for (var i = 0; i < n; i++) {
      final a = pcm.getInt16(i * 2, Endian.little).abs();
      if (a > peak) peak = a;
    }
    expect(
      peak,
      inExclusiveRange((32767 * 0.05).round(), (32767 * 0.35).round()),
    );
  });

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

  testWidgets('phone History limit, Shortcuts alignment, and syntax theme', (
    t,
  ) async {
    await withShell(t, layout: ShellLayout.phone, (s) async {
      await openSettingsTab(t, s.controller, SettingsTab.providers);
      final row = find.byType(HistoryLimitRow);
      await scrollSettingsTo(t, row);
      final dd = _k('history_limit_dropdown');
      expect(dd, findsOneWidget);
      expect(_in(row, find.byType(BistreSegmentedControl<int>)), findsNothing);
      expect(isControlStacked(t, row), isFalse);
      await tapSettled(t, dd);
      await tapSettled(t, find.text('20').last);
      expect(
        (
          s.controller.historyMessageLimit,
          await s.gateway.getKvMeta(kHistoryLimitKvKey),
        ),
        (20, '20'),
      );

      s.controller.closeSettings();
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      await openSettingsTab(t, s.controller, SettingsTab.appearance);
      await scrollSettingsTo(t, find.byType(ShortcutsSettingsView));
      final edges = <double>[];
      for (final id in const ['palette', 'theme', 'layout', 'escape']) {
        final r = _k('shortcut_row_$id');
        await scrollSettingsTo(t, r);
        final rBox = t.getRect(r);
        expect(_in(r, find.byType(DecoratedBox)), findsWidgets);
        final maxR = trailingKeycapRightEdge(t, r, rBox);
        expect(maxR, greaterThan(rBox.left + rBox.width * 0.55));
        edges.add(maxR);
      }
      for (final e in edges) {
        expect((e - edges.first).abs(), lessThan(2.0));
      }
      await tapScrolled(
        t,
        find.text(s.t(L10nKey.settingsAppearanceMoreOptions)),
      );
      final syntaxDd = _k('prefs_syntax_theme_dropdown');
      await scrollSettingsTo(t, syntaxDd);
      await pickDropdownOption(
        t,
        syntaxDd,
        s.t(L10nKey.settingsPrefsSyntaxThemeGithubLight),
      );
      expect(s.controller.uiPrefs.codeSyntaxThemeLight, 'github_light');
      expect(t.takeException(), isNull);
    });
  });

  testWidgets(
    'ThinkingLevelsChecklist renders vertical rows with descriptions and toggles levels',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.providers);
        final list = find.byType(ThinkingLevelsChecklist);
        await scrollSettingsTo(t, list);
        await scrollSettingsTo(t, _k('thinking_level_row_max'));
        double? prevTop;
        for (final (level, _) in kThinkingSliderStops) {
          final row = _k('thinking_level_row_$level');
          expect(row, findsOneWidget);
          final top = t.getRect(row).top;
          if (prevTop != null) expect(top, greaterThan(prevTop));
          prevTop = top;
        }
        expect(
          find.text(s.t(L10nKey.settingsDefaultModelsThinkingDescHigh)),
          findsOneWidget,
        );
        final highSwitch = _in(
          _k('thinking_level_row_high'),
          find.byType(BistreSwitch),
        );
        await tapScrolled(t, highSwitch);
        expect(c.disabledThinkingLevels, contains('high'));
        await tapScrolled(t, highSwitch);
        expect(c.disabledThinkingLevels, isNot(contains('high')));
      });
    },
  );

  testWidgets(
    'openSettingsAt scrolls to shortcuts and default models sections at 200% scale',
    (t) async {
      await withShell(t, scale: 2.0, (s) async {
        final c = s.controller;
        c.openSettingsAt(SettingsTab.appearance, sectionKey: 'shortcuts');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.pendingSettingsSectionKey, isNull);
        final shortcuts = find.byType(ShortcutsSettingsView);
        expect(shortcuts, findsOneWidget);
        expect(
          t.getRect(shortcuts).top,
          lessThan(ShellLayout.desktop.size.height),
        );

        c.openSettingsAt(SettingsTab.providers, sectionKey: 'default_models');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.pendingSettingsSectionKey, isNull);
        final defaults = find.byType(DefaultModelsSettingsView);
        expect(defaults, findsOneWidget);
        expect(
          t.getRect(defaults).top,
          lessThan(ShellLayout.desktop.size.height),
        );
      });
    },
  );

  testWidgets(
    'shortcut conflict announces liveRegion, Esc and blur exit capture, and color reset names token',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await c.saveUiPrefs(
          c.uiPrefs.copyWith(
            customTheme: c.uiPrefs.customTheme.withToken('bgCanvas', '#F4ECE1'),
          ),
          quiet: true,
        );
        await openSettingsTab(t, c, SettingsTab.appearance);
        await tapScrolled(t, _k('appearance_customize_surfaces_toggle'));
        final resetBtn = iconButtonByLabel(
          s.t(L10nKey.settingsAppearanceResetColor, {
            'name': s.t(L10nKey.settingsAppearanceTokenBgCanvas),
          }),
        );
        await scrollSettingsTo(t, resetBtn);
        expect(resetBtn, findsOneWidget);
        await tapSettled(t, resetBtn);
        expect(c.uiPrefs.customTheme.token('bgCanvas'), isNull);

        final row = _k('shortcut_row_sidebar');
        await tapScrolled(t, row);
        expect(find.text(s.t(L10nKey.shortcutsRecordHint)), findsOneWidget);
        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
        ], LogicalKeyboardKey.keyK);
        final taken = s.t(L10nKey.shortcutsTaken, {
          'action': s.t(L10nKey.shortcutPalette),
        });
        final takenText = find.text(taken);
        expect(takenText, findsOneWidget);
        final liveRegion = find.ancestor(
          of: takenText,
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          ),
        );
        expect(liveRegion, findsOneWidget);

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.text(s.t(L10nKey.shortcutsRecordHint)), findsNothing);

        await tapScrolled(t, row);
        expect(find.text(s.t(L10nKey.shortcutsRecordHint)), findsOneWidget);
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.text(s.t(L10nKey.shortcutsRecordHint)), findsNothing);
      });
    },
  );
}
