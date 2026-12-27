import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);

EngineNode _mkNode(String id, String? parent, String role, int ms) =>
    EngineNode(
      id: id,
      threadId: 't1',
      parentId: parent,
      role: role,
      content: 'Turn $id',
      createdAtMs: ms,
    );

EngineCheckpoint _mkCp(String id, String? nodeId, String path, int ms) =>
    EngineCheckpoint(
      id: id,
      threadId: 't1',
      nodeId: nodeId,
      filePath: path,
      preHashBlake3: 'a',
      postHashBlake3: 'b',
      createdAtMs: ms,
      preImageBytes: 4,
    );

void registerTurnRewindPerfTests(RecordingStubGateway Function() seedGateway) {
  test('precomputeTurnFileCounts matches legacy DFS across DAGs, cycles, and legacy checkpoints', () {
    final all = <EngineNode>[
      _mkNode('u1', null, 'user', 100),
      _mkNode('a1', 'u1', 'assistant', 110),
      _mkNode('u_off', 'a1', 'user', 120),
      _mkNode('a_off', 'u_off', 'assistant', 130),
      _mkNode('u2', 'a1', 'user', 200),
      _mkNode('a2', 'u2', 'assistant', 210),
      _mkNode('u3', 'a2', 'user', 300),
      _mkNode('c1', 'c2', 'assistant', 400),
      _mkNode('c2', 'c1', 'assistant', 410),
    ];
    final visible = <EngineNode>[all[0], all[1], all[4], all[5], all[6]];
    final cps = <EngineCheckpoint>[
      _mkCp('cp1', 'a1', 'lib/a.dart', 115),
      _mkCp('cp2', 'a_off', 'lib/off.dart', 135),
      _mkCp('cp3', 'a2', 'lib/a.dart', 215),
      _mkCp('cp4', 'u3', 'lib/b.dart', 305),
      _mkCp('cp5', 'c1', 'lib/cycle.dart', 405),
      _mkCp('cp6', null, 'lib/legacy_old.dart', 150),
      _mkCp('cp7', null, 'lib/b.dart', 350),
      _mkCp('cp8', null, 'lib/legacy_new.dart', 360),
    ];
    final actual = precomputeTurnFileCounts(
      allThreadNodes: all,
      visibleBranchNodes: visible,
      checkpoints: cps,
    );
    for (final t in visible.where((n) => n.role == 'user')) {
      expect(actual[t.id], _legacyCountFilesForTurn(t.id, all, cps));
    }

    // Non-monotonic timestamps + turn missing from allThreadNodes.
    final skewVis = <EngineNode>[
      _mkNode('u_hi', null, 'user', 500),
      _mkNode('u_lo', 'u_hi', 'user', 100),
      _mkNode('u_missing', 'u_lo', 'user', 200),
    ];
    final skewAll = <EngineNode>[skewVis[0], skewVis[1]];
    final skewCps = <EngineCheckpoint>[
      _mkCp('s1', 'u_lo', 'lib/x.dart', 110),
      _mkCp('s2', null, 'lib/y.dart', 250),
    ];
    final skewActual = precomputeTurnFileCounts(
      allThreadNodes: skewAll,
      visibleBranchNodes: skewVis,
      checkpoints: skewCps,
    );
    for (final t in skewVis) {
      expect(
        skewActual[t.id],
        _legacyCountFilesForTurn(t.id, skewAll, skewCps),
      );
    }
  });

  testWidgets(
    'TurnRewindOverlay caches turn counts and previews across selection and conflict toggles',
    (t) async {
      await openChatShell(t, seedGateway(), (s) async {
        final preBefore = debugRewindPrecomputeCount;
        final prevBefore = debugRewindPreviewCount;
        s.controller.openRewindMenu();
        await _settle(t);
        expect(debugRewindPrecomputeCount - preBefore, 1);
        expect(debugRewindPreviewCount - prevBefore, 2);

        final preAfterOpen = debugRewindPrecomputeCount;
        final prevAfterOpen = debugRewindPreviewCount;
        final narrowToggle = find.byKey(
          const ValueKey<String>('workbench_narrow_rail_toggle'),
        );
        if (narrowToggle.evaluate().isNotEmpty) {
          await tapVisible(t, narrowToggle);
          await pumpFrames(t, 4);
        }
        await tapVisible(
          t,
          find.descendant(
            of: find.byType(TurnRewindOverlay),
            matching: find.text('Where to?'),
          ),
        );
        await _settle(t);
        expect(debugRewindPrecomputeCount, preAfterOpen);
        expect(debugRewindPreviewCount, prevAfterOpen);

        await tapVisible(t, _btn(s.t(L10nKey.rewindConflictOverwrite)));
        await pumpFrames(t, 2);
        await tapVisible(t, _btn(s.t(L10nKey.rewindConflictSkip)));
        await pumpFrames(t, 2);
        expect(debugRewindPrecomputeCount, preAfterOpen);
        expect(debugRewindPreviewCount, prevAfterOpen);

        final firstUserId = s.controller.visibleBranchNodes.first.id;
        s.controller.threadStore.checkpoints = <EngineCheckpoint>[
          _mkCp('cp-live', firstUserId, 'lib/live.dart', 5000),
        ];
        s.controller.threadStore.notify();
        await pumpFrames(t, 2);
        expect(debugRewindPrecomputeCount, preAfterOpen + 1);

        s.controller.closeRewindMenu();
        await pumpFrames(t, 2);
        final preCp = debugRewindPrecomputeCount;
        final prevCp = debugRewindPreviewCount;
        s.controller.openRewindMenu(checkpointId: 'cp-live');
        await _settle(t);
        expect(debugRewindPrecomputeCount, preCp);
        expect(debugRewindPreviewCount, prevCp);
      });
    },
  );

  testWidgets(
    'TurnRewindOverlay virtualizes 100 user turns and 40 previewed file cards',
    (t) async {
      final gw = _seedLargeRewindGateway(userTurns: 100, files: 40);
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        s.controller.openRewindMenu();
        await _settle(t);
        expect(find.byType(ListView), findsWidgets);
        final builtRows = find
            .descendant(
              of: find.byType(TurnRewindOverlay),
              matching: find.byType(BistreInteractive),
            )
            .evaluate()
            .length;
        final builtDiffs = find
            .byType(ToolDiffViewer, skipOffstage: false)
            .evaluate()
            .length;
        expect(builtRows, inInclusiveRange(1, 39));
        expect(builtDiffs, inInclusiveRange(1, 14));

        s.controller.closeRewindMenu();
        await pumpFrames(t, 2);
        s.controller.openRewindMenu(checkpointId: 'cp-0');
        await _settle(t);
        final cpDiffs = find
            .byType(ToolDiffViewer, skipOffstage: false)
            .evaluate()
            .length;
        expect(cpDiffs, inInclusiveRange(1, 14));
      });
    },
  );

  test('benchmark: 200 user turns, 1000 nodes, 500 checkpoints reduces per-click rebuild by >=90%', () {
    final (allNodes, visibleNodes, checkpoints) = _buildBenchmarkGraph(
      userTurns: 200,
      totalNodes: 1000,
      checkpointCount: 500,
    );
    final userTurns = [
      for (final n in visibleNodes.reversed)
        if (n.role == 'user') n,
    ];
    int runLegacy() {
      var sum = 0;
      for (final turn in userTurns) {
        sum +=
            plainPreview(turn.content).length +
            _legacyCountFilesForTurn(turn.id, allNodes, checkpoints);
      }
      return sum;
    }

    final baseOpen = Stopwatch()..start();
    final baseCheck = runLegacy();
    baseOpen.stop();

    const clicks = 5;
    final baseClick = Stopwatch()..start();
    for (var c = 0; c < clicks; c++) {
      runLegacy();
    }
    baseClick.stop();

    final optOpen = Stopwatch()..start();
    final counts = precomputeTurnFileCounts(
      allThreadNodes: allNodes,
      visibleBranchNodes: visibleNodes,
      checkpoints: checkpoints,
    );
    final cached = [
      for (final turn in userTurns)
        (
          id: turn.id,
          summary: plainPreview(turn.content),
          count: counts[turn.id] ?? 0,
        ),
    ];
    optOpen.stop();

    var optCheck = 0;
    final optClick = Stopwatch()..start();
    for (var c = 0; c < clicks; c++) {
      for (final row in cached) {
        optCheck += row.summary.length + row.count;
      }
    }
    optClick.stop();

    final baseUs = baseClick.elapsedMicroseconds / clicks;
    final optUs = optClick.elapsedMicroseconds / clicks;
    final reductionPct = (1 - (optUs / baseUs)) * 100;
    debugPrint(
      'turn_rewind_benchmark: open ${baseOpen.elapsedMilliseconds}ms -> '
      '${optOpen.elapsedMilliseconds}ms | per-click '
      '${baseUs.toStringAsFixed(0)}us -> ${optUs.toStringAsFixed(0)}us '
      '(${reductionPct.toStringAsFixed(2)}% reduction)',
    );
    expect(optCheck, greaterThan(0));
    expect(baseCheck, greaterThan(0));
    expect(reductionPct, greaterThanOrEqualTo(90));
  });
}

