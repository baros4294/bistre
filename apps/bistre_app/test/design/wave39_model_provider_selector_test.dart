import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_metadata.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/providers/provider_model_config_row.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineProvider _provider(int index) {
  final id = 'prov-${index.toString().padLeft(2, '0')}';
  return EngineProvider(
    id: id,
    name: 'Provider ${index.toString().padLeft(2, '0')}',
    dialect: index.isEven ? 'openai' : 'gemini',
    baseUrl: 'https://api.example$index.test/v1',
    defaultModel: '$id-model-000',
    keyHint: 'sk-****',
    hasApiKey: true,
    isEnabled: true,
    isBuiltin: false,
    useServerStateCache: false,
    createdAtMs: 1,
    updatedAtMs: 1,
  );
}

List<EngineProviderModel> _syntheticModels(int count, {String prefix = 'm'}) =>
    List<EngineProviderModel>.generate(count, (i) {
      return EngineProviderModel(
        id: '$prefix-model-${i.toString().padLeft(3, '0')}',
        displayName: '$prefix-model-${i.toString().padLeft(3, '0')}',
        catalog: EngineModelCatalogInfo(
          contextWindow: i.isEven ? 128000 : 1000000,
          inputPerMtokMicros: i.isEven ? 2500000 : 150000,
          outputPerMtokMicros: i.isEven ? 10000000 : 600000,
          readsImages: i % 2 == 0,
          readsPdf: i % 4 == 0,
          reasoning: i % 3 == 0,
          writesImages: i % 5 == 0,
        ),
      );
    });

Future<(FolioController, RecordingStubGateway)> _bootScaledCatalog({
  int providerCount = 22,
  int modelsPerProvider = 6,
}) async {
  final gw = RecordingStubGateway();
  gw.providers
    ..clear()
    ..addAll(List<EngineProvider>.generate(providerCount, _provider));
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await c.lifecycleController.bootstrap('/tmp/test');
  for (var i = 0; i < providerCount; i++) {
    final id = 'prov-${i.toString().padLeft(2, '0')}';
    c.catalog.modelsByProvider[id] = _syntheticModels(
      modelsPerProvider,
      prefix: id,
    );
  }
  return (c, gw);
}

Widget _popoverHarness(
  FolioController c, {
  VoidCallback? onDismiss,
  void Function(String providerId, String modelId)? onSelected,
}) {
  final link = LayerLink();
  final anchorKey = GlobalKey();
  return Stack(
    children: [
      Align(
        alignment: AlignmentDirectional.bottomStart,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: CompositedTransformTarget(
            link: link,
            child: SizedBox(key: anchorKey, width: 220, height: 34),
          ),
        ),
      ),
      ModelPickerPopover(
        controller: c,
        link: link,
        anchorKey: anchorKey,
        onDismiss: onDismiss ?? () {},
        onModelSelected: onSelected,
      ),
    ],
  );
}

