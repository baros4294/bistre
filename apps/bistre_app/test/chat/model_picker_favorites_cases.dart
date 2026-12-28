import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineProvider _provider(String id, String name, {bool isLocal = false}) =>
    EngineProvider(
      id: id,
      name: name,
      dialect: 'openai',
      baseUrl: isLocal ? 'http://127.0.0.1:11434/v1' : 'https://api.example/v1',
      defaultModel: isLocal ? 'test-local-model' : 'test-chat-model',
      keyHint: isLocal ? '' : 'sk-****',
      hasApiKey: !isLocal,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 1,
      updatedAtMs: 1,
      isLocal: isLocal,
      requiresApiKey: !isLocal,
    );

const _kVisionCatalog = EngineModelCatalogInfo(
  contextWindow: 128000,
  inputPerMtokMicros: 2500000,
  outputPerMtokMicros: 10000000,
  readsImages: true,
  readsPdf: true,
);

const _kReasoningCatalog = EngineModelCatalogInfo(
  contextWindow: 1000000,
  inputPerMtokMicros: 150000,
  outputPerMtokMicros: 600000,
  reasoning: true,
);

const _kImageCatalog = EngineModelCatalogInfo(
  writesText: false,
  writesImages: true,
);

Future<(FolioController, RecordingStubGateway)> _bootWithCatalogModels() async {
  final gw = RecordingStubGateway();
  gw.providers
    ..clear()
    ..addAll([
      _provider('cloud', 'Cloud Provider'),
      _provider('local', 'Local Provider', isLocal: true),
    ]);
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await c.lifecycleController.bootstrap('/tmp/test');
  c.catalog.modelsByProvider['cloud'] = const [
    EngineProviderModel(
      id: 'test-vision-model',
      displayName: 'test-vision-model',
      catalog: _kVisionCatalog,
    ),
    EngineProviderModel(
      id: 'test-reasoning-model',
      displayName: 'test-reasoning-model',
      catalog: _kReasoningCatalog,
    ),
    EngineProviderModel(
      id: 'test-image-model',
      displayName: 'test-image-model',
      catalog: _kImageCatalog,
    ),
  ];
  c.catalog.modelsByProvider['local'] = const [
    EngineProviderModel(
      id: 'test-local-model',
      displayName: 'test-local-model',
    ),
  ];
  return (c, gw);
}

Widget _popoverHost(
  FolioController controller, {
  VoidCallback? onDismiss,
  void Function(String providerId, String modelId)? onModelSelected,
}) {
  final link = LayerLink();
  return Stack(
    children: [
      CompositedTransformTarget(
        link: link,
        child: const SizedBox(width: 240, height: 32),
      ),
      ModelPickerPopover(
        controller: controller,
        link: link,
        onDismiss: onDismiss ?? () {},
        onModelSelected: onModelSelected,
      ),
    ],
  );
}

