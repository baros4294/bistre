import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_selection_state.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineAgentRun _run({
  required String id,
  required String threadId,
  int stepIndex = 0,
  int createdAtMs = 1000,
  int updatedAtMs = 2000,
  int costMicros = 1000,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  mode: 'act',
  status: EngineRunStatus.completed,
  stepIndex: stepIndex,
  maxSteps: 4,
  unattendedPolicy: 'pause_and_notify',
  lastHeartbeatMs: updatedAtMs,
  costMicros: costMicros,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

Future<FolioController> _bootController(RecordingStubGateway gw) async {
  final l10n = loadShellCatalogs();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    onClockFormatSynced: l10n.setClockFormat,
    isDevEnvironment: true,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  group('StudioSelectionState pure model', () {
    test('openCompareFor updates pair while ledger stays open', () {
      const ids = <String>['run-a', 'run-b', 'run-c'];
      final first = const StudioSelectionState().openCompareFor(
        'run-b',
        runIds: ids,
        activeRunId: 'run-a',
      );
      expect(first.compareOpen, isTrue);
      expect(first.resolveComparePair(ids), (
        baselineId: 'run-a',
        candidateId: 'run-b',
      ));

      final second = first.openCompareFor(
        'run-c',
        runIds: ids,
        activeRunId: 'run-a',
      );
      expect(second.compareOpen, isTrue);
      expect(second.resolveComparePair(ids), (
        baselineId: 'run-a',
        candidateId: 'run-c',
      ));
    });

    test('reconcileActiveThread keeps targeted run then clears on switch', () {
      const runs = <({String id, String threadId})>[
        (id: 'run-b-new', threadId: 'thread-b'),
        (id: 'run-b-old', threadId: 'thread-b'),
        (id: 'run-a', threadId: 'thread-a'),
      ];
      final targeted = const StudioSelectionState().selectRun(
        runId: 'run-b-old',
        threadId: 'thread-b',
      );
      final afterTargetSwitch = targeted.reconcileActiveThread('thread-b');
      expect(afterTargetSwitch.selectedRunId, 'run-b-old');
      expect(
        afterTargetSwitch.resolveInspectedRunId(
          activeThreadId: 'thread-b',
          runs: runs,
        ),
        'run-b-old',
      );

      final afterOtherSwitch = afterTargetSwitch.reconcileActiveThread(
        'thread-a',
      );
      expect(afterOtherSwitch.selectedRunId, isNull);
      expect(
        afterOtherSwitch.resolveInspectedRunId(
          activeThreadId: 'thread-a',
          runs: runs,
        ),
        'run-a',
      );
    });

    test('resolveStudioComparePair falls back when stored IDs vanish', () {
      expect(
        resolveStudioComparePair(
          const <String>['run-x', 'run-y'],
          baselineId: 'stale',
          candidateId: 'missing',
        ),
        (baselineId: 'run-x', candidateId: 'run-y'),
      );
      expect(resolveStudioComparePair(const <String>[]), (
        baselineId: '',
        candidateId: '',
      ));
    });
  });

  group('RunsDockPanel selection', () {
    testWidgets('clicking Compare updates open ledger immediately', (
      tester,
    ) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final tA = gw.seedThread(title: 'Alpha Run');
      final tB = gw.seedThread(title: 'Beta Run');
      final tC = gw.seedThread(title: 'Gamma Run');
      gw.agentRuns.addAll(<EngineAgentRun>[
        _run(id: 'run-a', threadId: tA.id, updatedAtMs: 4000),
        _run(id: 'run-b', threadId: tB.id, updatedAtMs: 3000),
        _run(id: 'run-c', threadId: tC.id),
      ]);
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);
      await ctrl.threadController.selectThread(tA.id);

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 560,
            height: 900,
            child: RunsDockPanel(
              controller: ctrl,
              width: 560,
              initialCompareOpen: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('cmp_run-a_run-b')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_expand_run-c')),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('studio_run_compare_run-c')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_compare_run-c')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('cmp_run-a_run-c')),
        findsOneWidget,
      );

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });

    testWidgets('swap keeps controlled ledger pair synced across rebuilds', (
      tester,
    ) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final tA = gw.seedThread(title: 'First Thread');
      final tB = gw.seedThread(title: 'Second Thread');
      gw.agentRuns.addAll(<EngineAgentRun>[
        _run(id: 'run-a', threadId: tA.id),
        _run(id: 'run-b', threadId: tB.id, updatedAtMs: 3000),
      ]);
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);
      await ctrl.threadController.selectThread(tA.id);

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 560,
            height: 900,
            child: RunsDockPanel(
              controller: ctrl,
              width: 560,
              initialCompareOpen: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('cmp_run-a_run-b')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('studio_compare_swap')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('cmp_run-b_run-a')),
        findsOneWidget,
      );

      ctrl.session.notifyListeners();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('cmp_run-b_run-a')),
        findsOneWidget,
      );

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });

    testWidgets('cross-thread tap keeps older run selected on one card', (
      tester,
    ) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final tA = gw.seedThread(title: 'Thread Alpha');
      final tB = gw.seedThread(title: 'Thread Beta');
      gw.agentRuns.addAll(<EngineAgentRun>[
        _run(id: 'run-b-new', threadId: tB.id, stepIndex: 2, updatedAtMs: 5000),
        _run(id: 'run-b-old', threadId: tB.id),
        _run(
          id: 'run-a-only',
          threadId: tA.id,
          stepIndex: 1,
          updatedAtMs: 3000,
        ),
      ]);
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);
      await ctrl.threadController.selectThread(tA.id);

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            height: 760,
            child: RunsDockPanel(controller: ctrl, width: 360),
          ),
        ),
      );
      await tester.pumpAndSettle();

      bool isCardSelected(String runId) =>
          tester
              .widget<BistreInteractive>(
                find.byKey(ValueKey<String>('studio_run_card_$runId')),
              )
              .selected ??
          false;

      expect(isCardSelected('run-a-only'), isTrue);
      expect(isCardSelected('run-b-new'), isFalse);
      expect(isCardSelected('run-b-old'), isFalse);

      await tester.tap(
        find.byKey(const ValueKey<String>('studio_run_card_run-b-old')),
      );
      await tester.pumpAndSettle();

      expect(ctrl.activeThread?.id, tB.id);
      expect(isCardSelected('run-b-old'), isTrue);
      expect(isCardSelected('run-b-new'), isFalse);
      expect(isCardSelected('run-a-only'), isFalse);

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });
  });
}
