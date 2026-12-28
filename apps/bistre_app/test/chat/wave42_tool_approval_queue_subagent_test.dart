import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/timeline/live_hairline_rule.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_split_button.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

EngineAgentRun _subRun({
  required String threadId,
  String id = 'sub-run-42',
  EngineRunStatus status = EngineRunStatus.running,
  String mode = 'worker',
  String? heldBy = 'orchestrator',
  int stepIndex = 2,
  int maxSteps = 8,
  int createdAtMs = 1766835000000,
  int updatedAtMs = 1766835042000,
}) => EngineAgentRun(
  id: id,
  threadId: threadId,
  rootNodeId: 'root-42',
  parentRunId: 'parent-run-1',
  subRunId: id,
  mode: mode,
  status: status,
  stepIndex: stepIndex,
  maxSteps: maxSteps,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: updatedAtMs,
  costMicros: 12000,
  spawnDepth: 1,
  heldBy: heldBy,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

ToolActivityEntry _approvalEntry({
  String id = 'tc-ap-42',
  String toolName = 'shell',
  String riskTier = 'tier2_destructive',
  String? allowlistPrefix,
  String runId = 'run-main',
  String threadId = 't-1',
}) => ToolActivityEntry(
  id: id,
  toolName: toolName,
  summary: 'cargo test -p bistre-core',
  argumentsJson: '{"command":"cargo test -p bistre-core"}',
  status: 'awaiting_approval',
  riskTier: riskTier,
  allowlistPrefix: allowlistPrefix,
  runId: runId,
  threadId: threadId,
);

Future<FolioController> _bootWithSubagent(
  RecordingStubGateway gw, {
  required EngineAgentRun run,
  List<EngineSubagentTranscriptIndexRow> indexRows = const [],
  List<EngineSubagentTranscriptEntry> sliceEntries = const [],
  DateTime? fixedNow,
}) async {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => [run]);
  gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (call) {
    final mode = call.named['mode'] as String? ?? 'index';
    return EngineSubagentTranscriptSlice(
      subRunId: effectiveSubRunId(run),
      mode: mode,
      totalEntries: indexRows.length,
      indexRows: indexRows,
      entries: mode == 'slice' ? sliceEntries : const [],
    );
  });
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: 'Untitled',
    clock: fixedNow == null ? DateTime.now : () => fixedNow,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

BistreThemeData _preset(
  String themeId, {
  bool isDark = false,
  bool reducedEffects = false,
}) => BistreThemeData.resolve(
  isDark: isDark,
  themeId: themeId,
  reducedEffects: reducedEffects,
);

