import 'dart:typed_data' show Uint8List;

import 'api.dart'
    show
        parseActionTriggerBinOrNull,
        projectBranchCompareBinOrNull,
        queryActionStreamBinOrNull;
import 'bin_reader.dart';

const int _kActionStreamBinVersion = 1;
const int _kBranchCompareBinVersion = 1;

int _triggerKindToU8(String trigger) => switch (trigger) {
  'palette' => 0,
  'slash' => 1,
  'mention' => 2,
  _ => 3,
};

String _readTriggerKind(BinReader r) => switch (r.readU8()) {
  0 => 'palette',
  1 => 'slash',
  2 => 'mention',
  3 => 'unknown',
  _ => throw const FormatException('binary_action_trigger_tag'),
};

int _sourceKindToU8(String source) => switch (source) {
  'builtin_command' => 0,
  'slash_command' => 1,
  'skill' => 2,
  'prompt_template' => 3,
  'mention_kind' => 4,
  'workspace_file' => 5,
  'thread' => 6,
  'assistant' => 7,
  'mcp_server' => 8,
  'branch_fork' => 9,
  _ => 10,
};

String _readSourceKind(BinReader r) => switch (r.readU8()) {
  0 => 'builtin_command',
  1 => 'slash_command',
  2 => 'skill',
  3 => 'prompt_template',
  4 => 'mention_kind',
  5 => 'workspace_file',
  6 => 'thread',
  7 => 'assistant',
  8 => 'mcp_server',
  9 => 'branch_fork',
  10 => 'unknown',
  _ => throw const FormatException('binary_action_source_tag'),
};

/// Parsed trigger route returned by Rust `bistre_protocol::parse_action_trigger`.
final class ActionTriggerRoute {
  const ActionTriggerRoute({
    required this.trigger,
    required this.prefix,
    required this.query,
    required this.replaceStart,
    required this.replaceEnd,
  });

  static const ActionTriggerRoute empty = ActionTriggerRoute(
    trigger: 'palette',
    prefix: '',
    query: '',
    replaceStart: 0,
    replaceEnd: 0,
  );

  final String trigger, prefix, query;
  final int replaceStart, replaceEnd;

  factory ActionTriggerRoute.fromBin(BinReader r) => ActionTriggerRoute(
    trigger: _readTriggerKind(r),
    prefix: r.readString(),
    query: r.readString(),
    replaceStart: r.readU32(),
    replaceEnd: r.readU32(),
  );

  static ActionTriggerRoute decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kActionStreamBinVersion);
    final route = ActionTriggerRoute.fromBin(r);
    r.finish();
    return route;
  }
}

/// Candidate action submitted to the Rust unified action-stream ranker.
final class ActionItemInput {
  const ActionItemInput({
    required this.id,
    required this.trigger,
    required this.source,
    this.token = '',
    required this.label,
    this.description = '',
    this.section = '',
    this.badge = '',
    this.shortcut = '',
    this.keywords = const <String>[],
    this.usageCount = 0,
    this.recencyMs = 0,
    this.isKeyCombo = false,
    this.iconKey = '',
  });

  final String id, trigger, source, token, label, description, section, badge;
  final String shortcut, iconKey;
  final List<String> keywords;
  final int usageCount, recencyMs;
  final bool isKeyCombo;

  void writeTo(BinWriter w) {
    w
      ..writeString(id)
      ..writeU8(_triggerKindToU8(trigger))
      ..writeU8(_sourceKindToU8(source))
      ..writeString(token)
      ..writeString(label)
      ..writeString(description)
      ..writeString(section)
      ..writeString(badge)
      ..writeString(shortcut)
      ..writeStrings(keywords)
      ..writeU32(usageCount)
      ..writeI64(recencyMs)
      ..writeBool(isKeyCombo)
      ..writeString(iconKey);
  }
}

/// One deterministically ranked action projected by Rust.
final class ActionStreamItem {
  const ActionStreamItem({
    required this.id,
    required this.source,
    required this.token,
    required this.label,
    required this.description,
    required this.section,
    required this.badge,
    required this.shortcut,
    required this.isKeyCombo,
    required this.iconKey,
    required this.score,
  });

