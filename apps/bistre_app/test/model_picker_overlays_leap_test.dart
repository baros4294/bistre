import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/diff_review_workbench.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

const int _kBaseTs = 1735742100000;

void _expectAlignedY(Rect a, Rect b, {double maxDelta = 1.5}) {
  expect(
    (a.center.dy - b.center.dy).abs(),
    lessThanOrEqualTo(maxDelta),
    reason: 'Expected vertical centers within $maxDelta dp: a=$a b=$b',
  );
}

EngineProvider _provider(String id, String name, {bool hasKey = true}) =>
    EngineProvider(
      id: id,
      name: name,
      dialect: 'openai',
      baseUrl: 'https://$id.example.test/v1',
      defaultModel: 'family-a/test-chat-model',
      keyHint: hasKey ? 'sk-****' : '',
      hasApiKey: hasKey,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 1,
      updatedAtMs: 1,
    );

List<EngineProviderModel> _mixedCatalogModels() => const [
  EngineProviderModel(
    id: 'family-a/test-chat-model',
    displayName: 'family-a/test-chat-model',
    catalog: EngineModelCatalogInfo(
      contextWindow: 128000,
      inputPerMtokMicros: 1000000,
      outputPerMtokMicros: 2000000,
      reasoning: true,
      readsImages: true,
      supportsTools: true,
    ),
  ),
  EngineProviderModel(
    id: 'family-b/test-context-only',
    displayName: 'family-b/test-context-only',
    catalog: EngineModelCatalogInfo(contextWindow: 200000, reasoning: true),
  ),
  EngineProviderModel(
    id: 'family-a/test-price-only',
    displayName: 'family-a/test-price-only',
    catalog: EngineModelCatalogInfo(
      inputPerMtokMicros: 2000000,
      outputPerMtokMicros: 4000000,
      supportsTools: true,
    ),
  ),
];

Widget _anchoredPopover(
  Widget Function(LayerLink link, GlobalKey anchor) build,
) {
  final link = LayerLink();
  final anchorKey = GlobalKey();
  return Stack(
    children: [
      Align(
        alignment: AlignmentDirectional.topStart,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: CompositedTransformTarget(
            link: link,
            child: SizedBox(key: anchorKey, width: 220, height: 34),
          ),
        ),
      ),
      build(link, anchorKey),
    ],
  );
}

List<DiffReviewFileItem> _sampleDiffFiles() => const [
  DiffReviewFileItem(
    path: 'crates/bistre-storage/src/wal.rs',
    callId: 'call-wal',
    badgeLabel: 'Restore',
    diffText:
        '--- a/wal.rs\n+++ b/wal.rs\n'
        '@@ -10,3 +10,4 @@\n fn wal() {}\n-let a = 1;\n+let a = 2;\n+let b = 3;\n'
        '@@ -40,2 +41,3 @@\n fn sync() {}\n+let ok = true;\n',
  ),
  DiffReviewFileItem(
    path: 'crates/bistre-core/src/engine.rs',
    callId: 'call-engine',
    badgeLabel: 'Restore',
    hasConflict: true,
    diffText:
        '--- a/engine.rs\n+++ b/engine.rs\n'
        '@@ -1,2 +1,3 @@\n fn run() {}\n+let mode = 1;\n',
  ),
];

