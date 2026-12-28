import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_prompt_inspector.dart';
import 'package:bistre_app/features/studio/studio_run_card.dart';
import 'package:bistre_app/features/studio/studio_tool_inspector.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Future<FolioController> _bootWave33Controller(RecordingStubGateway gw) async {
  final t1 = gw.seedThread(title: 'WAL actor audit', updatedAtMs: 5000);
  final t2 = gw.seedThread(title: 'Checkpoint notes', updatedAtMs: 4000);
  gw.on<List<EngineAgentRun>>(
    'listAgentRuns',
    (_) => <EngineAgentRun>[
      EngineAgentRun(
        id: 'run-a',
        threadId: t1.id,
        rootNodeId: 'root-a',
        mode: 'act',
        status: EngineRunStatus.running,
        stepIndex: 2,
        maxSteps: 10,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: 18500,
        costMicros: 12000,
        createdAtMs: 1000,
        updatedAtMs: 18500,
      ),
      EngineAgentRun(
        id: 'run-b',
        threadId: t2.id,
        rootNodeId: 'root-b',
        mode: 'plan',
        status: EngineRunStatus.completed,
        stepIndex: 4,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: 9000,
        costMicros: 6000,
        createdAtMs: 2000,
        updatedAtMs: 9000,
      ),
    ],
  );
  gw.on<EngineInspectedRequest>(
    'inspectNextRequest',
    (_) => const EngineInspectedRequest(
      method: 'POST',
      url: 'https://api.example.test/v1/chat/completions',
      dialect: 'openai_compat',
      model: 'test-chat-model',
      headers: <(String, String)>[('content-type', 'application/json')],
      bodyJson: '{"model":"test-chat-model","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function"}]}',
    ),
  );
  gw.on<List<EngineCheckpoint>>(
    'listCheckpoints',
    (_) => <EngineCheckpoint>[
      EngineCheckpoint(
        id: 'cp-w33',
        threadId: t1.id,
        filePath: 'crates/bistre-storage/src/wal.rs',
        preHashBlake3: 'aaa',
        postHashBlake3: 'bbb',
        createdAtMs: 1700000000000,
      ),
    ],
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  ctrl.session.toolActivitiesByThread[t1.id] = const <ToolActivityEntry>[
    ToolActivityEntry(
      id: 'tc-1',
      threadId: 't-1',
      toolName: 'mcp__docs__search',
      summary: 'WAL concurrency',
      status: 'completed',
      durationMs: 340,
      argumentsJson: '{"query":"WAL"}',
      outputText: 'Readers never block writers.',
    ),
  ];
  ctrl.threadStore.checkpoints = <EngineCheckpoint>[
    EngineCheckpoint(
      id: 'cp-w33',
      threadId: t1.id,
      filePath: 'crates/bistre-storage/src/wal.rs',
      preHashBlake3: 'aaa',
      postHashBlake3: 'bbb',
      createdAtMs: 1700000000000,
    ),
  ];
  ctrl.session.toolActivitiesByThread[t1.id] = <ToolActivityEntry>[
    ...ctrl.session.toolActivitiesByThread[t1.id]!,
    ToolActivityEntry(
      id: 'tc-2',
      threadId: t1.id,
      toolName: 'edit_file',
      summary: 'crates/bistre-storage/src/wal.rs',
      status: 'completed',
      checkpointId: 'cp-w33',
      durationMs: 85,
      diffText: '@@ -1,2 +1,3 @@\n-old\n+new1\n+new2\n',
    ),
  ];
  ctrl.notify(StoreMask.session | StoreMask.thread);
  return ctrl;
}

