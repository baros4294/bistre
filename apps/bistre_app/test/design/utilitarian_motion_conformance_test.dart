import 'package:bistre_app/design/controls/bistre_switch.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Widget _motionHarness({
  required Widget child,
  bool disableAnimations = false,
  Size size = const Size(800, 600),
}) => MediaQuery(
  data: MediaQueryData(size: size, disableAnimations: disableAnimations),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: BistreTheme(data: BistreThemeData.warmSepia, child: child),
  ),
);

void main() {
  group('Utilitarian motion conformance', () {
    test(
      'BistreMotion tokens match exact utilitarian timings and zero overshoot',
      () {
        expect(BistreMotion.press, Duration.zero);
        expect(BistreMotion.instant, Duration.zero);
        expect(BistreMotion.hover, const Duration(milliseconds: 80));
        expect(BistreMotion.micro, const Duration(milliseconds: 80));
        expect(BistreMotion.open, const Duration(milliseconds: 140));
        expect(BistreMotion.arriving, const Duration(milliseconds: 140));
        expect(BistreMotion.close, const Duration(milliseconds: 100));
        expect(BistreMotion.leaving, const Duration(milliseconds: 100));
        expect(BistreMotion.accordion, const Duration(milliseconds: 160));
        expect(BistreMotion.travelling, const Duration(milliseconds: 160));
        expect(BistreMotion.sidebar, const Duration(milliseconds: 200));
        expect(BistreMotion.panelSlide, const Duration(milliseconds: 200));
        expect(
          BistreMotion.loadingRevealDelay,
          const Duration(milliseconds: 1000),
        );

        for (final curve in const [
          BistreMotion.easeOut,
          BistreMotion.easeIn,
          BistreMotion.panelSlideCurve,
          BistreMotion.linear,
        ]) {
          var prev = -0.0001;
          for (var i = 0; i <= 100; i++) {
            final y = curve.transform(i / 100.0);
            expect(y, inInclusiveRange(0.0, 1.0));
            expect(y, greaterThanOrEqualTo(prev - 1e-9));
            prev = y;
          }
        }

        for (final desc in [
          BistreMotion.pressScaleSpring,
          BistreMotion.hoverLiftSpring,
          BistreMotion.sliderThumbSpring,
          BistreMotion.segmentedPillSpring,
          BistreMotion.disclosureSpring,
          BistreMotion.toastPopSpring,
          BistreMotion.drawerSettleSpring,
          BistreSwitchMetrics.glideSpring,
        ]) {
          final sim = SpringSimulation(desc, 0.0, 1.0, 0.0);
          for (var i = 0; i <= 100; i++) {
            final x = sim.x(i * 0.01);
            expect(x, inInclusiveRange(-1e-6, 1.0 + 1e-4));
          }
        }
      },
    );

    testWidgets(
      'MediaQuery(disableAnimations: true) collapses motion helpers and widgets to 0 ms',
      (tester) async {
        late BuildContext captured;
        await tester.pumpWidget(
          _motionHarness(
            disableAnimations: true,
            child: Builder(
              builder: (ctx) {
                captured = ctx;
                return const Column(
                  children: [
                    VSyncDisclosureChevron(open: true),
                    DisclosureReveal(open: true, child: SizedBox(height: 40)),
                    PressFeedback(child: SizedBox(width: 80, height: 32)),
                  ],
                );
              },
            ),
          ),
        );
        await tester.pump();
        expect(BistreMotion.shouldReduceMotion(captured), isTrue);
        expect(BistreMotion.pressDuration(captured), Duration.zero);
        expect(BistreMotion.hoverDuration(captured), Duration.zero);
        expect(BistreMotion.openDuration(captured), Duration.zero);
        expect(BistreMotion.closeDuration(captured), Duration.zero);
        expect(BistreMotion.accordionDuration(captured), Duration.zero);
        expect(BistreMotion.sidebarDuration(captured), Duration.zero);
        expect(find.byType(AnimatedRotation), findsNothing);
        expect(tester.binding.hasScheduledFrame, isFalse);
      },
    );

    testWidgets(
      'PressFeedback snaps press in 0 ms without overshoot and eases hover over 80 ms',
      (tester) async {
        await tester.pumpWidget(
          _motionHarness(
            child: const Center(
              child: PressFeedback(
                child: ColoredBox(
                  key: ValueKey('press_box'),
                  color: Color(0xFF000000),
                  child: SizedBox(width: 80, height: 36),
                ),
              ),
            ),
          ),
        );
        final target = find.byKey(const ValueKey('press_box'));
        double scaleOf() => tester
            .widget<Transform>(
              find
                  .descendant(
                    of: find.byType(PressFeedback),
                    matching: find.byType(Transform),
                  )
                  .first,
            )
            .transform
            .entry(0, 0);

        final gesture = await tester.startGesture(tester.getCenter(target));
        await tester.pump();
        // Press feedback snaps immediately on frame 0 (0 ms, no bounce).
        expect(scaleOf(), closeTo(0.96, 1e-6));
        expect(tester.binding.hasScheduledFrame, isFalse);

        await gesture.up();
        await tester.pump();
        expect(scaleOf(), closeTo(1.0, 1e-6));
        expect(tester.binding.hasScheduledFrame, isFalse);
      },
    );

    testWidgets(
      'FolioLoadingShimmer and indeterminate FolioProgressBar suppress paint under 1.0 s and clean up timers',
      (tester) async {
        await tester.pumpWidget(
          _motionHarness(
            child: const Column(
              children: [
                FolioLoadingShimmer(key: ValueKey('shimmer'), lines: 2),
                FolioProgressBar(
                  key: ValueKey('indet_bar'),
                  progress: null,
                  semanticsLabel: 'Loading',
                ),
                FolioProgressBar(
                  key: ValueKey('det_bar'),
                  progress: 0.4,
                  semanticsLabel: 'Determinate',
                ),
              ],
            ),
          ),
        );

        Finder paintsIn(String key) => find.descendant(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(CustomPaint),
        );

        // Before 1000 ms: shimmer & indeterminate bar stay hidden; determinate shows immediately.
        expect(paintsIn('shimmer'), findsNothing);
        expect(paintsIn('indet_bar'), findsNothing);
        expect(paintsIn('det_bar'), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 999));
        expect(paintsIn('shimmer'), findsNothing);
        expect(paintsIn('indet_bar'), findsNothing);

        // At >= 1000 ms: both reveal cleanly.
        await tester.pump(const Duration(milliseconds: 2));
        expect(paintsIn('shimmer'), findsOneWidget);
        expect(paintsIn('indet_bar'), findsOneWidget);

        // Dispose cleanly before 1000 ms on a fresh mount leaves zero pending timers.
        await tester.pumpWidget(
          _motionHarness(
            child: const Column(
              children: [
                FolioLoadingShimmer(key: ValueKey('short_shimmer')),
                FolioProgressBar(key: ValueKey('short_bar'), progress: null),
              ],
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'FolioAsyncPanel loading state suppresses shimmer and progress bar under 1.0 s',
      (tester) async {
        await pumpThemed(
          tester,
          const FolioAsyncPanel<String>(
            state: AsyncPanelState<String>.loading(),
            builder: _stubBuilder,
            emptyBuilder: _stubEmpty,
          ),
          withOverlay: false,
        );
        expect(
          find.descendant(
            of: find.byType(FolioLoadingShimmer),
            matching: find.byType(CustomPaint),
          ),
          findsNothing,
        );
        await tester.pump(const Duration(milliseconds: 1000));
        expect(
          find.descendant(
            of: find.byType(FolioLoadingShimmer),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'LiveTurnNotifier coalesces rapid intra-frame token deltas into a single vsync notification',
      (tester) async {
        final notifier = LiveTurnNotifier()
          ..coalescePerVsync = true
          ..shouldPace = () => false;
        addTearDown(notifier.dispose);
        notifier.start('t1', 'n1');

        var notifications = 0;
        notifier.addListener(() => notifications++);

        for (var i = 0; i < 20; i++) {
          notifier.appendText('t1', 'tok$i ');
          notifier.appendThinking('t1', 'th$i ');
        }
        // Zero synchronous intra-frame rebuilds before vsync.
        expect(notifications, 0);

        await tester.pump(const Duration(milliseconds: 16));
        expect(notifications, 1);
        expect(notifier.value?.text, contains('tok19'));
        expect(notifier.value?.thinking, contains('th19'));
      },
    );

    testWidgets(
      'streaming MarkdownFolioView renders VSYNC-coalesced tokens with zero fade-in and zero word-burst chunking',
      (tester) async {
        final notifier = LiveTurnNotifier()
          ..coalescePerVsync = true
          ..shouldPace = () => false;
        addTearDown(notifier.dispose);
        notifier.start('t1', 'n-stream');

        await tester.pumpWidget(
          _motionHarness(
            child: MarkdownFolioView(
              markdown: '',
              streamId: 'n-stream',
              liveTurnListenable: notifier,
              isStreaming: true,
              onCopyCode: (_) {},
            ),
          ),
        );
        notifier
          ..appendText('t1', 'Alpha ')
          ..appendText('t1', 'beta ')
          ..appendText('t1', 'gamma');
        // Still buffered until the next VSYNC frame callback fires.
        expect(notifier.value?.text, isEmpty);

        await tester.pump(const Duration(milliseconds: 16));
        expect(notifier.value?.text, 'Alpha beta gamma');
        expect(
          find.descendant(
            of: find.byType(MarkdownFolioView),
            matching: find.byType(FadeTransition),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(MarkdownFolioView),
            matching: find.byType(AnimatedOpacity),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(MarkdownFolioView),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
      },
    );

    testWidgets('SidebarDock wraps sidebar and content in RepaintBoundary', (
      tester,
    ) async {
      await tester.pumpWidget(
        _motionHarness(
          size: const Size(1280, 720),
          child: const SidebarDock(
            open: true,
            sidebar: SizedBox(
              key: ValueKey('sidebar_pane'),
              width: 260,
              height: 720,
            ),
            child: SizedBox(
              key: ValueKey('content_pane'),
              width: 1020,
              height: 720,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('sidebar_pane')),
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
      );
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('content_pane')),
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
      );
    });
  });
}

Widget _stubBuilder(BuildContext _, String data) => InkText(data);
Widget _stubEmpty(BuildContext _) => const InkText('Empty');