List<EngineNode> _sampleNodes(int turns, {String threadId = 'thread-1'}) => [
  for (var i = 0; i < turns; i++) ...[
    EngineNode(
      id: 'u-$i',
      threadId: threadId,
      parentId: i == 0 ? null : 'a-${i - 1}',
      role: 'user',
      content: 'Inspect checkpoint $i layout contract',
      createdAtMs: _kBaseTs + i * 2000,
    ),
    EngineNode(
      id: 'a-$i',
      threadId: threadId,
      parentId: 'u-$i',
      role: 'assistant',
      content: 'Verified checkpoint $i contract cleanly.',
      createdAtMs: _kBaseTs + i * 2000 + 1000,
    ),
  ],
];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
  });

  testWidgets(
    'ModelPickerPopover aligns header/filter controls, reserves uniform tabular ledger columns, and settles in 0 ms under reduced motion',
    (t) async {
      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll([
          _provider('prov-a', 'Provider A'),
          _provider('prov-b', 'Provider B'),
          _provider('prov-c', 'Provider C', hasKey: false),
        ]);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      ctrl.catalog.modelsByProvider['prov-a'] = _mixedCatalogModels();
      ctrl.catalog.modelsByProvider['prov-b'] = [_mixedCatalogModels().first];
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        t,
        _anchoredPopover(
          (link, anchor) => ModelPickerPopover(
            controller: ctrl,
            link: link,
            anchorKey: anchor,
            onDismiss: () {},
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final searchRect = t.getRect(
        find.byKey(const Key('model_picker_search')),
      );
      final refreshRect = t.getRect(
        find.byKey(const Key('model_picker_refresh')),
      );
      _expectAlignedY(searchRect, refreshRect);

      final provFilter = find.byKey(
        const ValueKey('model_picker_provider_filter'),
      );
      final famFilter = find.byKey(
        const ValueKey('model_picker_family_filter'),
      );
      _expectAlignedY(t.getRect(provFilter), t.getRect(famFilter));

      // Verify uniform right-edge column alignment across rows with partial metrics.
      final ctxFinders = find.byKey(const ValueKey('model_ledger_ctx'));
      final priceFinders = find.byKey(const ValueKey('model_ledger_price'));
      expect(ctxFinders, findsAtLeastNWidgets(2));
      expect(priceFinders, findsAtLeastNWidgets(2));
      final firstCtxRight = t.getRect(ctxFinders.at(0)).right;
      final secondCtxRight = t.getRect(ctxFinders.at(1)).right;
      expect((firstCtxRight - secondCtxRight).abs(), lessThanOrEqualTo(1.0));
      final firstPriceRight = t.getRect(priceFinders.at(0)).right;
      final secondPriceRight = t.getRect(priceFinders.at(1)).right;
      expect(
        (firstPriceRight - secondPriceRight).abs(),
        lessThanOrEqualTo(1.0),
      );

      // Verify 0 ms reduced-motion filter drawer & unconfigured footer settle.
      await t.tap(provFilter);
      await t.pump();
      expect(
        find.byKey(const ValueKey('model_picker_provider_search')),
        findsOneWidget,
      );
      await t.tap(provFilter);
      await t.pump();
      await t.tap(find.byKey(const Key('model_picker_unconfigured_toggle')));
      await t.pump();
      expect(
        find.byKey(const ValueKey('model_picker_unconfigured_prov-c')),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ModelPickerPopover survives 200% text scale Arabic RTL without overflow on desktop and phone',
    (t) async {
      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll([
          _provider('prov-a', 'Provider A'),
          _provider('prov-b', 'Provider B'),
        ]);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      ctrl.catalog.modelsByProvider['prov-a'] = _mixedCatalogModels();
      ctrl.catalog.modelsByProvider['prov-b'] = [_mixedCatalogModels().first];
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      for (final size in const [Size(1280, 720), Size(375, 812)]) {
        await pumpThemed(
          t,
          KeyedSubtree(
            key: ValueKey('mp_rtl_${size.width}'),
            child: _anchoredPopover(
              (link, anchor) => ModelPickerPopover(
                controller: ctrl,
                link: link,
                anchorKey: anchor,
                onDismiss: () {},
              ),
            ),
          ),
          size: size,
          textScale: 2.0,
          locale: 'ar',
          settle: true,
        );
        expect(find.byKey(const Key('model_picker_search')), findsOneWidget);
        expect(t.takeException(), isNull);
      }
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
    },
  );

  testWidgets(
    'DiffReviewWorkbench aligns stage toolbar and footer controls and settles in 0 ms under reduced motion',
    (t) async {
      final files = _sampleDiffFiles();
      var selected = files.first.path;
      Widget buildWorkbench() => StatefulBuilder(
        builder: (_, setState) => DiffReviewWorkbench(
          title: 'Diff review',
          closeLabel: 'Close',
          onClose: () {},
          files: files,
          selectedFilePath: selected,
          onSelectFile: (p) => setState(() => selected = p),
          reduceMotionOverride: true,
          footer: DiffReviewWorkbenchFooter(
            leading: const InkText.caption('2 files'),
            trailing: EngravedButton(
              label: 'Apply',
              compact: true,
              onPressed: () {},
            ),
          ),
        ),
      );

      await pumpThemed(
        t,
        buildWorkbench(),
        size: const Size(1280, 720),
        settle: true,
      );

      final prevRect = t.getRect(
        find.byKey(const ValueKey('workbench_hunk_prev')),
      );
      final counterRect = t.getRect(
        find.byKey(const ValueKey('workbench_hunk_counter')),
      );
      final nextRect = t.getRect(
        find.byKey(const ValueKey('workbench_hunk_next')),
      );
      final copyRect = t.getRect(
        find.byKey(const ValueKey('workbench_copy_diff')),
      );
      _expectAlignedY(prevRect, counterRect);
      _expectAlignedY(counterRect, nextRect);
      _expectAlignedY(nextRect, copyRect);

      final leadRect = t.getRect(
        find.byKey(const ValueKey('workbench_footer_leading')),
      );
      final trailRect = t.getRect(
        find.byKey(const ValueKey('workbench_footer_trailing')),
      );
      _expectAlignedY(leadRect, trailRect);

      await t.tap(find.byKey(const ValueKey('workbench_hunk_next')));
      await t.pump();
      expect(find.text('2/2'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnRewindOverlay survives 200% text scale Arabic RTL on desktop and mobile without overflow',
    (t) async {
      final gw = RecordingStubGateway();
      final thread = gw.seedThread(
        title: 'Rewind RTL audit',
        updatedAtMs: _kBaseTs,
      );
      gw.nodes.addAll(_sampleNodes(6, threadId: thread.id));
      gw.on<List<EngineCheckpoint>>('listCheckpoints', (_) => const []);
      gw.on<EngineRewindPreview>(
        'previewRewind',
        (_) => const EngineRewindPreview(
          files: [
            EngineRewindFilePreview(
              filePath: 'crates/bistre-storage/src/wal.rs',
              action: EngineRewindFileAction.restore,
              diffText:
                  '--- a/wal.rs\n+++ b/wal.rs\n@@ -1,2 +1,2 @@\n-old\n+new\n',
              hasExternalConflict: true,
            ),
          ],
        ),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await ctrl.selectThread(thread.id);
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      for (final size in const [Size(1280, 720), Size(375, 812)]) {
        await pumpThemed(
          t,
          TurnRewindOverlay(controller: ctrl, onClose: () {}),
          size: size,
          textScale: 2.0,
          locale: 'ar',
          settle: true,
        );
        expect(find.byKey(const ValueKey('turn_rewind_modal')), findsOneWidget);
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'MessageNavMapPopover survives 200% Arabic RTL with 0 ms reduced-motion open',
    (t) async {
      final nodes = _sampleNodes(8);
      await pumpThemed(
        t,
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: MessageNavRail(
            nodes: nodes,
            visible: true,
            onJumpTop: () {},
            onJumpPrev: () {},
            onJumpNext: () {},
            onJumpLatest: () {},
            onJumpToIndex: (_) {},
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(1280, 720),
        textScale: 2.0,
        locale: 'ar',
        settle: true,
      );
      await t.tap(find.byType(BistreIconButton).at(2));
      await t.pump();
      expect(
        find.byKey(const ValueKey('message_nav_map_filter')),
        findsOneWidget,
      );
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnDetailsModal renders VSyncDisclosureChevron and survives 200% Arabic RTL',
    (t) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        t,
        TurnDetailsModal(
          node: const EngineNode(
            id: 'a-0',
            threadId: 't-1',
            role: 'assistant',
            content: 'Response',
            providerMetaJson: '{"status":"ok"}',
            createdAtMs: _kBaseTs,
          ),
          controller: ctrl,
          onClose: () {},
        ),
        size: const Size(1280, 720),
        textScale: 2.0,
        locale: 'ar',
        settle: true,
      );
      expect(find.byType(VSyncDisclosureChevron), findsAtLeastNWidgets(1));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      expect(t.takeException(), isNull);
    },
  );
}