void registerModelPickerCatalogFavoritesTests() {
  testWidgets(
    'ModelPickerPopover renders metadata and capability badges with zero per-row FFI calls and omits local \$0',
    (t) async {
      final (c, gw) = await _bootWithCatalogModels();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      final beforeLookups = gw.callsTo('lookupModelCatalogInfo').length;

      await pumpThemed(t, _popoverHost(c), settle: true);

      expect(gw.callsTo('lookupModelCatalogInfo').length, beforeLookups);
      expect(find.text('128k'), findsOneWidget);
      expect(find.text('\$2.50 / \$10'), findsOneWidget);
      expect(find.text('1M'), findsOneWidget);
      expect(find.text('\$0.15 / \$0.60'), findsOneWidget);
      expect(find.text('Vision'), findsOneWidget);
      expect(find.text('PDF'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SliverList),
          matching: find.text('Thinking'),
        ),
        findsOneWidget,
      );
      expect(find.text('Image'), findsOneWidget);
      expect(find.textContaining('\$0 / \$0'), findsNothing);
    },
  );

  testWidgets(
    'pinning toggles Favorites without dismissing popover and persists across reload',
    (t) async {
      final (c, gw) = await _bootWithCatalogModels();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      var dismissed = 0;
      var selected = 0;

      await pumpThemed(
        t,
        _popoverHost(
          c,
          onDismiss: () => dismissed++,
          onModelSelected: (_, _) => selected++,
        ),
        settle: true,
      );

      await t.tap(
        find.byKey(const ValueKey('model_picker_pin_cloud_test-vision-model')),
      );
      await t.pumpAndSettle();

      expect(dismissed, 0);
      expect(selected, 0);
      expect(
        find.byKey(const ValueKey('model_picker_section_favorites')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('model_picker_section_all')),
        findsOneWidget,
      );

      final persisted = gw.kvMeta[kFavoriteModelsKvKey];
      expect(persisted, isNotNull);
      expect(persisted, contains('test-vision-model'));

      final reloaded = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(reloaded.dispose);
      await reloaded.lifecycleController.bootstrap('/tmp/test');
      await reloaded.modelCatalogController.loadModelPickerPrefs(force: true);
      expect(
        reloaded.catalog.isFavoriteModel('cloud', 'test-vision-model'),
        isTrue,
      );
    },
  );

  testWidgets(
    'selecting models populates bounded MRU Recent section excluding favorites',
    (t) async {
      final (c, gw) = await _bootWithCatalogModels();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      c.catalog.modelsByProvider['cloud'] = [
        for (var i = 1; i <= 7; i++)
          EngineProviderModel(
            id: 'test-model-$i',
            displayName: 'test-model-$i',
          ),
      ];

      await c.modelCatalogController.toggleFavoriteModel(
        'cloud',
        'test-model-1',
      );
      for (final id in [
        'test-model-1',
        'test-model-2',
        'test-model-3',
        'test-model-4',
        'test-model-5',
        'test-model-6',
        'test-model-7',
      ]) {
        await c.recordRecentModel('cloud', id);
      }

      expect(c.catalog.recentModels.length, kMaxRecentModels);
      expect(c.catalog.recentModels.first.modelId, 'test-model-7');

      await pumpThemed(t, _popoverHost(c), settle: true);

      expect(
        find.byKey(const ValueKey('model_picker_section_favorites')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('model_picker_section_recent')),
        findsOneWidget,
      );
      expect(find.text('test-model-7'), findsOneWidget);
      await t.scrollUntilVisible(
        find.text('test-model-3'),
        120,
        scrollable: find
            .descendant(
              of: find.byType(ModelPickerPopover),
              matching: find.byWidgetPredicate(
                (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
              ),
            )
            .first,
      );
      expect(find.text('test-model-3'), findsOneWidget);
    },
  );

  testWidgets(
    'capability search matches vision, reasoning, and image across ready providers',
    (t) async {
      final (c, gw) = await _bootWithCatalogModels();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      c.catalog.modelsByProvider['cloud'] = const [
        EngineProviderModel(
          id: 'test-alpha-model',
          displayName: 'alpha',
          catalog: _kVisionCatalog,
        ),
        EngineProviderModel(
          id: 'test-beta-model',
          displayName: 'beta',
          catalog: _kReasoningCatalog,
        ),
        EngineProviderModel(
          id: 'test-gamma-model',
          displayName: 'gamma',
          catalog: _kImageCatalog,
        ),
        EngineProviderModel(id: 'test-plain-1', displayName: 'plain-1'),
        EngineProviderModel(id: 'test-plain-2', displayName: 'plain-2'),
      ];

      await pumpThemed(t, _popoverHost(c), settle: true);

      final searchField = find
          .descendant(
            of: find.byType(ModelPickerPopover),
            matching: find.byType(EditableText),
          )
          .first;
      await t.enterText(searchField, 'vision');
      await t.pumpAndSettle();
      expect(find.text('test-alpha-model'), findsOneWidget);
      expect(find.text('test-beta-model'), findsNothing);

      await t.enterText(searchField, 'reasoning');
      await t.pumpAndSettle();
      expect(find.text('test-beta-model'), findsOneWidget);
      expect(find.text('test-alpha-model'), findsNothing);

      await t.enterText(searchField, 'image');
      await t.pumpAndSettle();
      expect(find.text('test-gamma-model'), findsOneWidget);
      expect(find.text('test-beta-model'), findsNothing);
    },
  );

  test('cached models v2 round-trips catalog metadata and refreshPrices batch-resolves without /models', () async {
    final (c, gw) = await _bootWithCatalogModels();
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });

    await c.saveCachedModels('cloud', c.catalog.modelsByProvider['cloud']!);
    final raw = gw.kvMeta['provider.cached_models:cloud'];
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, Object?>;
    expect(decoded['v'], kCachedModelsFormatVersion);

    c.catalog.modelsByProvider.remove('cloud');
    await c.modelCatalogController.ensureCachedModelsLoaded('cloud');
    final restored = c.modelsForProvider('cloud').first;
    expect(restored.catalog?.contextWindow, 128000);
    expect(restored.catalog?.readsImages, isTrue);

    const updatedCatalog = EngineModelCatalogInfo(
      contextWindow: 256000,
      inputPerMtokMicros: 1000000,
      outputPerMtokMicros: 4000000,
      readsImages: true,
    );
    gw.on<Map<String, EngineModelCatalogInfo>>(
      'resolveProviderModelCatalog',
      (_) => const {'test-vision-model': updatedCatalog},
    );
    final fetchCallsBefore = gw.callsTo('fetchProviderModels').length;
    await c.refreshPrices();

    expect(gw.callsTo('fetchProviderModels').length, fetchCallsBefore);
    expect(c.modelsForProvider('cloud').first.catalog?.contextWindow, 256000);
  });
}
