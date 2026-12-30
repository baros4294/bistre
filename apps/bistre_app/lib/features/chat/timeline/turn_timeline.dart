import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'activity_timeline_helpers.dart' show extractToolTarget;
import 'tool_approval_preview.dart'
    show ToolApprovalRiskLevel, classifyToolApprovalRisk;
import 'tool_timeline_view.dart';

/// One ordered item inside a unified assistant turn's thinking + tool drawer.
sealed class TurnTimelineStep {
  const TurnTimelineStep();
}

/// One thinking trace segment (`Thought #N`) emitted before a tool call or before the final answer.
final class ThoughtTimelineStep extends TurnTimelineStep {
  const ThoughtTimelineStep({
    required this.id,
    required this.index,
    required this.text,
    this.durationMs = 0,
    this.hasSignature = false,
  });

  final String id, text;
  final int index, durationMs;
  final bool hasSignature;
}

/// One tool execution row inside the unified timeline.
final class ToolTimelineStep extends TurnTimelineStep {
  const ToolTimelineStep({required this.entry});

  final ToolActivityEntry entry;
}

/// Structural equivalence for [TurnTimelineStep] lists so drawer memo caches
/// hit across rebuilt `combinedSteps` lists during streaming.
bool timelineStepsEquivalent(
  List<TurnTimelineStep>? a,
  List<TurnTimelineStep> b,
) {
  if (identical(a, b)) return true;
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final x = a[i], y = b[i];
    if (identical(x, y)) continue;
    switch (x) {
      case ThoughtTimelineStep():
        if (y is! ThoughtTimelineStep ||
            x.id != y.id ||
            x.index != y.index ||
            x.text != y.text ||
            x.durationMs != y.durationMs ||
            x.hasSignature != y.hasSignature) {
          return false;
        }
      case ToolTimelineStep():
        if (y is! ToolTimelineStep) return false;
        final xe = x.entry, ye = y.entry;
        if (!identical(xe, ye) &&
            (xe.id != ye.id ||
                xe.toolName != ye.toolName ||
                xe.summary != ye.summary ||
                xe.status != ye.status ||
                xe.outputText != ye.outputText ||
                xe.argumentsJson != ye.argumentsJson ||
                xe.riskTier != ye.riskTier ||
                xe.durationMs != ye.durationMs ||
                xe.attachments.length != ye.attachments.length)) {
          return false;
        }
    }
  }
  return true;
}

/// Single-pass summary of tool counts, image attachments, and approval/run state.
({
  int toolCount,
  List<EngineNodeAttachment> images,
  ToolApprovalRiskLevel? pendingRisk,
  bool hasRunningTool,
  bool hasFailedTool,
})
scanTimelineSteps(List<TurnTimelineStep> steps, {required bool isStreaming}) {
  var toolCount = 0;
  var hasRunning = false;
  var hasFailed = false;
  ToolApprovalRiskLevel? highestRisk;
  List<EngineNodeAttachment>? images;
  for (final s in steps) {
    if (s is! ToolTimelineStep) continue;
    toolCount++;
    final e = s.entry;
    final st = e.status;
    if (st == 'awaiting_approval') {
      if (highestRisk != ToolApprovalRiskLevel.destructive) {
        final risk = classifyToolApprovalRisk(e);
        if (risk == ToolApprovalRiskLevel.destructive ||
            risk == ToolApprovalRiskLevel.workspaceWrite ||
            highestRisk == null) {
          highestRisk = risk;
        }
      }
    } else if (st == 'running') {
      hasRunning = true;
    } else if (st == 'failed') {
      hasFailed = true;
    }
    for (final att in e.attachments) {
      if (att.mimeType.startsWith('image/')) {
        (images ??= <EngineNodeAttachment>[]).add(att);
      }
    }
  }
  final hasPending = highestRisk != null;
  return (
    toolCount: toolCount,
    images: images ?? const <EngineNodeAttachment>[],
    pendingRisk: highestRisk,
    hasRunningTool: isStreaming && !hasPending && hasRunning,
    hasFailedTool: !hasPending && hasFailed,
  );
}

/// Converts Rust-projected [EngineRenderStep] items into UI drawer steps without parsing.
List<TurnTimelineStep> renderStepsToTimeline(
  List<EngineRenderStep> steps,
  String threadId,
) => <TurnTimelineStep>[
  for (final s in steps)
    if (s.kind == 'thought')
      ThoughtTimelineStep(
        id: s.id,
        index: s.index,
        text: s.text,
        durationMs: s.durationMs,
        hasSignature: s.hasSignature,
      )
    else
      ToolTimelineStep(
        entry: ToolActivityEntry(
          id: s.id,
          toolName: s.toolName,
          summary: s.summary,
          status: s.status,
          argumentsJson: s.argumentsJson,
          riskTier: s.riskTier,
          outputText: s.text,
          diffText: s.diffText,
          checkpointId: s.checkpointId,
          durationMs: s.durationMs,
          threadId: threadId,
          attachments: s.attachments,
        ),
      ),
];

