import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_slash_commands.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const EngineSettingSectionSpec _kSyntheticSection = EngineSettingSectionSpec(
  id: 'test.synthetic',
  tab: 'general',
  titleKey: 'settings.profile_section',
  rows: [
    EngineSettingRowSpec(
      id: 'code_wrap_mode',
      anchorKey: 'test.segmented',
      tab: 'general',
      sectionId: 'test.synthetic',
      labelKey: 'settings.appearance.code_wrap',
      platform: EngineSettingPlatform.all,
      control: EngineChoiceControlSpec(
        value: 'auto',
        choices: [
          EngineSettingChoice(
            value: 'auto',
            labelKey: 'settings.appearance.code_wrap_auto',
          ),
          EngineSettingChoice(
            value: 'on',
            labelKey: 'settings.appearance.code_wrap_on',
          ),
        ],
        presentation: EngineChoicePresentation.segmented,
      ),
    ),
    EngineSettingRowSpec(
      id: 'user_display_name',
      anchorKey: 'test.secret',
      tab: 'general',
      sectionId: 'test.synthetic',
      labelKey: 'settings.profile_name',
      platform: EngineSettingPlatform.all,
      control: EngineTextControlSpec(
        value: 'Ada',
        placeholderKey: 'settings.profile_name',
        secret: true,
        technicalLtr: true,
      ),
    ),
    EngineSettingRowSpec(
      id: 'reset_user_settings',
      anchorKey: 'test.action',
      tab: 'general',
      sectionId: 'test.synthetic',
      labelKey: 'settings.profile_section',
      platform: EngineSettingPlatform.all,
      control: EngineActionControlSpec(
        actionId: 'reset_all',
        labelKey: 'settings.storage.reset_settings_action',
        destructive: true,
      ),
    ),
  ],
);

