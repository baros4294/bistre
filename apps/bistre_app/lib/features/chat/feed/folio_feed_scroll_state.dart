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
  final int count;
  final String? headKey, tailKey;
}

/// Pure-core classification of how a feed row list changed between updates.
enum FeedRowChangeKind { unchanged, prepended, appended }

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
  required bool autoFollow,
  required bool jumpingToLatest,
  required bool anchorOnGrowth,
  required double oldViewport,
  required double newViewport,
  required double oldMaxExtent,
  required double newMaxExtent,
}) {
  if (!autoFollow || jumpingToLatest) return false;
  if (newViewport < oldViewport - 0.5) return true;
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
