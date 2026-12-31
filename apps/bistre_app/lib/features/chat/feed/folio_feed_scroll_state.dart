/// Height of the cleared bottom slot below feed rows so floating controls and
/// the composer dock never clip expanded cards or timelines.
const double kFeedBottomOverlaySlot = 68.0;

/// Pixel distance from bottom before the Jump to latest pill appears.
const double kFeedJumpToLatestThreshold = 120.0;

/// Pixel distance from bottom treated as settled at the latest message.
const double kFeedNearBottomThreshold = 28.0;

/// Pure-core snapshot of feed row endpoints used to classify prepends and appends.
final class FeedRowCursor {
  const FeedRowCursor(this.count, this.headKey, this.tailKey);

  static const FeedRowCursor empty = FeedRowCursor(0, null, null);

  final int count;
  final String? headKey, tailKey;

  @override
  bool operator ==(Object other) =>
      other is FeedRowCursor &&
      other.count == count &&
      other.headKey == headKey &&
      other.tailKey == tailKey;

  @override
  int get hashCode => Object.hash(count, headKey, tailKey);
}

/// Pure-core classification of how a feed row list changed between updates.
enum FeedRowChangeKind { unchanged, prepended, appended }

/// Pure-core sealed scroll mode for `FolioFeedScrollCoordinator`.
sealed class FeedScrollMode {
  const FeedScrollMode();

  /// Whether the feed stays anchored to the bottom on viewport shrink or growth.
  bool get autoFollow => switch (this) {
    AnchoringToBottom() || AutoFollowing() => true,
    IdleReading() ||
    JumpingToLatest() ||
    PreservingPrepend() ||
    RevealingTarget() => false,
  };

  /// Whether a programmatic scroll chain is active and should abort on user drag.
  bool get isActiveProgrammaticChain => switch (this) {
    AnchoringToBottom() ||
    JumpingToLatest() ||
    PreservingPrepend() ||
    RevealingTarget() => true,
    IdleReading() || AutoFollowing() => false,
  };
}

/// User is reading freely without automatic bottom-following.
final class IdleReading extends FeedScrollMode {
  const IdleReading();

  @override
  bool operator ==(Object other) => other is IdleReading;

  @override
  int get hashCode => (IdleReading).hashCode;
}

/// Anchoring to the bottom of a newly opened or initially loaded thread.
final class AnchoringToBottom extends FeedScrollMode {
  const AnchoringToBottom({this.waitingForRows = false});

  final bool waitingForRows;

  @override
  bool operator ==(Object other) =>
      other is AnchoringToBottom && other.waitingForRows == waitingForRows;

  @override
  int get hashCode => Object.hash(AnchoringToBottom, waitingForRows);
}

/// Following new messages and active streaming output at the bottom of the feed.
final class AutoFollowing extends FeedScrollMode {
  const AutoFollowing({this.pendingAppend = false});

  final bool pendingAppend;

  @override
  bool operator ==(Object other) =>
      other is AutoFollowing && other.pendingAppend == pendingAppend;

  @override
  int get hashCode => Object.hash(AutoFollowing, pendingAppend);
}

/// Animating or jumping to the latest message after a Jump to Latest request.
final class JumpingToLatest extends FeedScrollMode {
  const JumpingToLatest();

  @override
  bool operator ==(Object other) => other is JumpingToLatest;

  @override
  int get hashCode => (JumpingToLatest).hashCode;
}

/// Preserving reading offset while older history rows prepend above the viewport.
final class PreservingPrepend extends FeedScrollMode {
  const PreservingPrepend();

  @override
  bool operator ==(Object other) => other is PreservingPrepend;

  @override
  int get hashCode => (PreservingPrepend).hashCode;
}

/// Iteratively locating and revealing a specific target row or compare node.
final class RevealingTarget extends FeedScrollMode {
  const RevealingTarget({required this.rowIndex, this.compare = false});

  final int rowIndex;
  final bool compare;

  @override
  bool operator ==(Object other) =>
      other is RevealingTarget &&
      other.rowIndex == rowIndex &&
      other.compare == compare;

  @override
  int get hashCode => Object.hash(RevealingTarget, rowIndex, compare);
}

/// Effect on `completionNotice` produced by a controller update transition.
enum CompletionNoticeEffect { unchanged, clear, announce }

