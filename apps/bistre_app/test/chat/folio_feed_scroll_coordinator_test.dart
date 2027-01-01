import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/features/chat/feed/anchored_feed_viewport.dart';
import 'package:bistre_app/features/chat/feed/folio_feed_scroll_coordinator.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

RecordingStubGateway _seedTwoThreads({int messagesPerThread = 2}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final t1 = gw.seedThread(title: 'Streaming Thread');
  final t2 = gw.seedThread(title: 'Idle Thread');
  String? parent1;
  String? parent2;
  for (var i = 0; i < messagesPerThread; i++) {
    final u1 = gw.seedNode(
      threadId: t1.id,
      parentId: parent1,
      role: 'user',
      content:
          'Thread 1 question $i with enough text to occupy vertical space.',
    );
    final a1 = gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'Thread 1 answer $i.\n\n${'Line of detail.\n' * 6}',
      meta: const {'model_id': kTestChatModel},
    );
    parent1 = a1.id;

    final u2 = gw.seedNode(
      threadId: t2.id,
      parentId: parent2,
      role: 'user',
      content:
          'Thread 2 question $i with enough text to occupy vertical space.',
    );
    final a2 = gw.seedNode(
      threadId: t2.id,
      parentId: u2.id,
      role: 'assistant',
      content: 'Thread 2 answer $i.\n\n${'Line of detail.\n' * 6}',
      meta: const {'model_id': kTestChatModel},
    );
    parent2 = a2.id;
  }
  return gw;
}

List<String> _feedLiveAnnouncements(WidgetTester tester) {
  final feed = find.byType(FolioMessageFeed);
  return tester
      .widgetList<BistreLiveStatus>(
        find.descendant(of: feed, matching: find.byType(BistreLiveStatus)),
      )
      .map((w) => w.announcement)
      .where((a) => a.isNotEmpty)
      .toList();
}