  final String id, source, token, label, description, section, badge, shortcut;
  final String iconKey;
  final bool isKeyCombo;
  final int score;

  factory ActionStreamItem.fromBin(BinReader r) => ActionStreamItem(
    id: r.readString(),
    source: _readSourceKind(r),
    token: r.readString(),
    label: r.readString(),
    description: r.readString(),
    section: r.readString(),
    badge: r.readString(),
    shortcut: r.readString(),
    isKeyCombo: r.readBool(),
    iconKey: r.readString(),
    score: r.readI32(),
  );
}

/// Ranked projection returned by Rust `bistre_protocol::query_action_stream`.
final class ActionStreamProjection {
  const ActionStreamProjection({
    required this.route,
    required this.totalMatches,
    required this.items,
  });

  static const ActionStreamProjection empty = ActionStreamProjection(
    route: ActionTriggerRoute.empty,
    totalMatches: 0,
    items: <ActionStreamItem>[],
  );

  final ActionTriggerRoute route;
  final int totalMatches;
  final List<ActionStreamItem> items;

  static ActionStreamProjection decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kActionStreamBinVersion);
    r.readU32(); // schema_version
    final route = ActionTriggerRoute.fromBin(r);
    final totalMatches = r.readU32();
    final count = r.readLen();
    final items = count == 0
        ? const <ActionStreamItem>[]
        : List<ActionStreamItem>.generate(
            count,
            (_) => ActionStreamItem.fromBin(r),
            growable: false,
          );
    r.finish();
    return ActionStreamProjection(
      route: route,
      totalMatches: totalMatches,
      items: items,
    );
  }
}

/// Encodes an action-stream query request into compact binary wire bytes.
Uint8List encodeActionQueryRequest({
  required String trigger,
  required String query,
  String? rawInput,
  required List<ActionItemInput> items,
  int limit = 64,
}) {
  final w = BinWriter()
    ..writeU8(_kActionStreamBinVersion)
    ..writeU8(_triggerKindToU8(trigger))
    ..writeString(query)
    ..writeOptString(rawInput)
    ..writeU32(limit)
    ..writeU32(items.length);
  for (final item in items) {
    item.writeTo(w);
  }
  return w.takeBytes();
}

/// Parses composer or palette text via the Rust trigger-prefix router.
ActionTriggerRoute parseActionTrigger(String rawInput) {
  final raw = parseActionTriggerBinOrNull(rawInput);
  if (raw == null || raw.isEmpty) return ActionTriggerRoute.empty;
  return ActionTriggerRoute.decodeBytes(raw);
}

/// Queries the single Rust-indexed action stream for `@`, `/`, or Command Palette.
ActionStreamProjection queryActionStream({
  required String trigger,
  required String query,
  required List<ActionItemInput> items,
  int limit = 64,
}) {
  final payload = encodeActionQueryRequest(
    trigger: trigger,
    query: query,
    items: items,
    limit: limit,
  );
  final raw = queryActionStreamBinOrNull(payload);
  if (raw == null || raw.isEmpty) return ActionStreamProjection.empty;
  return ActionStreamProjection.decodeBytes(raw);
}

/// Input sibling record for Rust `bistre_protocol::project_branch_compare`.
final class BranchSiblingInput {
  const BranchSiblingInput({
    required this.id,
    required this.role,
    required this.modelId,
    required this.content,
    required this.createdAtMs,
    required this.descendantCount,
    required this.inputTokens,
    required this.outputTokens,
  });

  final String id, role, modelId, content;
  final int createdAtMs, descendantCount, inputTokens, outputTokens;

  void writeTo(BinWriter w) {
    w
      ..writeString(id)
      ..writeString(role)
      ..writeString(modelId)
      ..writeString(content)
      ..writeI64(createdAtMs)
      ..writeU32(descendantCount)
      ..writeU64(inputTokens)
      ..writeU64(outputTokens);
  }
}

