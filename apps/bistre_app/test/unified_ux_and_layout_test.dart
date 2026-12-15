import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

Widget _wrap(Widget child, {String locale = 'en'}) {
  final l10n = loadShellCatalogs()..setLocale(locale);
  const theme = BistreThemeData.warmSepia;
  return Directionality(
    textDirection: locale == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: BistreTheme(
      data: theme,
      child: BistreLocalizations(
        controller: l10n,
        child: Overlay(
          key: UniqueKey(),
          initialEntries: <OverlayEntry>[OverlayEntry(builder: (_) => child)],
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'BistreSegmentedControl wraps 4 options with zero truncation on 360dp phone and 200% text',
    (tester) async {
      for (final (width, scale) in const <(double, double)>[
        (328.0, 1.0),
        (328.0, 2.0),
      ]) {
        var selected = 'allow_all';
        await tester.pumpWidget(
          _wrap(
            MediaQuery(
              data: MediaQueryData(
                size: Size(width, 640),
                textScaler: TextScaler.linear(scale),
              ),
              child: Center(
                child: SizedBox(
                  width: width - 32,
                  child: BistreSegmentedControl<String>(
                    selected: selected,
                    onSelected: (v) => selected = v,
                    options: const <BistreSegmentedOption<String>>[
                      BistreSegmentedOption(value: 'off', label: 'No tools'),
                      BistreSegmentedOption(value: 'ask', label: 'Ask'),
                      BistreSegmentedOption(
                        value: 'balanced',
                        label: 'Balanced',
                      ),
                      BistreSegmentedOption(
                        value: 'allow_all',
                        label: 'Allow all',
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final label in const <String>[
          'No tools',
          'Ask',
          'Balanced',
          'Allow all',
        ]) {
          expect(find.text(label), findsOneWidget);
        }
      }
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer shows live collapsed peek, expands interleaved thoughts + quiet tool group, and opens on approval',
    (tester) async {
      final steps = <TurnTimelineStep>[
        const ThoughtTimelineStep(
          id: 't1',
          index: 1,
          text: 'Inspecting workspace files first.',
          durationMs: 1200,
          hasSignature: true,
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'c1',
            toolName: 'read',
            summary: 'read lib/main.dart',
            status: 'completed',
            outputText: 'void main() {}',
            durationMs: 40,
          ),
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'c2',
            toolName: 'read',
            summary: 'read pubspec.yaml',
            status: 'completed',
            outputText: 'name: bistre_app',
            durationMs: 30,
          ),
        ),
      ];

      await tester.pumpWidget(
        _wrap(
          UnifiedThinkingToolDrawer(
            steps: steps,
            liveThinking: 'Checking the second file for settings.',
            totalDurationMs: 2500,
            isStreaming: true,
            hasSignature: true,
            onCopyCode: (_) {},
          ),
        ),
      );
      await tester.pump();
      // Collapsed live peek shows latest streaming thinking line and signed reasoning badge.
      expect(
        find.textContaining('Checking the second file for settings.'),
        findsOneWidget,
      );
      expect(find.text('Signed reasoning'), findsOneWidget);

      // Expand drawer and verify collapsible Thought row (no `#N`) + grouped Read 2 row.
      await tester.tap(find.textContaining('Explored'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Thought #1'), findsNothing);
      expect(find.textContaining('Thought'), findsOneWidget);
      expect(find.text('Read 2'), findsOneWidget);

      // Approval forces drawer open automatically even when collapsed.
      var approved = false;
      await tester.pumpWidget(
        _wrap(
          UnifiedThinkingToolDrawer(
            steps: const <TurnTimelineStep>[
              ToolTimelineStep(
                entry: ToolActivityEntry(
                  id: 'appr-1',
                  toolName: 'shell',
                  summary: 'shell cargo test',
                  status: 'awaiting_approval',
                  outputText: '{"command":"cargo test"}',
                ),
              ),
            ],
            isStreaming: true,
            onCopyCode: (_) {},
            onApproveOnce: (_) => approved = true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = loadShellCatalogs();
      await tester.tap(find.text(l10n.t(L10nKey.toolApproveOnce)));
      await tester.pump();
      expect(approved, isTrue);
    },
  );

  testWidgets(
    'FloatingVoicePill and JumpToLatestPill stack cleanly without overlapping',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.bootstrap('memory');
      addTearDown(ctrl.dispose);

      // Put controller into paused dictation state so FloatingVoicePill renders.
      await tester.runAsync(ctrl.pauseDictation);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 480,
            height: 400,
            child: Stack(
              children: [
                Align(
                  alignment: AlignmentDirectional.bottomCenter,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      JumpToLatestPill(
                        visible: true,
                        reduceMotionOverride: true,
                        onPressed: () {},
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      FloatingVoicePill(controller: ctrl),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final jumpRect = tester.getRect(find.byType(JumpToLatestPill));
      final voiceRect = tester.getRect(find.byType(FloatingVoicePill));
      expect(jumpRect.overlaps(voiceRect), isFalse);
      expect(voiceRect.height, lessThanOrEqualTo(54.0));
      expect(find.text('Resume Mic'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.semanticsLabel == 'Start Live',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'UsageDetailsPill toggles Last request vs Whole turn and shows estimated marker',
    (tester) async {
      const lastReq = NodeUsageMeta(
        modelId: 'model-a',
        providerName: 'Provider',
        inputTokens: 500,
        outputTokens: 120,
        firstTokenMs: 420,
        firstVisibleMs: 1180,
        usageEstimated: true,
        elapsedMs: 2400,
        decodeMs: 1200,
        decodeTokens: 100,
        decodeTokensNet: true,
        outputChunks: 12,
        costMicros: 2500,
      );
      final summary = TurnUsageSummary.aggregate(const <NodeUsageMeta>[
        NodeUsageMeta(inputTokens: 400, outputTokens: 80, costMicros: 1500),
        lastReq,
      ]);

      await tester.pumpWidget(
        _wrap(
          Center(
            child: UsageDetailsPill(
              usage: lastReq,
              turnUsage: summary,
              summaryText: '↑ 500 ↓ 120',
              reduceMotionOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('↑ 500 ↓ 120'));
      await tester.pumpAndSettle();

      expect(find.text('Last request'), findsOneWidget);
      expect(find.text('Whole turn (2)'), findsOneWidget);
      expect(find.text('First response'), findsOneWidget);
      expect(find.text('First word'), findsOneWidget);
      expect(find.text('Estimated locally'), findsOneWidget);

      await tester.tap(find.text('Whole turn (2)'));
      await tester.pumpAndSettle();
      expect(find.text('~900'), findsOneWidget);
    },
  );

  testWidgets(
    'ComposerNotice maps heal detail code to specific amber notice and InlineSourcesDrawer expands',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.bootstrap('memory');
      addTearDown(ctrl.dispose);

      gw.emit(
        const DiagnosticRaisedEvent(
          key: 'diag.provider.request_healed',
          detailCode: 'heal_drop_reasoning',
        ),
      );
      await tester.pump();

      var openedUrl = '';
      await tester.pumpWidget(
        _wrap(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ComposerNotice(controller: ctrl),
              InlineSourcesDrawer(
                sources: const <EngineGroundingSource>[
                  EngineGroundingSource(
                    nodeId: 'n1',
                    url: 'https://example.org/spec',
                    title: 'Protocol Spec',
                    citedText: 'Line 12 detail',
                  ),
                ],
                onOpenLink: (u) => openedUrl = u,
                onCopyLink: (_) {},
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = BistreLocalizations.of(
        tester.element(find.byType(ComposerNotice)),
      );
      expect(
        find.text(l10n.t(L10nKey.noticeHealDropReasoning)),
        findsOneWidget,
      );
      expect(find.text('1 Source'), findsOneWidget);
      await tester.tap(find.text('1 Source'));
      await tester.pumpAndSettle();
      expect(find.text('Protocol Spec'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.chatSourceOpen)));
      await tester.pump();
      expect(openedUrl, 'https://example.org/spec');
    },
  );
}
