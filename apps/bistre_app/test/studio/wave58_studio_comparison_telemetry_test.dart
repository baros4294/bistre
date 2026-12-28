import 'dart:ui' show FontFeature, PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:bistre_app/features/studio/studio_telemetry_widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

final int _kRefMs = DateTime(2026, 12, 27, 14, 35).millisecondsSinceEpoch;

Future<FolioController> _bootWave58Controller(RecordingStubGateway gw) async {
  final t1 = gw.seedThread(title: 'WAL actor audit', updatedAtMs: _kRefMs);
  final t2 = gw.seedThread(
    title: 'Index compaction pass',
    updatedAtMs: _kRefMs - 60000,
  );
  gw.on<List<EngineAgentRun>>(
    'listAgentRuns',
    (_) => <EngineAgentRun>[
      EngineAgentRun(
        id: 'run-base',
        threadId: t1.id,
        rootNodeId: 'root-base',
        mode: 'act',
        status: EngineRunStatus.running,
        stepIndex: 3,
        maxSteps: 10,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kRefMs,
        costMicros: 14000,
        createdAtMs: _kRefMs - 18500,
        updatedAtMs: _kRefMs,
      ),
      EngineAgentRun(
        id: 'run-cand',
        threadId: t2.id,
        rootNodeId: 'root-cand',
        mode: 'plan',
        status: EngineRunStatus.completed,
        stepIndex: 1,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kRefMs - 60000,
        costMicros: 6000,
        createdAtMs: _kRefMs - 65200,
        updatedAtMs: _kRefMs - 60000,
      ),
    ],
  );
  gw.on<List<EngineCheckpoint>>(
    'listCheckpoints',
    (_) => <EngineCheckpoint>[
      EngineCheckpoint(
        id: 'cp-w58',
        threadId: t1.id,
        filePath: 'crates/bistre-storage/src/wal.rs',
        preHashBlake3: 'aaa',
        postHashBlake3: 'bbb',
        createdAtMs: _kRefMs,
      ),
    ],
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  ctrl.session.toolActivitiesByThread[t1.id] = const <ToolActivityEntry>[
    ToolActivityEntry(
      id: 'tc-58a',
      threadId: 't-1',
      toolName: 'mcp__docs__search',
      summary: 'WAL concurrency',
      status: 'completed',
      durationMs: 340,
      argumentsJson: '{"query":"WAL"}',
      outputText: 'Readers never block writers.',
    ),
  ];
  ctrl.session.toolActivitiesByThread[t2.id] = const <ToolActivityEntry>[
    ToolActivityEntry(
      id: 'tc-58b',
      threadId: 't-2',
      toolName: 'fs_read',
      summary: 'Read compaction plan',
      status: 'completed',
      durationMs: 120,
    ),
  ];
  ctrl.threadStore.checkpoints = <EngineCheckpoint>[
    EngineCheckpoint(
      id: 'cp-w58',
      threadId: t1.id,
      filePath: 'crates/bistre-storage/src/wal.rs',
      preHashBlake3: 'aaa',
      postHashBlake3: 'bbb',
      createdAtMs: _kRefMs,
    ),
  ];
  ctrl.notify(StoreMask.session | StoreMask.thread);
  return ctrl;
}

void main() {
  testWidgets(
    'Wave 58 desktop comparison expands side by side with searchable pickers, 2.5 px rubric rails, and swap VSYNC',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave58Controller(gw);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: RunsDockPanel(controller: ctrl),
        ),
      );
      await pumpFrames(t, 6);

      final beforeWidth = t.getSize(find.byType(RunsDockPanel)).width;
      expect(beforeWidth, lessThanOrEqualTo(320.5));
      expect(find.byType(StudioRunComparisonLedger), findsNothing);

      await t.tap(find.byKey(const ValueKey<String>('studio_compare_toggle')));
      await pumpFrames(t, 12);

      final expandedWidth = t.getSize(find.byType(RunsDockPanel)).width;
      expect(expandedWidth, greaterThan(480.0));
      expect(find.byType(StudioRunComparisonLedger), findsOneWidget);
      expect(find.byType(BistreDropdown<String>), findsNWidgets(2));

      final baseRubric = find.byKey(
        const ValueKey<String>('studio_compare_rubric_baseline'),
      );
      final candRubric = find.byKey(
        const ValueKey<String>('studio_compare_rubric_candidate'),
      );
      expect(t.getSize(baseRubric).width, kStudioRubricWidth);
      expect(t.getSize(candRubric).width, kStudioRubricWidth);
      expect(
        t.getTopLeft(candRubric).dx,
        greaterThan(t.getTopLeft(baseRubric).dx + 120),
      );

      final desktopRows = find.byType(StudioTelemetryRow);
      expect(desktopRows, findsAtLeastNWidgets(8));
      final baseValues = find.descendant(
        of: find.ancestor(
          of: baseRubric,
          matching: find.byType(StudioRubricRow),
        ),
        matching: find.byType(StudioLtrMetricText),
      );
      final baseRight = t.getBottomRight(baseValues.first).dx;
      for (var i = 1; i < t.widgetList(baseValues).length; i++) {
        expect(t.getBottomRight(baseValues.at(i)).dx, closeTo(baseRight, 0.5));
      }

      await t.tap(find.byKey(const ValueKey<String>('studio_compare_swap')));
      await t.pump(const Duration(milliseconds: 16));
      await pumpFrames(t, 14);
      expect(find.byType(FolioSurface), findsNothing);
      expect(find.byType(WaxSealBadge), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 58 comparison snaps in 0 ms under reduced motion and stacks cleanly on narrow viewports',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave58Controller(gw);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 820),
            disableAnimations: true,
          ),
          child: RunsDockPanel(controller: ctrl, initialCompareOpen: true),
        ),
        size: const Size(360, 820),
      );
      await t.pump();

      final baseRubric = find.byKey(
        const ValueKey<String>('studio_compare_rubric_baseline'),
      );
      final candRubric = find.byKey(
        const ValueKey<String>('studio_compare_rubric_candidate'),
      );
      expect(
        t.getTopLeft(candRubric).dy,
        greaterThan(t.getBottomLeft(baseRubric).dy),
      );
      final stackedValues = find.descendant(
        of: find.ancestor(
          of: baseRubric,
          matching: find.byType(StudioRubricRow),
        ),
        matching: find.byType(StudioLtrMetricText),
      );
      final stackedRight = t.getBottomRight(stackedValues.first).dx;
      for (var i = 1; i < t.widgetList(stackedValues).length; i++) {
        expect(
          t.getBottomRight(stackedValues.at(i)).dx,
          closeTo(stackedRight, 0.5),
        );
      }

      await t.tap(find.byKey(const ValueKey<String>('studio_compare_swap')));
      await t.pump();
      expect(find.byType(StudioRunComparisonLedger), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 58 enforces LTR tabular figures in Arabic RTL and 24-hour HH:mm timestamps by default',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave58Controller(gw);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        MediaQuery(
          data: const MediaQueryData(size: Size(1000, 820)),
          child: RunsDockPanel(controller: ctrl, initialCompareOpen: true),
        ),
        locale: 'ar',
        size: const Size(1000, 820),
      );
      await pumpFrames(t, 8);

      final metricFinder = find.byType(StudioLtrMetricText);
      expect(metricFinder, findsWidgets);
      final firstMetric = t.widget<Directionality>(
        find.descendant(
          of: metricFinder.first,
          matching: find.byType(Directionality),
        ),
      );
      expect(firstMetric.textDirection, TextDirection.ltr);
      final rich = t.widget<Text>(
        find.descendant(of: metricFinder.first, matching: find.byType(Text)),
      );
      expect(
        rich.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      expect(find.textContaining('2026-12-27'), findsWidgets);
      expect(find.textContaining('14:35'), findsWidgets);

      final ctx = t.element(find.byType(StudioRunComparisonLedger));
      expect(formatStudioClockTime(ctx, l10n, _kRefMs), contains('14:35'));
      expect(
        formatStudioClockTime(ctx, l10n, _kRefMs, use24Hour: false),
        contains('2:35'),
      );
      expect(
        formatStudioIsoTimestamp(ctx, l10n, _kRefMs, use24Hour: false),
        contains('2:35'),
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 58 keeps desktop comparison actions quiet until hover and stays overflow-free across themes, RTL, 320 dp, and 200% scale',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootWave58Controller(gw);
      addTearDown(ctrl.dispose);

      await pumpThemed(
        t,
        RunsDockPanel(controller: ctrl, initialCompareOpen: true),
      );
      await pumpFrames(t, 6);

      final copyFinder = find.byKey(
        const ValueKey<String>('studio_compare_copy_telemetry'),
      );
      expect(copyFinder, findsOneWidget);
      final restActions = t.widget<RestAccessibleActions>(
        find
            .ancestor(
              of: copyFinder,
              matching: find.byType(RestAccessibleActions),
            )
            .first,
      );
      expect(restActions.visible, isFalse);

      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(t.getCenter(copyFinder));
      await pumpFrames(t, 8);
      await t.tap(copyFinder);
      await pumpFrames(t, 6);
      await mouse.removePointer();

      final matrix = <(String, bool, String, double, double)>[
        ('day', false, 'en', 320, 1.0),
        ('deep_sepia', false, 'vi', 320, 1.0),
        ('slate', true, 'ar', 320, 2.0),
        ('night', true, 'ar', 360, 2.0),
      ];
      for (final (presetId, highContrast, locale, width, scale) in matrix) {
        final theme = BistreThemeData.resolve(
          isDark: presetId == 'night' || presetId == 'slate',
          themeId: presetId,
          highContrast: highContrast,
        );
        await pumpThemed(
          t,
          RunsDockPanel(controller: ctrl, initialCompareOpen: true),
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
}