Widget _wrap({
  required Widget child,
  BistreThemeData? theme,
  String locale = 'en',
  double width = 640,
  double height = 900,
  double textScale = 1.0,
  bool alwaysUse24HourFormat = true,
  bool disableAnimations = false,
}) {
  final resolved = theme ?? _preset('day');
  final l10n = BistreLocalizationController(initialLocale: locale);
  return WidgetsApp(
    color: resolved.bgCanvas,
    pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
      settings: settings,
      pageBuilder: (ctx, _, _) => builder(ctx),
    ),
    home: Directionality(
      textDirection: l10n.textDirection,
      child: MediaQuery(
        data: MediaQueryData(
          size: Size(width, height),
          textScaler: TextScaler.linear(textScale),
          alwaysUse24HourFormat: alwaysUse24HourFormat,
          disableAnimations: disableAnimations,
        ),
        child: BistreLocalizations(
          controller: l10n,
          child: BistreTheme(
            data: resolved,
            child: ColoredBox(
              color: resolved.bgCanvas,
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: SizedBox(width: width, height: height, child: child),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'ToolApprovalControls keeps secondary actions borderless and opens hairline-divided scope menu',
    (t) async {
      String? decided;
      await t.pumpWidget(
        _wrap(
          child: UnifiedThinkingToolDrawer(
            steps: [
              ToolTimelineStep(
                entry: _approvalEntry(
                  toolName: 'fs_edit',
                  riskTier: 'tier1_standard',
                  allowlistPrefix: 'fs_edit:lib/**',
                ),
              ),
            ],
            onCopyCode: (_) {},
            onToolApproval: (id, d, {feedback, saveAllowlist = false}) {
              decided = '$id:$d';
            },
          ),
        ),
      );
      await t.pumpAndSettle();

      final buttons = t.widgetList<EngravedButton>(find.byType(EngravedButton));
      expect(buttons.length, greaterThanOrEqualTo(3));
      expect(buttons.every((b) => b.borderless), isTrue);
      expect(find.byType(ApproveSplitButton), findsOneWidget);

      await t.tap(find.byKey(const Key('tool_approval_scope_trigger')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('tool_approval_scope_menu')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('tool_approval_scope_menu')),
          matching: find.byType(FolioDivider),
        ),
        findsOneWidget,
      );

      await t.tap(find.byKey(const Key('tool_approval_scope_chat')));
      await t.pumpAndSettle();
      expect(decided, 'tc-ap-42:approve_for_thread');
    },
  );

  testWidgets(
    'LiveHairlineActivityRule animates when active, falls back to FolioDivider when idle, and snaps under reduced motion',
    (t) async {
      await t.pumpWidget(
        _wrap(
          child: const LiveHairlineActivityRule(
            active: true,
            color: Color(0xFF9A6B2F),
          ),
        ),
      );
      final rule = find.byType(LiveHairlineActivityRule);
      expect(
        find.descendant(of: rule, matching: find.byType(CustomPaint)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: rule, matching: find.byType(FolioDivider)),
        findsNothing,
      );
      await t.pump(const Duration(milliseconds: 200));

      await t.pumpWidget(
        _wrap(
          child: const LiveHairlineActivityRule(
            active: false,
            color: Color(0xFF9A6B2F),
          ),
        ),
      );
      await t.pump();
      expect(
        find.descendant(of: rule, matching: find.byType(FolioDivider)),
        findsOneWidget,
      );

      await t.pumpWidget(
        _wrap(
          disableAnimations: true,
          child: const LiveHairlineActivityRule(
            active: true,
            color: Color(0xFF9A6B2F),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(
        find.descendant(of: rule, matching: find.byType(CustomPaint)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Live running tool drawer mounts LiveHairlineActivityRule and composer steering banner uses borderless quiet actions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Queue test', updatedAtMs: 5000);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.threadController.selectThread(thread.id);
      ctrl.session.pendingSteeringByThread[thread.id] = [
        EngineSteeringMessage(
          id: 'st-1',
          threadId: thread.id,
          content: 'Verify edge cases before committing',
          status: 'queued',
          createdAtMs: 5000,
        ),
      ];

      await t.pumpWidget(
        _wrap(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              UnifiedThinkingToolDrawer(
                isStreaming: true,
                steps: const [
                  ToolTimelineStep(
                    entry: ToolActivityEntry(
                      id: 'tc-run-1',
                      toolName: 'shell',
                      summary: 'cargo check',
                      argumentsJson: '{"command":"cargo check"}',
                      status: 'running',
                    ),
                  ),
                ],
                onCopyCode: (_) {},
              ),
              Builder(
                builder: (ctx) =>
                    buildComposerSteeringBanner(ctx, ctrl, (_) {}),
              ),
            ],
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 32));

      expect(find.byType(LiveHairlineActivityRule), findsOneWidget);
      final editBtn = t.widget<EngravedButton>(
        find.byKey(const ValueKey('steering_edit_st-1')),
      );
      final nextBtn = t.widget<EngravedButton>(
        find.byKey(const ValueKey('steering_promote_st-1')),
      );
      expect(editBtn.borderless, isTrue);
      expect(nextBtn.borderless, isTrue);
    },
  );

  testWidgets(
    'formatSubagentClockTimestamp defaults to 24-hour HH:mm, formats ISO YYYY-MM-DD cross-day, and respects MediaQuery',
    (t) async {
      final sameDay = DateTime(2026, 12, 27, 15, 45);
      final earlierDay = DateTime(2026, 12, 25, 9, 5);
      final now = DateTime(2026, 12, 27, 16);
      late String same24, diff24, same12;

      late BistreLocalizationController capturedL10n;
      await t.pumpWidget(
        _wrap(
          child: Builder(
            builder: (ctx) {
              final l10n = BistreLocalizations.of(ctx);
              capturedL10n = l10n;
              if (l10n.clockFormat == '24h') {
                same24 = formatSubagentClockTimestamp(
                  ctx,
                  l10n,
                  sameDay.millisecondsSinceEpoch,
                  now: now,
                );
                diff24 = formatSubagentClockTimestamp(
                  ctx,
                  l10n,
                  earlierDay.millisecondsSinceEpoch,
                  now: now,
                );
              } else {
                same12 = formatSubagentClockTimestamp(
                  ctx,
                  l10n,
                  sameDay.millisecondsSinceEpoch,
                  now: now,
                );
              }
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      capturedL10n.setClockFormat('12h');
      await t.pump();

      expect(same24, '15:45');
      expect(diff24, '2026-12-25 09:05');
      expect(same12, contains('3:45'));
    },
  );

  testWidgets(
    'SubagentLiveDrawer displays handoff telemetry, LiveHairlineActivityRule, flat approval band, and VSYNC step reveal',
    (t) async {
      final fixedNow = DateTime(2026, 12, 27, 14, 30, 42);
      final started = DateTime(2026, 12, 27, 14, 30);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Subagent check', updatedAtMs: 5000);
      final run = _subRun(
        threadId: thread.id,
        maxSteps: 6,
        createdAtMs: started.millisecondsSinceEpoch,
        updatedAtMs: fixedNow.millisecondsSinceEpoch,
      );
      final rows = [
        const EngineSubagentTranscriptIndexRow(
          step: 1,
          eventType: 'tool_call',
          toolName: 'fs_read',
          targetSummary: 'lib/main.dart',
          status: 'ok',
          charLen: 120,
          errorFlag: false,
        ),
        const EngineSubagentTranscriptIndexRow(
          step: 2,
          eventType: 'tool_call',
          toolName: 'shell',
          targetSummary: 'cargo test',
          status: 'running',
          charLen: 240,
          errorFlag: false,
        ),
      ];
      final ctrl = await _bootWithSubagent(
        gw,
        run: run,
        indexRows: rows,
        fixedNow: fixedNow,
      );
      addTearDown(ctrl.dispose);
      ctrl.session.toolActivitiesByThread[thread.id] = [
        _approvalEntry(runId: run.id, threadId: thread.id),
      ];

      t.view.physicalSize = const Size(900, 1200);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        _wrap(
          width: 720,
          height: 1100,
          child: Column(
            children: [
              ChatInlineHelperStrip(controller: ctrl),
              Expanded(
                child: SubagentLiveDrawer(
                  controller: ctrl,
                  run: run,
                  docked: true,
                  onClose: () {},
                ),
              ),
            ],
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 50));

      final l10n = BistreLocalizationController(initialLocale: 'en');
      expect(find.byType(LiveHairlineActivityRule), findsOneWidget);
      expect(find.byType(SubagentStepReveal), findsNWidgets(2));
      expect(find.textContaining('2/6'), findsOneWidget);
      expect(find.textContaining('14:30'), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.subagentHeldByOrchestrator)),
        findsOneWidget,
      );

      final theme = _preset('day');
      final stripShadowBoxes = t
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(ChatInlineHelperStrip),
              matching: find.byType(DecoratedBox),
            ),
          )
          .where((d) {
            final dec = d.decoration;
            return dec is BoxDecoration && dec.boxShadow == theme.cardShadow;
          });
      expect(stripShadowBoxes, isEmpty);
    },
  );

  testWidgets(
    'Wave 42 approval and subagent drawer survive all 4 presets, High Contrast, Arabic RTL, Vietnamese, 320 dp, and 200% text scale without overflow',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Matrix check', updatedAtMs: 5000);
      final run = _subRun(
        threadId: thread.id,
        status: EngineRunStatus.completed,
      );
      final ctrl = await _bootWithSubagent(
        gw,
        run: run,
        indexRows: const [
          EngineSubagentTranscriptIndexRow(
            step: 1,
            eventType: 'tool_call',
            toolName: 'fs_edit',
            targetSummary: 'lib/app.dart',
            status: 'ok',
            charLen: 180,
            errorFlag: false,
          ),
        ],
      );
      addTearDown(ctrl.dispose);

      final configs = <(BistreThemeData, String, double, double)>[
        (_preset('day'), 'en', 320, 2.0),
        (_preset('deep_sepia', isDark: true), 'vi', 320, 1.5),
        (_preset('night', isDark: true), 'ar', 360, 2.0),
        (_preset('pure_black', isDark: true), 'en', 320, 1.0),
        (_preset('day', reducedEffects: true), 'ar', 320, 2.0),
      ];

      t.view.physicalSize = const Size(800, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);

      for (final (theme, locale, width, scale) in configs) {
        await t.pumpWidget(
          _wrap(
            theme: theme,
            locale: locale,
            width: width,
            height: 1300,
            textScale: scale,
            child: Column(
              children: [
                UnifiedThinkingToolDrawer(
                  reduceMotionOverride: true,
                  steps: [
                    ToolTimelineStep(
                      entry: _approvalEntry(threadId: thread.id),
                    ),
                  ],
                  onCopyCode: (_) {},
                  onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
                ),
                Expanded(
                  child: SubagentLiveDrawer(
                    controller: ctrl,
                    run: run,
                    docked: true,
                    onClose: () {},
                  ),
                ),
              ],
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      }
    },
  );
}
