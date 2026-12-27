import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

PassageItem _buildPassage({
  required String role,
  String content = 'Editorial folio reading stream verification.',
  BranchSlotInfo? branchInfo,
  List<EngineGroundingSource> sources = const [],
  bool reduceMotionOverride = false,
  bool showActionsAtRest = false,
  bool isComparingBranch = false,
  VoidCallback? onToggleBranchCompare,
  ValueChanged<int>? onBranchDelta,
}) => PassageItem(
  node: EngineNode(
    id: 'w44-$role',
    threadId: 't-w44',
    role: role,
    content: content,
    createdAtMs: 1700000000000,
    providerMetaJson: role == 'assistant'
        ? '{"modelId":"test-chat-model","providerName":"Local","inputTokens":120,"outputTokens":64,"costMicros":1400,"costKnown":true}'
        : null,
  ),
  onOpenAttachment: (_) {},
  userName: 'Reader',
  assistantName: 'Bistre',
  activeProvider: null,
  showTokenMetrics: role == 'assistant',
  branchInfo: branchInfo,
  showBottomDivider: role == 'assistant',
  reduceMotionOverride: reduceMotionOverride,
  showActionsAtRest: showActionsAtRest,
  onCopy: () {},
  onCopyCode: (_) {},
  onSaveCode: (_, _) async {},
  onReply: () {},
  onQuoteThinking: (_) {},
  onToggleContextPin: () {},
  onEditResend: (_) async => true,
  onRegenerate: () {},
  onDelete: () {},
  onBranchDelta: onBranchDelta,
  isComparingBranch: isComparingBranch,
  onToggleBranchCompare: onToggleBranchCompare,
  sources: sources,
);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'User turn renders as full-width editorial prompt register with start-edge rail and zero bubble shadows',
    (tester) async {
      await pumpThemed(
        tester,
        SizedBox(width: 680, child: _buildPassage(role: 'user')),
        size: const Size(800, 600),
        settle: true,
      );

      final boxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(PassageItem),
          matching: find.byType(DecoratedBox),
        ),
      );
      var foundStartRail = false;
      for (final box in boxes) {
        final dec = box.decoration;
        if (dec is BoxDecoration) {
          expect(dec.boxShadow, isNull);
          final border = dec.border;
          if (border is BorderDirectional &&
              border.start.width == 2.5 &&
              border.top == BorderSide.none &&
              border.end == BorderSide.none &&
              border.bottom == BorderSide.none) {
            foundStartRail = true;
            expect(dec.borderRadius, isNull);
          }
        }
      }
      expect(foundStartRail, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Message action bar reveals via GPU fade+translate VSYNC with zero vertical layout jump and snaps under reduced motion',
    (tester) async {
      await pumpThemed(
        tester,
        SizedBox(
          width: 680,
          child: _buildPassage(
            role: 'assistant',
            branchInfo: const BranchSlotInfo(
              parentKey: 'p1',
              index: 0,
              total: 3,
            ),
            onBranchDelta: (_) {},
            onToggleBranchCompare: () {},
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );

      final passageBefore = tester.getRect(find.byType(PassageItem));
      final actionsBefore = tester.getRect(find.byType(RestAccessibleActions));

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await gesture.moveTo(tester.getCenter(find.byType(PassageItem)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));

      expect(
        find.descendant(
          of: find.byType(RestAccessibleActions),
          matching: find.byType(SlideTransition),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(RestAccessibleActions),
          matching: find.byType(FadeTransition),
        ),
        findsOneWidget,
      );

      await tester.pumpAndSettle();
      final passageAfter = tester.getRect(find.byType(PassageItem));
      final actionsAfter = tester.getRect(find.byType(RestAccessibleActions));
      expect(passageAfter.height, closeTo(passageBefore.height, 0.01));
      expect(actionsAfter.top, closeTo(actionsBefore.top, 0.01));
      expect(actionsAfter.height, closeTo(actionsBefore.height, 0.01));

      await pumpThemed(
        tester,
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: SizedBox(
            width: 680,
            child: _buildPassage(role: 'assistant', reduceMotionOverride: true),
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );
      await gesture.moveTo(tester.getCenter(find.byType(PassageItem)));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(RestAccessibleActions),
          matching: find.byType(SlideTransition),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'Reasoning disclosure uses directional start rail, VSyncDisclosureChevron, tabular live duration, and instant reduced-motion snap',
    (tester) async {
      final thought = makeThoughtStep('t-w44', 'Verifying WAL frame cadence.');
      await pumpThemed(
        tester,
        SizedBox(
          width: 640,
          child: UnifiedThinkingToolDrawer(
            steps: <TurnTimelineStep>[thought],
            totalDurationMs: 2400,
            isStreaming: true,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(800, 600),
      );

      expect(find.byType(VSyncDisclosureChevron), findsOneWidget);
      expect(find.byType(DisclosureReveal), findsOneWidget);

      final railBoxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(UnifiedThinkingToolDrawer),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        railBoxes.any(
          (b) =>
              b.decoration is BoxDecoration &&
              (b.decoration as BoxDecoration).border is BorderDirectional &&
              ((b.decoration as BoxDecoration).border! as BorderDirectional)
                      .start
                      .width ==
                  1.5,
        ),
        isTrue,
      );

      final durText = tester.widgetList<Text>(
        find.descendant(
          of: find.byType(UnifiedThinkingToolDrawer),
          matching: find.byType(Text),
        ),
      );
      expect(
        durText.any(
          (t) =>
              RegExp(r'2(\.\d+)?s').hasMatch(t.data ?? '') &&
              t.textDirection == TextDirection.ltr &&
              (t.style?.fontFeatures?.contains(
                    const FontFeature.tabularFigures(),
                  ) ??
                  false),
        ),
        isTrue,
      );

      await pumpThemed(
        tester,
        SizedBox(
          width: 640,
          child: UnifiedThinkingToolDrawer(
            steps: <TurnTimelineStep>[thought],
            totalDurationMs: 2400,
            reduceMotionOverride: true,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );
      await tester.tap(find.byType(VSyncDisclosureChevron));
      await tester.pump();
      expect(
        find.textContaining('Verifying WAL frame cadence.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Inline citations, borderless source ledger (12 sources), and LTR-pinned branch switcher scale cleanly across presets, RTL, 320dp, and 200% scale',
    (tester) async {
      final sources = List<EngineGroundingSource>.generate(
        12,
        (i) => EngineGroundingSource(
          nodeId: 'w44-src',
          title: 'Reference Document ${i + 1}',
          url: 'https://example.org/docs/ref-${i + 1}',
          citedText: i == 0 ? 'Editorial citation excerpt.' : null,
        ),
      );
      var branchDelta = 0;
      late BistreLocalizationController lastL10n;

      for (final (theme, size, scale, locale) in [
        (BistreThemeData.warmSepia, const Size(800, 760), 1.0, 'en'),
        (BistreThemeData.warmDark, const Size(800, 760), 1.0, 'ar'),
        (
          BistreThemeData.resolve(isDark: true, highContrast: true),
          const Size(320, 760),
          2.0,
          'vi',
        ),
        (
          BistreThemeData.resolve(isDark: false, highContrast: true),
          const Size(320, 760),
          2.0,
          'ar',
        ),
      ]) {
        lastL10n = await pumpThemed(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildPassage(
                  role: 'assistant',
                  content: 'Checkpoints stay lock-free [[1]](https://example.org/docs/ref-1) across readers.',
                  branchInfo: const BranchSlotInfo(
                    parentKey: 'p-w44',
                    index: 1,
                    total: 3,
                  ),
                  showActionsAtRest: true,
                  sources: sources,
                  onBranchDelta: (d) => branchDelta = d,
                  onToggleBranchCompare: () {},
                ),
                MarkdownFolioView(
                  markdown:
                      'See [[2]](https://example.org/docs/ref-2) for details.',
                  onCopyCode: (_) {},
                ),
              ],
            ),
          ),
          theme: theme,
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );

        final counterLabel = lastL10n.t(L10nKey.chatBranchIndicator, {
          'current': 2,
          'total': 3,
        });
        final counterWidget = tester.widget<Text>(find.text(counterLabel));
        expect(counterWidget.textDirection, TextDirection.ltr);
        expect(
          counterWidget.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );

        final sourceTrigger = tester.widget<EngravedButton>(
          find.descendant(
            of: find.byType(InlineSourcesDrawer),
            matching: find.byType(EngravedButton),
          ),
        );
        expect(sourceTrigger.pill, isFalse);
        expect(sourceTrigger.borderless, isTrue);
        expect(tester.takeException(), isNull);
      }

      await tester.tap(
        find.descendant(
          of: find.byType(InlineSourcesDrawer),
          matching: find.byType(EngravedButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Reference Document 1'), findsOneWidget);
      expect(find.text('Reference Document 12'), findsOneWidget);

      final nextBranch = find.bySemanticsLabel(
        lastL10n.t(L10nKey.chatBranchNext),
      );
      await tester.ensureVisible(nextBranch);
      await tester.pumpAndSettle();
      await tester.tap(nextBranch);
      await tester.pump();
      expect(branchDelta, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
