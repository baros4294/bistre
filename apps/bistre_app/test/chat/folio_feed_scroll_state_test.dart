import 'package:bistre_app/features/chat/feed/folio_feed_scroll_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const rowA = FeedRowCursor(1, 'r1', 'r1');
  const rowAB = FeedRowCursor(2, 'r1', 'r2');
  const rowABC = FeedRowCursor(3, 'r1', 'r3');
  const rowZAB = FeedRowCursor(3, 'r0', 'r2');

  group('FeedScrollSnapshot.initial', () {
    test('enters AnchoringToBottom when thread has rows or waits for rows', () {
      final withRows = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: true,
        cursor: rowA,
      );
      expect(withRows.mode, const AnchoringToBottom());
      expect(withRows.wasStreaming, isTrue);
      expect(withRows.epoch, 0);

      final waiting = FeedScrollSnapshot.initial(
        threadId: 't-2',
        isStreaming: false,
        cursor: FeedRowCursor.empty,
      );
      expect(waiting.mode, const AnchoringToBottom(waitingForRows: true));

      final empty = FeedScrollSnapshot.initial(
        threadId: null,
        isStreaming: false,
        cursor: FeedRowCursor.empty,
      );
      expect(empty.mode, const AutoFollowing());
    });
  });

  group('FeedScrollSnapshot.onControllerUpdate thread switches', () {
    test('switching from streaming thread to idle thread emits no notice', () {
      final streaming = FeedScrollSnapshot.initial(
        threadId: 't-stream',
        isStreaming: true,
        cursor: rowA,
      ).onAnchorSettled();

      final result = streaming.onControllerUpdate(
        threadId: 't-idle',
        nextCursor: rowAB,
        isStreaming: false,
      );

      expect(result.threadChanged, isTrue);
      expect(result.completionNotice, CompletionNoticeEffect.clear);
      expect(result.scrollEffect, FeedScrollEffect.anchorAtBottom);
      expect(result.appendedRow, AppendedRowEffect.clear);
      expect(result.snapshot.threadId, 't-idle');
      expect(result.snapshot.wasStreaming, isFalse);
      expect(result.snapshot.epoch, streaming.epoch + 1);
      expect(result.snapshot.mode, const AnchoringToBottom());
      expect(result.snapshot.suppressNextAppendReveal, isFalse);
    });

    test('switching to empty thread enters waitingForRows without anchor', () {
      final active = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: rowA,
      );

      final result = active.onControllerUpdate(
        threadId: 't-empty',
        nextCursor: FeedRowCursor.empty,
        isStreaming: false,
      );

      expect(result.threadChanged, isTrue);
      expect(result.scrollEffect, FeedScrollEffect.none);
      expect(
        result.snapshot.mode,
        const AnchoringToBottom(waitingForRows: true),
      );
      expect(result.snapshot.epoch, active.epoch + 1);
    });

    test(
      'switching from idle thread to streaming thread syncs wasStreaming',
      () {
        final idle = FeedScrollSnapshot.initial(
          threadId: 't-idle',
          isStreaming: false,
          cursor: rowA,
        );

        final result = idle.onControllerUpdate(
          threadId: 't-stream',
          nextCursor: rowA,
          isStreaming: true,
        );

        expect(result.threadChanged, isTrue);
        expect(result.completionNotice, CompletionNoticeEffect.clear);
        expect(result.snapshot.wasStreaming, isTrue);
      },
    );
  });

  group('FeedScrollSnapshot.onControllerUpdate same-thread transitions', () {
    test(
      'finishing stream announces once and suppresses next append reveal',
      () {
        final streaming = FeedScrollSnapshot.initial(
          threadId: 't-1',
          isStreaming: true,
          cursor: rowA,
        ).onAnchorSettled();

        final done = streaming.onControllerUpdate(
          threadId: 't-1',
          nextCursor: rowA,
          isStreaming: false,
        );
        expect(done.threadChanged, isFalse);
        expect(done.completionNotice, CompletionNoticeEffect.announce);
        expect(done.snapshot.wasStreaming, isFalse);
        expect(done.snapshot.suppressNextAppendReveal, isTrue);

        final finalizedAppend = done.snapshot.onControllerUpdate(
          threadId: 't-1',
          nextCursor: rowAB,
          isStreaming: false,
        );
        expect(
          finalizedAppend.completionNotice,
          CompletionNoticeEffect.unchanged,
        );
        expect(finalizedAppend.appendedRow, AppendedRowEffect.clear);
        expect(finalizedAppend.snapshot.suppressNextAppendReveal, isFalse);
        expect(
          finalizedAppend.snapshot.mode,
          const AutoFollowing(pendingAppend: true),
        );

        final nextAppend = finalizedAppend.snapshot.onControllerUpdate(
          threadId: 't-1',
          nextCursor: rowABC,
          isStreaming: false,
        );
        expect(nextAppend.appendedRow, AppendedRowEffect.setTailKey);
      },
    );

    test('starting stream clears completionNotice and suppression flag', () {
      final idle = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: rowA,
      ).copyWith(suppressNextAppendReveal: true);

      final started = idle.onControllerUpdate(
        threadId: 't-1',
        nextCursor: rowA,
        isStreaming: true,
      );
      expect(started.completionNotice, CompletionNoticeEffect.clear);
      expect(started.snapshot.wasStreaming, isTrue);
      expect(started.snapshot.suppressNextAppendReveal, isFalse);
    });

    test('waitingForRows wakes up when rows arrive and bumps epoch', () {
      final waiting = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: FeedRowCursor.empty,
      );

      final loaded = waiting.onControllerUpdate(
        threadId: 't-1',
        nextCursor: rowA,
        isStreaming: false,
      );
      expect(loaded.scrollEffect, FeedScrollEffect.anchorAtBottom);
      expect(loaded.snapshot.mode, const AnchoringToBottom());
      expect(loaded.snapshot.epoch, waiting.epoch + 1);
    });

    test('prepend transitions to PreservingPrepend and bumps epoch', () {
      final following = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: rowAB,
      ).onAnchorSettled();

      final prepended = following.onControllerUpdate(
        threadId: 't-1',
        nextCursor: rowZAB,
        isStreaming: false,
      );
      expect(prepended.scrollEffect, FeedScrollEffect.preservePrepend);
      expect(prepended.snapshot.mode, const PreservingPrepend());
      expect(prepended.snapshot.epoch, following.epoch + 1);

      final settled = prepended.snapshot.onPrependSettled();
      expect(settled.mode, const IdleReading());
    });
  });

  group('FeedScrollSnapshot mode and interruption transitions', () {
    test('user interruption bumps epoch, enters IdleReading, clears flag', () {
      final anchoring = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: rowA,
      ).withProgrammaticScroll(true);

      final interrupted = anchoring.onUserInterrupted();
      expect(interrupted.epoch, anchoring.epoch + 1);
      expect(interrupted.mode, const IdleReading());
      expect(interrupted.isProgrammaticScroll, isFalse);

      final rejoined = interrupted.onUserReachedBottom();
      expect(rejoined.mode, const AutoFollowing());
    });

    test('jumpToLatest, reveal, scrollToOffset, and metrics transitions', () {
      final base = FeedScrollSnapshot.initial(
        threadId: 't-1',
        isStreaming: false,
        cursor: rowA,
      ).onUserInterrupted();

      final jumping = base.onJumpToLatestStarted();
      expect(jumping.mode, const JumpingToLatest());
      expect(jumping.epoch, base.epoch + 1);

      final jumped = jumping.onJumpToLatestCompleted();
      expect(jumped.mode, const AutoFollowing());

      final pending = jumped.copyWith(
        mode: const AutoFollowing(pendingAppend: true),
      );
      expect(pending.onMetricsAtBottom().mode, const AutoFollowing());

      final revealing = jumped.onRevealStarted(rowIndex: 4, compare: true);
      expect(revealing.mode, const RevealingTarget(rowIndex: 4, compare: true));
      expect(revealing.epoch, jumped.epoch + 1);
      expect(revealing.onRevealSettled().mode, const IdleReading());

      final scrolledTop = jumped.onScrollToOffset(autoFollow: false);
      expect(scrolledTop.mode, const IdleReading());
      expect(scrolledTop.epoch, jumped.epoch + 1);

      final scrolledFollow = scrolledTop.onScrollToOffset(autoFollow: true);
      expect(scrolledFollow.mode, const AutoFollowing());

      final immediate = base.onJumpToLatestImmediate();
      expect(immediate.mode, const AutoFollowing());
      expect(immediate.epoch, base.epoch + 1);
    });
  });

  group('shouldAnchorFeedToBottom', () {
    test('covers all FeedScrollMode variants', () {
      expect(
        shouldAnchorFeedToBottom(
          mode: const IdleReading(),
          isStreaming: true,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 500,
          oldMaxExtent: 1000,
          newMaxExtent: 1200,
        ),
        isFalse,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const JumpingToLatest(),
          isStreaming: true,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 500,
          oldMaxExtent: 1000,
          newMaxExtent: 1200,
        ),
        isFalse,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const PreservingPrepend(),
          isStreaming: true,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 500,
          oldMaxExtent: 1000,
          newMaxExtent: 1200,
        ),
        isFalse,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const RevealingTarget(rowIndex: 1),
          isStreaming: true,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 500,
          oldMaxExtent: 1000,
          newMaxExtent: 1200,
        ),
        isFalse,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const AnchoringToBottom(),
          isStreaming: false,
          followWhileStreaming: false,
          oldViewport: 600,
          newViewport: 600,
          oldMaxExtent: 1000,
          newMaxExtent: 1100,
        ),
        isTrue,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const AutoFollowing(pendingAppend: true),
          isStreaming: false,
          followWhileStreaming: false,
          oldViewport: 600,
          newViewport: 600,
          oldMaxExtent: 1000,
          newMaxExtent: 1100,
        ),
        isTrue,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const AutoFollowing(),
          isStreaming: true,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 600,
          oldMaxExtent: 1000,
          newMaxExtent: 1100,
        ),
        isTrue,
      );
      expect(
        shouldAnchorFeedToBottom(
          mode: const AutoFollowing(),
          isStreaming: false,
          followWhileStreaming: true,
          oldViewport: 600,
          newViewport: 500,
          oldMaxExtent: 1000,
          newMaxExtent: 1000,
        ),
        isTrue,
      );
    });
  });
}