void main() {
  testWidgets(
    'switching from streaming thread to idle thread emits zero completion notices',
    (tester) async {
      final gw = _seedTwoThreads();
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);

      final threads = harness.controller.threads;
      final t1 = threads.firstWhere((t) => t.title == 'Streaming Thread');
      final t2 = threads.firstWhere((t) => t.title == 'Idle Thread');
      await harness.controller.threadController.selectThread(t1.id);
      await pumpFrames(tester, 4);

      final overrides = CodeWrapOverrides();
      final coordinator = FolioFeedScrollCoordinator(
        controller: harness.controller,
        codeWrapOverrides: overrides,
        isMounted: () => true,
        panelDuration: () => Duration.zero,
        onRevealTargetChanged: () {},
      );
      final noticePulses = <bool>[];
      coordinator.completionNotice.addListener(
        () => noticePulses.add(coordinator.completionNotice.value),
      );
      addTearDown(() {
        coordinator.dispose();
        overrides.dispose();
      });

      final completedText = harness.t(L10nKey.studioRunStatusCompleted);
      gw.emit(RunStartedEvent(threadId: t1.id, nodeId: 'live-1'));
      await tester.pump();
      expect(harness.controller.isStreaming, isTrue);
      expect(_feedLiveAnnouncements(tester), isNot(contains(completedText)));

      await harness.controller.threadController.selectThread(t2.id);
      await tester.pump();
      expect(harness.controller.activeThread?.id, t2.id);
      expect(harness.controller.isStreaming, isFalse);
      expect(noticePulses, isNot(contains(true)));
      expect(_feedLiveAnnouncements(tester), isNot(contains(completedText)));

      await pumpFrames(tester, 4);
      expect(noticePulses, isNot(contains(true)));
      expect(_feedLiveAnnouncements(tester), isNot(contains(completedText)));
    },
  );

  testWidgets(
    'completing stream on active thread announces studioRunStatusCompleted once',
    (tester) async {
      final gw = _seedTwoThreads();
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);

      final t1 = harness.controller.threads.firstWhere(
        (t) => t.title == 'Streaming Thread',
      );
      await harness.controller.threadController.selectThread(t1.id);
      await pumpFrames(tester, 4);

      final completedText = harness.t(L10nKey.studioRunStatusCompleted);
      gw.emit(RunStartedEvent(threadId: t1.id, nodeId: 'live-2'));
      await tester.pump();
      expect(_feedLiveAnnouncements(tester), isNot(contains(completedText)));

      gw.emit(
        RunFinishedEvent(threadId: t1.id, nodeId: 'live-2', cancelled: false),
      );
      await tester.pump();
      expect(_feedLiveAnnouncements(tester), contains(completedText));
    },
  );

  testWidgets(
    'scrolling upward during initial thread anchoring cancels queued bottom jumps',
    (tester) async {
      final gw = _seedTwoThreads(messagesPerThread: 8);
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);

      final t2 = harness.controller.threads.firstWhere(
        (t) => t.title == 'Idle Thread',
      );
      await harness.controller.threadController.selectThread(t2.id);
      // Pump 1 frame so first anchor jump runs while 2 retries remain queued.
      await tester.pump();

      final scrollView = tester.widget<AnchoredFeedScrollView>(
        find.byType(AnchoredFeedScrollView),
      );
      final scrollCtrl = scrollView.controller!;
      expect(scrollCtrl.hasClients, isTrue);
      expect(scrollCtrl.position.maxScrollExtent, greaterThan(200.0));

      final feedCenter = tester.getCenter(find.byType(FolioMessageFeed));
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: feedCenter,
          scrollDelta: const Offset(0, -180),
        ),
      );
      scrollCtrl.jumpTo((scrollCtrl.position.pixels - 180).clamp(0.0, 1e9));
      final offsetAfterUserScroll = scrollCtrl.position.pixels;

      // Pump remaining frames where stale _anchorAtBottom retries would fire.
      await pumpFrames(tester, 5);
      expect(
        scrollCtrl.position.pixels,
        closeTo(offsetAfterUserScroll, 1.0),
        reason: 'Queued anchor callbacks must not pull the viewport back down.',
      );
    },
  );

  testWidgets(
    'rapidly switching threads during reveal drops stale reveal callbacks',
    (tester) async {
      final gw = _seedTwoThreads(messagesPerThread: 8);
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);

      final t1 = harness.controller.threads.firstWhere(
        (t) => t.title == 'Streaming Thread',
      );
      final t2 = harness.controller.threads.firstWhere(
        (t) => t.title == 'Idle Thread',
      );
      await harness.controller.threadController.selectThread(t1.id);
      await pumpFrames(tester, 4);

      final firstNodeId = harness.controller.visibleBranchNodes.first.id;
      harness.controller.revealRequest.value = firstNodeId;
      // Switch threads immediately while up to 6 _revealIndex frames are queued.
      await harness.controller.threadController.selectThread(t2.id);
      await pumpFrames(tester, 8);

      final scrollView = tester.widget<AnchoredFeedScrollView>(
        find.byType(AnchoredFeedScrollView),
      );
      final pos = scrollView.controller!.position;
      expect(
        pos.maxScrollExtent - pos.pixels,
        lessThanOrEqualTo(2.0),
        reason: 'Destination thread must stay anchored at bottom, not pulled by stale reveal.',
      );
    },
  );

  testWidgets(
    'single-pass anchored feed growth reconciles hit-test geometry for newly revealed trailing buttons',
    (tester) async {
      final prevFatal = WidgetController.hitTestWarningShouldBeFatal;
      WidgetController.hitTestWarningShouldBeFatal = true;
      addTearDown(
        () => WidgetController.hitTestWarningShouldBeFatal = prevFatal,
      );

      final ctrl = AnchoredFeedScrollController(
        shouldAnchorToBottom: (_, _) => true,
      );
      addTearDown(ctrl.dispose);

      var expanded = false;
      var taps = 0;
      late StateSetter setLocalState;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: StatefulBuilder(
            builder: (_, setState) {
              setLocalState = setState;
              return SizedBox(
                width: 400,
                height: 300,
                child: AnchoredFeedScrollView(
                  controller: ctrl,
                  slivers: <Widget>[
                    SliverList(
                      delegate: SliverChildListDelegate(<Widget>[
                        const SizedBox(height: 500),
                        if (expanded)
                          SizedBox(
                            height: 160,
                            child: Align(
                              alignment: Alignment.bottomCenter,
                              child: GestureDetector(
                                key: const Key('anchored_trailing_action'),
                                behavior: HitTestBehavior.opaque,
                                onTap: () => taps++,
                                child: const SizedBox(
                                  width: 140,
                                  height: 40,
                                  child: Text('Approve'),
                                ),
                              ),
                            ),
                          ),
                      ]),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      ctrl.jumpTo(ctrl.position.maxScrollExtent);
      await tester.pump();

      setLocalState(() => expanded = true);
      await tester.pump();
      await tester.pump();

      expect(
        ctrl.position.maxScrollExtent - ctrl.position.pixels,
        closeTo(0, 1),
      );
      await tester.tap(find.byKey(const Key('anchored_trailing_action')));
      await tester.pump();
      expect(taps, 1);
    },
  );
}
