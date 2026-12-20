import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_presets.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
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
        final eye = find.descendant(
          of: input,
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

  testWidgets(
    'provider advanced load drops stale responses and merges model overrides',
    (t) async {
      final gw = wireShareCodeGateway();
      final slowOpenAi = Completer<String?>();
      gw.kvMeta['provider.adv:openai'] = jsonEncode(
        const ProviderAdvancedConfig(
          serviceTier: 'priority',
          autoFetchModels: false,
        ).toJson(),
      );
      gw.kvMeta['provider.adv:anthropic'] = jsonEncode(
        const ProviderAdvancedConfig(
          serviceTier: 'flex',
          anthropicCache1h: true,
        ).toJson(),
      );
      gw.on<String?>('getKvMeta', (c) {
        final key = c.arg(0)! as String;
        if (key == 'provider.adv:openai') return slowOpenAi.future;
        return gw.kvMeta[key];
      });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        if (!slowOpenAi.isCompleted) slowOpenAi.complete(null);
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_test');
      await c.saveProviderConfig(
        providerId: 'anthropic',
        defaultModel: kTestChatModel,
      );
      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: c),
        size: const Size(1280, 960),
      );
      await t.pump();
      await _tap(t, find.text('Anthropic').first);
      slowOpenAi.complete(gw.kvMeta['provider.adv:openai']);
      await t.pumpAndSettle();

      await _tap(t, find.text(l.t(L10nKey.settingsProviderAdvancedTitle)));
      final cacheRow = switchByLabel(l.t(L10nKey.settingsProviderCacheHour));
      expect(t.widget<BistreSwitch>(cacheRow).value, isTrue);
      await _tap(t, find.text(l.t(L10nKey.settingsBack)));

      await _tap(t, iconButtonByLabel(l.t(L10nKey.providerModelSettings)));
      await t.enterText(
        find
            .descendant(
              of: find.byType(ProviderModelConfigSubpage),
              matching: find.byType(EditableText),
            )
            .first,
        '64000',
      );
      await _tap(t, find.text(l.t(L10nKey.threadSave)));

      final saved = ProviderAdvancedConfig.fromJson(
        jsonDecode(gw.kvMeta['provider.adv:anthropic']!)
            as Map<String, Object?>,
      );
      expect(
        (
          saved.serviceTier,
          saved.anthropicCache1h,
          saved.modelOverrides[kTestChatModel]?.contextLimit,
        ),
        ('flex', true, 64000),
      );
    },
  );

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
      await c.bootstrap('memory');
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
      await _tap(t, find.byType(EditableText));
      expect(popover, findsOneWidget);
      expect(AnchoredPopoverRegistry.hasOpen, isTrue);
      expect(
        t.getRect(popover).bottom,
        lessThanOrEqualTo(t.getRect(picker).top + 2),
      );
      expect(AnchoredPopoverRegistry.dismissTop(), isTrue);
      await t.pumpAndSettle();
      expect(popover, findsNothing);
      expect(AnchoredPopoverRegistry.hasOpen, isFalse);
      expect(focus.hasFocus, isTrue);

      await _tap(t, iconButtonByIcon(BistreUiIcon.chevronDown));
      await _tap(
        t,
        find.descendant(of: popover, matching: find.text(kTestChatModel)),
      );
      expect((picked, textCtrl.text), (kTestChatModel, kTestChatModel));
      expect(popover, findsNothing);
    },
  );

  testWidgets(
    'provider share code warns on API key export and requires two-step key import',
    (t) async {
      final gw = wireShareCodeGateway();
      final (_, l) = await _pumpProviders(t, gw: gw);
      final toggle = switchByLabel(l.t(L10nKey.providerShareWithKey));
      await scrollSettingsTo(t, toggle);
      expect(find.text(l.t(L10nKey.providerShareStripNote)), findsOneWidget);
      expect(find.text(l.t(L10nKey.providerShareKeyWarning)), findsNothing);
      await _tap(t, toggle);
      expect(find.text(l.t(L10nKey.providerShareKeyWarning)), findsOneWidget);

      await _tap(t, find.text(l.t(L10nKey.providerImportShareCode)).first);
      expect(
        find.text(l.t(L10nKey.providerImportSecurityNote)),
        findsOneWidget,
      );
      final payload = jsonEncode(<String, Object?>{
        'name': 'Shared Relay',
        'dialect': 'custom_openai',
        'baseUrl': 'https://relay.example/v1',
        'defaultModel': kTestLocalModel,
        'apiKey': 'sk-shared-secret-value',
      });
      final code = 'ai-provider:v1:${base64Url.encode(utf8.encode(payload))}';
      final card = find.byType(ProviderShareImportCard);
      await t.enterText(
        find.descendant(of: card, matching: find.byType(EditableText)),
        code,
      );
      await t.pumpAndSettle();
      expect(find.text(l.t(L10nKey.providerImportKeyWarning)), findsOneWidget);
      await _tap(
        t,
        find.descendant(
          of: card,
          matching: find.text(l.t(L10nKey.providerImportAction)),
        ),
      );
      expect(gw.callsTo('importProviderShareCode'), isEmpty);
      final confirmBtn = find.descendant(
        of: card,
        matching: find.text(l.t(L10nKey.providerImportConfirmKey)),
      );
      expect(confirmBtn, findsOneWidget);
      await _tap(t, confirmBtn);
      expect(gw.callsTo('importProviderShareCode'), hasLength(1));
    },
  );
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