/// Post-frame scroll action requested by a controller update transition.
enum FeedScrollEffect { none, anchorAtBottom, preservePrepend }

/// Effect on `appendedRowKey` produced by a controller update transition.
enum AppendedRowEffect { unchanged, clear, setTailKey }

/// Result of applying a controller update to a [FeedScrollSnapshot].
final class FeedControllerUpdateResult {
  const FeedControllerUpdateResult({
    required this.snapshot,
    this.threadChanged = false,
    this.completionNotice = CompletionNoticeEffect.unchanged,
    this.scrollEffect = FeedScrollEffect.none,
    this.appendedRow = AppendedRowEffect.unchanged,
  });

  final FeedScrollSnapshot snapshot;
  final bool threadChanged;
  final CompletionNoticeEffect completionNotice;
  final FeedScrollEffect scrollEffect;
  final AppendedRowEffect appendedRow;
}

/// Immutable, thread-scoped state snapshot for `FolioFeedScrollCoordinator`.
final class FeedScrollSnapshot {
  const FeedScrollSnapshot({
    required this.threadId,
    required this.wasStreaming,
    required this.cursor,
    required this.epoch,
    required this.mode,
    this.suppressNextAppendReveal = false,
    this.isProgrammaticScroll = false,
  });

  /// Creates the initial snapshot when a feed coordinator mounts.
  factory FeedScrollSnapshot.initial({
    required String? threadId,
    required bool isStreaming,
    required FeedRowCursor cursor,
  }) => FeedScrollSnapshot(
    threadId: threadId,
    wasStreaming: isStreaming,
    cursor: cursor,
    epoch: 0,
    mode: _initialModeFor(threadId, cursor),
  );

  final String? threadId;
  final bool wasStreaming;
  final FeedRowCursor cursor;
  final int epoch;
  final FeedScrollMode mode;
  final bool suppressNextAppendReveal;
  final bool isProgrammaticScroll;

  static FeedScrollMode _initialModeFor(
    String? threadId,
    FeedRowCursor cursor,
  ) {
    if (threadId == null) return const AutoFollowing();
    return AnchoringToBottom(waitingForRows: cursor.count == 0);
  }

  FeedScrollSnapshot copyWith({
    String? Function()? threadId,
    bool? wasStreaming,
    FeedRowCursor? cursor,
    int? epoch,
    FeedScrollMode? mode,
    bool? suppressNextAppendReveal,
    bool? isProgrammaticScroll,
  }) => FeedScrollSnapshot(
    threadId: threadId != null ? threadId() : this.threadId,
    wasStreaming: wasStreaming ?? this.wasStreaming,
    cursor: cursor ?? this.cursor,
    epoch: epoch ?? this.epoch,
    mode: mode ?? this.mode,
    suppressNextAppendReveal:
        suppressNextAppendReveal ?? this.suppressNextAppendReveal,
    isProgrammaticScroll: isProgrammaticScroll ?? this.isProgrammaticScroll,
  );

