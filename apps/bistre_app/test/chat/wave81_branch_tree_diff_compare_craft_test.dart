import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_pane.dart';
import 'package:bistre_app/features/chat/feed/branch_navigator_popover.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kParentId = 'u1';
const int _kBaseTimeMs = 1735739400000; // 2025-01-01T13:50:00Z

EngineNode _makeBranch(
  int index, {
  required String content,
  String modelId = 'gpt-4o',
}) => EngineNode(
  id: 'a$index',
  threadId: 't1',
  parentId: _kParentId,
  role: 'assistant',
  content: content,
  createdAtMs: _kBaseTimeMs + index * 60000,
  providerMetaJson: '{"model_id":"$modelId"}',
);

List<BranchSiblingSummary> _makeSummaries(int count) => <BranchSiblingSummary>[
  for (var i = 0; i < count; i++)
    BranchSiblingSummary(
      id: 'a$i',
      index: i,
      total: count,
      role: 'assistant',
      preview: i == 17
          ? 'Deterministic rust ledger refactor for archival compare'
          : 'Variant $i concise editorial synthesis',
      modelId: i.isEven ? 'gpt-4o' : 'claude-sonnet',
      createdAtMs: _kBaseTimeMs + i * 60000,
      descendantCount: 1 + (i % 3),
      tokenCount: 180 + i * 10,
      wordCount: 24,
      isActive: i == 0,
      isCompared: i == 1,
    ),
];

Future<FolioController> _makeController(
  WidgetTester tester,
  List<EngineNode> siblings, {
  bool openCompare = true,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.threads.add(
    const EngineThread(
      id: 't1',
      workspaceId: 'ws-1',
      title: 'Wave 81 Branch Craft',
      mode: 'chat',
      createdAtMs: _kBaseTimeMs,
      updatedAtMs: _kBaseTimeMs,
    ),
  );
  gw.nodes.add(
    const EngineNode(
      id: _kParentId,
      threadId: 't1',
      role: 'user',
      content: 'Compare the two drafts',
      createdAtMs: _kBaseTimeMs,
    ),
  );
  gw.nodes.addAll(siblings);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: 'Untitled',
    isDevEnvironment: true,
  );
  addTearDown(ctrl.dispose);
  await ctrl.lifecycleController.bootstrap('memory');
  await ctrl.selectThread('t1');
  if (openCompare && siblings.length > 1) {
    ctrl.toggleBranchCompare(_kParentId);
    await tester.pump();
  }
  return ctrl;
}

int _countOpacityLayers(WidgetTester tester) {
  var count = 0;
  void walk(Layer? layer) {
    if (layer == null) return;
    if (layer is OpacityLayer) count++;
    if (layer is ContainerLayer) {
      var child = layer.firstChild;
      while (child != null) {
        walk(child);
        child = child.nextSibling;
      }
    }
  }

  // Inspect the compositor layer tree to assert zero idle OpacityLayer.
  // ignore: invalid_use_of_protected_member
  walk(tester.binding.renderViews.first.layer);
  return count;
}

