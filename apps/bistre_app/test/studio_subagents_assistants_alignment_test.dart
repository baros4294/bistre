import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/features/assistants/assistant_editor_dialog.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

const int _kTs = 1735742100000;

void _expectAlignedY(Rect a, Rect b, {double maxDelta = 1.5}) {
  expect((a.center.dy - b.center.dy).abs(), lessThanOrEqualTo(maxDelta));
}

Future<FolioController> _bootFixture(RecordingStubGateway gw) async {
  final t1 = gw.seedThread(title: 'Storage WAL audit', updatedAtMs: _kTs);
  final t2 = gw.seedThread(
    title: 'Protocol cleanup',
    updatedAtMs: _kTs - 60000,
  );
  final seededRuns = <EngineAgentRun>[
    EngineAgentRun(
      id: 'run-1',
      threadId: t1.id,
      rootNodeId: 'root-1',
      mode: 'act',
      status: EngineRunStatus.completed,
      stepIndex: 2,
      maxSteps: 8,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: _kTs,
      costMicros: 12000,
      createdAtMs: _kTs - 12500,
      updatedAtMs: _kTs,
    ),
    EngineAgentRun(
      id: 'run-2',
      threadId: t2.id,
      rootNodeId: 'root-2',
      mode: 'plan',
      status: EngineRunStatus.completed,
      stepIndex: 4,
      maxSteps: 8,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: _kTs - 50000,
      costMicros: 8000,
      createdAtMs: _kTs - 60000,
      updatedAtMs: _kTs - 50000,
    ),
    EngineAgentRun(
      id: 'sub-1',
      threadId: t1.id,
      rootNodeId: 'root-1',
      mode: 'act',
      status: EngineRunStatus.running,
      stepIndex: 1,
      maxSteps: 6,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: _kTs,
      costMicros: 3200,
      createdAtMs: _kTs - 4000,
      updatedAtMs: _kTs,
      parentRunId: 'run-1',
      subRunId: 'sub-1',
      heldBy: 'orchestrator',
    ),
  ];
  gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => seededRuns);
  gw.on<EngineSubagentTranscriptSlice>(
    'listSubagentTranscript',
    (call) => EngineSubagentTranscriptSlice(
      subRunId: 'sub-1',
      mode: (call.named['mode'] as String?) ?? 'index',
      totalEntries: 2,
      indexRows: const <EngineSubagentTranscriptIndexRow>[
        EngineSubagentTranscriptIndexRow(
          step: 1,
          eventType: 'tool_call',
          toolName: 'read_file',
          targetSummary: 'crates/bistre-core/src/lib.rs',
          status: 'ok',
          errorFlag: false,
          charLen: 120,
        ),
        EngineSubagentTranscriptIndexRow(
          step: 2,
          eventType: 'tool_call',
          toolName: 'grep',
          targetSummary: 'StudioRunComparisonLedger',
          status: 'running',
          errorFlag: false,
          charLen: 64,
        ),
      ],
      entries: const <EngineSubagentTranscriptEntry>[
        EngineSubagentTranscriptEntry(
          id: 'e-1',
          step: 1,
          role: 'orchestrator',
          toolName: 'read_file',
          content: 'fn main() {}',
          status: 'ok',
          createdAtMs: _kTs - 3500,
          truncated: false,
        ),
      ],
    ),
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  ctrl.session.agentRuns = seededRuns;
  ctrl.session.toolActivitiesByThread[t1.id] = <ToolActivityEntry>[
    ToolActivityEntry(
      id: 'tc-1',
      threadId: t1.id,
      toolName: 'read_file',
      summary: 'crates/bistre-core/src/lib.rs',
      status: 'completed',
      durationMs: 140,
    ),
  ];
  ctrl.notify(StoreMask.session | StoreMask.thread);
  return ctrl;
}

Future<void> _pumpSurface(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1280, 800),
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
}) async {
  await pumpThemed(
    tester,
    Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: child,
      ),
    ),
    size: size,
    textScale: textScale,
    locale: locale,
  );
}

