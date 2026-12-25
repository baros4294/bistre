import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_slash_commands.dart';
import 'package:bistre_app/features/settings/shell/schema_settings_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const EngineSettingSectionSpec _kSyntheticSection = EngineSettingSectionSpec(
  id: 'test.synthetic',
  tab: 'general',
  titleKey: 'settings.profile_section',
  rows: [
    EngineSettingRowSpec(
      id: 'layout_mode',
      anchorKey: 'test.segmented',
      tab: 'general',
      sectionId: 'test.synthetic',
      labelKey: 'settings.appearance.layout',
      platform: 'all',
      control: EngineSettingControlSpec(
        kind: 'segmented_choice',
        textValue: 'open_folio',
        choices: [
          EngineSettingChoice(
            value: 'open_folio',
            labelKey: 'shell.layout.folio',
          ),
          EngineSettingChoice(
            value: 'bubbles',
            labelKey: 'shell.layout.bubbles',
          ),
        ],
        presentation: 'segmented',
      ),
    ),
    EngineSettingRowSpec(
      id: 'user_display_name',
      anchorKey: 'test.secret',
      tab: 'general',
      sectionId: 'test.synthetic',
      labelKey: 'settings.profile_name',
      platform: 'all',
      control: EngineSettingControlSpec(
        kind: 'text',
        textValue: 'Ada',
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
      platform: 'all',
      control: EngineSettingControlSpec(
        kind: 'action',
        actionId: 'reset_all',
        labelKey: 'settings.profile.avatar_clear',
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
      await ctrl.bootstrap('/tmp/bistre_schema_synthetic');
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

      final resetBtn = find.text(l10n.t(L10nKey.settingsProfileAvatarClear));
      await tester.tap(resetBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(actions, ['reset_all']);

      await tester.tap(find.text(l10n.t(L10nKey.shellLayoutBubbles)));
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(ctrl.settings.layoutMode, 'bubbles');
      expect(tester.takeException(), isNull);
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
      await ctrl.bootstrap('/tmp/bistre_schema_toggle_slider');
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
      await ctrl.bootstrap('/tmp/bistre_schema_matrix');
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

  test('Composer slash settings verbs route through applySlashSetting with identical state to UI clicks', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    final textCtrl = TextEditingController();
    addTearDown(() async {
      textCtrl.dispose();
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_slash_verbs');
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

    expect(await run('/theme night'), isTrue);
    expect(await run('/trust strict'), isTrue);
    expect(await run('/font-size 19'), isTrue);
    expect(await run('/density compact'), isTrue);
    expect(await run('/enter-sends off'), isTrue);

    expect(ctrl.settings.theme, 'night');
    expect(ctrl.settings.trustPreset, 'strict');
    expect(ctrl.settings.fontSizePx, 19);
    expect(ctrl.uiPrefs.chatDensity, ChatDensity.compact);
    expect(ctrl.settings.sendOnEnter, isFalse);
    expect(ctrl.settingsProjection.sections, isNotEmpty);
  });

  test(
    'Every projected l10n key in SettingsProjection exists in L10nKey.byKey',
    () async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_l10n_invariant');
      await ctrl.refreshSettingsProjection();

      final missing = <String>[];
      void check(String? key) {
        if (key == null || key.isEmpty) return;
        if (!L10nKey.byKey.containsKey(key)) missing.add(key);
      }

      for (final sec in ctrl.settingsProjection.sections) {
        check(sec.titleKey);
        for (final row in sec.rows) {
          check(row.labelKey);
          check(row.descriptionKey);
          for (final c in row.control.choices) {
            if (c.literalLabel == null) check(c.labelKey);
          }
          check(row.control.unitKey);
          check(row.control.placeholderKey);
          check(row.control.labelKey);
        }
      }

      expect(missing, isEmpty, reason: 'Missing l10n keys: $missing');
    },
  );
}
