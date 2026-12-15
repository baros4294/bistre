import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../feed/plain_preview.dart';
import 'committed_tool_steps.dart';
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

  final String id;
  final int index;
  final String text;
  final int durationMs;
  final bool hasSignature;
}

/// One tool execution row inside the unified timeline.
final class ToolTimelineStep extends TurnTimelineStep {
  const ToolTimelineStep({required this.entry});

  final ToolActivityEntry entry;
}

/// One grouped entry in the chat feed: either a standalone node (user, compaction, ask_user)
/// or a unified assistant turn that combines preceding tool/thought steps with its reply node.
sealed class FeedEntry {
  const FeedEntry();
}

final class SingleNodeFeedEntry extends FeedEntry {
  const SingleNodeFeedEntry({required this.node, required this.nodeIndex});

  final EngineNode node;
  final int nodeIndex;
}

final class AssistantTurnFeedEntry extends FeedEntry {
  const AssistantTurnFeedEntry({required this.group});

  final TurnGroup group;
}

/// Logical assistant turn grouping zero or more intermediate tool/thought steps with the
/// final visible assistant reply node (and aggregated whole-turn usage).
class TurnGroup {
  const TurnGroup({
    required this.anchorNode,
    required this.anchorIndex,
    required this.steps,
    required this.turnUsage,
    required this.totalDurationMs,
    required this.toolCount,
    required this.hasSignature,
  });

  /// The final visible assistant reply node (or the first step node if no reply yet).
  final EngineNode anchorNode;
  final int anchorIndex;

  /// Interleaved thinking + tool steps across the whole turn, in execution order.
  final List<TurnTimelineStep> steps;

  /// Aggregated usage across every provider request in this turn.
  final TurnUsageSummary? turnUsage;

  /// Summed thinking + tool durations across the turn (ms).
  final int totalDurationMs;
  final int toolCount;
  final bool hasSignature;

  bool get hasSteps => steps.isNotEmpty;
}

/// Compact summary extracted for the collapsed live peek container while streaming.
class LiveAgentPeekInfo {
  const LiveAgentPeekInfo({
    required this.headline,
    required this.preview,
    required this.isToolActive,
    this.activeToolName,
  });

  final String headline;
  final String preview;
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
    // Advance past a cut mid-line when we hit the char floor before maxLines.
    final nl = source.indexOf('\n', start);
    if (nl >= 0 && nl < cursor && cursor - nl > 40) {
      start = nl + 1;
    }
  }
  return source.substring(start, cursor).trim();
}

