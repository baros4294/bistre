import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_metadata.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/chat/overlays/diff_review_workbench.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const Size _kDesktopSize = Size(1280, 800);
const Size _kMobileSize = Size(390, 844);
const int _kBaseTs = 1775485800000;

const Map<String, List<EngineProviderModel>>
_kSeedModels = <String, List<EngineProviderModel>>{
  'prov_alpha': <EngineProviderModel>[
    EngineProviderModel(
      id: 'acme/vision-alpha',
      displayName: 'Vision Alpha',
      catalog: EngineModelCatalogInfo(
        contextWindow: 128000,
        readsImages: true,
        supportsTools: true,
      ),
    ),
    EngineProviderModel(
      id: 'acme/text-fast',
      displayName: 'Text Fast',
      catalog: EngineModelCatalogInfo(contextWindow: 64000),
    ),
    EngineProviderModel(
      id: 'nova/vision-lite',
      displayName: 'Vision Lite',
      catalog: EngineModelCatalogInfo(contextWindow: 128000, readsImages: true),
    ),
  ],
  'prov_beta': <EngineProviderModel>[
    EngineProviderModel(
      id: 'nova/reason-local',
      displayName: 'Reason Local',
      catalog: EngineModelCatalogInfo(contextWindow: 32000, reasoning: true),
    ),
  ],
};

RecordingStubGateway _seedModelPickerGateway() {
  final gw = RecordingStubGateway();
  gw.providers
    ..clear()
    ..addAll(const <EngineProvider>[
      EngineProvider(
        id: 'prov_alpha',
        name: 'Alpha Cloud',
        dialect: 'openai',
        baseUrl: 'https://alpha.example/v1',
        defaultModel: 'acme/vision-alpha',
        keyHint: '...test',
        hasApiKey: true,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: _kBaseTs,
        updatedAtMs: _kBaseTs,
      ),
      EngineProvider(
        id: 'prov_beta',
        name: 'Beta Local',
        dialect: 'openai',
        baseUrl: 'http://127.0.0.1:11434/v1',
        defaultModel: 'nova/reason-local',
        keyHint: '',
        hasApiKey: false,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: _kBaseTs,
        updatedAtMs: _kBaseTs,
        isLocal: true,
        requiresApiKey: false,
      ),
    ]);
  return gw;
}

Widget _anchoredModelPicker(
  FolioController ctrl, {
  required VoidCallback onDismiss,
  void Function(String providerId, String modelId)? onSelected,
}) {
  final link = LayerLink();
  final anchorKey = GlobalKey();
  return Stack(
    children: <Widget>[
      Positioned(
        top: 16,
        left: 24,
        child: CompositedTransformTarget(
          link: link,
          child: SizedBox(key: anchorKey, width: 160, height: 32),
        ),
      ),
      ModelPickerPopover(
        controller: ctrl,
        link: link,
        anchorKey: anchorKey,
        onDismiss: onDismiss,
        onModelSelected: onSelected,
      ),
    ],
  );
}

RecordingStubGateway _seedRewindBranchGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<EngineRewindPreview>(
      'previewRewind',
      (_) => const EngineRewindPreview(
        files: <EngineRewindFilePreview>[
          EngineRewindFilePreview(
            filePath: 'src/engine.dart',
            action: EngineRewindFileAction.restore,
            diffText: '--- a/src/engine.dart\n+++ b/src/engine.dart\n@@ -1 +1 @@\n-new\n+old\n',
          ),
        ],
      ),
    )
    ..on<EngineRewindResult>(
      'executeRewind',
      (_) =>
          const EngineRewindResult(restoredFiles: <String>['src/engine.dart']),
    );
  gw.threads.add(
    const EngineThread(
      id: 't-journey',
      workspaceId: 'ws-1',
      title: 'Release Verification',
      mode: 'chat',
      createdAtMs: _kBaseTs,
      updatedAtMs: _kBaseTs,
    ),
  );
  gw.nodes.addAll(const <EngineNode>[
    EngineNode(
      id: 'u-1',
      threadId: 't-journey',
      role: 'user',
      content: 'Compare release branch strategies',
      createdAtMs: _kBaseTs,
    ),
    EngineNode(
      id: 'a-1a',
      threadId: 't-journey',
      parentId: 'u-1',
      role: 'assistant',
      content: 'Branch A keeps atomic rollback checkpoints.',
      createdAtMs: _kBaseTs + 1000,
    ),
    EngineNode(
      id: 'a-1b',
      threadId: 't-journey',
      parentId: 'u-1',
      role: 'assistant',
      content: 'Branch B favors incremental feature flags.',
      createdAtMs: _kBaseTs + 2000,
    ),
  ]);
  return gw;
}