int _legacyCountFilesForTurn(
  String turnNodeId,
  List<EngineNode> allThreadNodes,
  List<EngineCheckpoint> checkpoints,
) {
  if (checkpoints.isEmpty) return 0;
  final children = <String, List<String>>{};
  int? targetMs;
  for (final n in allThreadNodes) {
    if (n.id == turnNodeId) targetMs = n.createdAtMs;
    if (n.parentId case final p?) (children[p] ??= []).add(n.id);
  }
  final desc = <String>{};
  for (final stack = [turnNodeId]; stack.isNotEmpty;) {
    final id = stack.removeLast();
    if (desc.add(id)) stack.addAll(children[id] ?? const []);
  }
  return {
    for (final cp in checkpoints)
      if ((cp.nodeId != null && desc.contains(cp.nodeId)) ||
          (cp.nodeId == null && targetMs != null && cp.createdAtMs >= targetMs))
        cp.filePath,
  }.length;
}

RecordingStubGateway _seedLargeRewindGateway({
  required int userTurns,
  required int files,
}) {
  final gw = wireChatActionStubs(
    RecordingStubGateway(seedConnectedOpenAi: true),
  );
  final th = gw.seedThread(title: 'Long Session', updatedAtMs: 5000);
  String? parent;
  for (var i = 0; i < userTurns; i++) {
    parent = gw
        .seedNode(
          threadId: th.id,
          parentId: parent,
          role: 'user',
          content: 'User prompt #$i with **markdown** and `code_span_$i`',
        )
        .id;
    parent = gw
        .seedNode(
          threadId: th.id,
          parentId: parent,
          role: 'assistant',
          content: 'Reply #$i',
        )
        .id;
  }
  final previews = List<EngineRewindFilePreview>.generate(
    files,
    (i) => EngineRewindFilePreview(
      filePath: 'src/file_$i.dart',
      action: EngineRewindFileAction.restore,
      diffText:
          '--- a/src/file_$i.dart\n+++ b/src/file_$i.dart\n@@ -1 +1 @@\n-a\n+b\n',
    ),
    growable: false,
  );
  gw.on<EngineRewindPreview>(
    'previewRewind',
    (_) => EngineRewindPreview(files: previews),
  );
  return gw;
}