void main() {
  group('Studio, Subagents, and Assistants alignment & responsive matrix', () {
    testWidgets(
      'StudioRunComparisonLedger aligns pickers, swap button, and settles in 0 ms under disableAnimations',
      (tester) async {
        final gw = RecordingStubGateway();
        final ctrl = await _bootFixture(gw);
        addTearDown(ctrl.dispose);

        await _pumpSurface(
          tester,
          Center(
            child: SizedBox(
              width: 640,
              child: StudioRunComparisonLedger(
                runs: ctrl.agentRuns.take(2).toList(),
                controller: ctrl,
              ),
            ),
          ),
          disableAnimations: true,
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final basePicker = find.byKey(
          const ValueKey<String>('studio_compare_baseline_picker'),
        );
        final swapBtn = find.byKey(
          const ValueKey<String>('studio_compare_swap'),
        );
        final candPicker = find.byKey(
          const ValueKey<String>('studio_compare_candidate_picker'),
        );
        final baseRect = tester.getRect(basePicker);
        final swapRect = tester.getRect(swapBtn);
        final candRect = tester.getRect(candPicker);

        _expectAlignedY(baseRect, swapRect);
        _expectAlignedY(baseRect, candRect);
        expect((baseRect.width - candRect.width).abs(), lessThanOrEqualTo(0.5));

        await tester.tap(swapBtn);
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Studio RunsDockPanel renders cleanly across desktop, 320px mobile, 200% text scale, and Arabic RTL',
      (tester) async {
        final gw = RecordingStubGateway();
        final ctrl = await _bootFixture(gw);
        addTearDown(ctrl.dispose);

        for (final (size, scale, locale) in const <(Size, double, String)>[
          (Size(1280, 800), 1.0, 'en'),
          (Size(320, 640), 1.0, 'en'),
          (Size(360, 720), 2.0, 'en'),
          (Size(420, 720), 1.0, 'ar'),
        ]) {
          await _pumpSurface(
            tester,
            SizedBox(
              width: size.width < 420 ? size.width : 360,
              height: size.height,
              child: RunsDockPanel(controller: ctrl),
            ),
            size: size,
            textScale: scale,
            locale: locale,
            disableAnimations: true,
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'ChatInlineHelperStrip uses DisclosureReveal + trailing VSyncDisclosureChevron and aligns header controls',
      (tester) async {
        final gw = RecordingStubGateway();
        final ctrl = await _bootFixture(gw);
        addTearDown(ctrl.dispose);

        for (final (size, scale, locale) in const <(Size, double, String)>[
          (Size(1280, 800), 1.0, 'en'),
          (Size(320, 640), 1.0, 'en'),
          (Size(360, 720), 2.0, 'en'),
          (Size(420, 720), 1.0, 'ar'),
        ]) {
          await _pumpSurface(
            tester,
            Align(
              alignment: Alignment.bottomCenter,
              child: ChatInlineHelperStrip(controller: ctrl),
            ),
            size: size,
            textScale: scale,
            locale: locale,
            disableAnimations: true,
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.byType(DisclosureReveal), findsOneWidget);
          expect(find.byType(VSyncDisclosureChevron), findsOneWidget);

          final stripRect = tester.getRect(
            find.byKey(const ValueKey<String>('chat_inline_helper_strip')),
          );
          final chevronRect = tester.getRect(
            find.byType(VSyncDisclosureChevron),
          );
          if (locale == 'ar') {
            expect(chevronRect.center.dx, lessThan(stripRect.center.dx));
          } else {
            expect(chevronRect.center.dx, greaterThan(stripRect.center.dx));
          }
        }

        // Collapse and expand settle in 0 ms under disableAnimations.
        await tester.tap(find.byType(VSyncDisclosureChevron));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.tap(find.byType(VSyncDisclosureChevron));
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SubagentLiveDrawer aligns step row trailing chevrons and settles step expansion in 0 ms',
      (tester) async {
        final gw = RecordingStubGateway();
        final ctrl = await _bootFixture(gw);
        addTearDown(ctrl.dispose);
        final subRun = ctrl.agentRuns.firstWhere((r) => r.id == 'sub-1');

        for (final (size, scale, locale) in const <(Size, double, String)>[
          (Size(1280, 800), 1.0, 'en'),
          (Size(320, 640), 1.0, 'en'),
          (Size(360, 720), 2.0, 'en'),
          (Size(420, 720), 1.0, 'ar'),
        ]) {
          await _pumpSurface(
            tester,
            SubagentLiveDrawer(
              controller: ctrl,
              run: subRun,
              docked: true,
              dockedWidth: size.width < 420 ? size.width : 380,
              onClose: () {},
            ),
            size: size,
            textScale: scale,
            locale: locale,
            disableAnimations: true,
          );
          await tester.pump();
          await tester.pump();
          expect(tester.takeException(), isNull);
        }

        final chevrons = find.byType(VSyncDisclosureChevron);
        expect(chevrons, findsNWidgets(2));
        final c0 = tester.getRect(chevrons.at(0));
        final c1 = tester.getRect(chevrons.at(1));
        expect((c0.right - c1.right).abs(), lessThanOrEqualTo(0.5));

        // Expand first step under disableAnimations -> 0 ms settle.
        await tester.tap(chevrons.first);
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'AssistantEditorDialog aligns dropdowns, vertical capability list, sampling disclosure, and footer across viewports',
      (tester) async {
        final gw = RecordingStubGateway();
        final ctrl = await _bootFixture(gw);
        addTearDown(ctrl.dispose);

        await _pumpSurface(
          tester,
          AssistantEditorDialog(
            controller: ctrl,
            initial: ctrl.assistants.first,
            onClose: () {},
          ),
          disableAnimations: true,
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        // Right-pane dropdowns share uniform width and trailing edge.
        final providerDropdown = find.byKey(
          const Key('assistant_editor_provider_dropdown'),
        );
        final trustDropdown = find.byKey(
          const Key('assistant_editor_trust_dropdown'),
        );
        expect(providerDropdown, findsOneWidget);
        expect(trustDropdown, findsOneWidget);
        final pRect = tester.getRect(providerDropdown);
        final tRect = tester.getRect(trustDropdown);
        expect((pRect.width - tRect.width).abs(), lessThanOrEqualTo(0.5));
        expect((pRect.right - tRect.right).abs(), lessThanOrEqualTo(0.5));

        // Unlimited-item capability picker is a vertical ListView with fuzzy search.
        expect(
          find.byKey(const Key('assistant_capabilities_list')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('assistant_capabilities_search_input')),
          findsOneWidget,
        );
        expect(find.byType(BistreDropdown<String>), findsAtLeastNWidgets(2));

        // Footer actions align vertically on desktop.
        final cancelRect = tester.getRect(
          find.byKey(const Key('assistant_editor_cancel_btn')),
        );
        final saveRect = tester.getRect(
          find.byKey(const Key('assistant_editor_save_btn')),
        );
        _expectAlignedY(cancelRect, saveRect);

        // Sampling disclosure settles in 0 ms under disableAnimations.
        final samplingToggle = find.byKey(
          const Key('assistant_editor_sampling_toggle'),
        );
        await tester.tap(samplingToggle);
        await tester.pump();
        expect(tester.takeException(), isNull);

        // Mobile 320px, 200% text scale, and Arabic RTL render with zero overflow.
        for (final (size, scale, locale) in const <(Size, double, String)>[
          (Size(320, 640), 1.0, 'en'),
          (Size(420, 720), 2.0, 'en'),
          (Size(1024, 760), 1.0, 'ar'),
        ]) {
          await _pumpSurface(
            tester,
            AssistantEditorDialog(
              controller: ctrl,
              initial: ctrl.assistants.first,
              onClose: () {},
            ),
            size: size,
            textScale: scale,
            locale: locale,
            disableAnimations: true,
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      },
    );
  });
}