void main() {
  testWidgets(
    'ModelPickerPopover scales to 120+ models and 20+ providers with virtualized hairlines, tabular ledger, and keyboard nav',
    (t) async {
      final (c, gw) = await _bootScaledCatalog();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      var selectedCalls = 0;
      var dismissedCalls = 0;

      await pumpThemed(
        t,
        _popoverHarness(
          c,
          onDismiss: () => dismissedCalls++,
          onSelected: (_, _) => selectedCalls++,
        ),
        settle: true,
      );

      // 22 * 6 = 132 models rendered via virtualized SliverList with FolioDivider hairlines.
      expect(find.byType(SliverList), findsOneWidget);
      expect(find.byType(FolioDivider), findsWidgets);
      expect(find.text('132'), findsOneWidget);
      expect(find.text('128k'), findsWidgets);
      expect(find.text('\$2.50 / \$10'), findsWidgets);

      // Verify zero bordered pill-soup around capability indicators.
      final visionLabel = find.text('Vision').first;
      final pillDecorations = t
          .widgetList<DecoratedBox>(
            find.ancestor(of: visionLabel, matching: find.byType(DecoratedBox)),
          )
          .where((d) {
            final dec = d.decoration;
            if (dec is! BoxDecoration) return false;
            final b = dec.border;
            return b is Border &&
                b.top.width > 0 &&
                b.bottom.width > 0 &&
                b.left.width > 0 &&
                b.right.width > 0 &&
                dec.borderRadius == BorderRadius.circular(999);
          });
      expect(pillDecorations, isEmpty);

      // Fuzzy search narrows count with tabular matched/total readout.
      await t.enterText(find.byType(EditableText).first, 'prov-15-model-002');
      await t.pumpAndSettle();
      expect(find.text('1 / 132'), findsOneWidget);

      // Keyboard ArrowDown + Enter selects the matched model.
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(selectedCalls, 1);

      // Escape dismisses cleanly.
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(dismissedCalls, greaterThanOrEqualTo(1));
    },
  );

  testWidgets(
    'Searchable BistreDropdown and VerticalFuzzyPicker virtualize 30+ items with hairlines, tabular count, and keyboard nav',
    (t) async {
      String pickedDropdown = 'p-00';
      String pickedFuzzy = 'f-00';
      final options = List<BistreDropdownOption<String>>.generate(
        30,
        (i) => BistreDropdownOption<String>(
          value: 'p-${i.toString().padLeft(2, '0')}',
          label: 'Provider ${i.toString().padLeft(2, '0')}',
          searchTerms: <String>['dialect-$i'],
        ),
      );
      final fuzzyItems = List<String>.generate(
        30,
        (i) => 'f-${i.toString().padLeft(2, '0')}',
      );

      await pumpThemed(
        t,
        StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BistreDropdown<String>(
                selected: pickedDropdown,
                options: options,
                searchable: true,
                onSelected: (String v) => setState(() => pickedDropdown = v),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: 320,
                child: VerticalFuzzyPicker<String>(
                  items: fuzzyItems,
                  searchFieldsOf: (String s) => <String>[s],
                  labelOf: (String s) => 'Family $s',
                  isSelected: (String s) => s == pickedFuzzy,
                  searchPlaceholder: 'Search families',
                  onSelected: (String s) => setState(() => pickedFuzzy = s),
                ),
              ),
            ],
          ),
        ),
        settle: true,
      );

      expect(find.text('30'), findsOneWidget);
      expect(find.byType(FolioDivider), findsWidgets);

      // Open searchable BistreDropdown and filter to item 24.
      await t.tap(find.text('Provider 00'));
      await t.pumpAndSettle();
      expect(find.text('30'), findsNWidgets(2));
      await t.enterText(
        find.byKey(const ValueKey<String>('bistre_dropdown_search_input')),
        'dialect-24',
      );
      await t.pumpAndSettle();
      expect(find.text('1 / 30'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(pickedDropdown, 'p-24');
    },
  );

  testWidgets(
    'ProviderModelsList virtualizes 120 models with tabular match count, ledger columns, and keyboard selection',
    (t) async {
      final models = _syntheticModels(120, prefix: 'oa');
      final filterCtrl = TextEditingController();
      final filterFocus = FocusNode();
      addTearDown(() {
        filterCtrl.dispose();
        filterFocus.dispose();
      });
      var selectedId = models.first.id;
      var shown = models;

      await pumpThemed(
        t,
        StatefulBuilder(
          builder: (context, setState) => SizedBox(
            width: 540,
            child: ProviderModelsList(
              providerId: 'openai',
              selectedModelId: selectedId,
              models: shown,
              totalCount: models.length,
              filterCtrl: filterCtrl,
              filterFocus: filterFocus,
              onFilterChanged: (q) => setState(() {
                final needle = q.trim().toLowerCase();
                shown = needle.isEmpty
                    ? models
                    : models
                          .where((m) => m.id.toLowerCase().contains(needle))
                          .toList();
              }),
              onSelectModel: (id) => setState(() => selectedId = id),
              onConfigureModel: (_) {},
              onHideModel: (_) {},
            ),
          ),
        ),
        settle: true,
      );

      expect(find.byType(ListView), findsOneWidget);
      expect(find.text('120'), findsOneWidget);
      expect(find.text('128k'), findsWidgets);

      await t.enterText(find.byType(EditableText), 'oa-model-042');
      await t.pumpAndSettle();
      expect(find.text('1 / 120'), findsOneWidget);

      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(selectedId, 'oa-model-042');
    },
  );

  testWidgets(
    'Model ledger and selector render cleanly across all 4 themes, High Contrast, Arabic RTL, Vietnamese, 320dp, and 200% scale',
    (t) async {
      final (c, gw) = await _bootScaledCatalog(
        providerCount: 3,
        modelsPerProvider: 4,
      );
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });

      final presets = <BistreThemeData>[
        for (final p in BistreThemePreset.presets) p.theme,
        BistreThemeData.resolve(
          isDark: false,
          themeId: 'day',
          highContrast: true,
          reducedEffects: true,
        ),
        BistreThemeData.resolve(
          isDark: true,
          themeId: 'night',
          highContrast: true,
          reducedEffects: true,
        ),
      ];

      for (final preset in presets) {
        await pumpThemed(
          t,
          _popoverHarness(c),
          theme: preset,
          size: const Size(1024, 720),
          settle: true,
        );
        expect(t.takeException(), isNull);
      }

      // Narrow 320dp phone at 200% text scale in Arabic RTL and Vietnamese.
      for (final lang in const ['ar', 'vi']) {
        await pumpThemed(
          t,
          _popoverHarness(c),
          locale: lang,
          textScale: 2.0,
          size: const Size(320, 680),
          settle: true,
        );
        expect(t.takeException(), isNull);
      }

      // Verify activeRailDecoration uses a clean rounded-rectangle hairline frame.
      final deco = activeRailDecoration(
        BistreThemeData.warmSepia,
        selected: true,
      );
      final border = deco.border as Border;
      expect(border.top.width, 1.0);
      expect(deco.borderRadius, BistreRadius.control);
    },
  );
}
