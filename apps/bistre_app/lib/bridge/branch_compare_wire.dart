import 'dart:typed_data' show Uint8List;

import 'api.dart' show projectBranchCompareBinOrNull;
import 'bin_reader.dart';

const int _kBranchCompareBinVersion = 2;

/// Semantic polarity for one ordered line in a branch comparison diff.
enum BranchDiffRowKind { unchanged, added, removed }

BranchDiffRowKind _readDiffRowKind(BinReader r) => switch (r.readU8()) {
  0 => BranchDiffRowKind.unchanged,
  1 => BranchDiffRowKind.added,
  2 => BranchDiffRowKind.removed,
  _ => throw const FormatException('binary_branch_diff_row_kind'),
};

/// One ordered line projected by Rust `bistre_protocol::project_branch_compare`.
final class BranchDiffRow {
  const BranchDiffRow({required this.kind, required this.text});

  final BranchDiffRowKind kind;
  final String text;

  factory BranchDiffRow.fromBin(BinReader r) =>
      BranchDiffRow(kind: _readDiffRowKind(r), text: r.readString());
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
    required this.createdAtMs,
    required this.descendantCount,
    required this.tokenCount,
    required this.wordCount,
    required this.isActive,
    required this.isCompared,
  });

  final String id, role, modelId, preview;
  final int index, total, createdAtMs, descendantCount, tokenCount, wordCount;
  final bool isActive, isCompared;

  factory BranchSiblingSummary.fromBin(BinReader r) => BranchSiblingSummary(
    id: r.readString(),
    index: r.readU32(),
    total: r.readU32(),
    role: r.readString(),
    modelId: r.readString(),
    preview: r.readString(),
    createdAtMs: r.readI64(),
    descendantCount: r.readU32(),
    tokenCount: r.readU64(),
    wordCount: r.readU32(),
    isActive: r.readBool(),
    isCompared: r.readBool(),
  );
}

/// Projected full-bleed branch comparison frame from Rust.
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
    this.diffRows = const <BranchDiffRow>[],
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
  final List<BranchDiffRow> diffRows;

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
    final rowCount = r.readLen();
    final diffRows = rowCount == 0
        ? const <BranchDiffRow>[]
        : List<BranchDiffRow>.generate(
            rowCount,
            (_) => BranchDiffRow.fromBin(r),
            growable: false,
          );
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
      diffRows: diffRows,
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

/// Projects inline DAG branch comparison metadata and ordered diff rows via Rust FFI.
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