  /// Applies a controller feed update. Evaluates thread identity first so a
  /// thread switch never emits a false completion notice for a background stream.
  FeedControllerUpdateResult onControllerUpdate({
    required String? threadId,
    required FeedRowCursor nextCursor,
    required bool isStreaming,
  }) {
    if (threadId != this.threadId) {
      final hasRows = threadId != null && nextCursor.count > 0;
      return FeedControllerUpdateResult(
        snapshot: FeedScrollSnapshot(
          threadId: threadId,
          wasStreaming: isStreaming,
          cursor: nextCursor,
          epoch: epoch + 1,
          mode: _initialModeFor(threadId, nextCursor),
        ),
        threadChanged: true,
        completionNotice: CompletionNoticeEffect.clear,
        scrollEffect: hasRows
            ? FeedScrollEffect.anchorAtBottom
            : FeedScrollEffect.none,
        appendedRow: AppendedRowEffect.clear,
      );
    }

    final streamingEnded = wasStreaming && !isStreaming;
    final streamingStarted = !wasStreaming && isStreaming;
    final notice = streamingEnded
        ? CompletionNoticeEffect.announce
        : (streamingStarted
              ? CompletionNoticeEffect.clear
              : CompletionNoticeEffect.unchanged);
    var nextSuppress = streamingEnded
        ? true
        : (streamingStarted ? false : suppressNextAppendReveal);

    if (mode case AnchoringToBottom(waitingForRows: true)
        when threadId != null && (nextCursor.count > 0 || isStreaming)) {
      return FeedControllerUpdateResult(
        snapshot: copyWith(
          wasStreaming: isStreaming,
          cursor: nextCursor,
          epoch: epoch + 1,
          mode: const AnchoringToBottom(),
          suppressNextAppendReveal: nextSuppress,
          isProgrammaticScroll: false,
        ),
        completionNotice: notice,
        scrollEffect: FeedScrollEffect.anchorAtBottom,
      );
    }

    final change = classifyFeedRowChange(cursor, nextCursor);
    switch (change) {
      case FeedRowChangeKind.prepended:
        return FeedControllerUpdateResult(
          snapshot: copyWith(
            wasStreaming: isStreaming,
            cursor: nextCursor,
            epoch: epoch + 1,
            mode: const PreservingPrepend(),
            suppressNextAppendReveal: nextSuppress,
            isProgrammaticScroll: false,
          ),
          completionNotice: notice,
          scrollEffect: FeedScrollEffect.preservePrepend,
        );
      case FeedRowChangeKind.appended:
        final appendedEffect = nextSuppress
            ? AppendedRowEffect.clear
            : AppendedRowEffect.setTailKey;
        if (nextSuppress) nextSuppress = false;
        final nextMode = mode is AutoFollowing
            ? const AutoFollowing(pendingAppend: true)
            : mode;
        return FeedControllerUpdateResult(
          snapshot: copyWith(
            wasStreaming: isStreaming,
            cursor: nextCursor,
            mode: nextMode,
            suppressNextAppendReveal: nextSuppress,
          ),
          completionNotice: notice,
          appendedRow: appendedEffect,
        );
      case FeedRowChangeKind.unchanged:
        return FeedControllerUpdateResult(
          snapshot: copyWith(
            wasStreaming: isStreaming,
            cursor: nextCursor,
            suppressNextAppendReveal: nextSuppress,
          ),
          completionNotice: notice,
        );
    }
  }

  /// Transitions from active bottom anchoring to [AutoFollowing] once settled.
  FeedScrollSnapshot onAnchorSettled() => mode is AnchoringToBottom
      ? copyWith(mode: const AutoFollowing(), isProgrammaticScroll: false)
      : this;

  /// Transitions from [PreservingPrepend] to [IdleReading] once settled.
  FeedScrollSnapshot onPrependSettled() => mode is PreservingPrepend
      ? copyWith(mode: const IdleReading(), isProgrammaticScroll: false)
      : this;

  /// Starts a target reveal, bumping [epoch] to cancel any queued scroll chain.
  FeedScrollSnapshot onRevealStarted({
    required int rowIndex,
    bool compare = false,
  }) => copyWith(
    epoch: epoch + 1,
    mode: RevealingTarget(rowIndex: rowIndex, compare: compare),
    isProgrammaticScroll: false,
  );

  /// Transitions from [RevealingTarget] to [IdleReading] once settled.
  FeedScrollSnapshot onRevealSettled() => mode is RevealingTarget
      ? copyWith(mode: const IdleReading(), isProgrammaticScroll: false)
      : this;

  /// Clears [AutoFollowing.pendingAppend] once metrics settle at the bottom.
  FeedScrollSnapshot onMetricsAtBottom() => switch (mode) {
    AutoFollowing(pendingAppend: true) => copyWith(mode: const AutoFollowing()),
    _ => this,
  };

  /// Cancels any active scroll chain on user scroll-up, drag, or pointer down.
  FeedScrollSnapshot onUserInterrupted() => copyWith(
    epoch: epoch + 1,
    mode: const IdleReading(),
    isProgrammaticScroll: false,
  );

  /// Re-engages [AutoFollowing] when the user scrolls back to the bottom.
  FeedScrollSnapshot onUserReachedBottom() =>
      mode is IdleReading ? copyWith(mode: const AutoFollowing()) : this;

  /// Starts an animated or immediate Jump to Latest, bumping [epoch].
  FeedScrollSnapshot onJumpToLatestStarted() => copyWith(
    epoch: epoch + 1,
    mode: const JumpingToLatest(),
    isProgrammaticScroll: false,
  );

