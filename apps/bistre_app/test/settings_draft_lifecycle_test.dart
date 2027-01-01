import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/local_stt_settings_section.dart';
import 'package:bistre_app/features/settings/providers/provider_model_config_subpage.dart';
import 'package:bistre_app/features/settings/shell/ota_updates_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

Finder _editableInside(Finder parent) =>
    find.descendant(of: parent, matching: find.byType(EditableText));

void main() {
  testWidgets(
    'BudgetSafetySettingsView commits custom cap on blur, survives rebuilds, flushes on deactivate, and guards IME',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      // Start with a non-preset daily cap ($10.00) so the custom input is open.
      await h.controller.applySettingMutation(
        const EngineSettingMutation.intValue(
          'wallet_daily_ceiling_micros',
          10000000,
        ),
      );
      final initialCalls = gw.callsTo('applySettingMutation').length;

      final showView = ValueNotifier<bool>(true);
      final rebuildTick = ValueNotifier<int>(0);
      addTearDown(() {
        showView.dispose();
        rebuildTick.dispose();
      });
      await pumpThemed(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: showView,
          builder: (_, visible, _) => visible
              ? ValueListenableBuilder<int>(
                  valueListenable: rebuildTick,
                  builder: (_, _, _) =>
                      BudgetSafetySettingsView(controller: h.controller),
                )
              : const SizedBox.shrink(),
        ),
        settle: true,
      );

      final input = _editableInside(find.byType(BudgetSafetySettingsView));
      await tester.ensureVisible(input);
      await tester.enterText(input, '12.50');
      await tester.pump();

      // Blur commits the valid custom USD cap.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.settings.walletDailyCeilingMicros, 12500000);

      // Invalid draft survives a parent rebuild without overwriting.
      await tester.enterText(input, 'not-a-number');
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      rebuildTick.value++;
      await tester.pump();
      expect(
        tester.widget<EditableText>(input).controller.text,
        'not-a-number',
      );

      // IME composing text is neither overwritten nor committed on blur.
      final callsBeforeIme = gw.callsTo('applySettingMutation').length;
      await tester.tap(input);
      await tester.pump();
      tester
          .widget<EditableText>(input)
          .controller
          .value = const TextEditingValue(
        text: '33.00',
        composing: TextRange(start: 0, end: 5),
      );
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(gw.callsTo('applySettingMutation').length, callsBeforeIme);

      // Valid edit flushes on deactivate() without throwing setState errors.
      await tester.enterText(input, '18.75');
      await tester.pump();
      showView.value = false;
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.settings.walletDailyCeilingMicros, 18750000);
      expect(
        gw.callsTo('applySettingMutation').length,
        greaterThan(initialCalls),
      );
    },
  );

  testWidgets(
    'WebSearchSettingsCard commits URL on blur and deactivate while guarding IME',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);
      await h.controller.assistantCatalogController.setWebSearchEndpoint(
        'searxng:https://seed.example',
      );

      final showCard = ValueNotifier<bool>(true);
      addTearDown(showCard.dispose);
      await pumpThemed(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: showCard,
          builder: (_, visible, _) => visible
              ? WebSearchSettingsCard(controller: h.controller)
              : const SizedBox.shrink(),
        ),
        settle: true,
      );

      final input = _editableInside(find.byType(WebSearchSettingsCard));
      await tester.enterText(input, 'https://blur.example');
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.webSearchEndpoint, 'searxng:https://blur.example');

      // IME composing text is skipped on blur.
      await tester.tap(input);
      await tester.pump();
      tester
          .widget<EditableText>(input)
          .controller
          .value = const TextEditingValue(
        text: 'https://ime.example',
        composing: TextRange(start: 0, end: 19),
      );
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.webSearchEndpoint, 'searxng:https://blur.example');

      // Valid draft flushes on deactivate().
      await tester.enterText(input, 'https://exit.example');
      await tester.pump();
      showCard.value = false;
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.webSearchEndpoint, 'searxng:https://exit.example');
    },
  );

  testWidgets(
    'OtaUpdatesSection saves ota_feed_url quietly on blur and deactivate without checking updates',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      final feedCtrl = TextEditingController();
      final feedFocus = FocusNode();
      final showSection = ValueNotifier<bool>(true);
      addTearDown(() {
        feedCtrl.dispose();
        feedFocus.dispose();
        showSection.dispose();
      });

      await pumpThemed(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: showSection,
          builder: (_, visible, _) => visible
              ? SingleChildScrollView(
                  child: OtaUpdatesSection(
                    controller: h.controller,
                    feedUrlCtrl: feedCtrl,
                    feedUrlFocus: feedFocus,
                  ),
                )
              : const SizedBox.shrink(),
        ),
        settle: true,
      );

      final input = _editableInside(find.byType(OtaUpdatesSection));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'custom-org/bistre-fork');
      await tester.pump();

      // Blur persists ota_feed_url without firing an unsolicited update check.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.settings.otaFeedUrl, 'custom-org/bistre-fork');
      expect(gw.callsTo('checkForUpdates'), isEmpty);

      // Deactivate persists ota_feed_url quietly without firing an update check.
      await tester.enterText(input, 'https://updates.example/feed');
      await tester.pump();
      showSection.value = false;
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.settings.otaFeedUrl, 'https://updates.example/feed');
      expect(gw.callsTo('checkForUpdates'), isEmpty);
    },
  );

  testWidgets(
    'ProviderModelConfigSubpage marks catalog fill dirty, survives rebuilds, and flushes on deactivate',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      final provider = h.controller.catalog.providers.first;
      final config = ValueNotifier<ModelConfigOverride>(
        const ModelConfigOverride(),
      );
      final showSubpage = ValueNotifier<bool>(true);
      addTearDown(() {
        config.dispose();
        showSubpage.dispose();
      });

      final saved = <ModelConfigOverride>[];
      final l10n = await pumpThemed(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: showSubpage,
          builder: (_, visible, _) => visible
              ? SingleChildScrollView(
                  child: ValueListenableBuilder<ModelConfigOverride>(
                    valueListenable: config,
                    builder: (_, cfg, _) => ProviderModelConfigSubpage(
                      controller: h.controller,
                      provider: provider,
                      modelId: 'test-model',
                      config: cfg,
                      onBack: () {},
                      onSaveOverride: saved.add,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        settle: true,
      );

      // Trigger catalog fill.
      final fillBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.settingsModelFillCatalog),
      );
      await tester.tap(fillBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final ctxEditable = tester.widget<EditableText>(
        _editableInside(find.byType(ProviderModelConfigSubpage)).first,
      );
      expect(ctxEditable.controller.text, '1048576');

      // Parent rebuild with updated config for the same model must not overwrite catalog fill.
      config.value = const ModelConfigOverride(
        contextLimit: 64000,
        maxOutputTokens: 4096,
      );
      await tester.pump();
      expect(ctxEditable.controller.text, '1048576');

      // Unmounting flushes the catalog-filled values automatically.
      showSubpage.value = false;
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(saved, hasLength(1));
      expect(saved.single.contextLimit, 1048576);
      expect(saved.single.maxOutputTokens, 65536);
    },
  );

  testWidgets(
    'LocalSttSettingsSection localizes _actionError diagnostic keys for text and announcements',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<EngineLocalSttStatus>('localSttDownloadModel', (_) {
        throw StateError('diag.network.offline');
      });
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      final l10n = await pumpThemed(
        tester,
        SingleChildScrollView(
          child: LocalSttSettingsSection(
            controller: h.controller,
            isDesktopOverride: true,
          ),
        ),
        settle: true,
      );

      final downloadBtn = find.byKey(
        const ValueKey('local_stt_download_whisper-tiny'),
      );
      await tester.ensureVisible(downloadBtn);
      await tester.tap(downloadBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final expected = l10n.resolveDiagnosticText('diag.network.offline');
      expect(find.text('diag.network.offline'), findsNothing);
      expect(find.text(expected), findsOneWidget);

      final footerLive = find.descendant(
        of: find.byKey(const ValueKey('local_stt_footer_row')),
        matching: find.byType(BistreLiveStatus),
      );
      expect(footerLive, findsOneWidget);
      expect(
        tester.widget<BistreLiveStatus>(footerLive).announcement,
        expected,
      );
    },
  );

  test('pickDefaultTextModel selects text-capable catalog models without model-name regexes', () {
    const embedOnly = EngineProviderModel(
      id: 'vendor/alpha-001',
      displayName: 'Alpha Embed',
      catalog: EngineModelCatalogInfo(
        writesText: false,
        writesEmbeddings: true,
      ),
    );
    const imageOnly = EngineProviderModel(
      id: 'vendor/beta-002',
      displayName: 'Beta Image',
      catalog: EngineModelCatalogInfo(writesText: false, writesImages: true),
    );
    const chatText = EngineProviderModel(
      id: 'vendor/embed-chat-v1',
      displayName: 'Embed Chat',
      catalog: EngineModelCatalogInfo(),
    );
    const customLocal = EngineProviderModel(
      id: 'local/custom-v1',
      displayName: 'Custom Local',
    );

    // Catalog modality wins over model-ID tokens (even if ID contains "embed").
    expect(
      pickDefaultTextModel(const [embedOnly, imageOnly, customLocal, chatText]),
      'vendor/embed-chat-v1',
    );
    // Falls back to uncatalogued custom/local model when no catalogued text model exists.
    expect(
      pickDefaultTextModel(const [embedOnly, customLocal]),
      'local/custom-v1',
    );
    // Falls back to first non-empty ID when all models are non-text.
    expect(
      pickDefaultTextModel(const [embedOnly, imageOnly]),
      'vendor/alpha-001',
    );
    expect(pickDefaultTextModel(const []), isNull);
  });
}
