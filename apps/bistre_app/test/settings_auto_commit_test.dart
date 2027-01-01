import 'dart:convert';

import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/settings/shared/settings_helpers.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

Finder _editableInside(Finder parent) =>
    find.descendant(of: parent, matching: find.byType(EditableText));

Finder _settingsInputByLabel(ShellHarness h, L10nKey key) {
  final label = h.l10n.t(key);
  return find.byWidgetPredicate(
    (w) => w is SettingsInputRow && w.label == label,
  );
}

Future<void> _openProviderAdvanced(WidgetTester tester, ShellHarness h) async {
  h.controller.settingsController.openSettings(SettingsTab.providers);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  await tester.tap(find.text('OpenAI').first);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  final advBtn = find.widgetWithText(EngravedButton, 'Advanced');
  await tester.ensureVisible(advBtn);
  await tester.tap(advBtn);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  expect(find.byType(ProviderAdvancedSubpage), findsOneWidget);
}

void main() {
  testWidgets(
    'ModelPickerField commits on outside tap and skips Escape or IME drafts',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final picker = find.byType(ModelPickerField).first;
      final input = _editableInside(picker);
      await tester.tap(input);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      await tester.enterText(input, 'vendor/custom-global-1');
      await tester.pump();

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h.controller.modelCatalogController.defaultModels.globalModelId,
        'vendor/custom-global-1',
      );
      final savesAfterCommit = gw.callsTo('setKvMeta').length;

      // Escape cancels without saving on subsequent outside tap.
      await tester.tap(input);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      await tester.enterText(input, 'vendor/cancelled-draft');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h.controller.modelCatalogController.defaultModels.globalModelId,
        'vendor/custom-global-1',
      );
      expect(gw.callsTo('setKvMeta').length, savesAfterCommit);

      // IME composing text is not committed on outside tap.
      await tester.tap(input);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final pickerWidget = tester.widget<ModelPickerField>(picker);
      pickerWidget.textController.value = const TextEditingValue(
        text: 'vendor/ime-draft',
        composing: TextRange(start: 0, end: 16),
      );
      await tester.pump();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h.controller.modelCatalogController.defaultModels.globalModelId,
        'vendor/custom-global-1',
      );
    },
  );

  testWidgets('ModelPickerField commits changed text on tab switch unmount', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    h.controller.settingsController.openSettings(SettingsTab.defaultModels);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    final picker = find.byType(ModelPickerField).first;
    final input = _editableInside(picker);
    await tester.tap(input);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    await tester.enterText(input, 'vendor/unmount-model');
    await tester.pump();

    h.controller.settingsController.openSettings(SettingsTab.providers);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(
      h.controller.modelCatalogController.defaultModels.globalModelId,
      'vendor/unmount-model',
    );
  });

  testWidgets(
    'DefaultModelsSettingsView auto-commits titlePrompt and transLang with no Save buttons',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final view = find.byType(DefaultModelsSettingsView);
      expect(
        find.descendant(
          of: view,
          matching: find.widgetWithText(EngravedButton, 'Save'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: view,
          matching: find.widgetWithText(EngravedButton, 'Reset'),
        ),
        findsOneWidget,
      );

      final promptRow = find.byWidgetPredicate(
        (w) => w is SettingsInputRow && w.anchorKey == 'providers.title_prompt',
      );
      await tester.ensureVisible(promptRow);
      await tester.enterText(
        _editableInside(promptRow),
        'Concise 4-word title',
      );
      await tester.pump();

      final langRow = find.byWidgetPredicate(
        (w) => w is SettingsInputRow && w.anchorKey == 'providers.target_lang',
      );
      await tester.ensureVisible(langRow);
      await tester.tap(_editableInside(langRow));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h.controller.modelCatalogController.defaultModels.titlePromptTemplate,
        'Concise 4-word title',
      );

      // Reset restores built-in prompt immediately.
      final resetBtn = find.descendant(
        of: view,
        matching: find.widgetWithText(EngravedButton, 'Reset'),
      );
      await tester.ensureVisible(resetBtn);
      await tester.tap(resetBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h.controller.modelCatalogController.defaultModels.titlePromptTemplate,
        '',
      );

      // Unmount flushes edited target language.
      await tester.ensureVisible(langRow);
      await tester.enterText(_editableInside(langRow), 'Japanese');
      await tester.pump();
      h.controller.settingsController.openSettings(SettingsTab.providers);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        h
            .controller
            .modelCatalogController
            .defaultModels
            .translationTargetLanguage,
        'Japanese',
      );
    },
  );

  testWidgets(
    'ProviderAdvancedSubpage auto-commits endpoint path on blur and Back',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      await _openProviderAdvanced(tester, h);
      expect(find.byKey(const Key('provider_overrides_save')), findsNothing);
      expect(find.byType(SettingsDirtyBar), findsNothing);

      final endpointRow = _settingsInputByLabel(
        h,
        L10nKey.settingsProviderEndpointOverride,
      );
      await tester.ensureVisible(endpointRow);
      await tester.enterText(_editableInside(endpointRow), '/v2/custom-chat');
      await tester.pump();

      // Blur commits endpoint override.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final saved1 = jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map;
      expect(saved1['endpointPathOverride'], '/v2/custom-chat');

      // Edit again and press Back without blurring first.
      await tester.enterText(_editableInside(endpointRow), '/v2/back-flush');
      await tester.pump();
      final backBtn = find.descendant(
        of: find.byType(SettingsSubpageHeader),
        matching: find.byType(EngravedButton),
      );
      await tester.ensureVisible(backBtn);
      await tester.tap(backBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      await tester.pump();
      final saved2 = jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map;
      expect(saved2['endpointPathOverride'], '/v2/back-flush');
      expect(find.byType(ProviderAdvancedSubpage), findsNothing);
    },
  );

  testWidgets(
    'ProviderAdvancedSubpage SettingsDirtyBar supports Discard and Save',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.kvMeta['provider.overrides:openai'] = jsonEncode(<String, String>{
        'headers_json': '{"X-Init":"1"}',
        'body_json': '{"seed":1}',
      });
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      await _openProviderAdvanced(tester, h);
      expect(find.byType(SettingsDirtyBar), findsNothing);

      final headersRow = _settingsInputByLabel(h, L10nKey.providerHeadersLabel);
      await tester.ensureVisible(headersRow);
      await tester.enterText(_editableInside(headersRow), '{"X-Init":"2"}');
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(SettingsDirtyBar), findsOneWidget);

      // Discard restores saved baseline and hides dirty bar.
      final discardBtn = find.descendant(
        of: find.byType(SettingsDirtyBar),
        matching: find.widgetWithText(EngravedButton, 'Discard'),
      );
      await tester.ensureVisible(discardBtn);
      await tester.tap(discardBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(SettingsDirtyBar), findsNothing);
      final headersEditable = tester.widget<EditableText>(
        _editableInside(headersRow),
      );
      expect(headersEditable.controller.text, '{"X-Init":"1"}');

      // Edit and Save persists overrides and hides dirty bar.
      final bodyRow = _settingsInputByLabel(h, L10nKey.providerExtraBodyLabel);
      await tester.ensureVisible(bodyRow);
      await tester.enterText(_editableInside(bodyRow), '{"seed":2}');
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(SettingsDirtyBar), findsOneWidget);

      final saveBtn = find.descendant(
        of: find.byType(SettingsDirtyBar),
        matching: find.widgetWithText(EngravedButton, 'Save'),
      );
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(SettingsDirtyBar), findsNothing);
      final calls = gw.callsTo('saveProviderOverrides').toList();
      expect(calls, hasLength(1));
      expect(calls.single.args['bodyJson'], '{"seed":2}');
    },
  );

  testWidgets(
    'ProviderAdvancedSubpage Back guards save valid JSON and block invalid JSON',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      bool Function()? registeredBack;
      await pumpThemed(
        tester,
        ProvidersSettingsView(
          controller: h.controller,
          onRegisterBackHandler: (fn) => registeredBack = fn,
        ),
        settle: true,
      );
      await tester.tap(find.text('OpenAI').first);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final advBtn = find.widgetWithText(EngravedButton, 'Advanced');
      await tester.ensureVisible(advBtn);
      await tester.tap(advBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ProviderAdvancedSubpage), findsOneWidget);

      final headersRow = _settingsInputByLabel(h, L10nKey.providerHeadersLabel);
      final bodyRow = _settingsInputByLabel(h, L10nKey.providerExtraBodyLabel);

      // Invalid headers blocks SettingsSubpageHeader Back and focuses headers.
      await tester.ensureVisible(headersRow);
      await tester.enterText(_editableInside(headersRow), '{bad');
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final backBtn = find.descendant(
        of: find.byType(SettingsSubpageHeader),
        matching: find.byType(EngravedButton),
      );
      await tester.ensureVisible(backBtn);
      await tester.tap(backBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ProviderAdvancedSubpage), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(_editableInside(headersRow))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(gw.callsTo('saveProviderOverrides'), isEmpty);

      // Fix headers, enter invalid body -> _handleSubpageBack blocks and focuses body.
      await tester.enterText(_editableInside(headersRow), '{"X-Ok":"1"}');
      await tester.ensureVisible(bodyRow);
      await tester.enterText(_editableInside(bodyRow), '[1,2]');
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(registeredBack?.call(), isTrue);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ProviderAdvancedSubpage), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(_editableInside(bodyRow))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(gw.callsTo('saveProviderOverrides'), isEmpty);

      // Fix body -> _handleSubpageBack saves overrides and navigates back.
      await tester.enterText(_editableInside(bodyRow), '{"max_out":42}');
      await tester.pump();
      expect(registeredBack?.call(), isTrue);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ProviderAdvancedSubpage), findsNothing);
      final calls = gw.callsTo('saveProviderOverrides').toList();
      expect(calls, hasLength(1));
      expect(calls.single.args['headersJson'], '{"X-Ok":"1"}');
      expect(calls.single.args['bodyJson'], '{"max_out":42}');
    },
  );
}
