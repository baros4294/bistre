import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

List<EngineProviderModel> _manySyntheticModels() => <EngineProviderModel>[
  for (var i = 1; i <= 12; i++)
    EngineProviderModel(
      id: 'vendor/synthetic-long-model-name-$i-preview',
      displayName: 'Synthetic Long Model Name $i Preview',
      catalog: const EngineModelCatalogInfo(
        contextWindow: 128000,
        inputPerMtokMicros: 1250000,
        outputPerMtokMicros: 5000000,
        readsImages: true,
        supportsTools: true,
      ),
    ),
];

RecordingStubGateway _gatewayWithManyModels() {
  final models = _manySyntheticModels();
  return RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProviderModel>>('listCachedProviderModels', (_) => models)
    ..on<List<EngineProviderModel>>('fetchProviderModels', (_) => models);
}

void main() {
  testWidgets(
    'Default models trigger and opened ModelPickerPopover are generously sized',
    (tester) async {
      final h = await ShellHarness.pump(
        tester,
        gateway: _gatewayWithManyModels(),
      );
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(DefaultModelsSettingsView), findsOneWidget);

      final providerDd = find.byKey(
        const ValueKey('default_models_global_provider_dropdown'),
      );
      final modelField = find.byType(ModelPickerField).first;
      final providerSize = tester.getSize(providerDd);
      final modelSize = tester.getSize(modelField);

      expect(providerSize.width, greaterThanOrEqualTo(320));
      expect(modelSize.width, greaterThanOrEqualTo(320));
      expect(
        (providerSize.width - modelSize.width).abs(),
        lessThanOrEqualTo(1),
      );
      expect(providerSize.height, greaterThanOrEqualTo(38));
      expect(modelSize.height, greaterThanOrEqualTo(38));

      await tester.tap(modelField);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final popover = find.byKey(
        const ValueKey<String>('model_picker_popover'),
      );
      expect(popover, findsOneWidget);
      final popSize = tester.getSize(popover);
      expect(popSize.width, greaterThanOrEqualTo(420));
      expect(popSize.height, greaterThanOrEqualTo(340));

      final listFinder = find.descendant(
        of: popover,
        matching: find.byType(ListView),
      );
      expect(tester.getSize(listFinder).height, greaterThanOrEqualTo(280));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Default models dropdown clamps cleanly on narrow phone viewport at 200% text scale',
    (tester) async {
      final h = await ShellHarness.pump(
        tester,
        gateway: _gatewayWithManyModels(),
        layout: ShellLayout.phone,
        textScale: 2.0,
      );
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final modelField = find.byType(ModelPickerField).first;
      await tester.ensureVisible(modelField);
      await tester.tap(modelField);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      final popover = find.byKey(
        const ValueKey<String>('model_picker_popover'),
      );
      expect(popover, findsOneWidget);
      final rect = tester.getRect(popover);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(ShellLayout.phone.size.width));
      expect(tester.takeException(), isNull);
    },
  );
}
