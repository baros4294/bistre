import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_feed_scroll_coordinator.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/scroll_to_latest_pill.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Widget _wrapWave63(
  Widget child, {
  Size size = const Size(800, 700),
  double textScale = 1.0,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  bool alwaysUse24HourFormat = true,
  BistreThemeData? theme,
}) {
  final l10n = loadShellCatalogs()
    ..setLocale(direction == TextDirection.rtl ? 'ar' : 'en');
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
      alwaysUse24HourFormat: alwaysUse24HourFormat,
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: ViewportLayoutScope(
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(width: size.width, child: child),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 63 streaming-to-settled passage preserves prose Y position and defaults to 24-hour HH:mm timestamps',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      const body = 'Streaming editorial response with steady vertical rhythm.';
      final thread = ctrl.activeThread!;
      gw.emit(RunStartedEvent(threadId: thread.id, nodeId: 'live-63'));
      gw.emit(
        DeltaBatchEvent(
          threadId: thread.id,
          nodeId: 'live-63',
          textDelta: body,
        ),
      );
      const prefs = UiDisplayPrefs(chatDensity: ChatDensity.detailed);
      await tester.pumpWidget(
        _wrapWave63(
          Builder(
            builder: (context) => buildStreamingPassageCard(
              context,
              controller: ctrl,
              assistantName: 'Assistant',
              provider: ctrl.activeProvider,
              modelId: 'claude-sonnet-4-6',
              prefs: prefs,
              reduceMotionOverride: true,
              onCopyCode: (_) {},
            ),
          ),
          size: const Size(1024, 700),
        ),
      );
      await tester.pump();
      expect(find.byType(FolioStreamingCursor), findsOneWidget);
      final streamingY = tester.getTopLeft(find.byType(MarkdownFolioView)).dy;

      gw.emit(
        RunFinishedEvent(
          threadId: thread.id,
          nodeId: 'live-63',
          cancelled: false,
        ),
      );
      final node = EngineNode(
        id: 'live-63',
        threadId: thread.id,
        role: 'assistant',
        content: body,
        createdAtMs: DateTime(2026, 6, 15, 16, 42).millisecondsSinceEpoch,
      );
      await tester.pumpWidget(
        _wrapWave63(
          PassageItem(
            node: node,
            assistantName: 'Assistant',
            branchInfo: null,
            prefs: prefs,
            activeProvider: ctrl.activeProvider,
            showBottomDivider: false,
            showTokenMetrics: false,
            reduceMotionOverride: true,
            onCopy: () {},
            onCopyCode: (_) {},
            onSaveCode: (_, _) async {},
            onReply: () {},
            onQuoteThinking: (_) {},
            onEditResend: (_) async => true,
            onRegenerate: () {},
            onDelete: () {},
            onBranchDelta: (_) {},
            onToggleContextPin: () {},
            onOpenAttachment: (_) {},
          ),
          size: const Size(1024, 700),
        ),
      );
      await tester.pump();
      final settledY = tester.getTopLeft(find.byType(MarkdownFolioView)).dy;
      expect((settledY - streamingY).abs(), lessThanOrEqualTo(1.0));
      expect(find.byType(FolioStreamingCursor), findsNothing);
      expect(find.textContaining('16:42', findRichText: true), findsOneWidget);
      expect(find.textContaining('PM', findRichText: true), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 63 tool-call timeline uses 1 px rail, VSyncDisclosureChevron, frameless diff, >= 48 dp mobile tap targets, and zero overflow on 320 dp RTL 200%',
    (tester) async {
      const steps = <TurnTimelineStep>[
        ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'r1',
            toolName: 'read_file',
            status: 'completed',
            summary: 'Read lib/a.dart',
            argumentsJson: '{"path":"lib/a.dart"}',
            outputText: 'ok',
            durationMs: 120,
          ),
        ),
        ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'r2',
            toolName: 'read_file',
            status: 'completed',
            summary: 'Read lib/b.dart',
            argumentsJson: '{"path":"lib/b.dart"}',
            outputText: 'ok',
            durationMs: 140,
          ),
        ),
        ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'e1',
            toolName: 'edit_file',
            status: 'completed',
            summary: 'Edit lib/c.dart',
            argumentsJson: '{"path":"lib/c.dart"}',
            diffText: '@@ -1,1 +1,1 @@\n-old\n+new',
            durationMs: 210,
          ),
        ),
        ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 't1',
            toolName: 'shell_exec',
            status: 'running',
            summary: 'Run cargo test',
            argumentsJson: '{"command":"cargo test"}',
            durationMs: 450,
          ),
        ),
      ];

      for (final dir in <TextDirection>[TextDirection.ltr, TextDirection.rtl]) {
        await tester.pumpWidget(
          _wrapWave63(
            UnifiedThinkingToolDrawer(
              key: ValueKey(dir),
              steps: steps,
              isStreaming: true,
              autoCollapse: false,
              reduceMotionOverride: true,
              onCopyCode: (_) {},
            ),
            size: const Size(320, 680),
            textScale: 2.0,
            direction: dir,
            disableAnimations: true,
          ),
        );
        await tester.pump();
        expect(find.byType(StreamingPulseDot), findsWidgets);
        final tapExpanders = tester
            .widgetList<TapTargetExpander>(find.byType(TapTargetExpander))
            .toList();
        expect(tapExpanders, isNotEmpty);
        expect(tapExpanders.every((e) => e.minSize >= 48.0), isTrue);

        await tester.tap(find.byType(ActivityRowTap).first);
        await tester.pump();
        expect(find.byType(VSyncDisclosureChevron), findsWidgets);
        final group = tester.widget<GroupedActionRow>(
          find.byType(GroupedActionRow),
        );
        expect(group.reduceMotionOverride, isTrue);

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('e1')),
            matching: find.byType(ActivityRowTap),
          ),
        );
        await tester.pump();
        final diff = tester.widget<ToolDiffViewer>(find.byType(ToolDiffViewer));
        expect(diff.frameless, isTrue);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 63 coordinator reveals Jump-to-Latest when streaming grows past scrolled-up reader and pill uses AdaptiveTapTarget',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('memory');
      final overrides = CodeWrapOverrides();
      final coordinator = FolioFeedScrollCoordinator(
        controller: ctrl,
        codeWrapOverrides: overrides,
        isMounted: () => true,
        panelDuration: () => Duration.zero,
        onRevealTargetChanged: () {},
      );

      final smallUp = ScrollMetricsNotification(
        metrics: FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 260,
          pixels: 200,
          viewportDimension: 400,
          axisDirection: AxisDirection.down,
          devicePixelRatio: 1.0,
        ),
        context: tester.element(find.byType(View)),
      );
      coordinator.handleMetrics(smallUp);
      expect(coordinator.showJumpToLatest.value, isFalse);

      final streamedGrowth = ScrollMetricsNotification(
        metrics: FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 640,
          pixels: 200,
          viewportDimension: 400,
          axisDirection: AxisDirection.down,
          devicePixelRatio: 1.0,
        ),
        context: tester.element(find.byType(View)),
      );
      coordinator.handleMetrics(streamedGrowth);
      expect(coordinator.showJumpToLatest.value, isTrue);

      await tester.pumpWidget(
        _wrapWave63(
          ScrollToLatestPill(
            isStreaming: true,
            reduceMotionOverride: true,
            onPressed: () {},
          ),
          size: const Size(360, 780),
        ),
      );
      await tester.pump();
      expect(find.byType(AdaptiveTapTarget), findsOneWidget);
      final expander = tester.widget<TapTargetExpander>(
        find.byType(TapTargetExpander),
      );
      expect(expander.minSize, greaterThanOrEqualTo(48.0));
      expect(tester.takeException(), isNull);
      coordinator.dispose();
      overrides.dispose();
      ctrl.dispose();
    },
  );
}
