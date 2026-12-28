import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/default_model_slot_row.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/shortcut_combo.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/calm_chime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart';
import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _k(String s) => find.byKey(ValueKey<String>(s));

void main() {
  testWidgets(
    'ShortcutsSettingsView renders only in-app shortcuts with no Quick Entry section and UiDisplayPrefs tolerates legacy keys',
    (t) async {
      final legacy = UiDisplayPrefs.fromWireMap(<String, Object?>{
        'systemTrayEnabled': true,
        'quickEntryShortcut': 'Ctrl+Alt+Shift+B',
      });
      expect(legacy.systemTrayEnabled, isTrue);
      expect(legacy.toWireMap().containsKey('quickEntryShortcut'), isFalse);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('memory');
      await pumpFresh(
        t,
        ShortcutsSettingsView(controller: c),
        size: const Size(1280, 960),
        settle: true,
      );

      expect(find.byType(BistreSettingsSection), findsOneWidget);
      final section = t.widget<BistreSettingsSection>(
        find.byType(BistreSettingsSection),
      );
      expect(section.anchorKey, 'appearance.shortcuts');
      expect(find.textContaining('Quick Entry'), findsNothing);
      expect(_k('shortcut_row_palette'), findsOneWidget);
      expect(_k('shortcut_row_escape'), findsOneWidget);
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
    expect(
      (
        ShortcutCombo.record(LogicalKeyboardKey.tab)?.refusal,
        ShortcutCombo.record(LogicalKeyboardKey.tab, shift: true)?.refusal,
        ShortcutActionSpec.defaults
            .firstWhere((s) => s.id == 'toggle_plan_mode')
            .defaultCombo,
      ),
      (
        ShortcutRefusal.needsModifier,
        ShortcutRefusal.needsModifier,
        'Ctrl+Shift+P',
      ),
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

  testWidgets('phone History limit, Shortcuts alignment, and syntax theme', (
    t,
  ) async {
    await withShell(t, layout: ShellLayout.phone, (s) async {
      await openSettingsTab(t, s.controller, SettingsTab.defaultModels);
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
      await openSettingsTab(
        t,
        s.controller,
        SettingsTab.general,
        sectionKey: 'shortcuts',
      );
      await scrollSettingsTo(t, find.byType(ShortcutsSettingsView));
      final edges = <double>[];
      for (final id in const ['palette', 'theme', 'new_chat', 'escape']) {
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
      await openSettingsTab(
        t,
        s.controller,
        SettingsTab.appearance,
        sectionKey: 'appearance',
      );
      await tapScrolled(
        t,
        find.text(s.t(L10nKey.settingsAppearanceCustomizeSurfaces)),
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
        await openSettingsTab(t, c, SettingsTab.defaultModels);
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
        c.openSettingsAt(SettingsTab.general, sectionKey: 'shortcuts');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.pendingSettingsSectionKey, isNull);
        final shortcuts = find.byType(ShortcutsSettingsView);
        expect(shortcuts, findsOneWidget);
        expect(
          t.getRect(shortcuts).top,
          lessThan(ShellLayout.desktop.size.height),
        );

        c.openSettingsAt(SettingsTab.providers, sectionKey: 'providers');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.byType(DefaultModelsSettingsView), findsNothing);

        c.openSettingsAt(
          SettingsTab.defaultModels,
          sectionKey: 'default_models',
        );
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
        await c.applySettingMutation(
          const EngineSettingMutation.textValue(
            'custom_theme_json',
            '{"bgCanvas":"#F4ECE1","autoContrast":true}',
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

        await openSettingsTab(
          t,
          c,
          SettingsTab.general,
          sectionKey: 'shortcuts',
        );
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

  testWidgets(
    'Curated provider presets and Budget/Assistants/DefaultModels settings views',
    (t) async {
      final gw0 = wireShareCodeGateway(seedConnectedOpenAi: false);
      final c0 = FolioController(gateway: gw0, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c0.dispose();
        await gw0.shutdown();
      });
      await c0.lifecycleController.bootstrap('/tmp/bistre_test');
      expect(c0.gateway.providerPresets(), hasLength(5));
      expect(
        c0.gateway.providerPresets().map((p) => p.name),
        containsAll(const [
          'OpenAI',
          'Google Gemini',
          'Anthropic',
          'OpenRouter',
          'Custom',
        ]),
      );
      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: c0),
        size: const Size(1280, 960),
        settle: true,
      );
      await tapSettled(t, find.text(l.t(L10nKey.providerAddButton)));
      final panel = find.byType(ProviderCreatePanel);
      expect(panel, findsOneWidget);
      for (final n in const [
        'OpenAI',
        'Google Gemini',
        'Anthropic',
        'OpenRouter',
        'Custom',
      ]) {
        expect(
          find.descendant(of: panel, matching: find.text(n)),
          findsWidgets,
        );
      }
      expect(
        find.descendant(
          of: panel,
          matching: find.textContaining('Detect local'),
        ),
        findsNothing,
      );

      final gw = GalleryGateway(connected: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('/tmp/bistre_test');
      var l2 = await pumpFresh(
        t,
        BudgetSafetySettingsView(controller: c),
        size: const Size(1280, 960),
        settle: true,
      );
      final dd = find.byKey(
        const ValueKey<String>('safety_tool_access_dropdown'),
      );
      await pickDropdownOption(t, dd, l2.t(L10nKey.settingsTrustParchment));
      expect(c.settings.trustPreset, 'strict');
      await pickDropdownOption(t, dd, l2.t(L10nKey.settingsTrustOffLabel));
      expect(c.settings.trustPreset, 'off');

      l2 = await pumpFresh(
        t,
        DefaultModelsSettingsView(controller: c),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(
        find.text(l2.t(L10nKey.settingsDefaultModelsGlobalHeading)),
        findsOneWidget,
      );
      expect(
        find.text(l2.t(L10nKey.settingsDefaultModelsFollowGlobal)),
        findsNWidgets(3),
      );
    },
  );

  test('only a real o-series model id gets the OpenAI mark', () {
    expect(LabIconCatalog.resolve(modelId: 'o3-test')?.slug, 'openai');
    expect(LabIconCatalog.resolve(modelId: 'openai/o4')?.slug, 'openai');
    expect(LabIconCatalog.resolve(modelId: 'solo1-chat'), isNull);
    expect(LabIconCatalog.resolve(modelId: 'pro3-local'), isNull);
    expect(
      LabIconCatalog.resolve(
        iconSlug: 'server',
        dialect: 'custom_openai',
        providerName: 'Self-hosted Server',
        modelId: 'local-model',
      ),
      isNull,
    );
  });

  testWidgets(
    'ModelPickerField flips upward above keyboard and dismisses via registry',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final textCtrl = TextEditingController();
      final focus = FocusNode();
      String? picked;
      addTearDown(() async {
        textCtrl.dispose();
        focus.dispose();
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('memory');
      await c.fetchModelsForProvider('openai');
      await pumpFresh(
        t,
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: ModelPickerField(
              controller: c,
              providerId: 'openai',
              textController: textCtrl,
              focusNode: focus,
              placeholder: 'Model',
              onSelectedModel: (id) => picked = id,
            ),
          ),
        ),
        size: const Size(390, 640),
        viewInsets: const EdgeInsets.only(bottom: 240),
        settle: true,
      );
      final picker = find.byType(ModelPickerField);
      final popover = find.byKey(
        const ValueKey<String>('model_picker_popover'),
      );
      await tapSettled(t, find.byType(EditableText));
      expect(popover, findsOneWidget);
      expect(AnchoredPopoverRegistry.hasOpen, isTrue);
      expect(
        t.getRect(popover).bottom,
        lessThanOrEqualTo(t.getRect(picker).top + 2),
      );
      expect(AnchoredPopoverRegistry.dismissTop(), isTrue);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      expect(popover, findsNothing);
      expect(AnchoredPopoverRegistry.hasOpen, isFalse);
      expect(focus.hasFocus, isTrue);

      await tapSettled(t, iconButtonByIcon(BistreUiIcon.chevronDown));
      await tapSettled(
        t,
        find.descendant(of: popover, matching: find.text(kTestChatModel)),
      );
      expect((picked, textCtrl.text), (kTestChatModel, kTestChatModel));
      expect(popover, findsNothing);
    },
  );

  testWidgets(
    'Appearance syntax theme dropdown defaults to Match theme preset and updates live preview surface',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await c.applySettingMutation(
          const EngineSettingMutation.textValue('theme', 'night'),
          quiet: true,
        );
        await t.pumpAndSettle();
        await openSettingsTab(t, c, SettingsTab.appearance);
        await tapScrolled(
          t,
          find.text(s.t(L10nKey.settingsAppearanceCustomizeSurfaces)),
        );
        final syntaxDd = _k('prefs_syntax_theme_dropdown');
        await scrollSettingsTo(t, syntaxDd);

        final autoLabel = s.t(L10nKey.settingsPrefsSyntaxThemeAuto);
        expect(
          find.descendant(of: syntaxDd, matching: find.text(autoLabel)),
          findsOneWidget,
        );
        expect(c.uiPrefs.codeSyntaxThemeDark, isEmpty);

        final previewText = find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.textSpan?.toPlainText().contains('pub fn run_wal(') == true,
        );
        Color? previewBg() {
          final boxes = t.widgetList<DecoratedBox>(
            find.ancestor(of: previewText, matching: find.byType(DecoratedBox)),
          );
          for (final b in boxes) {
            final d = b.decoration;
            if (d is BoxDecoration && d.color != null) return d.color;
          }
          return null;
        }

        expect(previewBg(), BistreThemeData.warmDark.codeBg);

        await pickDropdownOption(
          t,
          syntaxDd,
          s.t(L10nKey.settingsPrefsSyntaxThemeSlateDark),
        );
        expect(c.uiPrefs.codeSyntaxThemeDark, 'slate_dark');
        expect(previewBg(), BistreSyntaxPalette.slateDark.background);

        await pickDropdownOption(t, syntaxDd, autoLabel);
        expect(c.uiPrefs.codeSyntaxThemeDark, isEmpty);
        expect(previewBg(), BistreThemeData.warmDark.codeBg);
      });
    },
  );

  testWidgets(
    'shortcut recorder releases nav keys, discloses Esc, and uses live regions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('memory');
      final l = await pumpFresh(
        t,
        Shortcuts(
          shortcuts: WidgetsApp.defaultShortcuts,
          child: Actions(
            actions: WidgetsApp.defaultActions,
            child: FocusTraversalGroup(
              child: ShortcutsSettingsView(controller: c),
            ),
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final hint = l.t(L10nKey.shortcutsRecordHint);
      expect(hint, contains('Esc'));

      Finder liveRegionFor(Finder text) => find.ancestor(
        of: text,
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.liveRegion == true,
        ),
      );

      final paletteRow = _k('shortcut_row_palette');
      final sidebarRow = _k('shortcut_row_sidebar');
      await tapSettled(t, paletteRow);
      expect(liveRegionFor(find.text(hint)), findsOneWidget);

      await tapSettled(t, sidebarRow);
      expect(liveRegionFor(_in(sidebarRow, find.text(hint))), findsOneWidget);

      await sendKeyChord(t, const [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.tab);
      expect(find.text(hint), findsOneWidget);
      await sendKeyChord(t, const [
        LogicalKeyboardKey.altLeft,
      ], LogicalKeyboardKey.arrowLeft);
      expect(find.text(hint), findsOneWidget);

      final captureNode = FocusManager.instance.primaryFocus;
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.text(hint), findsNothing);
      expect(FocusManager.instance.primaryFocus, isNot(captureNode));

      await tapSettled(t, sidebarRow);
      final shiftTabNode = FocusManager.instance.primaryFocus;
      await sendKeyChord(t, const [
        LogicalKeyboardKey.shiftLeft,
      ], LogicalKeyboardKey.tab);
      expect(find.text(hint), findsNothing);
      expect(FocusManager.instance.primaryFocus, isNot(shiftTabNode));

      for (final arrow in const [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
      ]) {
        await tapSettled(t, sidebarRow);
        await t.sendKeyEvent(arrow);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.text(hint), findsNothing);
      }

      await tapSettled(t, sidebarRow);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.text(hint), findsNothing);
    },
  );

  testWidgets(
    'chat-scoped shortcuts stay inactive while SettingsWorkspace is open and resume on close',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        final initialThreads = c.threads.length;
        final initialSidebar = c.sidebarOpen;
        expect(c.activeThreadMode, 'act');

        c.openSettings();
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.settingsOpen, isTrue);

        const chatChords = [
          ([LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.keyN),
          ([LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.keyB),
          ([LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.keyF),
          (
            [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft],
            LogicalKeyboardKey.keyF,
          ),
          (
            [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.altLeft],
            LogicalKeyboardKey.keyG,
          ),
          (
            [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft],
            LogicalKeyboardKey.keyP,
          ),
        ];
        for (final (mods, key) in chatChords) {
          await sendKeyChord(t, mods, key);
        }
        expect(
          (
            c.threads.length,
            c.sidebarOpen,
            c.searchPanelOpen,
            c.threadSearchController.globalSearchOpen,
            c.threadStore.lastJumpedPromptNodeId,
            c.activeThreadMode,
          ),
          (initialThreads, initialSidebar, false, false, null, 'act'),
        );

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.settingsOpen, isFalse);

        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.keyP);
        expect(c.activeThreadMode, 'plan');
      });
    },
  );

  testWidgets(
    'Shift+Tab moves focus backward in SettingsWorkspace, FolioSidebar, and chat header',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;

        Future<void> verifyReverseTraversal(FocusNode first) async {
          first.requestFocus();
          await t.pumpAndSettle();
          expect(first.hasFocus, isTrue);

          await t.sendKeyEvent(LogicalKeyboardKey.tab);
          await t.pumpAndSettle();
          final afterTab = FocusManager.instance.primaryFocus;
          expect(afterTab, isNotNull);
          expect(afterTab, isNot(first));

          await sendKeyChord(t, const [
            LogicalKeyboardKey.shiftLeft,
          ], LogicalKeyboardKey.tab);
          expect(FocusManager.instance.primaryFocus, first);
          expect(c.activeThreadMode, 'act');
        }

        FocusNode firstFocusableIn(Finder scope) {
          final focusable = find.descendant(
            of: scope,
            matching: find.byType(FocusableActionDetector),
          );
          return Focus.of(
            t.element(
              find
                  .descendant(
                    of: focusable.first,
                    matching: find.byType(GestureDetector),
                  )
                  .first,
            ),
          );
        }

        // Chat header toggle button.
        final sidebarBtn = iconButtonByLabel(s.t(L10nKey.sidebarToggle));
        await verifyReverseTraversal(firstFocusableIn(sidebarBtn));

        // FolioSidebar controls.
        await verifyReverseTraversal(
          firstFocusableIn(find.byType(FolioSidebar)),
        );

        // SettingsWorkspace controls.
        c.openSettings();
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        await verifyReverseTraversal(
          firstFocusableIn(find.byType(SettingsWorkspace)),
        );
      });
    },
  );

  testWidgets(
    'ShortcutsSettingsView reset cancels recording before arming, disarms on Esc, and resets on second press',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('memory');
      await c.setShortcutBinding('new_chat', 'Ctrl+Alt+N');

      final l = await pumpFresh(
        t,
        ShortcutsSettingsView(controller: c),
        size: const Size(680, 720),
        settle: true,
      );
      await tapSettled(t, _k('shortcut_row_sidebar'));
      expect(find.text(l.t(L10nKey.shortcutsRecordHint)), findsOneWidget);

      final resetBtn = _k('shortcuts_reset_defaults');
      await t.ensureVisible(resetBtn);
      await t.tap(resetBtn);
      await t.pump();
      expect(find.byType(BistreModalDialog), findsNothing);
      expect(find.text(l.t(L10nKey.shortcutsRecordHint)), findsNothing);
      expect(
        find.text(l.t(L10nKey.settingsStorageResetSettingsConfirm)),
        findsOneWidget,
      );
      expect(c.shortcutFor('new_chat'), 'Ctrl+Alt+N');

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(
        find.text(l.t(L10nKey.settingsStorageResetSettingsConfirm)),
        findsNothing,
      );

      await t.tap(resetBtn);
      await t.pump();
      await t.tap(resetBtn);
      await t.pumpAndSettle();
      expect(c.shortcutFor('new_chat'), isNot('Ctrl+Alt+N'));
    },
  );
}