/// Projected summary for one sibling branch at a fork point.
final class BranchSiblingSummary {
  const BranchSiblingSummary({
    required this.id,
    required this.index,
    required this.total,
    required this.role,
    required this.modelId,
    required this.preview,
    required this.descendantCount,
    required this.tokenCount,
    required this.wordCount,
    required this.isActive,
    required this.isCompared,
  });

  final String id, role, modelId, preview;
  final int index, total, descendantCount, tokenCount, wordCount;
  final bool isActive, isCompared;

  factory BranchSiblingSummary.fromBin(BinReader r) => BranchSiblingSummary(
    id: r.readString(),
    index: r.readU32(),
    total: r.readU32(),
    role: r.readString(),
    modelId: r.readString(),
    preview: r.readString(),
    descendantCount: r.readU32(),
    tokenCount: r.readU64(),
    wordCount: r.readU32(),
    isActive: r.readBool(),
    isCompared: r.readBool(),
  );
}

/// Projected inline side-by-side branch comparison frame from Rust.
final class BranchCompareFrame {
  const BranchCompareFrame({
    required this.parentKey,
    required this.activeIndex,
    required this.compareIndex,
    required this.siblings,
    required this.addedLines,
    required this.removedLines,
    required this.unchangedLines,
    required this.wordDelta,
  });

  static const BranchCompareFrame empty = BranchCompareFrame(
    parentKey: '',
    activeIndex: 0,
    compareIndex: 0,
    siblings: <BranchSiblingSummary>[],
    addedLines: 0,
    removedLines: 0,
    unchangedLines: 0,
    wordDelta: 0,
  );

  final String parentKey;
  final int activeIndex, compareIndex, addedLines, removedLines, unchangedLines;
  final int wordDelta;
  final List<BranchSiblingSummary> siblings;

  static BranchCompareFrame decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kBranchCompareBinVersion);
    r.readU32(); // schema_version
    final parentKey = r.readString();
    final activeIndex = r.readU32();
    final compareIndex = r.readU32();
    final count = r.readLen();
    final siblings = count == 0
        ? const <BranchSiblingSummary>[]
        : List<BranchSiblingSummary>.generate(
            count,
            (_) => BranchSiblingSummary.fromBin(r),
            growable: false,
          );
    final addedLines = r.readU32();
    final removedLines = r.readU32();
    final unchangedLines = r.readU32();
    final wordDelta = r.readI64();
    r.finish();
    return BranchCompareFrame(
      parentKey: parentKey,
      activeIndex: activeIndex,
      compareIndex: compareIndex,
      siblings: siblings,
      addedLines: addedLines,
      removedLines: removedLines,
      unchangedLines: unchangedLines,
      wordDelta: wordDelta,
    );
  }
}

/// Encodes a branch-compare request into compact binary wire bytes.
Uint8List encodeBranchCompareRequest({
  required String parentKey,
  required int activeIndex,
  int? compareIndex,
  required List<BranchSiblingInput> siblings,
}) {
  final w = BinWriter()
    ..writeU8(_kBranchCompareBinVersion)
    ..writeString(parentKey)
    ..writeU32(activeIndex)
    ..writeOptU32(compareIndex)
    ..writeU32(siblings.length);
  for (final s in siblings) {
    s.writeTo(w);
  }
  return w.takeBytes();
}

/// Projects inline DAG branch comparison metadata via Rust FFI.
BranchCompareFrame projectBranchCompare({
  required String parentKey,
  required int activeIndex,
  int? compareIndex,
  required List<BranchSiblingInput> siblings,
}) {
  final payload = encodeBranchCompareRequest(
    parentKey: parentKey,
    activeIndex: activeIndex,
    compareIndex: compareIndex,
    siblings: siblings,
  );
  final raw = projectBranchCompareBinOrNull(payload);
  if (raw == null || raw.isEmpty) return BranchCompareFrame.empty;
  return BranchCompareFrame.decodeBytes(raw);
}
