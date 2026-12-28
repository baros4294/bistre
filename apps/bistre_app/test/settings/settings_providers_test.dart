import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/provider_model_config_row.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart'
    show SettingsSubpageHeader;
import 'package:bistre_app/features/settings/shell/settings_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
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
  await c.lifecycleController.bootstrap('/tmp/bistre_test');
  final l = await pumpFresh(
    t,
    ProvidersSettingsView(controller: c),
    size: size,
    settle: true,
  );
  return (c, l);
}

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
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
      await _tap(t, find.text('OpenAI').first);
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

      await c.providerCatalogController.createProvider(
        name: 'Proxy',
        dialect: 'custom_openai',
        baseUrl: 'https://proxy.example.com/v1',
        defaultModel: 'm',
        iconSlug: 'server',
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
        await c.providerCatalogController.testProviderConnection(p.id);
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
        await _tap(t, find.text('OpenAI').first);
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

        await c.applySettingMutation(
          const EngineSettingMutation.boolValue(
            'provider_stateless_default',
            true,
          ),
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
    'Providers UI shows aligned eye icon, model removal, and format dropdown',
    (t) async {
      await withShell(t, (s) async {
        await s.controller.fetchModelsForProvider('openai');
        s.controller.openSettings();
        await t.pumpAndSettle();
        await _tap(t, find.text('OpenAI').first);
        expect(
          iconButtonByLabel(s.t(L10nKey.providerModelSettings)),
          findsOneWidget,
        );
        for (final id in const [kTestChatModel, kTestReasoningModel]) {
          expect(
            iconButtonByLabel(
              s.l10n.t(L10nKey.providerModelSettingsNamed, {'model': id}),
            ),
            findsOneWidget,
          );
        }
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

        await s.controller.modelCatalogController.removeModelForProvider(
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

        await _tap(
          t,
          find.descendant(
            of: find.byType(SettingsSubpageHeader),
            matching: find.text(s.t(L10nKey.settingsTabProviders)),
          ),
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
        ).toWireMap(),
      );
      gw.kvMeta['provider.adv:anthropic'] = jsonEncode(
        const ProviderAdvancedConfig(
          serviceTier: 'flex',
          anthropicCache1h: true,
        ).toWireMap(),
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
      await c.lifecycleController.bootstrap('/tmp/bistre_test');
      await c.providerCatalogController.saveProviderConfig(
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

      final saved = ProviderAdvancedConfig.fromWireMap(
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
    'Preset picker searches by name, dialect, and icon slug and prefills editable loopback URLs',
    (t) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_test');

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

      await t.enterText(search, 'openrouter');
      await t.pumpAndSettle();
      await _tap(
        t,
        find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.data == 'OpenRouter',
          ),
        ),
      );
      expect(
        find.descendant(
          of: panel,
          matching: find.text('https://openrouter.ai/api/v1'),
        ),
        findsOneWidget,
      );

      await t.enterText(search, 'Custom');
      await t.pumpAndSettle();
      await _tap(
        t,
        find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.data == 'Custom',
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

      final urlEditable = find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) =>
              w is EditableText &&
              w.controller.text == 'http://127.0.0.1:11434/v1',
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
      await c.lifecycleController.bootstrap('/tmp/bistre_test');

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
    'ProviderFieldRow inline error fits 320dp width at 200% text scale in RTL',
    (t) async {
      final ctrl = TextEditingController(text: 'bad'), focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });
      final l = await pumpFresh(
        t,
        Builder(
          builder: (ctx) {
            final ar = BistreLocalizations.of(ctx);
            return MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 400),
                textScaler: TextScaler.linear(2.0),
              ),
              child: SingleChildScrollView(
                child: ProviderFieldRow(
                  label: ar.t(L10nKey.settingsModelContextLimit),
                  ctrl: ctrl,
                  focus: focus,
                  placeholder: '128000',
                  errorText: ar.t(L10nKey.settingsModelInvalidLimit),
                ),
              ),
            );
          },
        ),
        size: const Size(320, 400),
        locale: 'ar',
        settle: true,
      );
      expect(t.takeException(), isNull);
      expect(find.text(l.t(L10nKey.settingsModelInvalidLimit)), findsOneWidget);
    },
  );

  testWidgets(
    'Multi-key provider hides redundant Remove key, Providers omits Default models, and Storage omits internal jargon',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<String>>(
          'getProviderApiKeys',
          (c) => (c.arg(0) as String?) == 'openai'
              ? const <String>['sk-primary-1234', 'sk-backup-5678']
              : const <String>[],
        );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.openSettings(SettingsTab.providers);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        await _tap(t, find.text('OpenAI').first);
        expect(find.byType(DefaultModelsSettingsView), findsNothing);
        expect(find.text(s.t(L10nKey.providerActionClearKey)), findsNothing);
        expect(
          find.bySemanticsLabel(
            s.t(L10nKey.providerKeyRemove, {
              'label': s.t(L10nKey.providerKeyPrimaryBadge),
            }),
          ),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel(
            s.t(L10nKey.providerKeyRemove, {'label': '#2'}),
          ),
          findsOneWidget,
        );

        c.openSettings(SettingsTab.defaultModels);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.byType(DefaultModelsSettingsView), findsOneWidget);

        c.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.text('Local storage'), findsOneWidget);
        expect(find.text('Local Storage'), findsNothing);
        expect(find.textContaining('Core v'), findsNothing);
        expect(find.textContaining('Storage format v'), findsNothing);
        expect(find.textContaining('Active:'), findsNothing);
      });
    },
  );

  testWidgets(
    'ProviderCreatePanel validates empty name and invalid URL with inline error and focus',
    (t) async {
      final gw = RecordingStubGateway();
      final (_, l) = await _pumpProviders(t, gw: gw);
      await _tap(t, find.text(l.t(L10nKey.providerAddButton)).first);
      final panel = find.byType(ProviderCreatePanel);
      Finder quillByLabel(L10nKey k) => find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) => w is QuillInput && w.semanticsLabel == l.t(k),
        ),
      );
      Finder editableIn(Finder q) =>
          find.descendant(of: q, matching: find.byType(EditableText));
      final nameField = quillByLabel(L10nKey.providerFieldName);
      final urlField = quillByLabel(L10nKey.providerFieldBaseUrl);
      final submit = find.byKey(const Key('provider_create_submit'));

      await t.enterText(editableIn(nameField), '   ');
      await t.pump();
      await tapScrolled(t, submit);
      expect(gw.callsTo('createProvider'), isEmpty);
      expect(
        t.widget<QuillInput>(nameField).errorText,
        l.t(L10nKey.providerSetupErrorName),
      );
      expect(t.widget<QuillInput>(nameField).focusNode.hasFocus, isTrue);

      await t.enterText(editableIn(nameField), 'Local Proxy');
      await t.enterText(editableIn(urlField), 'not-a-url');
      await t.pump();
      expect(t.widget<QuillInput>(nameField).errorText, isNull);

      await tapScrolled(t, submit);
      expect(gw.callsTo('createProvider'), isEmpty);
      expect(
        t.widget<QuillInput>(urlField).errorText,
        l.t(L10nKey.providerSetupErrorUrl),
      );
      expect(t.widget<QuillInput>(urlField).focusNode.hasFocus, isTrue);

      await t.enterText(editableIn(urlField), 'http://127.0.0.1:11434/v1');
      await t.pump();
      expect(t.widget<QuillInput>(urlField).errorText, isNull);
    },
  );

  testWidgets(
    'ProviderCreatePanel verifies live connectivity and offers Save without verifying fallback',
    (t) async {
      final gw = RecordingStubGateway();
      var reachable = false;
      gw.on<List<EngineProviderModel>>('fetchProviderModels', (_) {
        if (!reachable) throw StateError('diag.network.unreachable');
        return const <EngineProviderModel>[
          EngineProviderModel(id: kTestLocalModel, displayName: 'Local Model'),
        ];
      });
      gw.gate('fetchProviderModels');

      final (c, l) = await _pumpProviders(t, gw: gw);
      await _tap(t, find.text(l.t(L10nKey.providerAddButton)).first);
      final panel = find.byType(ProviderCreatePanel);
      Finder editableFor(L10nKey k) => find.descendant(
        of: find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) => w is QuillInput && w.semanticsLabel == l.t(k),
          ),
        ),
        matching: find.byType(EditableText),
      );
      final submit = find.byKey(const Key('provider_create_submit'));
      final saveAnyway = find.byKey(const Key('provider_create_save_anyway'));

      await t.enterText(editableFor(L10nKey.providerFieldName), 'Ollama');
      await t.enterText(
        editableFor(L10nKey.providerFieldBaseUrl),
        'http://127.0.0.1:11434/v1',
      );
      await t.pump();
      await t.ensureVisible(submit);
      await t.tap(submit);
      await t.pump();
      expect(find.text(l.t(L10nKey.providerSetupVerifying)), findsOneWidget);

      gw.release('fetchProviderModels');
      await t.pumpAndSettle();
      expect(gw.callsTo('deleteProvider'), isNotEmpty);
      expect(find.byKey(const Key('provider_create_error_banner')), findsOne);
      expect(saveAnyway, findsOneWidget);

      await tapScrolled(t, saveAnyway);
      expect(c.providers.any((p) => p.name == 'Ollama'), isTrue);
      expect(panel, findsNothing);

      reachable = true;
      gw.gate('fetchProviderModels');
      await _tap(
        t,
        find.descendant(
          of: find.byType(SettingsSubpageHeader),
          matching: find.text(l.t(L10nKey.settingsTabProviders)),
        ),
      );
      await _tap(t, find.text(l.t(L10nKey.providerAddButton)).first);
      await t.enterText(editableFor(L10nKey.providerFieldName), 'Local vLLM');
      await t.enterText(
        editableFor(L10nKey.providerFieldBaseUrl),
        'http://127.0.0.1:8000/v1',
      );
      await t.pump();
      await t.ensureVisible(submit);
      await t.tap(submit);
      await t.pump();
      gw.release('fetchProviderModels');
      await t.pumpAndSettle();

      final created = c.providers.firstWhere((p) => p.name == 'Local vLLM');
      expect(c.modelsForProvider(created.id).map((m) => m.id), [
        kTestLocalModel,
      ]);
      expect(panel, findsNothing);
    },
  );

  testWidgets(
    'Providers drills down into single-column Provider settings subpage with single header and Back navigation',
    (t) async {
      final (c, l) = await _pumpProviders(t);
      final active = c.activeProvider!;
      expect(find.byType(SettingsSubpageHeader), findsNothing);
      expect(
        find.descendant(
          of: find.byType(ProviderListRow),
          matching: find.text(active.name),
        ),
        findsOneWidget,
      );

      await _tap(t, find.text(active.name).first);
      expect(find.byType(SettingsSubpageHeader), findsOneWidget);
      expect(find.byType(ProviderListRow), findsNothing);
      expect(
        find.descendant(
          of: find.byType(SettingsPageHeader),
          matching: find.text(active.name),
        ),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(
          EngravedButton,
          l.t(L10nKey.settingsProviderTestAction),
        ),
        findsOneWidget,
      );

      await _tap(
        t,
        find.descendant(
          of: find.byType(SettingsSubpageHeader),
          matching: find.text(l.t(L10nKey.settingsTabProviders)),
        ),
      );
      expect(find.byType(SettingsSubpageHeader), findsNothing);
      expect(
        find.descendant(
          of: find.byType(ProviderListRow),
          matching: find.text(active.name),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'clicking Test on a provider keeps all Settings sidebar items intact before, during, and after',
    (t) async {
      final probe = Completer<List<EngineProviderModel>>();
      var failNext = false;
      final gw = wireShareCodeGateway()
        ..on<List<EngineProviderModel>>('fetchProviderModels', (_) {
          if (failNext) throw StateError('diag.provider.auth_failed');
          return probe.future;
        });
      await withShell(t, gw: gw, (s) async {
        final nav = find.byType(SearchableSettingsNav);
        void expectAllNavTabs() {
          for (final (_, key, _) in kSettingsTabs) {
            expect(
              find.descendant(of: nav, matching: find.text(s.t(key))),
              findsOneWidget,
            );
          }
        }

        s.controller.openSettings(SettingsTab.providers);
        await t.pumpAndSettle();
        await _tap(t, find.text('OpenAI').first);
        expectAllNavTabs();

        final testBtn = find.widgetWithText(
          EngravedButton,
          s.t(L10nKey.settingsProviderTestAction),
        );
        await t.tap(testBtn);
        await t.pump(const Duration(milliseconds: 50));
        expectAllNavTabs();

        probe.complete(const [
          EngineProviderModel(
            id: kTestChatModel,
            displayName: kTestChatModelName,
          ),
        ]);
        await t.pumpAndSettle();
        expectAllNavTabs();

        failNext = true;
        await t.tap(testBtn);
        await t.pumpAndSettle();
        expectAllNavTabs();
      });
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
  if (find.byType(SettingsSubpageHeader).evaluate().isNotEmpty) {
    final backBtn = find.descendant(
      of: find.byType(SettingsSubpageHeader),
      matching: find.byType(EngravedButton),
    );
    await _tap(t, backBtn.first);
    if (find.byType(SettingsSubpageHeader).evaluate().isNotEmpty) {
      await _tap(
        t,
        find
            .descendant(
              of: find.byType(SettingsSubpageHeader),
              matching: find.byType(EngravedButton),
            )
            .first,
      );
    }
  }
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