/// Compact summary extracted for the collapsed live peek container while streaming.
class LiveAgentPeekInfo {
  const LiveAgentPeekInfo({
    required this.headline,
    required this.preview,
    required this.isToolActive,
    this.activeToolName,
  });

  final String headline, preview;
  final bool isToolActive;
  final String? activeToolName;
}

/// O(1) backward tail scan extracting at most [maxLines] non-empty trailing lines within the
/// last [maxChars] characters of [source], preserving Markdown structure for live peek rendering.
String _scanMarkdownTail(
  String source, {
  int maxLines = 6,
  int maxChars = 600,
}) {
  final end = source.length;
  var cursor = end;
  while (cursor > 0 && source.codeUnitAt(cursor - 1) <= 32) {
    cursor--;
  }
  if (cursor == 0) return '';
  final floor = cursor > maxChars ? cursor - maxChars : 0;
  var start = cursor;
  var newlines = 0;
  for (var i = cursor - 1; i >= floor; i--) {
    if (source.codeUnitAt(i) == 10) {
      newlines++;
      if (newlines >= maxLines) {
        start = i + 1;
        break;
      }
    }
    start = i;
  }
  if (start > floor && start > 0) {
    final nl = source.indexOf('\n', start);
    if (nl >= 0 && nl < cursor && cursor - nl > 40) {
      start = nl + 1;
    }
  }
  return source.substring(start, cursor).trim();
}

String _scanRopeMarkdownTail(LiveTextRope rope) {
  var end = rope.length;
  while (end > 0 && rope.codeUnitAt(end - 1) <= 32) {
    end--;
  }
  if (end == 0) return '';
  final start = end > 600 ? end - 600 : 0;
  final raw = end == rope.length
      ? rope.sliceFrom(start)
      : rope.sliceRange(start, end);
  return _scanMarkdownTail(raw);
}

LiveAgentPeekInfo _toolPeek(ToolActivityEntry entry, bool isToolActive) {
  final args = memoizedDecodeToolArgs(entry.id, entry.argumentsJson);
  final target = extractToolTarget(entry, args).trim();
  final rawSummary = entry.summary.trim();
  final headline = target.isNotEmpty
      ? target
      : (rawSummary.toLowerCase() == entry.toolName.trim().toLowerCase()
            ? ''
            : rawSummary);
  return LiveAgentPeekInfo(
    headline: headline,
    preview: _scanMarkdownTail(entry.outputText, maxLines: 5, maxChars: 420),
    isToolActive: isToolActive,
    activeToolName: entry.toolName,
  );
}

/// Extracts the single latest meaningful activity (running/awaiting tool or latest thinking
/// Markdown excerpt) for the collapsed live peek container.
LiveAgentPeekInfo extractLatestAgentPeek({
  required List<TurnTimelineStep> steps,
  String liveThinking = '',
  LiveTextRope? liveThinkingRope,
}) {
  for (var i = steps.length - 1; i >= 0; i--) {
    final step = steps[i];
    if (step is ToolTimelineStep &&
        (step.entry.status == 'awaiting_approval' ||
            step.entry.status == 'running')) {
      return _toolPeek(step.entry, true);
    }
  }
  final liveTail = liveThinkingRope != null
      ? _scanRopeMarkdownTail(liveThinkingRope)
      : (liveThinking.trim().isNotEmpty ? _scanMarkdownTail(liveThinking) : '');
  if (liveTail.isNotEmpty) {
    final lastNl = liveTail.lastIndexOf('\n');
    final lastLine = (lastNl >= 0 ? liveTail.substring(lastNl + 1) : liveTail)
        .trim();
    return LiveAgentPeekInfo(
      headline: clipText(lastLine, 96),
      preview: liveTail,
      isToolActive: false,
    );
  }
  if (steps.isNotEmpty) {
    switch (steps.last) {
      case ToolTimelineStep(:final entry):
        return _toolPeek(entry, false);
      case ThoughtTimelineStep(:final text):
        final tail = _scanMarkdownTail(text);
        final firstNl = tail.indexOf('\n');
        final firstLine = (firstNl >= 0 ? tail.substring(0, firstNl) : tail)
            .trim();
        return LiveAgentPeekInfo(
          headline: clipText(firstLine, 96),
          preview: tail,
          isToolActive: false,
        );
    }
  }
  return const LiveAgentPeekInfo(
    headline: '',
    preview: '',
    isToolActive: false,
  );
}
