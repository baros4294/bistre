import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/branch_junction_bar.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/shell/controller/stores/render_projection_sync.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

({RecordingStubGateway gw, String parentId}) _threeSiblingForkGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final thread = gw.seedThread(title: 'Fork slot retention');
  final user = gw.seedNode(
    threadId: thread.id,
    role: 'user',
    content: 'Compare three storage strategies.',
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Branch Alpha: single writer queue.',
    meta: const {'model_id': kTestChatModel},
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Branch Beta: WAL with short readers.',
    meta: const {'model_id': kTestChatModel},
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Branch Gamma: bounded checkpoint bursts.',
    meta: const {'model_id': kTestProModel},
  );
  return (gw: gw, parentId: user.id);
}

double _deckSlideX(WidgetTester tester, Finder deckFinder) {
  final transforms = tester.widgetList<Transform>(
    find.descendant(of: deckFinder, matching: find.byType(Transform)),
  );
  for (final t in transforms) {
    final dx = t.transform.getTranslation().x;
    if (dx.abs() > 0.001) return dx;
  }
  return 0.0;
}

void main() {
  testWidgets(
    'sibling branch switch keeps row mounted with FolioSurfaceDeck slide',
    (tester) async {
      final seeded = _threeSiblingForkGateway();
      final h = await ShellHarness.pump(tester, gateway: seeded.gw);
      addTearDown(h.dispose);
      await tester.pumpAndSettle();

      final slotKey = ValueKey<String>('row:fork:${seeded.parentId}');
      final deckKey = ValueKey<String>('branch_deck_${seeded.parentId}');
      final rowStateBefore = tester.state(find.byKey(slotKey));
      final deckStateBefore = tester.state(find.byKey(deckKey));
      expect(
        find.descendant(
          of: find.byKey(slotKey),
          matching: find.textContaining('Branch Gamma'),
        ),
        findsOneWidget,
      );

      h.controller.branchCompareController.selectSiblingBranch(
        seeded.parentId,
        -1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(
        identical(tester.state(find.byKey(slotKey)), rowStateBefore),
        true,
      );
      expect(
        identical(tester.state(find.byKey(deckKey)), deckStateBefore),
        true,
      );
      expect(_deckSlideX(tester, find.byKey(deckKey)), lessThan(0.0));

      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(slotKey),
          matching: find.textContaining('Branch Beta'),
        ),
        findsOneWidget,
      );
      expect(_deckSlideX(tester, find.byKey(deckKey)), 0.0);

      h.controller.branchCompareController.selectSiblingBranch(
        seeded.parentId,
        1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(
        identical(tester.state(find.byKey(slotKey)), rowStateBefore),
        true,
      );
      expect(
        identical(tester.state(find.byKey(deckKey)), deckStateBefore),
        true,
      );
      expect(_deckSlideX(tester, find.byKey(deckKey)), greaterThan(0.0));

      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(slotKey),
          matching: find.textContaining('Branch Gamma'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchJunctionBar retains keyboard focus across sibling switches',
    (tester) async {
      final seeded = _threeSiblingForkGateway();
      final h = await ShellHarness.pump(tester, gateway: seeded.gw);
      addTearDown(h.dispose);
      await tester.pumpAndSettle();

      final junctionFinder = find.byType(BranchJunctionBar);
      final junctionStateBefore = tester.state(junctionFinder);
      final counterText = find.descendant(
        of: find.byKey(const ValueKey<String>('passage_branch_counter')),
        matching: find.byType(InkText),
      );
      final focusNode = Focus.of(tester.element(counterText.first));
      focusNode.requestFocus();
      await tester.pump();
      final primaryBefore = FocusManager.instance.primaryFocus;
      expect(primaryBefore, isNotNull);
      expect(primaryBefore, same(focusNode));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(ValueKey<String>('row:fork:${seeded.parentId}')),
          matching: find.textContaining('Branch Beta'),
        ),
        findsOneWidget,
      );
      expect(FocusManager.instance.primaryFocus, same(primaryBefore));
      expect(
        identical(tester.state(junctionFinder), junctionStateBefore),
        true,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(ValueKey<String>('row:fork:${seeded.parentId}')),
          matching: find.textContaining('Branch Alpha'),
        ),
        findsOneWidget,
      );
      expect(FocusManager.instance.primaryFocus, same(primaryBefore));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(ValueKey<String>('row:fork:${seeded.parentId}')),
          matching: find.textContaining('Branch Beta'),
        ),
        findsOneWidget,
      );
      expect(FocusManager.instance.primaryFocus, same(primaryBefore));
      expect(
        identical(tester.state(junctionFinder), junctionStateBefore),
        true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchCompareCanvas retains mounted state across active sibling switch',
    (tester) async {
      final seeded = _threeSiblingForkGateway();
      final h = await ShellHarness.pump(tester, gateway: seeded.gw);
      addTearDown(h.dispose);
      await tester.pumpAndSettle();

      h.controller.branchCompareController.toggleBranchCompare(seeded.parentId);
      await tester.pumpAndSettle();

      final compareFinder = find.byType(BranchCompareCanvas);
      expect(compareFinder, findsOneWidget);
      final compareStateBefore = tester.state(compareFinder);

      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_swap')),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BranchCompareHeader>(find.byType(BranchCompareHeader))
            .swapTurns,
        1,
      );

      h.controller.branchCompareController.selectSiblingBranch(
        seeded.parentId,
        -1,
      );
      await tester.pumpAndSettle();

      expect(identical(tester.state(compareFinder), compareStateBefore), true);
      expect(tester.widget<BranchCompareCanvas>(compareFinder).activeIndex, 1);
      expect(
        tester
            .widget<BranchCompareHeader>(find.byType(BranchCompareHeader))
            .swapTurns,
        1,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'non-forked rows retain key identity while streaming turn renders cleanly',
    (tester) async {
      final seeded = _threeSiblingForkGateway();
      final h = await ShellHarness.pump(tester, gateway: seeded.gw);
      addTearDown(h.dispose);
      await tester.pumpAndSettle();

      final threadId = h.controller.activeThread!.id;
      final userRowKey = ValueKey<String>('node:${seeded.parentId}');
      final userStateBefore = tester.state(find.byKey(userRowKey));

      h.controller.branchCompareController.selectSiblingBranch(
        seeded.parentId,
        -1,
      );
      await tester.pumpAndSettle();
      expect(
        identical(tester.state(find.byKey(userRowKey)), userStateBefore),
        true,
      );

      h.gateway.emit(RunStartedEvent(threadId: threadId, nodeId: 'stream-1'));
      await tester.pump();
      final streamRowKey = 'row:streaming:$threadId';
      final currentRows = h.controller.threadStore.renderProjection.rows;
      seedThreadRenderProjection(
        h.controller,
        threadId,
        EngineRenderProjection(
          threadId: threadId,
          rows: <EngineRenderRow>[
            ...currentRows,
            EngineRenderRow(
              key: streamRowKey,
              slotKey: streamRowKey,
              kind: 'streaming_turn',
              role: 'assistant',
              body: 'Streaming reply',
            ),
          ],
          visibleNodeCount: currentRows.length,
          navTurnCount: currentRows.length,
        ),
        requestedIsStreaming: true,
      );
      h.controller.threadStore.notify();
      await tester.pump();
      expect(find.byKey(ValueKey<String>(streamRowKey)), findsOneWidget);
      expect(
        identical(tester.state(find.byKey(userRowKey)), userStateBefore),
        true,
      );
      h.gateway.emit(
        RunFinishedEvent(
          threadId: threadId,
          nodeId: 'stream-1',
          cancelled: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