void main() {
  testWidgets(
    'SchemaSettingsSheet renders and mutates SegmentedChoice, Secret, and Action controls',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_schema_synthetic');
      await tester.pumpAndSettle();
      await ctrl.refreshSettingsProjection();

      final actions = <String>[];
      ctrl.prefs.settingsProjection = EngineSettingsProjection(
        sections: [...ctrl.settingsProjection.sections, _kSyntheticSection],
      );

      final l10n = await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['test.synthetic'],
            onAction: actions.add,
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final resetBtn = find.text(
        l10n.t(L10nKey.settingsStorageResetSettingsAction),
      );
      await tester.tap(resetBtn);
      await tester.pump();
      expect(actions, isEmpty);
      final confirmBtn = find.text(
        l10n.t(L10nKey.settingsStorageResetSettingsConfirm),
      );
      expect(confirmBtn, findsOneWidget);
      await tester.tap(confirmBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(actions, ['reset_all']);

      await tester.tap(find.text(l10n.t(L10nKey.settingsAppearanceCodeWrapOn)));
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(ctrl.settings.codeWrapMode, 'on');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SchemaSettingsSheet guards destructive actions even when onAction is null',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_schema_destructive_null',
      );
      await ctrl.refreshSettingsProjection();

      final l10n = await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['data.storage'],
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final before = gw.callsTo('applySettingMutation').length;
      await tester.tap(
        find.text(l10n.t(L10nKey.settingsStorageResetSettingsAction)),
      );
      await tester.pump();
      expect(gw.callsTo('applySettingMutation'), hasLength(before));

      await tester.tap(
        find.text(l10n.t(L10nKey.settingsStorageResetSettingsConfirm)),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(gw.callsTo('applySettingMutation'), hasLength(before + 1));
    },
  );

  testWidgets(
    'Theme dropdown selects deep_sepia and pure_black without falling back to System',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_schema_theme_presets',
      );

      for (final (id, key) in const [
        ('deep_sepia', L10nKey.settingsAppearancePresetDeepSepia),
        ('pure_black', L10nKey.settingsAppearancePresetPureBlack),
      ]) {
        await ctrl.applySettingMutation(
          EngineSettingMutation.textValue('theme', id),
        );
        final l10n = await pumpFresh(
          tester,
          SingleChildScrollView(
            child: SchemaSettingsSheet(
              controller: ctrl,
              sectionIds: const ['appearance.theme'],
              excludeRowIds: const {'accent_preset', 'custom_accent_hex'},
            ),
          ),
          size: const Size(1280, 960),
          settle: true,
        );
        final dd = find.byKey(const ValueKey('appearance_theme_dropdown'));
        expect(
          find.descendant(of: dd, matching: find.text(l10n.t(key))),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dd,
            matching: find.text(l10n.t(L10nKey.shellThemeSystem)),
          ),
          findsNothing,
        );
      }
    },
  );

  test('SettingsController refreshes settingsProjection after patch, import, and reset', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_projection_sync');
    await ctrl.refreshSettingsProjection();

    String themeVal() =>
        (ctrl.settingsProjection
                    .sectionById('appearance.theme')!
                    .rows
                    .firstWhere((r) => r.id == 'theme')
                    .control
                as EngineChoiceControlSpec)
            .value;

    await ctrl.applySettingMutation(
      const EngineSettingMutation.textValue('theme', 'deep_sepia'),
    );
    expect(themeVal(), 'deep_sepia');

    gw.on<EngineSettings>(
      'importSettingsJson',
      (_) => gw.settings = gw.settings.copyWith(theme: 'pure_black'),
    );
    expect(await ctrl.importSettingsJson('{}'), isTrue);
    expect(themeVal(), 'pure_black');

    gw.on<EngineSettings>(
      'resetUserSettings',
      (_) => gw.settings = const EngineSettings(),
    );
    expect(await ctrl.resetUserSettings(), isTrue);
    expect(themeVal(), 'system');
  });

  testWidgets(
    'Every rendered settings tab has unique anchorKeys with no duplicate budget, sleep, or reset rows',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        void expectUniqueAnchors(String label) {
          final anchors = tester
              .widgetList<BistreSettingAnchor>(find.byType(BistreSettingAnchor))
              .map((a) => a.anchorKey)
              .toList();
          final seen = <String>{};
          final dupes = <String>[
            for (final a in anchors)
              if (!seen.add(a)) a,
          ];
          expect(dupes, isEmpty, reason: 'Duplicate anchors on $label: $dupes');
        }

        for (final (tab, sec, label) in const <(SettingsTab, String?, String)>[
          (SettingsTab.general, null, 'general'),
          (SettingsTab.general, 'shortcuts', 'general.shortcuts'),
          (SettingsTab.appearance, null, 'appearance'),
          (SettingsTab.appearance, 'custom_surfaces', 'appearance.surfaces'),
          (SettingsTab.providers, null, 'providers'),
          (SettingsTab.defaultModels, null, 'default_models'),
          (SettingsTab.trust, null, 'trust'),
          (SettingsTab.agent, 'workspace', 'agent.workspace'),
          (SettingsTab.agent, 'mcp', 'agent.mcp'),
          (SettingsTab.data, 'updates', 'data.updates'),
          (SettingsTab.data, 'storage', 'data.storage'),
        ]) {
          await openSettingsTab(tester, ctrl, tab, sectionKey: sec);
          expectUniqueAnchors(label);
          if (label == 'data.updates') {
            expect(
              find.text(s.t(L10nKey.settingsStorageResetSettingsAction)),
              findsNothing,
            );
          }
          if (label == 'agent.workspace') {
            expect(
              find.text(s.t(L10nKey.settingsSleepKeepAwake)),
              findsNothing,
            );
          }
        }
      });
    },
  );

  testWidgets(
    'SchemaSettingsSheet renders and mutates Toggle and Slider controls',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_schema_toggle_slider',
      );
      await ctrl.refreshSettingsProjection();

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['general.behavior', 'appearance.typography'],
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final toggleRow = find.byKey(
        const ValueKey<String>('setting_row_send_on_enter'),
      );
      await tester.ensureVisible(toggleRow);
      await tester.tap(
        find.descendant(of: toggleRow, matching: find.byType(BistreSwitch)),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(ctrl.settings.sendOnEnter, isFalse);

      final fontRow = find.byKey(
        const ValueKey<String>('setting_row_font_size_px'),
      );
      final fontField = find.descendant(
        of: fontRow,
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(fontField);
      await tester.enterText(fontField, '19');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(ctrl.settings.fontSizePx, 19);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SchemaSettingsSheet fits desktop, phone 320px/390px, 200% text scale, RTL, and dark sepia without overflow',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_schema_matrix');
      await ctrl.refreshSettingsProjection();

      final matrix = <(Size, double, String, bool)>[
        (const Size(1280, 820), 1.0, 'en', false),
        (const Size(390, 844), 1.0, 'en', true),
        (const Size(320, 720), 2.0, 'ar', false),
        (const Size(390, 844), 2.0, 'ar', true),
      ];

      for (final (size, scale, locale, dark) in matrix) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: SchemaSettingsSheet(
              controller: ctrl,
              sectionIds: const [
                'general.profile',
                'general.language',
                'appearance.typography',
                'appearance.layout',
                'trust.preset',
              ],
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          theme: dark ? BistreThemeData.warmDark : BistreThemeData.warmSepia,
          settle: true,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  test('Composer slash commands ignore settings verbs and keep settings projection intact', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    final textCtrl = TextEditingController();
    addTearDown(() async {
      textCtrl.dispose();
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_slash_verbs');
    final l10n = BistreLocalizationController(
      catalogs: const <String, BistreLocaleCatalog>{},
    );
    addTearDown(l10n.dispose);

    Future<bool> run(String cmd) => runComposerArgumentCommand(
      text: cmd,
      ctrl: ctrl,
      textController: textCtrl,
      l10n: l10n,
      clearSentText: (_) => textCtrl.clear(),
      isMounted: () => true,
    );

    expect(await run('/theme night'), isFalse);
    expect(await run('/trust strict'), isFalse);
    expect(await run('/font-size 19'), isFalse);
    expect(await run('/density compact'), isFalse);
    expect(await run('/enter-sends off'), isFalse);
    await ctrl.refreshSettingsProjection();
    expect(ctrl.settingsProjection.sections, isNotEmpty);
  });

  test('Every projected l10n key in SettingsProjection exists in L10nKey.tryFromKey', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_l10n_invariant');
    await ctrl.refreshSettingsProjection();

    final missing = <String>[];
    void check(String? key) {
      if (key == null || key.isEmpty) return;
      if (L10nKey.tryFromKey(key) == null) missing.add(key);
    }

    for (final sec in ctrl.settingsProjection.sections) {
      check(sec.titleKey);
      for (final row in sec.rows) {
        check(row.labelKey);
        check(row.descriptionKey);
        switch (row.control) {
          case EngineToggleControlSpec():
            break;
          case final EngineChoiceControlSpec c:
            for (final opt in c.choices) {
              if (opt.literalLabel == null) check(opt.labelKey);
            }
          case final EngineSliderControlSpec c:
            check(c.unitKey);
          case final EngineTextControlSpec c:
            check(c.placeholderKey);
          case final EngineActionControlSpec c:
            check(c.labelKey);
        }
      }
    }

    expect(missing, isEmpty, reason: 'Missing l10n keys: $missing');
  });

  test('settingsProjection refreshes centrally after applySettingMutation, importSettingsJson, and resetSettingsToDefaults', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_proj_refresh');
    await ctrl.refreshSettingsProjection();

    EngineSettingRowSpec? findRow(String id) {
      for (final sec in ctrl.settingsProjection.sections) {
        for (final row in sec.rows) {
          if (row.id == id) return row;
        }
      }
      return null;
    }

    await ctrl.applySettingMutation(
      const EngineSettingMutation.textValue('theme', 'deep_sepia'),
    );
    await ctrl.applySettingMutation(
      const EngineSettingMutation.intValue(
        'wallet_daily_ceiling_micros',
        5000000,
      ),
    );
    expect(
      (findRow('theme')?.control as EngineChoiceControlSpec?)?.value,
      'deep_sepia',
    );
    expect(
      (findRow('wallet_unlimited')?.control as EngineToggleControlSpec?)?.value,
      isFalse,
    );

    gw.on<EngineSettings>(
      'importSettingsJson',
      (_) => gw.settings = gw.settings.copyWith(
        theme: 'pure_black',
        fontSizePx: 20,
      ),
    );
    final ok = await ctrl.importSettingsJson(
      '{"theme":"pure_black","font_size_px":20}',
    );
    expect(ok, isTrue);
    expect(
      (findRow('theme')?.control as EngineChoiceControlSpec?)?.value,
      'pure_black',
    );
    expect(
      (findRow('font_size_px')?.control as EngineSliderControlSpec?)?.value,
      20,
    );

    await ctrl.resetUserSettings();
    expect(
      (findRow('theme')?.control as EngineChoiceControlSpec?)?.value,
      ctrl.settings.theme,
    );
    expect(
      (findRow('wallet_unlimited')?.control as EngineToggleControlSpec?)?.value,
      ctrl.settings.isWalletUnlimited,
    );
  });

  testWidgets(
    'Appearance theme dropdown exposes all 5 themes including deep_sepia and pure_black',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_theme_choices');
      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('theme', 'deep_sepia'),
      );

      final themeRow = ctrl.settingsProjection
          .sectionById('appearance.theme')!
          .rows
          .firstWhere((r) => r.id == 'theme');
      expect(
        (themeRow.control as EngineChoiceControlSpec).choices
            .map((c) => c.value)
            .toList(),
        const ['system', 'day', 'deep_sepia', 'night', 'pure_black'],
      );

      final l10n = await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['appearance.theme'],
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(
        find.text(l10n.t(L10nKey.settingsAppearancePresetDeepSepia)),
        findsOneWidget,
      );

      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('theme', 'pure_black'),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.t(L10nKey.settingsAppearancePresetPureBlack)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SchemaEditableRow reverts rejected edits to the last synced value',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_editable_revert');
      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('custom_accent_hex', '#A83625'),
        quiet: true,
      );

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['appearance.theme'],
            excludeRowIds: const {'theme', 'accent_preset'},
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final field = find.byType(EditableText).first;
      expect(tester.widget<EditableText>(field).controller.text, '#A83625');

      await tester.enterText(field, 'zzzzzz');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(tester.widget<EditableText>(field).controller.text, '#A83625');
      expect(ctrl.settings.customAccentHex, '#A83625');

      await tester.enterText(field, '#112233');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(tester.widget<EditableText>(field).controller.text, '#112233');
      expect(ctrl.settings.customAccentHex, '#112233');
    },
  );

  test('Rapid multi-tab settings mutations persist accent presets and OTA slugs without overwriting', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_rapid_mutations');

    final results = await Future.wait<bool>([
      ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('accent_preset', 'pine'),
        quiet: true,
      ),
      ctrl.applySettingMutation(
        const EngineSettingMutation.textValue(
          'ota_feed_url',
          'baros4294/bistre',
        ),
        quiet: true,
      ),
      ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('accent_preset', 'cobalt'),
        quiet: true,
      ),
    ]);

    expect(results, const [true, true, true]);
    expect(ctrl.settings.accentPreset, 'cobalt');
    expect(ctrl.settings.otaFeedUrl, 'baros4294/bistre');
    expect(gw.settings.accentPreset, 'cobalt');
    expect(gw.settings.otaFeedUrl, 'baros4294/bistre');
  });

  test('Interleaved settings and ui_prefs mutations preserve all edits even if a trailing mutation fails', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap(
      '/tmp/bistre_interleaved_mutations',
    );

    gw.gate('applySettingMutation');
    final f1 = ctrl.applySettingMutation(
      const EngineSettingMutation.intValue('font_size_px', 18),
      quiet: true,
    );
    final f2 = ctrl.applySettingMutation(
      const EngineSettingMutation.textValue('chat_density', 'compact'),
      quiet: true,
    );
    final f3 = ctrl.applySettingMutation(
      const EngineSettingMutation.boolValue('sidebar_open', false),
      quiet: true,
    );
    final f4 = ctrl.applySettingMutation(
      const EngineSettingMutation.textValue(
        'code_syntax_theme_dark',
        'slate_dark',
      ),
      quiet: true,
    );
    final f5 = ctrl.applySettingMutation(
      const EngineSettingMutation.intValue('font_size_px', 999),
      quiet: true,
    );
    gw.release('applySettingMutation');

    final results = await Future.wait<bool>([f1, f2, f3, f4, f5]);
    expect(results, const [true, true, true, true, false]);
    expect(ctrl.settings.fontSizePx, 18);
    expect(ctrl.settings.sidebarOpen, isFalse);
    expect(ctrl.uiPrefs.chatDensity, ChatDensity.compact);
    expect(ctrl.uiPrefs.codeSyntaxThemeDark, 'slate_dark');
    expect(gw.callsTo('saveSettings'), isEmpty);
  });

  testWidgets(
    'Color picker drags preview live without SQLite writes until onChangeEnd',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_color_drag');
      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('accent_preset', 'custom'),
        quiet: true,
      );

      await pumpFresh(
        tester,
        AppearanceSettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      final beforeAccent = gw.callsTo('applySettingMutation').length;
      final accentPicker = tester.widget<BistreColorPickerButton>(
        find.byKey(const ValueKey('appearance_accent_picker_toggle')),
      );
      accentPicker.onChanged('#112233');
      accentPicker.onChanged('#223344');
      await tester.pump();
      expect(ctrl.settings.customAccentHex, '#223344');
      expect(gw.callsTo('applySettingMutation').length, beforeAccent);

      accentPicker.onChangeEnd!('#445566');
      await tester.pumpAndSettle();
      expect(gw.callsTo('applySettingMutation').length, beforeAccent + 1);
      expect(gw.settings.customAccentHex, '#445566');

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: AppearanceThemeCustomizer(controller: ctrl),
        ),
        size: const Size(1280, 960),
        settle: true,
      );
      final beforeSurface = gw.callsTo('applySettingMutation').length;
      final surfacePicker = tester
          .widgetList<BistreColorPickerButton>(
            find.byType(BistreColorPickerButton),
          )
          .first;
      surfacePicker.onChanged('#AABBCC');
      surfacePicker.onChanged('#BBCCDD');
      await tester.pump();
      expect(ctrl.uiPrefs.customTheme.bgCanvas, '#BBCCDD');
      expect(gw.callsTo('applySettingMutation').length, beforeSurface);

      surfacePicker.onChangeEnd!('#DDEEFF');
      await tester.pumpAndSettle();
      expect(gw.callsTo('applySettingMutation').length, beforeSurface + 1);
      expect(ctrl.uiPrefs.customTheme.bgCanvas, '#DDEEFF');
      expect(gw.callsTo('saveSettings'), isEmpty);
    },
  );

  test('rehydrateAfterDatabaseRestore refreshes projection, extended prefs, storage files, and empty/populated threads', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final oldThread = gw.seedThread(title: 'Pre-restore chat');
    gw.seedNode(threadId: oldThread.id, role: 'user', content: 'Old message');
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_restore_rehydrate');
    expect(ctrl.activeThread?.id, oldThread.id);
    expect(ctrl.nodes, isNotEmpty);

    // Simulate restoring an empty DB with different settings, uiPrefs, extended KV, and storage files.
    gw.settings = const EngineSettings(theme: 'pure_black', fontSizePx: 18);
    gw.kvMeta[kUiPrefsKvKey] = jsonEncode(
      const UiDisplayPrefs(chatDensity: ChatDensity.compact).toWireMap(),
    );
    gw.kvMeta[kHistoryLimitKvKey] = '50';
    gw.on<List<EngineStorageFileEntry>>(
      'listStorageFiles',
      (_) => const [
        EngineStorageFileEntry(
          relPath: 'restored.sqlite3',
          sizeBytes: 4096,
          modifiedMs: 1000,
          category: EngineStorageFileCategory.database,
          deletable: false,
        ),
      ],
    );
    gw.threads.clear();
    gw.nodes.clear();

    await ctrl.rehydrateAfterDatabaseRestore();
    expect(ctrl.settings.theme, 'pure_black');
    expect(
      (ctrl.settingsProjection
                  .sectionById('appearance.theme')
                  ?.rows
                  .firstWhere((r) => r.id == 'theme')
                  .control
              as EngineChoiceControlSpec?)
          ?.value,
      'pure_black',
    );
    expect(ctrl.uiPrefs.chatDensity, ChatDensity.compact);
    expect(ctrl.historyMessageLimit, 50);
    expect(ctrl.otaStorageController.storageFiles.map((f) => f.relPath), [
      'restored.sqlite3',
    ]);
    expect(ctrl.activeThread, isNull);
    expect(ctrl.nodes, isEmpty);

    // Simulate restoring a populated DB and verify the first thread activates cleanly.
    final restoredThread = gw.seedThread(title: 'Restored chat');
    gw.seedNode(
      threadId: restoredThread.id,
      role: 'user',
      content: 'Restored note',
    );
    await ctrl.rehydrateAfterDatabaseRestore();
    expect(ctrl.activeThread?.id, restoredThread.id);
    expect(ctrl.nodes.single.content, 'Restored note');
  });

  testWidgets(
    'Auto-compact slider formats settingsDefaultModelsAutoCompactValue with numeric percent',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_auto_compact_label',
      );
      await ctrl.refreshSettingsProjection();

      final l10n = await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['default_models.behavior'],
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      final row = find.byKey(
        const ValueKey<String>('setting_row_auto_compact_at_percent'),
      );
      final slider = tester.widget<BistreSlider>(
        find.descendant(of: row, matching: find.byType(BistreSlider)),
      );
      expect(
        slider.valueLabel,
        l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue, {'percent': 85}),
      );
      expect(slider.valueLabel, '85% full');
      expect(slider.valueLabel, isNot(contains('{percent}')));
      expect(tester.takeException(), isNull);
    },
  );

  test('filterDropdownOptions matches English, native, locale code, diacritics, fuzzy subsequences, and empty state', () {
    const options = <BistreDropdownOption<String>>[
      BistreDropdownOption(
        value: 'en',
        label: 'English',
        badge: 'EN',
        searchTerms: ['English', 'en'],
      ),
      BistreDropdownOption(
        value: 'vi',
        label: 'Tiếng Việt',
        badge: 'VI',
        searchTerms: ['Vietnamese', 'Tiếng Việt', 'vi'],
      ),
      BistreDropdownOption(
        value: 'ar',
        label: 'العربية',
        badge: 'AR',
        searchTerms: ['Arabic', 'العربية', 'ar'],
      ),
    ];

    expect(filterDropdownOptions(options, 'viet').map((o) => o.value), ['vi']);
    expect(filterDropdownOptions(options, 'tieng').map((o) => o.value), ['vi']);
    expect(filterDropdownOptions(options, 'vtnm').map((o) => o.value), ['vi']);
    expect(filterDropdownOptions(options, 'arab').map((o) => o.value), ['ar']);
    expect(filterDropdownOptions(options, 'العربية').map((o) => o.value), [
      'ar',
    ]);
    expect(
      filterDropdownOptions(options, 'en').map((o) => o.value).first,
      'en',
    );
    expect(filterDropdownOptions(options, 'ngl').map((o) => o.value), ['en']);
    expect(filterDropdownOptions(options, 'klingon'), isEmpty);
  });

  testWidgets(
    'general.language renders compact searchable vertical dropdown with fuzzy filtering and keyboard nav',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_compact_locale');
      await ctrl.refreshSettingsProjection();

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['general.language'],
          ),
        ),
        size: const Size(960, 640),
        settle: true,
      );

      expect(find.text('Interface language'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('setting_row_locale')),
          matching: find.byType(BistreSegmentedControl<String>),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('setting_row_clock_format')),
        findsOneWidget,
      );
      final dropdownFinder = find.byKey(
        const ValueKey<String>('general_language_dropdown'),
      );
      expect(dropdownFinder, findsOneWidget);

      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      final searchInput = find.byKey(
        const ValueKey<String>('bistre_dropdown_search_input'),
      );
      expect(searchInput, findsOneWidget);

      await tester.enterText(searchInput, 'viet');
      await tester.pumpAndSettle();
      expect(find.text('Tiếng Việt'), findsOneWidget);
      expect(find.text('العربية'), findsNothing);

      await tester.enterText(searchInput, 'zzz-none');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsOneWidget);

      await tester.enterText(searchInput, 'arab');
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(ctrl.settings.locale, 'ar');

      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(searchInput, findsNothing);
    },
  );

  testWidgets(
    'general.language searchable dropdown stays overflow-free at 320 dp @ 200% and RTL Arabic',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_locale_a11y');
      await ctrl.refreshSettingsProjection();

      for (final locale in const ['en', 'vi', 'ar']) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: SchemaSettingsSheet(
              controller: ctrl,
              sectionIds: const ['general.language'],
            ),
          ),
          size: const Size(320, 720),
          textScale: 2.0,
          locale: locale,
          settle: true,
        );
        final trigger = find.byKey(
          const ValueKey<String>('general_language_dropdown'),
        );
        expect(trigger, findsOneWidget);
        await tester.tap(trigger);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('bistre_dropdown_search_input')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'searchable BistreDropdown scales to 150 options without overflow and selects via fuzzy subsequence',
    (tester) async {
      final options = <BistreDropdownOption<String>>[
        for (var i = 0; i < 150; i++)
          BistreDropdownOption<String>(
            value: 'opt-$i',
            label: i == 137 ? 'Solarized Ember Nocturne' : 'Provider Preset $i',
          ),
      ];
      var selected = 'opt-0';

      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: BistreDropdown<String>(
                key: const ValueKey<String>('unlimited_dropdown'),
                options: options,
                selected: selected,
                searchable: true,
                formField: true,
                expand: true,
                alignStart: true,
                onSelected: (v) => setState(() => selected = v),
              ),
            ),
          ),
        ),
        size: const Size(360, 640),
        settle: true,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('unlimited_dropdown')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final searchInput = find.byKey(
        const ValueKey<String>('bistre_dropdown_search_input'),
      );
      expect(searchInput, findsOneWidget);
      await tester.enterText(searchInput, 'slrznoct');
      await tester.pumpAndSettle();
      expect(find.text('Solarized Ember Nocturne'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 'opt-137');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Slider unit_keys resolve without placeholders across EN, VI, AR and render clean px suffixes',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_slider_units');
      final l10n = loadShellCatalogs();

      for (final locale in const <String>['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        for (final sec in ctrl.settingsProjection.sections) {
          for (final row in sec.rows) {
            if (row.control case EngineSliderControlSpec(
              unitKey: final unitKey?,
            )) {
              final key = L10nKey.tryFromKey(unitKey);
              expect(key, isNotNull);
              final resolved = l10n.t(key!);
              expect(resolved.contains('{') || resolved.contains('}'), isFalse);
            }
          }
        }
      }
      l10n.setLocale('en');

      final sem = tester.ensureSemantics();
      try {
        await pumpFresh(
          tester,
          AppearanceSettingsView(controller: ctrl),
          size: const Size(1280, 960),
          settle: true,
        );
        expect(find.textContaining('{px}'), findsNothing);
        expect(find.text('px'), findsAtLeastNWidgets(2));
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is BistreSlider &&
                (w.valueLabel == '14 px' || w.valueLabel == '760 px'),
          ),
          findsNWidgets(2),
        );
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'Trust daily limit and Appearance accent collapse custom inputs until Custom is selected',
    (tester) async {
      await withShell(tester, (s) async {
        final c = s.controller;
        await openSettingsTab(tester, c, SettingsTab.trust);
        expect(
          find.byKey(const ValueKey('budget_quick_cap_dropdown')),
          findsOneWidget,
        );
        expect(find.text(s.t(L10nKey.settingsBudgetApplyAmount)), findsNothing);
        await tester.tap(
          find.byKey(const ValueKey('budget_quick_cap_dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('bistre_dropdown_menu')),
            matching: find.text(s.t(L10nKey.settingsBudgetCustomAmount)),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(s.t(L10nKey.settingsBudgetApplyAmount)),
          findsOneWidget,
        );

        await openSettingsTab(tester, c, SettingsTab.appearance);
        expect(
          find.byKey(const ValueKey('appearance_accent_dropdown')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('appearance_accent_picker_toggle')),
          findsNothing,
        );
        await c.applySettingMutation(
          const EngineSettingMutation.textValue('accent_preset', 'custom'),
          quiet: true,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('appearance_accent_picker_toggle')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'MCP, Schedules, and Memory open cleanly without inline forms and restore focus on Escape',
    (tester) async {
      await withShell(tester, (s) async {
        final c = s.controller;
        await openSettingsTab(tester, c, SettingsTab.agent, sectionKey: 'mcp');
        expect(find.byKey(const Key('mcp_add_submit_btn')), findsNothing);
        final mcpBtn = find.byKey(const Key('mcp_add_open_btn'));
        await tester.tap(mcpBtn);
        await tester.pumpAndSettle();
        expect(find.byType(BistreModalDialog), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(BistreModalDialog), findsNothing);
        expect(tester.widget<EngravedButton>(mcpBtn).focusNode?.hasFocus, true);

        await openSettingsTab(
          tester,
          c,
          SettingsTab.agent,
          sectionKey: 'schedules',
        );
        expect(find.byType(SharedScheduleList), findsOneWidget);
        expect(find.byKey(const Key('schedule_add_btn')), findsNothing);
        final schBtn = find.byKey(const Key('schedule_add_open_btn'));
        await tester.tap(schBtn);
        await tester.pumpAndSettle();
        expect(find.byType(BistreModalDialog), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(tester.widget<EngravedButton>(schBtn).focusNode?.hasFocus, true);

        await openSettingsTab(
          tester,
          c,
          SettingsTab.agent,
          sectionKey: 'memory',
        );
        expect(find.byType(SharedMemoryList), findsOneWidget);
        expect(find.byKey(const Key('memory_modal_input')), findsNothing);
        final memBtn = find.byKey(const Key('memory_add_open_btn'));
        await tester.tap(memBtn);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byKey(const Key('memory_modal_input')),
            matching: find.byType(EditableText),
          ),
          'Prefer concise commit messages',
        );
        await tester.tap(find.byKey(const Key('memory_add_submit_btn')));
        await tester.pumpAndSettle();
        expect(find.byType(BistreModalDialog), findsNothing);
        expect(s.gateway.callsTo('upsertMemoryEntry'), hasLength(1));
        expect(tester.widget<EngravedButton>(memBtn).focusNode?.hasFocus, true);
      });
    },
  );

  testWidgets(
    'SchemaSettingsSheet renders all 4 EngineChoicePresentation modes exhaustively',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_choice_pres');
      await tester.pumpAndSettle();

      EngineSettingRowSpec choiceRow(
        String id,
        EngineChoicePresentation pres,
      ) => EngineSettingRowSpec(
        id: id,
        anchorKey: 'test.$id',
        tab: 'general',
        sectionId: 'test.presentations',
        labelKey: 'settings.appearance.code_wrap',
        platform: EngineSettingPlatform.all,
        control: EngineChoiceControlSpec(
          value: 'a',
          presentation: pres,
          choices: const [
            EngineSettingChoice(value: 'a', labelKey: '', literalLabel: 'A'),
            EngineSettingChoice(value: 'b', labelKey: '', literalLabel: 'B'),
          ],
        ),
      );

      ctrl.prefs.settingsProjection = EngineSettingsProjection(
        sections: [
          EngineSettingSectionSpec(
            id: 'test.presentations',
            tab: 'general',
            titleKey: 'settings.profile_section',
            rows: [
              choiceRow('p_opt', EngineChoicePresentation.optionList),
              choiceRow('p_seg', EngineChoicePresentation.segmented),
              choiceRow('p_drop', EngineChoicePresentation.dropdown),
              choiceRow(
                'p_search',
                EngineChoicePresentation.searchableDropdown,
              ),
            ],
          ),
        ],
      );

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['test.presentations'],
          ),
        ),
        size: const Size(1280, 960),
        settle: true,
      );

      expect(
        find.byKey(const ValueKey<String>('setting_row_p_opt')),
        findsOneWidget,
      );
      expect(find.byType(BistreSegmentedControl<String>), findsOneWidget);
      expect(
        tester
            .widget<BistreDropdown<String>>(
              find.byKey(const ValueKey('setting_dropdown_p_drop')),
            )
            .searchable,
        isFalse,
      );
      expect(
        tester
            .widget<BistreDropdown<String>>(
              find.byKey(const ValueKey('setting_dropdown_p_search')),
            )
            .searchable,
        isTrue,
      );
    },
  );
}
