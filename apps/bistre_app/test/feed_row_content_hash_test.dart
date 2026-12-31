import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/shell/controller/stores/render_projection_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

EngineRenderRow _userRow({
  required int contentHash,
  required int pagerIndex,
  required int pagerTotal,
  required List<String> actions,
}) => EngineRenderRow(
  key: 'row:u-1',
  kind: 'user_message',
  nodeId: 'u-1',
  nodeIndex: 0,
  coveredNodeIds: const <String>['u-1'],
  createdAtMs: 1700000000000,
  body: 'Earlier prompt',
  actions: actions,
  branchPager: EngineRenderBranchPager(
    parentKey: 'root',
    index: pagerIndex,
    total: pagerTotal,
    siblingIds: List<String>.generate(pagerTotal, (i) => 'u-1-$i'),
  ),
  contentHash: contentHash,
);

EngineRenderRow _planRow({
  required int contentHash,
  required String title,
  required String summary,
}) => EngineRenderRow(
  key: 'row:plan-1',
  kind: 'plan_approval',
  nodeId: 'p-1',
  nodeIndex: 1,
  coveredNodeIds: const <String>['p-1'],
  role: 'assistant',
  createdAtMs: 1700000001000,
  planTitle: title,
  planSummary: summary,
  actions: const <String>['approve_plan', 'revise_plan'],
  style: const EngineRenderRowStyle(canAct: true),
  contentHash: contentHash,
);

EngineRenderRow _unchangedAssistantRow({required int contentHash}) =>
    EngineRenderRow(
      key: 'row:a-2',
      kind: 'assistant_turn',
      nodeId: 'a-2',
      nodeIndex: 2,
      coveredNodeIds: const <String>['a-2'],
      role: 'assistant',
      createdAtMs: 1700000002000,
      body: 'Unchanged assistant reply',
      actions: const <String>['copy'],
      contentHash: contentHash,
    );

EngineRenderProjection _projection(
  String threadId,
  List<EngineRenderRow> rows,
) => EngineRenderProjection(
  threadId: threadId,
  rows: rows,
  visibleNodeCount: rows.length,
  navTurnCount: rows.length,
);

Future<void> _applyProjection(
  WidgetTester tester,
  ShellHarness h,
  String threadId,
  List<EngineRenderRow> rows,
) async {
  seedThreadRenderProjection(
    h.controller,
    threadId,
    _projection(threadId, rows),
    requestedIsStreaming: false,
  );
  h.controller.threadStore.notify();
  await tester.pump();
}

ReadingColumn _rowColumn(WidgetTester tester, String rowKey) =>
    tester.widget<ReadingColumn>(
      find.descendant(
        of: find.byKey(ValueKey<String>(rowKey)),
        matching: find.byType(ReadingColumn),
      ),
    );

void main() {
  testWidgets(
    'earlier row updates pager, actions, approval on new contentHash',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      final threadId = h.controller.activeThread!.id;

      await _applyProjection(tester, h, threadId, <EngineRenderRow>[
        _userRow(
          contentHash: 101,
          pagerIndex: 0,
          pagerTotal: 2,
          actions: const <String>['copy', 'edit', 'delete', 'branch_switch'],
        ),
        _planRow(contentHash: 201, title: 'Draft Plan', summary: 'Step A'),
        _unchangedAssistantRow(contentHash: 301),
      ]);

      final initialJunction = tester.widget<BranchJunctionBar>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('row:u-1')),
          matching: find.byType(BranchJunctionBar),
        ),
      );
      expect(initialJunction.branch.index, 0);
      expect(initialJunction.branch.total, 2);
      final initialPassage = tester.widget<PassageItem>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('row:u-1')),
          matching: find.byType(PassageItem),
        ),
      );
      expect(initialPassage.onEditResend, isNotNull);
      expect(initialPassage.onDelete, isNotNull);
      expect(find.text('Draft Plan'), findsOneWidget);
      expect(find.text('Step A'), findsOneWidget);

      await _applyProjection(tester, h, threadId, <EngineRenderRow>[
        _userRow(
          contentHash: 102,
          pagerIndex: 1,
          pagerTotal: 3,
          actions: const <String>['copy'],
        ),
        _planRow(contentHash: 202, title: 'Revised Plan', summary: 'Step B'),
        _unchangedAssistantRow(contentHash: 301),
      ]);

      final updatedJunction = tester.widget<BranchJunctionBar>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('row:u-1')),
          matching: find.byType(BranchJunctionBar),
        ),
      );
      expect(updatedJunction.branch.index, 1);
      expect(updatedJunction.branch.total, 3);
      final updatedPassage = tester.widget<PassageItem>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('row:u-1')),
          matching: find.byType(PassageItem),
        ),
      );
      expect(updatedPassage.onEditResend, isNull);
      expect(updatedPassage.onDelete, isNull);
      expect(find.text('Revised Plan'), findsOneWidget);
      expect(find.text('Step B'), findsOneWidget);
      expect(find.text('Draft Plan'), findsNothing);
    },
  );

  testWidgets(
    'unchanged row keeps cached memoized child across projection updates',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      final threadId = h.controller.activeThread!.id;

      await _applyProjection(tester, h, threadId, <EngineRenderRow>[
        _userRow(
          contentHash: 101,
          pagerIndex: 0,
          pagerTotal: 2,
          actions: const <String>['copy', 'edit'],
        ),
        _unchangedAssistantRow(contentHash: 301),
      ]);

      final unchangedBefore = _rowColumn(tester, 'row:a-2');
      final mutatedBefore = _rowColumn(tester, 'row:u-1');

      await _applyProjection(tester, h, threadId, <EngineRenderRow>[
        _userRow(
          contentHash: 102,
          pagerIndex: 1,
          pagerTotal: 2,
          actions: const <String>['copy'],
        ),
        _unchangedAssistantRow(contentHash: 301),
      ]);

      final unchangedAfter = _rowColumn(tester, 'row:a-2');
      final mutatedAfter = _rowColumn(tester, 'row:u-1');

      expect(identical(unchangedBefore, unchangedAfter), isTrue);
      expect(identical(mutatedBefore, mutatedAfter), isFalse);
    },
  );
}
