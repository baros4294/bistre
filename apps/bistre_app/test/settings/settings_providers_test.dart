import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/provider_presets.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<(FolioController, BistreLocalizationController)> _pumpProviders(
  WidgetTester t, {
  RecordingStubGateway? gw,
  Size size = const Size(1280, 960),
}) async {
  final g = gw ?? wireShareCodeGateway();
  final c = FolioController(gateway: g, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    c.dispose();
    await g.shutdown();
  });
  await c.bootstrap('/tmp/bistre_test');
  final l = await pumpFresh(
    t,
    ProvidersSettingsView(controller: c),
    size: size,
    settle: true,
  );
  return (c, l);
}

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('OpenAI and Anthropic advanced switches toggle cleanly', (
    t,
  ) async {
    await withShell(t, gw: wireShareCodeGateway(), (s) async {
      final c = s.controller;
      final adv = find.widgetWithText(
        EngravedButton,
        s.t(L10nKey.settingsProviderAdvancedTitle),
      );
      c.openSettings();
      await t.pumpAndSettle();
      expect(find.text(s.t(L10nKey.providerHeadersLabel)), findsNothing);
      expect(find.text(s.t(L10nKey.providerExtraBodyLabel)), findsNothing);
      await _tap(t, adv);
      expect(find.text(s.t(L10nKey.providerHeadersLabel)), findsOneWidget);
      expect(find.text(s.t(L10nKey.providerExtraBodyLabel)), findsOneWidget);
      expect(
        switchByLabel(s.t(L10nKey.settingsProviderCacheHour)),
        findsNothing,
      );
      expect(
        switchByLabel(s.t(L10nKey.settingsProviderServerCompaction)),
        findsNothing,
      );

      final ownOpenAi = s.t(L10nKey.settingsProviderOwnTools, {
        'name': 'OpenAI',
      });
      final store = s.t(L10nKey.settingsProviderStoreServer);
      expect(switchByLabel(ownOpenAi), findsNothing);
      expect(find.text(store), findsOneWidget);
      final paid = switchByLabel(
        s.t(L10nKey.settingsProviderPaidTools, {'name': 'OpenAI'}),
      );
      expect(paid, findsOneWidget);
      await tapScrolled(t, paid);
      expect(
        (await c.loadProviderAdvanced('openai')).paidProviderTools,
        isTrue,
      );

      await _openProviderAdvanced(t, s, 'Anthropic');
      final cache = switchByLabel(s.t(L10nKey.settingsProviderCacheHour));
      final compact = switchByLabel(
        s.t(L10nKey.settingsProviderServerCompaction),
      );
      expect(cache, findsOneWidget);
      expect(compact, findsOneWidget);
      expect(
        (
          t.widget<BistreSwitch>(cache).value,
          t.widget<BistreSwitch>(compact).value,
        ),
        (false, true),
      );
      await tapScrolled(t, cache);
      await tapScrolled(t, compact);
      final saved = await c.loadProviderAdvanced('anthropic');
      expect(
        (saved.anthropicCache1h, saved.enableServerCompaction),
        (true, false),
      );
    });
  });

  testWidgets('Gemini and Custom advanced switches plus Gemini core URL', (
    t,
  ) async {
    await withShell(t, gw: wireShareCodeGateway(), (s) async {
      final c = s.controller;
      String own(String n) =>
          s.t(L10nKey.settingsProviderOwnTools, {'name': n});
      final store = s.t(L10nKey.settingsProviderStoreServer);

      await _openProviderAdvanced(t, s, 'Google Gemini');
      final tools = switchByLabel(own('Google Gemini'));
      expect(tools, findsOneWidget);
      expect(
        find.text(
          s.t(L10nKey.settingsProviderOwnToolsCapped, {
            'name': 'Google Gemini',
          }),
        ),
        findsOneWidget,
      );
      await tapScrolled(t, tools);
      expect(
        (await c.loadProviderAdvanced('google_gemini')).providerTools,
        isTrue,
      );

      await c.createCustomProvider(
        name: 'Proxy',
        baseUrl: 'https://proxy.example.com/v1',
        defaultModel: 'm',
      );
      await _openProviderAdvanced(t, s, 'Proxy');
      expect(find.text(store), findsNothing);
      expect(switchByLabel(own('Proxy')), findsNothing);
    });

    final (_, l) = await _pumpProviders(t);
    await _tap(t, find.text(l.t(L10nKey.providerAddButton)).first);
    await _tap(t, find.text('Google Gemini').last);
    final urls = t
        .widgetList<EditableText>(find.byType(EditableText))
        .map((e) => e.controller.text)
        .where((u) => u.startsWith('http'))
        .toList();
    expect(urls, contains('https://generativelanguage.googleapis.com'));
    expect(urls.any((u) => u.endsWith('/v1beta')), isFalse);
  });

  for (final size in const [Size(1280, 960), Size(400, 900)]) {
    testWidgets(
      'share code omits key unless asked and imports fresh (${size.width.toInt()} px)',
      (t) async {
        final copied = mockClipboard(t);
        final (c, l) = await _pumpProviders(t, size: size);
        final orig = c.providers.first;
        final before = c.providers.length;
        final phone = size.width < 680;
        if (phone) await tapScrolled(t, find.text(orig.name).first);

        final share = find.text(l.t(L10nKey.providerShareConfig));
        await tapScrolled(t, share);
        expect(copied, hasLength(1));
        expect(copied.single, startsWith('ai-provider:v1:'));
        expect(
          decodeSharePayload(copied.single).containsKey('apiKey'),
          isFalse,
        );

        await tapScrolled(t, switchByLabel(l.t(L10nKey.providerShareWithKey)));
        await tapScrolled(t, share);
        expect(
          decodeSharePayload(copied.last)['apiKey'],
          'sk-test-primary-key',
        );

        if (phone) {
          await tapScrolled(
            t,
            find.widgetWithText(
              EngravedButton,
              l.t(L10nKey.settingsTabProviders),
            ),
          );
        }
        await tapScrolled(t, find.text(l.t(L10nKey.providerAddButton)).first);
        final field = find.byWidgetPredicate(
          (w) =>
              w is QuillInput &&
              w.semanticsLabel == l.t(L10nKey.providerImportTitle),
        );
        await scrollSettingsTo(t, field);
        await t.enterText(field, 'not a code');
        final imp = find.text(l.t(L10nKey.providerImportAction));
        await tapScrolled(t, imp);
        expect(find.text(l.t(L10nKey.providerImportInvalid)), findsOneWidget);
        expect(c.providers, hasLength(before));

        await t.enterText(field, copied.first);
        await t.pump();
        expect(find.text(l.t(L10nKey.providerImportInvalid)), findsNothing);
        await tapScrolled(t, imp);
        expect(c.providers, hasLength(before + 1));
        final copy = c.providers.last;
        expect(copy.id, isNot(orig.id));
        expect(
          (copy.name, copy.baseUrl, copy.hasApiKey),
          (orig.name, orig.baseUrl, false),
        );
      },
    );
  }

  testWidgets(
    'failed connection names URL and Private requests gates server storage',
    (t) async {
      final gw = wireShareCodeGateway()
        ..on<List<EngineProviderModel>>(
          'fetchProviderModels',
          (_) => throw StateError('diag.provider.auth_failed'),
        );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final p = c.providers.first;
        await c.testProviderConnection(p.id);
        await t.pump();
        final toast = c.toast.value;
        final want = gw.resolveProviderEndpoint(p.dialect, p.baseUrl).modelsUrl;
        expect(
          (toast?.key, toast?.args?['url']),
          (L10nKey.toastProviderConnectionFailed, want),
        );
        expect(
          s.t(L10nKey.toastProviderConnectionFailed, {'url': want}),
          contains(want),
        );

        expect(c.settings.providerStatelessDefault, isTrue);
        c.openSettings(SettingsTab.trust);
        await t.pumpAndSettle();
        await tapScrolled(
          t,
          switchByLabel(s.t(L10nKey.settingsTrustStateless)),
        );
        expect(c.settings.providerStatelessDefault, isFalse);

        c.openSettings();
        await t.pumpAndSettle();
        await _tap(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsProviderAdvancedTitle),
          ),
        );
        final storage = switchByLabel(s.t(L10nKey.settingsProviderStoreServer));
        final chain = switchByLabel(s.t(L10nKey.settingsProviderStatefulChain));
        expect(storage, findsOneWidget);
        expect(chain, findsNothing);
        await tapScrolled(t, storage);
        expect(c.activeProvider?.useServerStateCache, isTrue);
        expect(chain, findsOneWidget);

        await c.updateSettings(
          c.settings.copyWith(providerStatelessDefault: true),
          quiet: true,
        );
        await t.pumpAndSettle();
        final locked = t.widget<BistreSwitch>(storage);
        expect((locked.enabled, locked.value), (false, false));
        expect(
          find.text(s.t(L10nKey.settingsProviderStoreServerPrivate)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Providers UI shows share code, aligned eye icon, model removal, and format dropdown',
    (t) async {
      await withShell(t, (s) async {
        await s.controller.fetchModelsForProvider('openai');
        s.controller.openSettings();
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.providerImportShareCode)), findsWidgets);
        expect(
          iconButtonByLabel(s.t(L10nKey.providerModelSettings)),
          findsNWidgets(3),
        );
        expect(find.textContaining('Restore hidden'), findsNothing);

        final input = find.byKey(const Key('provider_api_key_input'));
        final row = find.ancestor(of: input, matching: find.byType(Row)).first;
        final eye = find.descendant(
          of: row,
          matching: iconButtonByIcon(BistreUiIcon.eye),
        );
        expect(eye, findsOneWidget);
        expect(
          (t.getCenter(eye).dy - t.getCenter(input).dy).abs(),
          lessThanOrEqualTo(2.0),
        );

        await s.controller.removeModelForProvider(
          'openai',
          kTestReasoningModel,
        );
        await t.pumpAndSettle();
        expect(s.controller.modelsForProvider('openai').map((m) => m.id), [
          kTestChatModel,
        ]);
        final cached = await s.gateway.getKvMeta(
          'provider.cached_models:openai',
        );
        expect(
          cached,
          allOf(contains(kTestChatModel), isNot(contains(kTestReasoningModel))),
        );

        await _tap(t, find.text(s.t(L10nKey.providerAddButton)).first);
        expect(
          find.byKey(const ValueKey<String>('provider_add_format_dropdown')),
          findsOneWidget,
        );
        expect(
          find.text(s.t(L10nKey.settingsProviderApiFormat)),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('provider_template_search')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('provider_protocol_search')),
          findsNothing,
        );
      });
    },
  );

  testWidgets(
    'Big 3+Custom presets and Budget/Assistants/DefaultModels settings views',
    (t) async {
      expect(kProviderPresets.map((p) => p.name), [
        'OpenAI',
        'Google Gemini',
        'Anthropic',
        'Custom',
      ]);
      final (_, l) = await _pumpProviders(
        t,
        gw: wireShareCodeGateway(seedConnectedOpenAi: false),
      );
      await _tap(t, find.text(l.t(L10nKey.providerAddButton)));
      final panel = find.byType(ProviderCreatePanel);
      expect(panel, findsOneWidget);
      for (final n in const [
        'OpenAI',
        'Google Gemini',
        'Anthropic',
        'Custom',
      ]) {
        expect(
          find.descendant(of: panel, matching: find.text(n)),
          findsWidgets,
        );
      }
      for (final no in const [
        'Ollama',
        'OpenRouter',
        'DeepSeek',
        'Detect local',
      ]) {
        expect(
          find.descendant(of: panel, matching: find.textContaining(no)),
          findsNothing,
        );
      }

      final gw = GalleryGateway(connected: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_test');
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
        AssistantsSettingsView(controller: c),
        size: const Size(1280, 960),
        settle: true,
      );
      await _tap(t, find.text(l2.t(L10nKey.sidebarAddAssistant)));
      final create = find.text(l2.t(L10nKey.settingsAssistantsCreateAction));
      await t.ensureVisible(create);
      await t.pumpAndSettle();
      await _tap(t, create);
      expect(
        find.text(l2.t(L10nKey.diagValidationInvalidInput)),
        findsOneWidget,
      );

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
  });
}

Future<void> _openProviderAdvanced(
  WidgetTester t,
  ShellHarness s,
  String name,
) async {
  final adv = find.widgetWithText(
    EngravedButton,
    s.t(L10nKey.settingsProviderAdvancedTitle),
  );
  s.controller.openSettings();
  await t.pumpAndSettle();
  final item = find.text(name).first;
  await t.ensureVisible(item);
  await t.pumpAndSettle();
  await _tap(t, item);
  await t.ensureVisible(adv);
  await t.pumpAndSettle();
  await _tap(t, adv);
  expect(
    find.text(s.t(L10nKey.settingsProviderAdvancedPageTitle, {'name': name})),
    findsOneWidget,
  );
}
