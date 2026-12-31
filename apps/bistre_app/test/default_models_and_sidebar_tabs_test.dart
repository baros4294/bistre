import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/folio_surface_deck.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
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

class _MountCounter extends StatefulWidget {
  const _MountCounter({required this.label, required this.onInit});

  final String label;
  final VoidCallback onInit;

  @override
  State<_MountCounter> createState() => _MountCounterState();
}

class _MountCounterState extends State<_MountCounter> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => Text(widget.label);
}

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

      h.controller.openSettings(SettingsTab.defaultModels);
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

      h.controller.openSettings(SettingsTab.defaultModels);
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

  testWidgets(
    'BistreSegmentedControl settles without post-glide EaseDecoration reflash',
    (tester) async {
      var selected = SidebarTab.chat;
      var selectCalls = 0;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemePreset.tryById('day')!.theme,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 240,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    setHostState = setState;
                    return BistreSegmentedControl<SidebarTab>(
                      expand: true,
                      selected: selected,
                      onSelected: (tab) {
                        selectCalls++;
                        setState(() => selected = tab);
                      },
                      options: const [
                        BistreSegmentedOption(
                          value: SidebarTab.assistant,
                          label: 'Assistant',
                        ),
                        BistreSegmentedOption(
                          value: SidebarTab.chat,
                          label: 'Chat',
                        ),
                        BistreSegmentedOption(
                          value: SidebarTab.pinned,
                          label: 'Pinned',
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Clicking the already-selected tab must not re-fire onSelected.
      await tester.tap(find.text('Chat'));
      await tester.pump();
      expect(selectCalls, 0);

      // Click Pinned with a mouse pointer (leaving hover active on Pinned).
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      final pinnedCenter = tester.getCenter(find.text('Pinned'));
      await gesture.moveTo(pinnedCenter);
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.down(pinnedCenter);
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump();
      expect(selectCalls, 1);

      // While gliding, the Pinned tile EaseDecoration must snap (no 80 ms fade-in).
      final pinnedTile = find.ancestor(
        of: find.text('Pinned'),
        matching: find.byType(EaseDecoration),
      );
      expect(tester.widget<EaseDecoration>(pinnedTile).snap, isTrue);

      // Step through the spring until glide stops and verify no post-glide
      // EaseDecoration animation starts after the resting pill appears.
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      final settledBg =
          (tester.widget<EaseDecoration>(pinnedTile).decoration
                  as BoxDecoration)
              .color;
      expect(settledBg, isNotNull);

      // Unrelated parent rebuild must not restart animation or alter selection.
      setHostState(() {});
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.widget<EaseDecoration>(pinnedTile).snap, isFalse);
      expect(selectCalls, 1);
    },
  );

  testWidgets(
    'FolioSurfaceDeck.indexed preserves tab child state across switches without remount',
    (tester) async {
      var activeIndex = 1;
      var assistantMounts = 0;
      var chatMounts = 0;
      var pinnedMounts = 0;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemePreset.tryById('day')!.theme,
            child: SizedBox(
              width: 240,
              height: 400,
              child: StatefulBuilder(
                builder: (_, setState) {
                  setHostState = setState;
                  return FolioSurfaceDeck.indexed(
                    index: activeIndex,
                    itemCount: 3,
                    slidePixels: 6.0,
                    itemBuilder: (_, i) => switch (i) {
                      0 => _MountCounter(
                        label: 'AssistantBody',
                        onInit: () => assistantMounts++,
                      ),
                      1 => _MountCounter(
                        label: 'ChatBody',
                        onInit: () => chatMounts++,
                      ),
                      _ => _MountCounter(
                        label: 'PinnedBody',
                        onInit: () => pinnedMounts++,
                      ),
                    },
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(chatMounts, 1);

      setHostState(() => activeIndex = 0);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(assistantMounts, 1);
      expect(chatMounts, 1);

      setHostState(() => activeIndex = 2);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(pinnedMounts, 1);

      setHostState(() => activeIndex = 1);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(assistantMounts, 1);
      expect(chatMounts, 1);
      expect(pinnedMounts, 1);
    },
  );
}