(List<EngineNode>, List<EngineNode>, List<EngineCheckpoint>)
_buildBenchmarkGraph({
  required int userTurns,
  required int totalNodes,
  required int checkpointCount,
}) {
  final all = <EngineNode>[], visible = <EngineNode>[];
  String? parent;
  var ms = 1000;
  for (var i = 0; i < userTurns; i++) {
    final u = EngineNode(
      id: 'u$i',
      threadId: 'bench',
      parentId: parent,
      role: 'user',
      content: '## Step $i\n- Refactor `module_$i.dart` and verify **tests**.',
      createdAtMs: ms += 10,
    );
    final a = EngineNode(
      id: 'a$i',
      threadId: 'bench',
      parentId: u.id,
      role: 'assistant',
      content: 'Done $i',
      createdAtMs: ms += 10,
    );
    all.addAll([u, a]);
    visible.addAll([u, a]);
    parent = a.id;
  }
  for (var i = all.length; i < totalNodes; i++) {
    all.add(
      EngineNode(
        id: 'branch_$i',
        threadId: 'bench',
        parentId: visible[i % visible.length].id,
        role: i.isEven ? 'assistant' : 'user',
        content: 'Branch node $i',
        createdAtMs: ms += 1,
      ),
    );
  }
  final cps = List<EngineCheckpoint>.generate(
    checkpointCount,
    (i) => EngineCheckpoint(
      id: 'cp_$i',
      threadId: 'bench',
      nodeId: i % 20 == 0 ? null : all[(i * 7) % all.length].id,
      filePath: 'lib/file_${i % 60}.dart',
      preHashBlake3: 'a',
      postHashBlake3: 'b',
      createdAtMs: 1000 + (i * 10),
      preImageBytes: 16,
    ),
    growable: false,
  );
  return (all, visible, cps);
}