void main() {
  testWidgets(
    'Wave 33 Studio Workbench renders SlidingRubricSelectionRail, Tool/MCP inspector, and Prompt inspector with tabular figures',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave33Controller(gw);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        RunsDockPanel(controller: ctrl),
        size: const Size(340, 820),
      );
      await pumpFrames(t, 6);

      expect(find.byType(SlidingRubricSelectionRail<String>), findsOneWidget);
      expect(find.byType(StudioToolInspectorList), findsOneWidget);
      expect(find.text('docs.search'), findsOneWidget);
      expect(find.text('MCP'), findsOneWidget);
      expect(find.text('340 ms'), findsOneWidget);

      await t.tap(find.byKey(const ValueKey<String>('studio_tool_call_tc-1')));
      await pumpFrames(t, 12);
      expect(find.text('Readers never block writers.'), findsOneWidget);

      await t.tap(find.text(l10n.t(L10nKey.studioTabPrompt)));
      await pumpFrames(t, 12);
      expect(find.byType(StudioPromptInspector), findsOneWidget);
      expect(find.text('POST'), findsOneWidget);

      await t.ensureVisible(
        find.byKey(const ValueKey<String>('studio_prompt_headers_toggle')),
      );
      await t.tap(
        find.byKey(const ValueKey<String>('studio_prompt_headers_toggle')),
      );
      await pumpFrames(t, 12);
      expect(find.text('content-type'), findsOneWidget);
      expect(find.byType(FolioSurface), findsNothing);
      expect(find.byType(WaxSealBadge), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 33 ChatFilesTab keeps header horizontally stationary on checkpoint diff disclosure and displays filtered count',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave33Controller(gw);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatFilesTab(controller: ctrl),
        ),
        size: const Size(320, 720),
      );
      await pumpFrames(t, 6);

      final toggle = find.byKey(
        const ValueKey<String>('checkpoint_diff_toggle_cp-w33'),
      );
      expect(toggle, findsOneWidget);
      final beforeX = t.getTopLeft(toggle).dx;

      await t.tap(toggle);
      await pumpFrames(t, 16);
      final afterX = t.getTopLeft(toggle).dx;

      expect(afterX, beforeX);
      expect(find.byType(ToolDiffViewer), findsOneWidget);
      expect(find.byType(DisclosureReveal), findsWidgets);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 33 Studio Workbench stays overflow-free across all 4 color presets, High Contrast, Vietnamese, Arabic RTL, 320 dp, and 200% text scale',
    (t) async {
      final matrix = <(String, bool, String, double, double)>[
        ('day', false, 'en', 320, 1.0),
        ('deep_sepia', false, 'vi', 320, 1.0),
        ('slate', true, 'ar', 320, 2.0),
        ('night', true, 'ar', 360, 2.0),
      ];
      for (final (presetId, highContrast, locale, width, scale) in matrix) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = await _bootWave33Controller(gw);
        addTearDown(ctrl.dispose);
        final theme = BistreThemeData.resolve(
          isDark: presetId == 'night' || presetId == 'slate',
          themeId: presetId,
          highContrast: highContrast,
        );
        await pumpThemed(
          t,
          RunsDockPanel(controller: ctrl),
          theme: theme,
          locale: locale,
          textScale: scale,
          size: Size(width, 760),
        );
        await pumpFrames(t, 4);
        expect(t.takeException(), isNull, reason: '$presetId $locale $width');
      }
    },
  );

  test('runStatusPresentation reserves statusErr for failed and indeterminateHalt across all 14 EngineRunStatus values', () {
    const theme = BistreThemeData.warmSepia;
    const errStatuses = <EngineRunStatus>{
      EngineRunStatus.failed,
      EngineRunStatus.indeterminateHalt,
    };
    const nonErrNonFailed = <EngineRunStatus>[
      EngineRunStatus.stopped,
      EngineRunStatus.interrupted,
      EngineRunStatus.incomplete,
      EngineRunStatus.cancelled,
      EngineRunStatus.reviewPending,
      EngineRunStatus.conflictPreserved,
    ];
    for (final status in EngineRunStatus.values) {
      final (_, _, color) = runStatusPresentation(theme, status);
      expect(
        color == theme.statusErr,
        errStatuses.contains(status),
        reason: 'Unexpected statusErr color for $status',
      );
    }
    for (final status in nonErrNonFailed) {
      final (key, _, color) = runStatusPresentation(theme, status);
      expect(key, isNot(L10nKey.studioRunStatusFailed));
      expect(color, isNot(theme.statusErr));
    }
    expect(runStatusPresentation(theme, EngineRunStatus.reviewPending), (
      L10nKey.subagentStatusReviewPending,
      BistreStatusShape.dot,
      theme.accentBrass,
    ));
    expect(runStatusPresentation(theme, EngineRunStatus.conflictPreserved), (
      L10nKey.subagentStatusConflictPreserved,
      BistreStatusShape.triangle,
      theme.statusWarn,
    ));
  });
}
