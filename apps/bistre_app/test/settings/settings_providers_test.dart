import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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
  await t.pumpAndSettle(const Duration(milliseconds: 250));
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

  testWidgets(
    'Preset picker searches by name, dialect, and icon slug and prefills editable loopback URLs',
    (t) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_test');

      final slugs = LabIconCatalog.all.map((e) => e.slug).toSet();
      for (final p in ctrl.gateway.providerPresets()) {
        if (p.iconSlug != 'server') expect(slugs.contains(p.iconSlug), isTrue);
      }

      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(gw.callsTo('fetchProviderModels'), isEmpty);

      await _tap(t, find.text(l.t(L10nKey.providerAddButton)));
      final panel = find.byType(ProviderCreatePanel);
      final search = find.descendant(
        of: find.byKey(const ValueKey<String>('provider_preset_search')),
        matching: find.byType(EditableText),
      );

      await t.enterText(search, 'google_gemini');
      await t.pumpAndSettle();
      expect(
        find.descendant(of: panel, matching: find.text('Google Gemini')),
        findsOneWidget,
      );

      await t.enterText(search, 'Ollama');
      await t.pumpAndSettle();
      await _tap(
        t,
        find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.data == 'Ollama',
          ),
        ),
      );
      expect(
        find.descendant(
          of: panel,
          matching: find.text('http://127.0.0.1:11434/v1'),
        ),
        findsOneWidget,
      );

      await t.enterText(search, 'lmstudio');
      await t.pumpAndSettle();
      await _tap(
        t,
        find.descendant(of: panel, matching: find.text('LM Studio')),
      );
      expect(
        find.descendant(
          of: panel,
          matching: find.text('http://127.0.0.1:1234/v1'),
        ),
        findsOneWidget,
      );

      final urlEditable = find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) =>
              w is EditableText &&
              w.controller.text == 'http://127.0.0.1:1234/v1',
        ),
      );
      await t.enterText(urlEditable, 'http://127.0.0.1:4321/v1');
      await t.pump();
      expect(
        find.descendant(
          of: panel,
          matching: find.text('http://127.0.0.1:4321/v1'),
        ),
        findsOneWidget,
      );
      expect(gw.callsTo('fetchProviderModels'), isEmpty);
    },
  );

  testWidgets(
    'saving API key auto-selects first text model and skips non-chat models',
    (t) async {
      final gw = RecordingStubGateway()
        ..on<List<EngineProviderModel>>('fetchProviderModels', (c) {
          final id = c.arg(0)! as String;
          if (id == 'anthropic') {
            return const <EngineProviderModel>[
              EngineProviderModel(id: 'test-embed-only', displayName: 'Embed'),
              EngineProviderModel(id: 'test-tts-only', displayName: 'TTS'),
            ];
          }
          return const <EngineProviderModel>[
            EngineProviderModel(id: 'test-embed-v1', displayName: 'Embed'),
            EngineProviderModel(id: 'test-tts-v1', displayName: 'TTS'),
            EngineProviderModel(id: 'test-whisper-v1', displayName: 'Whisper'),
            EngineProviderModel(
              id: 'test-transcribe-v1',
              displayName: 'Transcribe',
            ),
            EngineProviderModel(
              id: 'test-moderation-v1',
              displayName: 'Moderation',
            ),
            EngineProviderModel(id: 'test-dall-e-v1', displayName: 'Image'),
            EngineProviderModel(id: 'test-imagen-v1', displayName: 'Imagen'),
            EngineProviderModel(id: 'test-veo-v1', displayName: 'Veo'),
            EngineProviderModel(id: 'test-audio-v1', displayName: 'Audio'),
            EngineProviderModel(
              id: 'test-realtime-v1',
              displayName: 'Realtime',
            ),
            EngineProviderModel(id: kTestChatModel, displayName: 'Test Chat'),
            EngineProviderModel(
              id: kTestReasoningModel,
              displayName: 'Test Reasoning',
            ),
          ];
        });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_test');

      expect(await c.saveProviderApiKey('openai', 'sk-test-first-key'), isTrue);
      await t.pumpAndSettle();

      final openAi = c.providers.firstWhere((p) => p.id == 'openai');
      expect(openAi.defaultModel, kTestChatModel);
      expect(
        (c.settings.activeProviderId, c.settings.activeModelId),
        ('openai', kTestChatModel),
      );

      // When every fetched model is non-chat, fall back to the first model ID
      // without disturbing the already-active provider/model.
      await c.fetchModelsForProvider('anthropic');
      final anthropic = c.providers.firstWhere((p) => p.id == 'anthropic');
      expect(anthropic.defaultModel, 'test-embed-only');
      expect(
        (c.settings.activeProviderId, c.settings.activeModelId),
        ('openai', kTestChatModel),
      );
    },
  );

  testWidgets(
    'Keyless local providers auto-fetch models while cloud presets require an API key first',
    (t) async {
      final gw = RecordingStubGateway();
      gw.on<List<EngineProviderModel>>(
        'fetchProviderModels',
        (_) => const <EngineProviderModel>[
          EngineProviderModel(id: kTestLocalModel, displayName: 'Local Model'),
        ],
      );
      gw.on<EngineProvider>('importProviderShareCode', (_) {
        const imported = EngineProvider(
          id: 'imported-lmstudio',
          name: 'LM Studio',
          dialect: 'custom_openai',
          baseUrl: 'http://127.0.0.1:1234/v1',
          defaultModel: '',
          keyHint: '',
          isLocal: true,
          requiresApiKey: false,
          hasApiKey: false,
          isEnabled: true,
          isBuiltin: false,
          useServerStateCache: false,
          iconSlug: 'lmstudio',
          createdAtMs: 20,
          updatedAtMs: 20,
        );
        gw.providers.add(imported);
        return imported;
      });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_test');

      final ollama = await ctrl.createProvider(
        name: 'Ollama',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:11434/v1',
        defaultModel: '',
        iconSlug: 'ollama',
      );
      final imported = await ctrl.importProviderShareCode('bistre1:local');
      final deepseek = await ctrl.createProvider(
        name: 'DeepSeek',
        dialect: 'custom_openai',
        baseUrl: 'https://api.deepseek.com/v1',
        defaultModel: '',
        iconSlug: 'deepseek',
      );
      final groq = await ctrl.createProvider(
        name: 'Groq',
        dialect: 'custom_openai',
        baseUrl: 'https://api.groq.com/openai/v1',
        defaultModel: '',
        iconSlug: 'groq',
      );
      await t.pump();

      expect(ctrl.modelsForProvider(ollama!.id).map((m) => m.id), [
        kTestLocalModel,
      ]);
      expect(ctrl.modelsForProvider(imported!.id).map((m) => m.id), [
        kTestLocalModel,
      ]);
      expect(deepseek!.requiresApiKey, isTrue);
      expect(deepseek.isReady, isFalse);
      expect(groq!.requiresApiKey, isTrue);
      expect(groq.isReady, isFalse);
      expect(gw.callsTo('fetchProviderModels'), hasLength(2));

      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      await _tap(t, find.text('DeepSeek').first);
      final testBtn = t.widget<EngravedButton>(
        find.widgetWithText(
          EngravedButton,
          l.t(L10nKey.settingsProviderTestAction),
        ),
      );
      expect(testBtn.onPressed, isNull);

      await ctrl.saveProviderApiKey(deepseek.id, 'sk-deepseek-test-1234');
      await t.pumpAndSettle();
      expect(
        ctrl.providers.firstWhere((p) => p.id == deepseek.id).isReady,
        isTrue,
      );
      expect(gw.callsTo('fetchProviderModels'), hasLength(3));
    },
  );

  testWidgets(
    'fetching models preserves existing defaultModel and explicit activeModelId',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineProviderModel>>(
          'fetchProviderModels',
          (_) => const <EngineProviderModel>[
            EngineProviderModel(
              id: kTestReasoningModel,
              displayName: 'Test Reasoning',
            ),
          ],
        );
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_test');

      await c.fetchModelsForProvider('openai');
      expect(
        c.providers.firstWhere((p) => p.id == 'openai').defaultModel,
        kTestChatModel,
      );
      expect(c.settings.activeModelId, kTestChatModel);

      // Even if provider defaultModel is empty, an explicit activeModelId is kept.
      await gw.updateProvider(providerId: 'openai', defaultModel: '');
      c.catalog.providers = await gw.listProviders();
      await c.updateSettings(
        c.settings.copyWith(activeModelId: kTestLocalModel),
      );
      await c.fetchModelsForProvider('openai');
      expect(
        c.providers.firstWhere((p) => p.id == 'openai').defaultModel,
        kTestReasoningModel,
      );
      expect(c.settings.activeModelId, kTestLocalModel);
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
  await t.pumpAndSettle(const Duration(milliseconds: 250));
  final item = find.text(name).first;
  await t.ensureVisible(item);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
  await _tap(t, item);
  await t.ensureVisible(adv);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
  await _tap(t, adv);
  expect(
    find.text(s.t(L10nKey.settingsProviderAdvancedPageTitle, {'name': name})),
    findsOneWidget,
  );
}
