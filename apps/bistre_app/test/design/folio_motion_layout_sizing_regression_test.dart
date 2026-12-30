import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/markdown/markdown_fenced_special_bodies.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_split_button.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/shared/settings_ledger_widgets.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_overlay_coordinator.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/shell_harness.dart';

Widget _wrapHarness({
  Key? overlayKey,
  required Widget child,
  Size size = const Size(960, 720),
  TextDirection dir = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(
    size: size,
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: dir,
    child: BistreLocalizations(
      controller: BistreLocalizationController(
        initialLocale: dir == TextDirection.rtl ? 'ar' : 'en',
      ),
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: ViewportLayoutScope(
          child: FocusScope(
            autofocus: true,
            child: ColoredBox(
              color: BistreThemeData.warmSepia.bgCanvas,
              child: Overlay(
                key: overlayKey,
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => Align(
                      alignment: AlignmentDirectional.topStart,
                      child: SizedBox(width: size.width, child: child),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

EngineAgentRun _sampleRun(String id, {String? stopReason}) => EngineAgentRun(
  id: id,
  threadId: 'thread-1',
  rootNodeId: 'root-1',
  parentRunId: 'parent-1',
  subRunId: id,
  mode: 'worker',
  status: EngineRunStatus.completed,
  stopReason: stopReason,
  stepIndex: 2,
  maxSteps: 8,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 12000,
  costMicros: 150000,
  spawnDepth: 1,
  worktreePath: '/tmp/wt-$id',
  createdAtMs: 1000,
  updatedAtMs: 12000,
);

Future<FolioController> _bootController({bool reduceMotion = false}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.seedThread(title: 'Motion Thread', updatedAtMs: 2000);
  gw.on<EngineSubagentTranscriptSlice>(
    'listSubagentTranscript',
    (_) => const EngineSubagentTranscriptSlice(
      subRunId: 'sub-1',
      mode: 'index',
      totalEntries: 0,
    ),
  );
  gw.on<String>(
    'getSubagentConflictDiff',
    (_) => '--- a/file.dart\n+++ b/file.dart\n@@ -1 +1 @@\n-a\n+b\n',
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  if (reduceMotion) ctrl.session.safeMode = true;
  return ctrl;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'SettingsQuietActionButton resets confirmed state under reduced motion',
    (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        _wrapHarness(
          child: SettingsQuietActionButton(
            label: 'Copy key',
            confirmedLabel: 'Copied',
            icon: BistreUiIcon.copy,
            reduceMotionOverride: true,
            onPressed: () async => calls++,
          ),
        ),
      );

      expect(find.text('Copy key'), findsOneWidget);
      await tester.tap(find.text('Copy key'));
      await tester.pump();
      expect(calls, 1);
      expect(find.text('Copied'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 1150));
      expect(find.text('Copy key'), findsOneWidget);
      expect(find.text('Copied'), findsNothing);
    },
  );

  testWidgets(
    'SubagentOverlayHost fades out drawer and conflict sheet on close and snaps in 0 ms under reduced motion',
    (tester) async {
      final ctrl = await _bootController();
      addTearDown(ctrl.dispose);
      final run = _sampleRun('sub-1', stopReason: 'conflict_preserved');
      final hostKey = GlobalKey();

      await tester.pumpWidget(
        _wrapHarness(
          child: SubagentOverlayHost(
            controller: ctrl,
            child: SizedBox.expand(key: hostKey),
          ),
        ),
      );

      ctrl.openSubagentDrawer(run);
      await tester.pump();
      await tester.pump(BistreMotion.arriving);
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      expect(find.byType(FolioOverlayFade), findsOneWidget);

      ctrl.closeSubagentDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(SubagentLiveDrawer), findsNothing);

      await SubagentOverlayCoordinator.openConflictSheet(
        hostKey.currentContext!,
        run,
      );
      await tester.pump();
      await tester.pump(BistreMotion.arriving);
      expect(find.byType(SubagentConflictSheet), findsOneWidget);

      final closeBtn = find.descendant(
        of: find.byType(SubagentConflictSheet),
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == 'Close',
        ),
      );
      await tester.tap(closeBtn.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.byType(SubagentConflictSheet), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(SubagentConflictSheet), findsNothing);

      final reducedCtrl = await _bootController(reduceMotion: true);
      addTearDown(reducedCtrl.dispose);
      await tester.pumpWidget(
        _wrapHarness(
          overlayKey: const ValueKey<String>('reduced_subagent_overlay'),
          child: SubagentOverlayHost(
            controller: reducedCtrl,
            child: const SizedBox.expand(),
          ),
        ),
      );
      reducedCtrl.openSubagentDrawer(run);
      await tester.pump();
      expect(find.byType(SubagentLiveDrawer), findsOneWidget);
      reducedCtrl.closeSubagentDrawer();
      await tester.pump();
      expect(find.byType(SubagentLiveDrawer), findsNothing);
    },
  );

  testWidgets(
    'FolioComposer wraps ComposerAsides, SharedTodoLedgerBar, and ComposerTriggerMenu in FolioBannerMotion',
    (tester) async {
      final ctrl = await _bootController();
      final focus = FocusNode();
      addTearDown(() {
        focus.dispose();
        ctrl.dispose();
      });

      await pumpThemed(
        tester,
        Align(
          alignment: Alignment.bottomCenter,
          child: ListenableBuilder(
            listenable: Listenable.merge([ctrl.session, ctrl.threadStore]),
            builder: (_, _) =>
                FolioComposer(controller: ctrl, focusNode: focus),
          ),
        ),
        size: const Size(960, 720),
      );
      await tester.pump();

      ctrl.session.chatState.sideQuestion = 'Quick check?';
      ctrl.session.notify();
      ctrl.threadStore.activeTodos = const [
        EngineTodoItemRecord(
          id: 'todo-1',
          threadId: 'thread-1',
          title: 'Verify motion',
          status: 'in_progress',
        ),
      ];
      ctrl.threadStore.notify();
      final field = find.descendant(
        of: find.byType(FolioComposer),
        matching: find.byType(EditableText),
      );
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, '/');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      expect(
        find.ancestor(
          of: find.byType(ComposerAsides),
          matching: find.byType(FolioBannerMotion),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byType(SharedTodoLedgerBar),
          matching: find.byType(FolioBannerMotion),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byType(ComposerTriggerMenu),
          matching: find.byType(FolioBannerMotion),
        ),
        findsOneWidget,
      );

      ctrl.session.chatState.sideQuestion = '';
      ctrl.session.notify();
      ctrl.threadStore.activeTodos = const [];
      ctrl.threadStore.notify();
      await tester.enterText(field, 'hello');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(find.byType(SharedTodoLedgerBar), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(SharedTodoLedgerBar), findsNothing);
      expect(find.byType(ComposerAsides), findsNothing);
      expect(find.byType(ComposerTriggerMenu), findsNothing);
    },
  );

  testWidgets(
    'Compact viewport (< 600 dp) exposes >= 44 dp tap targets on five core controls',
    (tester) async {
      final ctrl = await _bootController();
      addTearDown(ctrl.dispose);
      const compactSize = Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = compactSize;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapHarness(
          size: compactSize,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BistreSwitch(
                  key: const Key('compact_switch'),
                  value: true,
                  semanticsLabel: 'Compact switch',
                  onChanged: (_) {},
                ),
                ComposerModelPill(
                  key: const Key('compact_model_pill'),
                  controller: ctrl,
                  compact: true,
                ),
                const ContextGaugeRing(
                  key: Key('compact_gauge'),
                  usage: EngineContextBreakdown(
                    totalSent: 1200,
                    limitTokens: 128000,
                  ),
                ),
                const UsageDetailsPill(
                  key: Key('compact_usage_pill'),
                  usage: NodeUsageMeta(
                    inputTokens: 120,
                    outputTokens: 60,
                    costMicros: 500,
                  ),
                  summaryText: '120 -> 60',
                ),
                SettingsDrilldownRow(
                  key: const Key('compact_drilldown'),
                  label: 'Appearance',
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      double expanderMinSize(Key key) {
        final exp = tester.widget<TapTargetExpander>(
          find.descendant(
            of: find.byKey(key),
            matching: find.byType(TapTargetExpander),
          ),
        );
        return exp.minSize;
      }

      expect(
        expanderMinSize(const Key('compact_switch')),
        greaterThanOrEqualTo(44.0),
      );
      expect(
        expanderMinSize(const Key('compact_model_pill')),
        greaterThanOrEqualTo(44.0),
      );
      expect(
        expanderMinSize(const Key('compact_gauge')),
        greaterThanOrEqualTo(44.0),
      );
      expect(
        expanderMinSize(const Key('compact_usage_pill')),
        greaterThanOrEqualTo(44.0),
      );
      expect(
        tester.getSize(find.byKey(const Key('compact_drilldown'))).height,
        greaterThanOrEqualTo(44.0),
      );
    },
  );

  testWidgets(
    'McpTokenRow aligns trailing BistreDropdown width and right edge within 0.5 dp of sibling settingsDropdownRow',
    (tester) async {
      final ctrl = await _bootController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrapHarness(
          size: const Size(800, 600),
          child: SizedBox(
            width: 680,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                settingsDropdownRow<String>(
                  label: 'Sibling setting',
                  dropdownKey: const Key('sibling_dropdown'),
                  selected: 'a',
                  options: const [
                    BistreDropdownOption(value: 'a', label: 'Alpha'),
                    BistreDropdownOption(value: 'b', label: 'Beta'),
                  ],
                  onSelected: (_) {},
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: McpTokenRow(
                    controller: ctrl,
                    serverId: 'srv-1',
                    onAuthModeChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final siblingRect = tester.getRect(
        find.byKey(const Key('sibling_dropdown')),
      );
      final mcpRect = tester.getRect(
        find.byKey(const ValueKey<String>('mcp_auth_mode_srv-1')),
      );
      expect(
        (mcpRect.width - kSettingsTrailingDropdownWidth).abs(),
        lessThanOrEqualTo(0.5),
      );
      expect((mcpRect.width - siblingRect.width).abs(), lessThanOrEqualTo(0.5));
      expect((mcpRect.right - siblingRect.right).abs(), lessThanOrEqualTo(0.5));
    },
  );

  testWidgets(
    'Replaced non-intrinsic layouts render cleanly at 200% text scale and RTL without overflow',
    (tester) async {
      final ctrl = await _bootController(reduceMotion: true);
      addTearDown(ctrl.dispose);
      final runs = [_sampleRun('r1'), _sampleRun('r2')];

      await tester.pumpWidget(
        _wrapHarness(
          size: const Size(760, 900),
          dir: TextDirection.rtl,
          textScale: 2.0,
          disableAnimations: true,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                FencedTerminalBody(
                  bands: const [
                    TerminalTranscriptBand(
                      isCommand: true,
                      lines: [r'$ cargo test --workspace'],
                    ),
                    TerminalTranscriptBand(
                      isCommand: false,
                      lines: ['test result: ok. 12 passed'],
                    ),
                  ],
                  wrap: false,
                  surface: BistreThemeData.warmSepia.bgElevated,
                ),
                FencedDiffBody(
                  code: '@@ -1,2 +1,2 @@\n-old line content\n+new wrapped line content for rtl check',
                  wrap: true,
                  surface: BistreThemeData.warmSepia.bgElevated,
                ),
                ApproveSplitButton(
                  label: 'Approve',
                  scopeMenuLabel: 'More options',
                  busy: false,
                  reduceMotionOverride: true,
                  scopeItems: [
                    ApproveScopeItem(
                      key: const Key('scope_once'),
                      label: 'Allow once',
                      onSelect: () {},
                    ),
                  ],
                  onPrimary: () {},
                ),
                const AppearancePreviewCard(reduceMotionOverride: true),
                AppearanceThemeCustomizer(controller: ctrl),
                StudioRunComparisonLedger(
                  runs: runs,
                  controller: ctrl,
                  reduceMotionOverride: true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
}
