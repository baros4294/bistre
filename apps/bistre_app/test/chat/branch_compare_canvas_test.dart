import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kParentId = 'u1';
const int _kBaseTimeMs = 1735689600000; // 2025-01-01T00:00:00Z

EngineNode _makeBranch(
  int index, {
  required String content,
  String modelId = kTestChatModel,
}) => EngineNode(
  id: 'a$index',
  threadId: 't1',
  parentId: _kParentId,
  role: 'assistant',
  content: content,
  createdAtMs: _kBaseTimeMs + index * 60000,
  providerMetaJson:
      '{"model_id":"$modelId","input_tokens":120,"output_tokens":${60 + index * 5}}',
);

Future<FolioController> _makeController(
  WidgetTester tester,
  List<EngineNode> siblings, {
  RecordingStubGateway? gateway,
  bool openCompare = true,
}) async {
  final gw = gateway ?? RecordingStubGateway(seedConnectedOpenAi: true);
  const thread = EngineThread(
    id: 't1',
    workspaceId: 'ws-1',
    title: 'Branch Compare Thread',
    mode: 'chat',
    createdAtMs: _kBaseTimeMs,
    updatedAtMs: _kBaseTimeMs,
  );
  gw.threads.add(thread);
  gw.nodes.add(
    const EngineNode(
      id: _kParentId,
      threadId: 't1',
      role: 'user',
      content: 'Compare implementations',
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

Widget _wrapCanvas(
  FolioController ctrl, {
  int activeIndex = 0,
  ValueChanged<int>? onSelectBranch,
  VoidCallback? onClose,
}) => AnimatedBuilder(
  animation: ctrl,
  builder: (context, _) => SingleChildScrollView(
    child: BranchCompareCanvas(
      controller: ctrl,
      parentKey: _kParentId,
      activeIndex: activeIndex,
      onSelectBranch: onSelectBranch ?? (_) {},
      onClose: onClose ?? () {},
    ),
  ),
);

void main() {
  testWidgets(
    'Cold-start Diff-Highlight renders 1-to-1 gutter markers and unclipped code blocks',
    (tester) async {
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(
          0,
          content: 'Intro line\n```rust\nlet mode = "sync";\nlet cap = 64;\n```\nKeep line',
        ),
        _makeBranch(
          1,
          content: 'Intro line\n```rust\nlet mode = "async";\nlet cap = 64;\nlet flush = true;\n```\nKeep line',
          modelId: kTestProModel,
        ),
      ]);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(860, 760),
        settle: true,
      );

      expect(find.byType(BranchCompareCanvas), findsOneWidget);
      expect(find.byType(BranchDiffHighlightView), findsOneWidget);
      expect(find.byType(BistreDropdown<int>), findsNWidgets(2));
      expect(
        find.byType(BistreSegmentedControl<BranchCompareViewMode>),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('diff_marker_added')),
        findsNWidgets(2),
      );
      expect(
        find.byKey(const ValueKey<String>('diff_marker_removed')),
        findsNWidgets(1),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('branch_compare_diff_badge')),
          matching: find.textContaining('+2'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('branch_compare_diff_badge')),
          matching: find.textContaining('-1'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('let flush = true;'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '20+ siblings use searchable vertical A/B dropdowns without horizontal pill wrapping',
    (tester) async {
      final siblings = List<EngineNode>.generate(
        24,
        (i) => _makeBranch(
          i,
          content: 'Branch $i payload with unique token needle_$i',
          modelId: i == 17 ? 'claude-opus-special' : kTestChatModel,
        ),
      );
      final ctrl = await _makeController(tester, siblings);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(820, 760),
        settle: true,
      );

      expect(find.byType(BistreDropdown<int>), findsNWidgets(2));
      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_picker_b')),
      );
      await tester.pumpAndSettle();

      final searchField = find.byKey(
        const ValueKey<String>('branch_compare_search_b'),
      );
      expect(searchField, findsOneWidget);
      await tester.enterText(searchField, 'needle_17');
      await tester.pumpAndSettle();

      expect(find.textContaining('claude-opus-special'), findsOneWidget);
      await tester.tap(find.textContaining('claude-opus-special').last);
      await tester.pumpAndSettle();

      expect(ctrl.compareSiblingIndexFor(_kParentId), 17);
      expect(find.textContaining('needle_17'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Empty/single sibling collapses to zero size and hydration failure offers Retry recovery',
    (tester) async {
      final emptyCtrl = await _makeController(tester, const <EngineNode>[]);
      await pumpThemed(
        tester,
        _wrapCanvas(emptyCtrl),
        size: const Size(760, 420),
        settle: true,
      );
      expect(tester.getSize(find.byType(BranchCompareCanvas)).height, 0.0);
      await tester.pumpWidget(const SizedBox.shrink());

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      var failHydrate = false;
      gw.on('listNodes', (call) {
        if (failHydrate) {
          throw StateError('disk_read_failed');
        }
        return gw.nodes;
      });
      final errCtrl = await _makeController(
        tester,
        <EngineNode>[
          _makeBranch(0, content: 'Alpha line'),
          _makeBranch(1, content: 'Beta line'),
        ],
        gateway: gw,
        openCompare: false,
      );
      failHydrate = true;
      errCtrl.toggleBranchCompare(_kParentId);
      await tester.pump();

      await pumpThemed(
        tester,
        _wrapCanvas(errCtrl),
        size: const Size(760, 420),
        settle: true,
      );
      expect(errCtrl.compareHydrationErrorFor(_kParentId), isNotNull);
      expect(
        find.byKey(const ValueKey<String>('branch_compare_retry')),
        findsOneWidget,
      );

      failHydrate = false;
      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_retry')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('branch_compare_retry')),
        findsNothing,
      );
      expect(find.byType(BranchDiffHighlightView), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Branch swap inverts targets and diff polarity and honors reduced motion',
    (tester) async {
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(0, content: 'Shared\nOnly A 1\nOnly A 2'),
        _makeBranch(1, content: 'Shared\nOnly B 1'),
      ]);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(820, 640),
        settle: true,
      );
      expect(find.textContaining('+1'), findsWidgets);
      expect(find.textContaining('-2'), findsWidgets);

      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_swap')),
      );
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle();

      expect(ctrl.compareBaseIndexFor(_kParentId), 1);
      expect(ctrl.compareSiblingIndexFor(_kParentId), 0);
      expect(find.textContaining('+2'), findsWidgets);
      expect(find.textContaining('-1'), findsWidgets);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(820, 640),
            disableAnimations: true,
          ),
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: BistreLocalizations(
                controller: loadShellCatalogs(),
                child: _wrapCanvas(ctrl),
              ),
            ),
          ),
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_swap')),
      );
      await tester.pump();
      expect(ctrl.compareBaseIndexFor(_kParentId), 0);
      expect(find.textContaining('+1'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mode switching and synchronized side-by-side scrolling map proportionally without loops',
    (tester) async {
      final longA = List<String>.generate(
        40,
        (i) => 'Branch A line $i',
      ).join('\n\n');
      final longB = List<String>.generate(
        60,
        (i) => 'Branch B line $i',
      ).join('\n\n');
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(0, content: longA),
        _makeBranch(1, content: longB),
      ]);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(920, 760),
        settle: true,
      );

      final l10n = loadShellCatalogs();
      await tester.tap(find.text(l10n.t(L10nKey.chatBranchCompareModeSplit)));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle();
      expect(find.byType(BranchSideBySideView), findsOneWidget);

      final baseScrollFinder = find.byKey(
        const ValueKey<String>('branch_compare_scroll_base'),
      );
      final cmpScrollFinder = find.byKey(
        const ValueKey<String>('branch_compare_scroll_compare'),
      );
      final baseView = tester.widget<SingleChildScrollView>(baseScrollFinder);
      final cmpView = tester.widget<SingleChildScrollView>(cmpScrollFinder);
      final baseCtrl = baseView.controller!;
      final cmpCtrl = cmpView.controller!;

      baseCtrl.jumpTo(baseCtrl.position.maxScrollExtent * 0.5);
      await tester.pump();
      final ratioA = baseCtrl.offset / baseCtrl.position.maxScrollExtent;
      final ratioB = cmpCtrl.offset / cmpCtrl.position.maxScrollExtent;
      expect(ratioB, closeTo(ratioA, 0.02));

      await tester.tap(find.text(l10n.t(L10nKey.chatBranchCompareModeStacked)));
      await tester.pumpAndSettle();
      expect(find.byType(BranchStackedView), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Responsive collapse at 620 dp, 200% text scale, Arabic RTL, and 3:1 control contrast',
    (tester) async {
      final ctrl = await _makeController(tester, <EngineNode>[
        _makeBranch(0, content: 'Line one\nLine two'),
        _makeBranch(1, content: 'Line one\nLine three'),
      ]);
      ctrl.setCompareViewMode(_kParentId, BranchCompareViewMode.sideBySide);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(760, 640),
        settle: true,
      );
      expect(find.byType(BranchSideBySideView), findsOneWidget);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(520, 640),
        settle: true,
      );
      expect(find.byType(BranchStackedView), findsOneWidget);
      expect(find.byType(BranchSideBySideView), findsNothing);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(760, 640),
        textScale: 2.0,
        settle: true,
      );
      expect(tester.takeException(), isNull);

      await pumpThemed(
        tester,
        _wrapCanvas(ctrl),
        size: const Size(760, 640),
        locale: 'ar',
        settle: true,
      );
      final pickerA = tester.getRect(
        find.byKey(const ValueKey<String>('branch_compare_picker_a')),
      );
      final pickerB = tester.getRect(
        find.byKey(const ValueKey<String>('branch_compare_picker_b')),
      );
      expect(pickerA.left, greaterThan(pickerB.left));
      expect(tester.takeException(), isNull);

      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        expect(
          BistreAccentOption.contrastRatio(theme.statusOk, theme.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.statusErr, theme.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkSecondary, theme.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
      }
    },
  );
}