List<DiffReviewFileItem> _sampleDiffFiles() => const <DiffReviewFileItem>[
  DiffReviewFileItem(
    path: 'apps/bistre_app/lib/features/chat/model_picker_header.dart',
    callId: 'call-1',
    diffText:
        '--- a/model_picker_header.dart\n+++ b/model_picker_header.dart\n'
        '@@ -1,2 +1,3 @@\n final total = 4;\n+final matched = 2;\n',
  ),
  DiffReviewFileItem(
    path: 'apps/bistre_app/lib/features/shell/controller/store_routing.dart',
    callId: 'call-2',
    diffText:
        '--- a/store_routing.dart\n+++ b/store_routing.dart\n'
        '@@ -91,1 +91,2 @@\n thread,\n+session.sidebarRunRevision,\n',
  ),
];

String? _countText(WidgetTester tester, String key) => tester
    .widget<Text>(
      find.descendant(
        of: find.byKey(ValueKey<String>(key)),
        matching: find.byType(Text),
      ),
    )
    .data;

Future<FolioController> _bootModelPickerController(
  RecordingStubGateway gw,
) async {
  BistreFontManager.debugSystemFontsOverride ??= const <LocalFontEntry>[];
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.lifecycleController.bootstrap('memory');
  for (final p in gw.providers) {
    ctrl.catalog.modelsByProvider[p.id] = _kSeedModels[p.id]!;
  }
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  return ctrl;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
  });

  test('ModelPickerCatalogIndex computes live provider and family counts', () {
    final gw = _seedModelPickerGateway();
    final index = ModelPickerCatalogIndex();
    index.sync(
      readyProviders: gw.providers,
      modelsForProvider: (id) => _kSeedModels[id] ?? const [],
      catalogInfoFor: (_, _) => null,
    );

    final allProv = index.providerMatchCounts(query: '');
    expect(allProv.total, 4);
    expect(allProv.byProvider['prov_alpha'], 3);
    expect(allProv.byProvider['prov_beta'], 1);

    final visionProv = index.providerMatchCounts(query: 'vision');
    expect(visionProv.total, 2);
    expect(visionProv.byProvider['prov_alpha'], 2);
    expect(visionProv.byProvider['prov_beta'] ?? 0, 0);

    final visionFam = index.vendorMatchCounts(
      query: 'vision',
      providerFilter: 'prov_alpha',
    );
    expect(visionFam.total, 2);
    expect(visionFam.byVendor['acme'], 1);
    expect(visionFam.byVendor['nova'], 1);

    final betaFam = index.vendorMatchCounts(
      query: 'vision',
      providerFilter: 'prov_beta',
    );
    expect(betaFam.total, 0);
    expect(betaFam.byVendor['nova'] ?? 0, 0);
  });

  testWidgets(
    'ModelPickerPopover shows live filter counts, fuzzy searches, and selects via keyboard',
    (tester) async {
      final ctrl = await _bootModelPickerController(_seedModelPickerGateway());
      String? pickedProvider;
      String? pickedModel;
      await pumpThemed(
        tester,
        _anchoredModelPicker(
          ctrl,
          onDismiss: () {},
          onSelected: (p, m) {
            pickedProvider = p;
            pickedModel = m;
          },
        ),
        size: _kDesktopSize,
        settle: true,
      );

      await tester.enterText(
        find.byKey(const Key('model_picker_search')),
        'vision',
      );
      await pumpFrames(tester, 4);

      await tester.tap(
        find.byKey(const ValueKey('model_picker_provider_filter')),
      );
      await tester.pumpAndSettle();

      expect(_countText(tester, 'model_picker_provider_count_all'), '2');
      expect(_countText(tester, 'model_picker_provider_count_prov_alpha'), '2');
      expect(_countText(tester, 'model_picker_provider_count_prov_beta'), '0');

      final labelRect = tester.getRect(find.text('Alpha Cloud').first);
      final countRect = tester.getRect(
        find.byKey(const ValueKey('model_picker_provider_count_prov_alpha')),
      );
      expect((labelRect.center.dy - countRect.center.dy).abs(), lessThan(1.5));

      await tester.tap(
        find.byKey(const ValueKey('model_picker_family_filter')),
      );
      await tester.pumpAndSettle();
      expect(_countText(tester, 'model_picker_family_count_all'), '2');
      expect(_countText(tester, 'model_picker_family_count_acme'), '1');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpFrames(tester, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFrames(tester, 2);

      expect(pickedProvider, 'prov_alpha');
      expect(pickedModel, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ModelPickerPopover live filter drawer survives 200% text scale and Arabic RTL on mobile',
    (tester) async {
      final ctrl = await _bootModelPickerController(_seedModelPickerGateway());
      await pumpThemed(
        tester,
        _anchoredModelPicker(ctrl, onDismiss: () {}),
        size: _kMobileSize,
        textScale: 2.0,
        locale: 'ar',
        settle: true,
      );

      await tester.tap(
        find.byKey(const ValueKey('model_picker_provider_filter')),
      );
      await tester.pumpAndSettle();

      final countWidget = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('model_picker_provider_count_all')),
          matching: find.byType(Text),
        ),
      );
      expect(countWidget.textDirection, TextDirection.ltr);
      expect(countWidget.data, '4');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Multi-turn thread rewind and branch compare navigation work on desktop',
    (tester) async {
      final gw = _seedRewindBranchGateway();
      await withShell(tester, gw: gw, (shell) async {
        configureTestView(tester, _kDesktopSize);
        await shell.controller.selectThread('t-journey');
        await pumpFrames(tester, 4);

        shell.controller.openRewindMenu();
        await pumpFrames(tester, 6);
        expect(find.byType(TurnRewindOverlay), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('rewind_confirm_action')),
        );
        await pumpFrames(tester, 6);
        expect(gw.callsTo('executeRewind'), hasLength(1));
        expect(find.byType(TurnRewindOverlay), findsNothing);

        shell.controller.toggleBranchCompare('u-1');
        await pumpFrames(tester, 4);
        expect(find.byType(BranchCompareCanvas), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'DiffReviewWorkbench renders and switches files across desktop and mobile viewports',
    (tester) async {
      final files = _sampleDiffFiles();
      var selected = files.first.path;
      for (final size in const <Size>[_kDesktopSize, _kMobileSize]) {
        await pumpThemed(
          tester,
          StatefulBuilder(
            builder: (_, setState) => DiffReviewWorkbench(
              title: 'Diff review',
              closeLabel: 'Close',
              onClose: () {},
              files: files,
              selectedFilePath: selected,
              onSelectFile: (path) => setState(() => selected = path),
              footer: DiffReviewWorkbenchFooter(
                leading: const InkText.caption('2 files'),
                trailing: EngravedButton(
                  label: 'Apply',
                  compact: true,
                  onPressed: () {},
                ),
              ),
            ),
          ),
          size: size,
          settle: true,
        );
        expect(find.byType(DiffReviewWorkbench), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Command palette, global search, and keyboard-first navigation flow on desktop',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(
        gw,
        title: 'Deploy Runbook',
        body: (i) =>
            i == 0 ? 'Prepare canary deploy' : 'Canary deploy verified',
      );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(shell.dispose);
      configureTestView(tester, _kDesktopSize);
      await pumpFrames(tester, 4);

      shell.controller.toggleCommandPalette();
      await pumpFrames(tester, 6);
      expect(find.byType(CommandPalette), findsOneWidget);

      final paletteInput = find.descendant(
        of: find.byType(CommandPalette),
        matching: find.byType(EditableText),
      );
      await tester.enterText(paletteInput, 'search');
      await pumpFrames(tester, 4);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpFrames(tester, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(tester, 4);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(tester, 12);
      expect(find.byType(CommandPalette), findsNothing);

      shell.controller.openGlobalSearch();
      await pumpFrames(tester, 6);
      expect(find.byType(GlobalSearchModal), findsOneWidget);

      final searchInput = find.descendant(
        of: find.byType(GlobalSearchModal),
        matching: find.byType(EditableText),
      );
      await tester.enterText(searchInput, 'canary');
      await pumpFrames(tester, 6);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(tester, 6);
      expect(shell.controller.threadSearchController.globalSearchOpen, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Theme switching, 200% text scale, Arabic RTL, and 0 ms reduced-motion shell transitions',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      final shell = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
        textScale: 2.0,
        locale: 'ar',
      );
      addTearDown(shell.dispose);

      expect(
        Directionality.of(tester.element(find.byType(EditableText).first)),
        TextDirection.rtl,
      );

      for (final themeId in const <String>['day', 'sepia', 'night']) {
        await shell.controller.applySettingMutation(
          EngineSettingMutation.textValue('theme', themeId),
          quiet: true,
        );
        await tester.pump();
        expect(shell.controller.settings.theme, themeId);
      }

      shell.controller.toggleCommandPalette();
      await tester.pump();
      expect(find.byType(CommandPalette), findsOneWidget);
      shell.controller.toggleCommandPalette();
      await tester.pump();
      expect(find.byType(CommandPalette), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  test('ShellStoreBindings.windowTitle notifies when session.sidebarRunRevision increments', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    var notifications = 0;
    void onWindowTitleChanged() => notifications++;
    ctrl.stores.windowTitle.addListener(onWindowTitleChanged);
    addTearDown(
      () => ctrl.stores.windowTitle.removeListener(onWindowTitleChanged),
    );

    expect(notifications, 0);
    ctrl.session.notifySidebarRun();
    expect(notifications, 1);

    ctrl.stores.dispatch(
      StoreMask.sidebarRun,
      onAttachments: () {},
      onContextUsage: () {},
      onAggregate: () {},
    );
    expect(notifications, 2);

    ctrl.stores.dispatch(
      StoreMask.run,
      onAttachments: () {},
      onContextUsage: () {},
      onAggregate: () {},
    );
    expect(notifications, 3);
  });
}
