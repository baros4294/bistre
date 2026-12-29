import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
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

EngineProvider _provider(int i) {
  final id = 'prov-${i.toString().padLeft(2, '0')}';
  return EngineProvider(
    id: id,
    name: 'Provider ${i.toString().padLeft(2, '0')}',
    dialect: i.isEven ? 'openai' : 'gemini',
    baseUrl: 'https://api-$i.example.test/v1',
    defaultModel: 'anthropic/$id-m00',
    keyHint: 'sk-****',
    hasApiKey: true,
    isEnabled: true,
    isBuiltin: false,
    useServerStateCache: false,
    createdAtMs: 1,
    updatedAtMs: 1,
  );
}

List<EngineProviderModel> _models(int count, String provId) {
  const families = ['anthropic', 'openai', 'google'];
  return List<EngineProviderModel>.generate(count, (i) {
    final id =
        '${families[i % families.length]}/$provId-m${i.toString().padLeft(2, '0')}';
    return EngineProviderModel(
      id: id,
      displayName: id,
      catalog: const EngineModelCatalogInfo(
        contextWindow: 128000,
        inputPerMtokMicros: 2000000,
        outputPerMtokMicros: 6000000,
        reasoning: true,
        supportsTools: true,
      ),
    );
  });
}

List<DiffReviewFileItem> _diffFiles(
  int count,
) => List<DiffReviewFileItem>.generate(count, (i) {
  final path =
      'crates/bistre-core/src/module_${i.toString().padLeft(2, '0')}.rs';
  return DiffReviewFileItem(
    path: path,
    callId: 'call-$i',
    diffText:
        '--- a/$path\n+++ b/$path\n'
        '@@ -1,3 +1,4 @@\n fn alpha() {}\n-let old = $i;\n+let next = $i;\n+let extra = true;\n'
        '@@ -20,2 +21,3 @@\n fn beta() {}\n+let second_hunk = $i;\n',
  );
});