void main() {
  testWidgets(
    'Wave 81 branch switcher exposes LTR tabular counter, 48dp mobile target, and 20+ fuzzy navigator',
    (tester) async {
      final nodes = <EngineNode>[
        for (var i = 0; i < 22; i++)
          _makeBranch(
            i,
            content: i == 17
                ? 'Deterministic rust ledger refactor for archival compare'
                : 'Variant $i concise editorial synthesis',
          ),
      ];
      final ctrl = await _makeController(tester, nodes, openCompare: false);
      final PickerAnchorSlot slot = (
        ctrl: FolioOverlayController(),
        link: LayerLink(),
        key: GlobalKey(),
      );
      var selectedIndex = 1;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) => Center(
            child: buildPassageBranchNavigatorPager(
              controller: ctrl,
              slot: slot,
              branch: BranchSlotInfo(
                parentKey: _kParentId,
                index: selectedIndex,
                total: nodes.length,
              ),
              onDelta: (delta) => setState(
                () => selectedIndex = (selectedIndex + delta).clamp(
                  0,
                  nodes.length - 1,
                ),
              ),
              onSelectIndex: (idx) => setState(() => selectedIndex = idx),
              comparing: false,
              reduceMotionOverride: true,
              onToggleCompare: () {},
            ),
          ),
        ),
        size: const Size(390, 780),
      );

      final counterFinder = find.byKey(
        const ValueKey('passage_branch_counter'),
      );
      expect(counterFinder, findsOneWidget);
      expect(find.text('2 / 22'), findsOneWidget);
      final tapTarget = find.ancestor(
        of: counterFinder,
        matching: find.byType(AdaptiveTapTarget),
      );
      expect(tapTarget, findsOneWidget);
      await tester.tap(counterFinder);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('branch_navigator_ledger')),
        findsOneWidget,
      );
      expect(find.byType(InkChip), findsNothing);
      expect(find.byType(ListView), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('branch_navigator_search')),
        'archival compare',
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('branch_nav_row_17')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('branch_nav_row_17')));
      await tester.pumpAndSettle();
      expect(selectedIndex, 17);
      expect(find.text('18 / 22'), findsOneWidget);
    },
  );

  testWidgets(
    'Wave 81 BranchNavigatorLedger supports keyboard stepping, 24h clock, and Arabic RTL rail mirroring',
    (tester) async {
      final summaries = _makeSummaries(5);
      int? picked;
      await pumpThemed(
        tester,
        SizedBox(
          width: 340,
          child: BranchNavigatorLedger(
            siblings: summaries,
            activeIndex: 0,
            onSelectBranch: (idx) => picked = idx,
            reduceMotionOverride: true,
          ),
        ),
        locale: 'ar',
      );

      final ledgerText = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .join(' ');
      expect(ledgerText.contains('AM'), isFalse);
      expect(ledgerText.contains('PM'), isFalse);

      final rowRect = tester.getRect(
        find.byKey(const ValueKey('branch_nav_row_0')),
      );
      final railRect = tester.getRect(
        find.byKey(const ValueKey('branch_nav_active_rail')),
      );
      expect((railRect.right - rowRect.right).abs(), lessThanOrEqualTo(1.0));
      expect(railRect.width, closeTo(2.0, 0.5));

      await tester.tap(find.byKey(const ValueKey('branch_navigator_search')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(picked, 1);
    },
  );

  test('Wave 81 readableDiffColors enforces WCAG AA across 4 presets and AAA in High Contrast', () {
    for (final preset in BistreThemePreset.presets) {
      final theme = preset.theme;
      final added = readableDiffColors(
        theme,
        BranchDiffRowKind.added,
        isCode: false,
      );
      final removed = readableDiffColors(
        theme,
        BranchDiffRowKind.removed,
        isCode: false,
      );
      expect(
        BistreAccentOption.contrastRatio(added.signInk, added.bg!),
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} added ink contrast',
      );
      expect(
        BistreAccentOption.contrastRatio(removed.signInk, removed.bg!),
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} removed ink contrast',
      );

      final hcTheme = BistreThemeData.resolve(
        themeId: preset.id,
        isDark: preset.theme.isDark,
        highContrast: true,
      );
      final hcAdded = readableDiffColors(
        hcTheme,
        BranchDiffRowKind.added,
        isCode: false,
      );
      final hcRemoved = readableDiffColors(
        hcTheme,
        BranchDiffRowKind.removed,
        isCode: false,
      );
      expect(
        BistreAccentOption.contrastRatio(hcAdded.signInk, hcAdded.bg!),
        greaterThanOrEqualTo(7.0),
        reason: '${preset.id} HC added ink contrast',
      );
      expect(
        BistreAccentOption.contrastRatio(hcRemoved.signInk, hcRemoved.bg!),
        greaterThanOrEqualTo(7.0),
        reason: '${preset.id} HC removed ink contrast',
      );
    }
  });

  testWidgets(
    'Wave 81 BranchCompareCanvas renders flush plates, Copy/Restore actions, and zero idle OpacityLayer',
    (tester) async {
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(0, content: 'Line one\nOld implementation\nLine three'),
        _makeBranch(1, content: 'Line one\nNew implementation\nLine three'),
      ]);
      String? clipboardText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardText =
                (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      int? restored;
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: BranchCompareCanvas(
            controller: ctrl,
            parentKey: _kParentId,
            activeIndex: 0,
            onSelectBranch: (idx) => restored = idx,
            onClose: () {},
          ),
        ),
        size: const Size(1280, 800),
      );
      await tester.pumpAndSettle();

      expect(find.byType(FolioSurface), findsNothing);
      expect(
        find.byKey(const ValueKey('branch_diff_meta_bar')),
        findsOneWidget,
      );
      expect(find.byType(BistreCopyIconButton), findsOneWidget);
      expect(_countOpacityLayers(tester), 0);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('branch_diff_meta_bar'))),
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('branch_diff_copy')));
      await tester.pump();
      expect(clipboardText, contains('New implementation'));

      await tester.tap(find.byKey(const ValueKey('branch_diff_restore')));
      await tester.pump();
      expect(restored, 1);
    },
  );

  testWidgets(
    'Wave 81 BranchCompareCanvas and BranchNavigatorLedger hold zero overflow at 320dp 200% Arabic RTL',
    (tester) async {
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(0, content: 'Alpha line\nBeta draft'),
        _makeBranch(1, content: 'Alpha line\nGamma revision'),
      ]);
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            children: [
              BranchCompareCanvas(
                controller: ctrl,
                parentKey: _kParentId,
                activeIndex: 0,
                onSelectBranch: (_) {},
                onClose: () {},
              ),
              const SizedBox(height: 12),
              BranchNavigatorLedger(
                siblings: _makeSummaries(4),
                activeIndex: 1,
                onSelectBranch: (_) {},
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(320, 780),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('branch_compare_canvas_frame')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('branch_navigator_ledger')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Wave 81 FolioSwitchTransition drops OpacityLayer at rest and snaps in 0ms under reduced motion',
    (tester) async {
      var keyId = 'a0';
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) => Column(
            children: [
              FolioSwitchTransition(
                transitionKey: keyId,
                reduceMotionOverride: true,
                child: Text('Body $keyId', key: ValueKey(keyId)),
              ),
              GestureDetector(
                onTap: () => setState(() => keyId = 'a1'),
                child: const Text('Switch'),
              ),
            ],
          ),
        ),
      );
      expect(_countOpacityLayers(tester), 0);

      await tester.tap(find.text('Switch'));
      await tester.pump();
      expect(find.text('Body a1'), findsOneWidget);
      expect(_countOpacityLayers(tester), 0);
    },
  );
}