/// Extracts the single latest meaningful activity (running/awaiting tool or latest thinking
/// Markdown excerpt) for the collapsed live peek container.
LiveAgentPeekInfo extractLatestAgentPeek({
  required List<TurnTimelineStep> steps,
  required String liveThinking,
}) {
  // Prefer any currently awaiting_approval or running tool.
  for (var i = steps.length - 1; i >= 0; i--) {
    final step = steps[i];
    if (step is ToolTimelineStep &&
        (step.entry.status == 'awaiting_approval' ||
            step.entry.status == 'running')) {
      return LiveAgentPeekInfo(
        headline: step.entry.summary,
        preview: _scanMarkdownTail(
          step.entry.outputText,
          maxLines: 5,
          maxChars: 420,
        ),
        isToolActive: true,
        activeToolName: step.entry.toolName,
      );
    }
  }
  if (liveThinking.trim().isNotEmpty) {
    final tail = _scanMarkdownTail(liveThinking);
    final lastNl = tail.lastIndexOf('\n');
    final lastLine = (lastNl >= 0 ? tail.substring(lastNl + 1) : tail).trim();
    return LiveAgentPeekInfo(
      headline: clipText(lastLine, 96),
      preview: tail,
      isToolActive: false,
    );
  }
  // Fall back to the most recent completed step.
  if (steps.isNotEmpty) {
    switch (steps.last) {
      case ToolTimelineStep(:final entry):
        return LiveAgentPeekInfo(
          headline: entry.summary,
          preview: _scanMarkdownTail(
            entry.outputText,
            maxLines: 5,
            maxChars: 420,
          ),
          isToolActive: false,
          activeToolName: entry.toolName,
        );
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

bool _nodeHasSignature(EngineNode node) {
  final raw = node.providerMetaJson;
  if (raw == null || raw.isEmpty) return false;
  if (!raw.contains('signature')) return false;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) return false;
    final sig = decoded['thought_signature'] ?? decoded['reasoning_signature'];
    if (sig is String && sig.isNotEmpty) return true;
    final blocks = decoded['reasoning_blocks'];
    if (blocks is List) {
      for (final b in blocks) {
        if (b is Map<String, Object?>) {
          final bs = b['signature'];
          if (bs is String && bs.isNotEmpty) return true;
        }
      }
    }
  } on FormatException {
    return false;
  }
  return false;
}

/// Builds the unified feed entries plus any trailing committed tool/thought steps that belong
/// to the currently streaming live turn (so they fold into the live streaming card's drawer
/// instead of rendering as a detached card above it).
typedef GroupedVisibleFeed = ({
  List<FeedEntry> entries,
  List<TurnTimelineStep> trailingLiveSteps,
  int trailingDurationMs,
  bool trailingHasSignature,
});

GroupedVisibleFeed groupVisibleNodes(
  List<EngineNode> nodes, {
  required bool isStreaming,
  required bool showThinkingCards,
  required bool showToolCards,
}) {
  final entries = <FeedEntry>[];
  var trailingSteps = <TurnTimelineStep>[];
  var trailingDurationMs = 0;
  var trailingHasSignature = false;

  var i = 0;
  while (i < nodes.length) {
    final node = nodes[i];
    final asked = askUserQuestionOf(nodes, i);
    if (asked != null ||
        node.role == 'user' ||
        node.role == 'compaction_summary') {
      entries.add(SingleNodeFeedEntry(node: node, nodeIndex: i));
      i++;
      continue;
    }

    // Collect a contiguous assistant turn: intermediate tool-step nodes followed by an optional
    // final visible assistant reply node.
    if (isToolStepNode(node) || node.role == 'assistant') {
      final start = i;
      final steps = <TurnTimelineStep>[];
      final usages = <NodeUsageMeta>[];
      var thoughtCounter = 0;
      var totalDurationMs = 0;
      var toolCount = 0;
      var hasSig = false;

      // 1. Consume intermediate tool/thought steps (stopping before ask_user or final reply).
      while (i < nodes.length &&
          isToolStepNode(nodes[i]) &&
          askUserQuestionOf(nodes, i) == null) {
        final cur = nodes[i];
        if (cur.role == 'assistant') {
          final u = cur.usageMeta;
          if (u != null) usages.add(u);
          final sig = _nodeHasSignature(cur);
          hasSig |= sig;
          if (showThinkingCards && u != null && u.hasThinking) {
            thoughtCounter++;
            totalDurationMs += u.thinkingDurationMs;
            steps.add(
              ThoughtTimelineStep(
                id: '${cur.id}:thought',
                index: thoughtCounter,
                text: u.thinkingText.trim(),
                durationMs: u.thinkingDurationMs,
                hasSignature: sig,
              ),
            );
          }
        }
        i++;
      }

      // Extract tool result entries for [start .. i) via existing parser so call args match.
      if (i > start) {
        final toolEntries = committedToolEntries(
          nodes,
          start,
          withThinking: false,
        );
        // Interleave tool entries cleanly right after the thoughts from those nodes.
        final interleaved = <TurnTimelineStep>[];
        var toolCursor = 0;
        var thoughtIdx = 0;
        for (var k = start; k < i; k++) {
          final cur = nodes[k];
          if (cur.role == 'assistant') {
            final u = cur.usageMeta;
            if (showThinkingCards && u != null && u.hasThinking) {
              thoughtIdx++;
              interleaved.add(
                ThoughtTimelineStep(
                  id: '${cur.id}:thought',
                  index: thoughtIdx,
                  text: u.thinkingText.trim(),
                  durationMs: u.thinkingDurationMs,
                  hasSignature: _nodeHasSignature(cur),
                ),
              );
            }
          } else if (cur.role == 'tool' && toolCursor < toolEntries.length) {
            final t = toolEntries[toolCursor++];
            totalDurationMs += t.durationMs;
            toolCount++;
            if (showToolCards) {
              interleaved.add(ToolTimelineStep(entry: t));
            }
          }
        }
        steps
          ..clear()
          ..addAll(interleaved);
      }

      // 2. Check whether a final visible assistant reply immediately follows these steps.
      EngineNode? finalReply;
      var finalIndex = -1;
      if (i < nodes.length &&
          nodes[i].role == 'assistant' &&
          !isToolStepNode(nodes[i])) {
        finalReply = nodes[i];
        finalIndex = i;
        final u = finalReply.usageMeta;
        if (u != null) usages.add(u);
        final sig = _nodeHasSignature(finalReply);
        hasSig |= sig;
        if (showThinkingCards && u != null && u.hasThinking) {
          thoughtCounter++;
          totalDurationMs += u.thinkingDurationMs;
          steps.add(
            ThoughtTimelineStep(
              id: '${finalReply.id}:thought',
              index: thoughtCounter,
              text: u.thinkingText.trim(),
              durationMs: u.thinkingDurationMs,
              hasSignature: sig,
            ),
          );
        }
        i++;
      }

      if (finalReply != null) {
        entries.add(
          AssistantTurnFeedEntry(
            group: TurnGroup(
              anchorNode: finalReply,
              anchorIndex: finalIndex,
              steps: steps,
              turnUsage: TurnUsageSummary.aggregate(usages),
              totalDurationMs: totalDurationMs,
              toolCount: toolCount,
              hasSignature: hasSig,
            ),
          ),
        );
      } else if (isStreaming && i == nodes.length) {
        // Steps committed so far during the active streaming run fold into the live card!
        trailingSteps = steps;
        trailingDurationMs = totalDurationMs;
        trailingHasSignature = hasSig;
      } else if (steps.isNotEmpty) {
        // Standalone completed tool steps with no final assistant text (e.g. stopped mid-run).
        entries.add(
          AssistantTurnFeedEntry(
            group: TurnGroup(
              anchorNode: nodes[start],
              anchorIndex: start,
              steps: steps,
              turnUsage: TurnUsageSummary.aggregate(usages),
              totalDurationMs: totalDurationMs,
              toolCount: toolCount,
              hasSignature: hasSig,
            ),
          ),
        );
      }
      continue;
    }

    entries.add(SingleNodeFeedEntry(node: node, nodeIndex: i));
    i++;
  }

  return (
    entries: entries,
    trailingLiveSteps: trailingSteps,
    trailingDurationMs: trailingDurationMs,
    trailingHasSignature: trailingHasSignature,
  );
}