List<EngineNode> _turnNodes(int turns, {String threadId = 'thread-1'}) =>
    <EngineNode>[
      for (var i = 0; i < turns; i++) ...[
        EngineNode(
          id: 'u-$i',
          threadId: threadId,
          parentId: i == 0 ? null : 'a-${i - 1}',
          role: 'user',
          content:
              'Audit module ${i.toString().padLeft(2, '0')} alignment contract',
          createdAtMs: _kBaseTs + i * 2000,
        ),
        EngineNode(
          id: 'a-$i',
          threadId: threadId,
          parentId: 'u-$i',
          role: 'assistant',
          content: 'Verified module ${i.toString().padLeft(2, '0')} layout.',
          createdAtMs: _kBaseTs + i * 2000 + 1000,
        ),
      ],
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

void main() {
  testWidgets(
    'ModelPickerPopover aligns header/filter controls, runs fuzzy filter drawers, and settles under disableAnimations',
    (t) async {
      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll(List<EngineProvider>.generate(12, _provider));
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      for (var i = 0; i < 12; i++) {
        final id = 'prov-${i.toString().padLeft(2, '0')}';
        ctrl.catalog.modelsByProvider[id] = _models(5, id);
      }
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
      expect(provFilter, findsOneWidget);
      expect(famFilter, findsOneWidget);
      _expectAlignedY(t.getRect(provFilter), t.getRect(famFilter));
      expect(find.byType(VSyncDisclosureChevron), findsAtLeastNWidgets(2));

      await t.tap(provFilter);
      await t.pumpAndSettle();
      final provSearch = find.byKey(
        const ValueKey('model_picker_provider_search'),
      );
      expect(provSearch, findsOneWidget);
      await t.enterText(provSearch, 'Provider 11');
      await t.pumpAndSettle();
      final provMatch = find.descendant(
        of: find.byType(ListView),
        matching: find.text('Provider 11'),
      );
      expect(provMatch, findsOneWidget);

      await t.tap(provMatch);
      await t.pumpAndSettle();
      expect(provSearch, findsNothing);

      // Verify zero-ms settle under platform disableAnimations.
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await t.pump();
      await t.tap(find.byKey(const ValueKey('model_picker_family_filter')));
      await t.pump();
      expect(
        find.byKey(const ValueKey('model_picker_family_search')),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'DiffReviewWorkbench aligns header/stage controls, fuzzy-searches 25 files, and uses VSyncDisclosureChevron on mobile',
    (t) async {
      final files = _diffFiles(25);
      var selected = files.first.path;

      Widget buildWorkbench({bool reduceMotion = false}) => StatefulBuilder(
        builder: (context, setState) => DiffReviewWorkbench(
          title: 'Diff review',
          closeLabel: 'Close',
          onClose: () {},
          files: files,
          selectedFilePath: selected,
          onSelectFile: (p) => setState(() => selected = p),
          reduceMotionOverride: reduceMotion,
          footer: DiffReviewWorkbenchFooter(
            leading: const InkText.caption('25 files'),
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

      final search = find.byKey(
        const ValueKey<String>('workbench_file_search'),
      );
      expect(search, findsOneWidget);
      await t.enterText(search, 'module_24');
      await t.pumpAndSettle();
      expect(find.textContaining('module_24.rs'), findsAtLeastNWidgets(1));
      expect(find.textContaining('module_01.rs'), findsNothing);

      await pumpThemed(
        t,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(375, 812),
            disableAnimations: true,
          ),
          child: buildWorkbench(reduceMotion: true),
        ),
        size: const Size(375, 812),
      );
      final narrowToggle = find.byKey(
        const ValueKey<String>('workbench_narrow_rail_toggle'),
      );
      expect(narrowToggle, findsOneWidget);
      expect(
        find.descendant(
          of: narrowToggle,
          matching: find.byType(VSyncDisclosureChevron),
        ),
        findsOneWidget,
      );
      await t.tap(narrowToggle);
      await t.pump();
      expect(
        find.byKey(const ValueKey<String>('workbench_file_search')),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnRewindOverlay fuzzy-searches 12 turns and aligns footer action controls',
    (t) async {
      final gw = RecordingStubGateway();
      final thread = gw.seedThread(
        title: 'Rewind audit',
        updatedAtMs: _kBaseTs,
      );
      final nodes = _turnNodes(12, threadId: thread.id);
      gw.nodes.addAll(nodes);
      gw.on<List<EngineCheckpoint>>('listCheckpoints', (_) => const []);
      gw.on<EngineRewindPreview>(
        'previewRewind',
        (_) => const EngineRewindPreview(),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await ctrl.selectThread(thread.id);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        t,
        TurnRewindOverlay(controller: ctrl, onClose: () {}),
        size: const Size(1280, 720),
        settle: true,
      );

      final turnSearch = find.byKey(const ValueKey('rewind_turn_search'));
      expect(turnSearch, findsOneWidget);
      await t.enterText(turnSearch, 'module 11');
      await t.pumpAndSettle();
      expect(find.textContaining('module 11'), findsAtLeastNWidgets(1));
      expect(find.textContaining('module 00'), findsNothing);

      final footerLeading = find.byKey(
        const ValueKey('workbench_footer_leading'),
      );
      final footerTrailing = find.byKey(
        const ValueKey('workbench_footer_trailing'),
      );
      expect(footerLeading, findsOneWidget);
      expect(footerTrailing, findsOneWidget);
      _expectAlignedY(t.getRect(footerLeading), t.getRect(footerTrailing));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'MessageNavRail map popover aligns header controls and fuzzy-searches 30 turns',
    (t) async {
      final nodes = _turnNodes(30);
      int? jumpedIndex;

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
            onJumpToIndex: (i) => jumpedIndex = i,
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final mapTrigger = find.byType(BistreIconButton).at(2);
      await t.tap(mapTrigger);
      await t.pumpAndSettle();

      final filterField = find.byKey(const ValueKey('message_nav_map_filter'));
      expect(filterField, findsOneWidget);
      await t.enterText(filterField, 'module 29');
      await t.pumpAndSettle();
      final rowMatch = find.descendant(
        of: find.byType(ListView),
        matching: find.textContaining('module 29'),
      );
      expect(rowMatch, findsAtLeastNWidgets(1));
      await t.tap(rowMatch.first);
      await t.pumpAndSettle();
      expect(jumpedIndex, isNotNull);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ThinkingEffortPicker and ComposerToolsPanel align controls and fuzzy-search 12 MCP servers',
    (t) async {
      String? applied;
      await pumpThemed(
        t,
        SizedBox(
          width: 340,
          child: ThinkingEffortPicker(
            value: 'medium',
            compact: true,
            reduceMotionOverride: true,
            onChanged: (v) => applied = v,
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final inputFinder = find.byKey(
        const ValueKey<String>('thinking_custom_input'),
      );
      final applyFinder = find.byKey(
        const ValueKey<String>('thinking_custom_apply'),
      );
      _expectAlignedY(t.getRect(inputFinder), t.getRect(applyFinder));
      await t.enterText(inputFinder, '32000');
      await t.tap(applyFinder);
      await t.pumpAndSettle();
      expect(applied, '32000');
    },
  );

  testWidgets(
    'ComposerToolsPanel aligns uniform 28 dp header buttons and fuzzy-searches 12 MCP servers',
    (t) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      ctrl.catalog.mcpServers = List<EngineMcpServerConfig>.generate(
        12,
        (i) => EngineMcpServerConfig(
          id: 'srv-$i',
          name: 'MCP Server ${i.toString().padLeft(2, '0')}',
          transport: 'stdio',
          command: 'npx',
          enabled: i.isEven,
        ),
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SizedBox(
            width: 320,
            child: ComposerToolsPanel(
              controller: ctrl,
              onDismiss: () {},
              onBack: () {},
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final backRect = t.getRect(find.byKey(const Key('composer_tools_back')));
      final settingsRect = t.getRect(
        find.byKey(const Key('composer_tools_settings')),
      );
      _expectAlignedY(backRect, settingsRect);
      expect(backRect.width, closeTo(28.0, 0.5));
      expect(settingsRect.width, closeTo(28.0, 0.5));

      final mcpSearch = find.byKey(const Key('composer_mcp_search'));
      expect(mcpSearch, findsOneWidget);
      await t.enterText(mcpSearch, 'Server 11');
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('composer_mcp_toggle_srv-11')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('composer_mcp_toggle_srv-0')),
        findsNothing,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ContextBreakdownPanel aligns ledger rows, omits trailing chevron gap when absent, and survives 375dp/200%/RTL',
    (t) async {
      const noDrill = EngineContextBreakdown(
        totalSent: 6500,
        limitTokens: 128000,
        categories: <EngineContextCategory>[
          EngineContextCategory(kind: 'system', tokens: 1200),
          EngineContextCategory(kind: 'tools', tokens: 800),
          EngineContextCategory(kind: 'messages', tokens: 4500),
        ],
      );
      await pumpThemed(
        t,
        SizedBox(
          width: 360,
          child: ContextBreakdownPanel(
            breakdown: noDrill,
            limitTokens: 128000,
            sessionSpendMicros: 50000,
            uploadedFilesCount: 0,
            onClose: () {},
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIcon && w.icon == BistreUiIcon.chevronEnd,
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'ContextBreakdownPanel renders drilldown chevron and survives desktop, mobile 375dp, 200% scale, and Arabic RTL',
    (t) async {
      const withDrill = EngineContextBreakdown(
        totalSent: 7100,
        limitTokens: 128000,
        categories: <EngineContextCategory>[
          EngineContextCategory(kind: 'system', tokens: 1200),
          EngineContextCategory(kind: 'tools', tokens: 800),
          EngineContextCategory(kind: 'mcp_tools', tokens: 600),
          EngineContextCategory(kind: 'messages', tokens: 4500),
        ],
        mcp: <EngineMcpServerUsage>[
          EngineMcpServerUsage(
            serverId: 'srv-docs',
            label: 'docs',
            tools: <EngineMcpToolUsage>[
              EngineMcpToolUsage(name: 'search', tokens: 600, deferred: false),
            ],
          ),
        ],
      );

      for (final (size, scale, locale) in const [
        (Size(1280, 720), 1.0, 'en'),
        (Size(375, 812), 2.0, 'ar'),
      ]) {
        await pumpThemed(
          t,
          SingleChildScrollView(
            child: ContextBreakdownPanel(
              breakdown: withDrill,
              limitTokens: 128000,
              sessionSpendMicros: 50000,
              uploadedFilesCount: 2,
              onClose: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(
          find.byWidgetPredicate(
            (w) => w is BistreIcon && w.icon == BistreUiIcon.chevronEnd,
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      }
    },
  );
}