  /// Completes a Jump to Latest and resumes [AutoFollowing].
  FeedScrollSnapshot onJumpToLatestCompleted() => mode is JumpingToLatest
      ? copyWith(mode: const AutoFollowing(), isProgrammaticScroll: false)
      : this;

  /// Marks [AutoFollowing] immediately when Jump to Latest has no scroll client.
  FeedScrollSnapshot onJumpToLatestImmediate() => copyWith(
    epoch: epoch + 1,
    mode: const AutoFollowing(),
    isProgrammaticScroll: false,
  );

  /// Starts a programmatic scroll to an explicit offset, bumping [epoch].
  FeedScrollSnapshot onScrollToOffset({bool? autoFollow}) {
    final nextMode = switch (autoFollow) {
      true => const AutoFollowing(),
      false => const IdleReading(),
      null => mode is RevealingTarget ? const IdleReading() : mode,
    };
    return copyWith(
      epoch: epoch + 1,
      mode: nextMode,
      isProgrammaticScroll: false,
    );
  }

  /// Updates whether a synchronous jump or active animation is driving scroll.
  FeedScrollSnapshot withProgrammaticScroll(bool value) =>
      isProgrammaticScroll == value
      ? this
      : copyWith(isProgrammaticScroll: value);

  @override
  bool operator ==(Object other) =>
      other is FeedScrollSnapshot &&
      other.threadId == threadId &&
      other.wasStreaming == wasStreaming &&
      other.cursor == cursor &&
      other.epoch == epoch &&
      other.mode == mode &&
      other.suppressNextAppendReveal == suppressNextAppendReveal &&
      other.isProgrammaticScroll == isProgrammaticScroll;

  @override
  int get hashCode => Object.hash(
    threadId,
    wasStreaming,
    cursor,
    epoch,
    mode,
    suppressNextAppendReveal,
    isProgrammaticScroll,
  );
}

/// Classifies a transition from [previous] to [next] row endpoints.
FeedRowChangeKind classifyFeedRowChange(
  FeedRowCursor previous,
  FeedRowCursor next,
) {
  if (next.count > previous.count &&
      previous.count > 0 &&
      next.tailKey == previous.tailKey &&
      next.headKey != previous.headKey) {
    return FeedRowChangeKind.prepended;
  }
  if (next.count > previous.count &&
      next.tailKey != null &&
      next.tailKey != previous.tailKey) {
    return FeedRowChangeKind.appended;
  }
  return FeedRowChangeKind.unchanged;
}

/// Pure-core decision for bottom-anchoring during viewport shrink or extent growth.
bool shouldAnchorFeedToBottom({
  required FeedScrollMode mode,
  required bool isStreaming,
  required bool followWhileStreaming,
  required double oldViewport,
  required double newViewport,
  required double oldMaxExtent,
  required double newMaxExtent,
}) {
  if (!mode.autoFollow) return false;
  if (newViewport < oldViewport - 0.5) return true;
  final anchorOnGrowth = switch (mode) {
    AutoFollowing(:final pendingAppend) =>
      pendingAppend || (isStreaming && followWhileStreaming),
    AnchoringToBottom(:final waitingForRows) =>
      !waitingForRows || (isStreaming && followWhileStreaming),
    IdleReading() ||
    JumpingToLatest() ||
    PreservingPrepend() ||
    RevealingTarget() => false,
  };
  return anchorOnGrowth && newMaxExtent > oldMaxExtent + 0.5;
}

/// Computes the target scroll offset to keep a branch-compare target visible
/// above [kFeedBottomOverlaySlot], or null when already in view.
double? computeCompareRevealOffset(
  double revealTopOffset,
  double revealBottomOffset,
  double currentPixels,
  double maxScrollExtent,
) {
  final top = revealTopOffset.clamp(0.0, maxScrollExtent);
  final bottom = (revealBottomOffset + kFeedBottomOverlaySlot).clamp(
    0.0,
    maxScrollExtent,
  );
  if (bottom > top) return top;
  if (currentPixels < bottom) return bottom;
  if (currentPixels > top) return top;
  return null;
}

/// Estimates an initial scroll offset for lazy-list reveal by row fraction.
double estimateRowScrollOffset(
  int rowIndex,
  int totalRows,
  double maxScrollExtent,
) =>
    (totalRows <= 1 ? 0.0 : (rowIndex / (totalRows - 1)).clamp(0.0, 1.0)) *
    maxScrollExtent;
