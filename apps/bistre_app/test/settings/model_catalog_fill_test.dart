import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<
  (
    FolioController,
    BistreLocalizationController,
    ModelConfigOverride? Function(),
  )
>
_pumpModelConfig(
  WidgetTester t, {
  required RecordingStubGateway gw,
  String modelId = kTestChatModel,
}) async {
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    c.dispose();
    await gw.shutdown();
  });
  await c.lifecycleController.bootstrap('/tmp/bistre_test');
  c.openSettings();
  ModelConfigOverride? saved;
  final provider = c.providers.firstWhere((p) => p.id == 'openai');
  final l = await pumpFresh(
    t,
    SingleChildScrollView(
      child: ProviderModelConfigSubpage(
        controller: c,
        provider: provider,
        modelId: modelId,
        config: const ModelConfigOverride(),
        onBack: () {},
        onSaveOverride: (cfg) => saved = cfg,
      ),
    ),
    size: const Size(720, 1400),
    settle: true,
  );
  return (c, l, () => saved);
}

void main() {
  test(
    'EngineModelCatalogInfo detects outputKind and round-trips wire map',
    () {
      const cases = <(EngineModelCatalogInfo, String)>[
        (EngineModelCatalogInfo(), 'text'),
        (
          EngineModelCatalogInfo(
            writesImages: true,
            readsImages: true,
            reasoning: true,
            supportsTools: true,
            reasoningPerMtokMicros: 12000000,
          ),
          'text_image',
        ),
        (EngineModelCatalogInfo(writesText: false, writesAudio: true), 'audio'),
        (EngineModelCatalogInfo(readsAudio: true), 'text'),
        (EngineModelCatalogInfo(writesText: false, writesVideo: true), 'video'),
        (EngineModelCatalogInfo(writesVideo: true), 'text_video'),
        (
          EngineModelCatalogInfo(writesText: false, writesEmbeddings: true),
          'embeddings',
        ),
      ];

      for (final (info, expectedKind) in cases) {
        expect(info.detectedOutputKind, expectedKind);
        final roundTrip = EngineModelCatalogInfo.fromWireMap(info.toWireMap());
        expect(
          (
            roundTrip.detectedOutputKind,
            roundTrip.reasoningPerMtokMicros,
            roundTrip.supportsTools,
            roundTrip.writesEmbeddings,
          ),
          (
            expectedKind,
            info.reasoningPerMtokMicros,
            info.supportsTools,
            info.writesEmbeddings,
          ),
        );
      }
    },
  );

  testWidgets(
    'cold-cache first click Fill in from catalog awaits refresh and applies pricing, limits, type, and capabilities',
    (t) async {
      final refreshGate = Completer<void>();
      var catalogReady = false;
      const visionToolsInfo = EngineModelCatalogInfo(
        contextWindow: 256000,
        maxOutputTokens: 32768,
        inputPerMtokMicros: 2500000,
        outputPerMtokMicros: 10000000,
        cachedInputPerMtokMicros: 625000,
        cacheWritePerMtokMicros: 3125000,
        cacheWrite1hPerMtokMicros: 5000000,
        reasoningPerMtokMicros: 15000000,
        reasoning: true,
        supportsTools: true,
        readsImages: true,
        readsPdf: true,
        writesImages: true,
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineModelCatalogInfo?>(
          'lookupModelCatalogInfo',
          (_) => catalogReady ? visionToolsInfo : null,
        )
        ..on<void>('refreshPrices', (_) async {
          await refreshGate.future;
          catalogReady = true;
        });

      final (c, l, saved) = await _pumpModelConfig(t, gw: gw);
      final fillBtn = find.widgetWithText(
        EngravedButton,
        l.t(L10nKey.settingsModelFillCatalog),
      );
      await t.tap(fillBtn);
      await t.pump();
      expect(gw.callsTo('refreshPrices').length, 1);
      expect(c.toast.value, isNull);

      refreshGate.complete();
      await t.pumpAndSettle();

      expect(c.toast.value?.key, L10nKey.toastCatalogFilled);
      expect(
        find.byKey(const ValueKey('model_catalog_capabilities')),
        findsOne,
      );
      expect(
        find.text(l.t(L10nKey.settingsModelOutputTextImage)),
        findsOneWidget,
      );
      expect(find.text(l.t(L10nKey.chatModelCapTools)), findsOneWidget);
      expect(find.text(l.t(L10nKey.chatModelCapReasoning)), findsOneWidget);

      await tapScrolled(
        t,
        find.widgetWithText(EngravedButton, l.t(L10nKey.threadSave)),
      );
      final out = saved();
      expect(
        (out?.contextLimit, out?.maxOutputTokens, out?.outputKind),
        (256000, 32768, 'text_image'),
      );
      expect(
        (out?.inputPerMillion, out?.outputPerMillion, out?.reasoningPerMillion),
        ('2.50', '10.00', '15.00'),
      );
    },
  );

  testWidgets(
    'Fill in from catalog surfaces network error diagnostic without false not-found toast',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (_) => null)
        ..on<void>(
          'refreshPrices',
          (_) => throw StateError('diag.network.unreachable'),
        );

      final (c, l, _) = await _pumpModelConfig(t, gw: gw);
      await tapScrolled(
        t,
        find.widgetWithText(
          EngravedButton,
          l.t(L10nKey.settingsModelFillCatalog),
        ),
      );

      expect(c.session.settingsDiagnostic, isNotNull);
      expect(c.toast.value?.key, isNot(L10nKey.toastCatalogNotFound));
      expect(c.toast.value?.key, isNot(L10nKey.toastCatalogFilled));
    },
  );

  testWidgets(
    'Fill in from catalog detects audio TTS, STT, video, and embedding model types',
    (t) async {
      const entries = <String, (EngineModelCatalogInfo, String, L10nKey)>{
        'tts-1': (
          EngineModelCatalogInfo(
            contextWindow: 4096,
            maxOutputTokens: 4096,
            writesText: false,
            writesAudio: true,
          ),
          'audio',
          L10nKey.chatModelCapAudio,
        ),
        'whisper-1': (
          EngineModelCatalogInfo(
            contextWindow: 16000,
            maxOutputTokens: 4096,
            readsAudio: true,
          ),
          'text',
          L10nKey.chatModelCapAudio,
        ),
        'veo-3': (
          EngineModelCatalogInfo(
            contextWindow: 32000,
            maxOutputTokens: 8192,
            writesText: false,
            writesVideo: true,
          ),
          'video',
          L10nKey.chatModelCapVideo,
        ),
        'text-embedding-3-large': (
          EngineModelCatalogInfo(
            contextWindow: 8192,
            maxOutputTokens: 4096,
            inputPerMtokMicros: 130000,
            writesText: false,
            writesEmbeddings: true,
          ),
          'embeddings',
          L10nKey.chatModelCapEmbeddings,
        ),
      };

      for (final MapEntry(key: modelId, value: (info, wantKind, wantCap))
          in entries.entries) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (_) => info);
        final (_, l, saved) = await _pumpModelConfig(
          t,
          gw: gw,
          modelId: modelId,
        );
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            l.t(L10nKey.settingsModelFillCatalog),
          ),
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('model_catalog_capabilities')),
            matching: find.text(l.t(wantCap)),
          ),
          findsOneWidget,
        );
        await tapScrolled(
          t,
          find.widgetWithText(EngravedButton, l.t(L10nKey.threadSave)),
        );
        expect(saved()?.outputKind, wantKind);
      }
    },
  );

  testWidgets(
    'selecting a default model in provider settings auto-fills catalog metadata on cold cache',
    (t) async {
      final refreshGate = Completer<void>();
      var catalogReady = false;
      const proInfo = EngineModelCatalogInfo(
        contextWindow: 256000,
        maxOutputTokens: 32768,
        inputPerMtokMicros: 2500000,
        outputPerMtokMicros: 10000000,
        reasoningPerMtokMicros: 15000000,
        reasoning: true,
        supportsTools: true,
        readsImages: true,
        writesImages: true,
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineModelCatalogInfo?>(
          'lookupModelCatalogInfo',
          (c) => catalogReady && c.arg(1) == kTestProModel ? proInfo : null,
        )
        ..on<void>('refreshPrices', (_) async {
          await refreshGate.future;
          catalogReady = true;
        });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('/tmp/bistre_test');
      c.openSettings();
      c.catalog.modelsByProvider['openai'] = const <EngineProviderModel>[
        EngineProviderModel(id: kTestChatModel, displayName: kTestChatModel),
        EngineProviderModel(id: kTestProModel, displayName: kTestProModel),
      ];
      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: c),
        size: const Size(1280, 960),
        settle: true,
      );
      await tapScrolled(t, find.text('OpenAI').first);
      await tapScrolled(t, find.text(kTestProModel).first);
      expect(gw.callsTo('refreshPrices').length, 1);

      refreshGate.complete();
      await t.pumpAndSettle();

      expect(c.session.settingsDiagnostic, isNull);
      expect(c.toast.value?.key, isNot(L10nKey.toastCatalogNotFound));
      final adv = ProviderAdvancedConfig.fromWireMap(
        jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
      );
      final ov = adv.modelOverrides[kTestProModel];
      expect(
        (ov?.contextLimit, ov?.maxOutputTokens, ov?.outputKind),
        (256000, 32768, 'text_image'),
      );
      expect((ov?.inputPerMillion, ov?.reasoningPerMillion), ('2.50', '15.00'));
      expect(
        (c.activeModelInfo?.readsImages, c.activeModelInfo?.supportsTools),
        (true, true),
      );

      await tapScrolled(
        t,
        iconButtonByLabel(l.t(L10nKey.providerModelSettings)),
      );
      await t.pumpAndSettle();
      expect(
        find.text(l.t(L10nKey.settingsModelOutputTextImage)),
        findsOneWidget,
      );
      expect(find.text(l.t(L10nKey.chatModelCapVision)), findsOneWidget);
      expect(find.text(l.t(L10nKey.chatModelCapTools)), findsOneWidget);
      expect(find.text(l.t(L10nKey.chatModelCapReasoning)), findsOneWidget);
    },
  );

  test(
    'rapid default model switches ignore stale in-flight catalog lookups',
    () async {
      final slowMini = Completer<EngineModelCatalogInfo?>();
      const miniInfo = EngineModelCatalogInfo(
        contextWindow: 16000,
        maxOutputTokens: 2048,
        writesText: false,
        writesAudio: true,
      );
      const proInfo = EngineModelCatalogInfo(
        contextWindow: 512000,
        maxOutputTokens: 16384,
        writesText: false,
        writesVideo: true,
        supportsTools: true,
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (c) {
          if (c.arg(1) == kTestMiniModel) return slowMini.future;
          if (c.arg(1) == kTestProModel) return proInfo;
          return null;
        });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        if (!slowMini.isCompleted) slowMini.complete(null);
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('/tmp/bistre_test');

      await c.providerCatalogController.setActiveProviderAndModel(
        'openai',
        kTestMiniModel,
      );
      await c.providerCatalogController.setActiveProviderAndModel(
        'openai',
        kTestProModel,
      );
      await Future<void>.delayed(Duration.zero);
      slowMini.complete(miniInfo);
      await Future<void>.delayed(Duration.zero);

      final adv = ProviderAdvancedConfig.fromWireMap(
        jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
      );
      expect(adv.modelOverrides.containsKey(kTestMiniModel), isFalse);
      expect(
        (
          adv.modelOverrides[kTestProModel]?.contextLimit,
          adv.modelOverrides[kTestProModel]?.outputKind,
        ),
        (512000, 'video'),
      );
      expect(
        (c.activeContextLimit, c.activeModelInfo?.writesVideo),
        (512000, true),
      );
      expect(c.activeModelInfo?.writesAudio, isFalse);
    },
  );

  test('Default Models selection auto-fills catalog and offline auto-fill does not surface error banner', () async {
    const ttsInfo = EngineModelCatalogInfo(
      contextWindow: 4096,
      maxOutputTokens: 4096,
      writesText: false,
      writesAudio: true,
    );
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineModelCatalogInfo?>(
        'lookupModelCatalogInfo',
        (c) => c.arg(1) == kTestTtsModel ? ttsInfo : null,
      )
      ..on<void>(
        'refreshPrices',
        (_) => throw StateError('diag.network.unreachable'),
      );
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });
    await c.lifecycleController.bootstrap('/tmp/bistre_test');
    c.openSettings();

    await c.modelCatalogController.saveDefaultModels(
      const DefaultModelsConfig(
        globalProviderId: 'openai',
        globalModelId: kTestTtsModel,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final adv = ProviderAdvancedConfig.fromWireMap(
      jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
    );
    expect(
      (
        adv.modelOverrides[kTestTtsModel]?.contextLimit,
        adv.modelOverrides[kTestTtsModel]?.outputKind,
      ),
      (4096, 'audio'),
    );
    expect(
      c.catalog.catalogInfoFor('openai', kTestTtsModel)?.writesAudio,
      isTrue,
    );

    await c.providerCatalogController.setActiveProviderAndModel(
      'openai',
      'custom-offline-model',
    );
    await Future<void>.delayed(Duration.zero);
    expect(c.session.settingsDiagnostic, isNull);
    expect(c.toast.value?.key, isNot(L10nKey.toastCatalogNotFound));
  });

  testWidgets(
    'selecting a model in the composer bar model selector auto-fills catalog metadata on cold cache',
    (t) async {
      final refreshGate = Completer<void>();
      var catalogReady = false;
      const proInfo = EngineModelCatalogInfo(
        contextWindow: 256000,
        maxOutputTokens: 32768,
        inputPerMtokMicros: 2500000,
        outputPerMtokMicros: 10000000,
        reasoningPerMtokMicros: 15000000,
        reasoning: true,
        supportsTools: true,
        readsImages: true,
        writesImages: true,
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineModelCatalogInfo?>(
          'lookupModelCatalogInfo',
          (c) => catalogReady && c.arg(1) == kTestProModel ? proInfo : null,
        )
        ..on<int?>('modelContextTokens', (_) => null)
        ..on<void>('refreshPrices', (_) async {
          await refreshGate.future;
          catalogReady = true;
        });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('/tmp/bistre_test');
      c.catalog.modelsByProvider['openai'] = const <EngineProviderModel>[
        EngineProviderModel(id: kTestChatModel, displayName: kTestChatModel),
        EngineProviderModel(id: kTestProModel, displayName: kTestProModel),
      ];
      await pumpFresh(
        t,
        Align(
          alignment: Alignment.bottomLeft,
          child: ListenableBuilder(
            listenable: c.stores.composer,
            builder: (_, _) => ComposerModelPill(controller: c),
          ),
        ),
        size: const Size(960, 720),
        settle: true,
      );

      await t.tap(find.byKey(const Key('composer_model_switcher')));
      await t.pumpAndSettle();
      await t.tap(find.text(kTestProModel).first);
      await t.pump();
      expect(gw.callsTo('refreshPrices').length, 1);

      refreshGate.complete();
      await t.pumpAndSettle();

      expect((c.session.settingsDiagnostic, c.lastDiagnosticKey), (null, null));
      expect(c.toast.value?.key, isNot(L10nKey.toastCatalogNotFound));
      final adv = ProviderAdvancedConfig.fromWireMap(
        jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
      );
      final ov = adv.modelOverrides[kTestProModel];
      expect(
        (ov?.contextLimit, ov?.maxOutputTokens, ov?.outputKind),
        (256000, 32768, 'text_image'),
      );
      expect(
        (ov?.inputPerMillion, ov?.outputPerMillion, ov?.reasoningPerMillion),
        ('2.50', '10.00', '15.00'),
      );
      expect(
        (
          c.activeContextLimit,
          c.activeModelInfo?.reasoning,
          c.activeModelInfo?.supportsTools,
          c.activeModelInfo?.readsImages,
          c.activeModelInfo?.writesImages,
        ),
        (256000, true, true, true, true),
      );
      expect(find.textContaining('\u00B7'), findsOneWidget);
    },
  );

  test('rapid composer bar model switches ignore stale lookups and stale context fetches', () async {
    final slowMini = Completer<EngineModelCatalogInfo?>();
    final slowContext = Completer<int?>();
    const miniInfo = EngineModelCatalogInfo(
      contextWindow: 16000,
      maxOutputTokens: 2048,
      writesText: false,
      writesAudio: true,
    );
    const proInfo = EngineModelCatalogInfo(
      contextWindow: 512000,
      maxOutputTokens: 16384,
      writesText: false,
      writesVideo: true,
      supportsTools: true,
    );
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (c) {
        if (c.arg(1) == kTestMiniModel) return slowMini.future;
        if (c.arg(1) == kTestProModel) return proInfo;
        return null;
      })
      ..on<int?>('modelContextTokens', (_) => slowContext.future);
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      if (!slowMini.isCompleted) slowMini.complete(null);
      if (!slowContext.isCompleted) slowContext.complete(null);
      c.dispose();
      await gw.shutdown();
    });
    await c.lifecycleController.bootstrap('/tmp/bistre_test');

    await c.providerCatalogController.setActiveProviderAndModel(
      'openai',
      kTestMiniModel,
      forOpenChat: true,
    );
    // Trigger composer context fetch while mini is active, then switch rapidly to pro.
    expect(c.activeContextLimitOrFetch, isNull);
    await c.providerCatalogController.setActiveProviderAndModel(
      'openai',
      kTestProModel,
      forOpenChat: true,
    );
    expect(c.activeContextLimitOrFetch, isNull);
    await Future<void>.delayed(Duration.zero);
    slowMini.complete(miniInfo);
    slowContext.complete(null);
    await Future<void>.delayed(Duration.zero);

    final adv = ProviderAdvancedConfig.fromWireMap(
      jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
    );
    expect(adv.modelOverrides.containsKey(kTestMiniModel), isFalse);
    expect(
      (
        adv.modelOverrides[kTestProModel]?.contextLimit,
        adv.modelOverrides[kTestProModel]?.outputKind,
      ),
      (512000, 'video'),
    );
    expect(
      (
        c.activeContextLimit,
        c.activeModelInfo?.writesVideo,
        c.activeModelInfo?.writesAudio,
      ),
      (512000, true, false),
    );
  });

  test('composer bar auto-fill populates missing catalog fields without overwriting custom overrides', () async {
    const proInfo = EngineModelCatalogInfo(
      contextWindow: 256000,
      maxOutputTokens: 32768,
      inputPerMtokMicros: 2500000,
      outputPerMtokMicros: 10000000,
      writesImages: true,
    );
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineModelCatalogInfo?>(
        'lookupModelCatalogInfo',
        (c) => c.arg(1) == kTestProModel ? proInfo : null,
      );
    gw.kvMeta['provider.adv:openai'] = jsonEncode(
      const ProviderAdvancedConfig(
        modelOverrides: <String, ModelConfigOverride>{
          kTestProModel: ModelConfigOverride(
            contextLimit: 64000,
            inputPerMillion: '1.25',
          ),
        },
      ).toWireMap(),
    );
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });
    await c.lifecycleController.bootstrap('/tmp/bistre_test');

    await c.providerCatalogController.setActiveProviderAndModel(
      'openai',
      kTestProModel,
      forOpenChat: true,
    );
    await Future<void>.delayed(Duration.zero);

    final adv = ProviderAdvancedConfig.fromWireMap(
      jsonDecode(gw.kvMeta['provider.adv:openai']!) as Map<String, Object?>,
    );
    final ov = adv.modelOverrides[kTestProModel];
    expect(
      (ov?.contextLimit, ov?.maxOutputTokens, ov?.outputKind),
      (64000, 32768, 'text_image'),
    );
    expect((ov?.inputPerMillion, ov?.outputPerMillion), ('1.25', '10.00'));
  });
}
