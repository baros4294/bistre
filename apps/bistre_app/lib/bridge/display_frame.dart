import 'dart:ui' show TextAlign, TextDirection;

export 'display_frame_decoder.dart';

const int kRunStyleBold = 1 << 0;
const int kRunStyleItalic = 1 << 1;
const int kRunStyleStrike = 1 << 2;

/// Discriminator for a flat inline run (`bistre_protocol::DisplayRunKind`).
enum DisplayRunKind {
  text,
  code,
  latex,
  link,
  image,
  softBreak,
  hardBreak,
  unknown,
}

/// Line classification inside a unified or split diff (`bistre_protocol::DiffLineKind`).
enum DiffLineKind { header, hunk, added, removed, context, unknown }

/// GitHub-flavored callout classification on a blockquote (`bistre_protocol::CalloutKind`).
enum CalloutKind { note, tip, important, warning, caution, unknown }

/// One flat, pre-styled inline run projected by Rust (`bistre_protocol::DisplayRun`).
final class DisplayRun {
  const DisplayRun({
    required this.kind,
    this.text = '',
    this.style = 0,
    this.url,
    this.title,
  });

  final DisplayRunKind kind;
  final String text;
  final int style;
  final String? url, title;

  bool get isBold => (style & kRunStyleBold) != 0;
  bool get isItalic => (style & kRunStyleItalic) != 0;
  bool get isStrike => (style & kRunStyleStrike) != 0;
}

final class DisplayTableCell {
  const DisplayTableCell({required this.runs, required this.plain, this.dir});

  final List<DisplayRun> runs;
  final String plain;
  final TextDirection? dir;
}

final class DisplayListItem {
  const DisplayListItem({this.checked, required this.blocks});

  final bool? checked;
  final List<DisplayBlock> blocks;
}

final class ProjectedDiffLine {
  const ProjectedDiffLine({required this.kind, required this.text});

  final DiffLineKind kind;
  final String text;
}

final class ProjectedSplitDiffRow {
  const ProjectedSplitDiffRow({
    this.left,
    this.right,
    required this.leftKind,
    required this.rightKind,
    required this.isHeader,
  });

  final String? left, right;
  final DiffLineKind leftKind, rightKind;
  final bool isHeader;
}

/// Pre-sliced unified and split diff frame projected by Rust (`bistre_protocol::DiffDisplayFrame`).
final class DiffDisplayFrame {
  const DiffDisplayFrame({
    required this.added,
    required this.removed,
    this.lineRange,
    required this.lines,
    required this.splitRows,
  });

  static const DiffDisplayFrame empty = DiffDisplayFrame(
    added: 0,
    removed: 0,
    lines: <ProjectedDiffLine>[],
    splitRows: <ProjectedSplitDiffRow>[],
  );

  final int added, removed;
  final String? lineRange;
  final List<ProjectedDiffLine> lines;
  final List<ProjectedSplitDiffRow> splitRows;
}

/// Typed display block projected by Rust (`bistre_protocol::DisplayBlock`).
sealed class DisplayBlock {
  const DisplayBlock({required this.id});

  final String id;
}

final class HeadingDisplayBlock extends DisplayBlock {
  const HeadingDisplayBlock({
    required super.id,
    required this.level,
    this.dir,
    required this.runs,
    required this.plain,
  });

  final int level;
  final TextDirection? dir;
  final List<DisplayRun> runs;
  final String plain;
}

final class ParagraphDisplayBlock extends DisplayBlock {
  const ParagraphDisplayBlock({
    required super.id,
    this.dir,
    required this.runs,
    required this.plain,
  });

  final TextDirection? dir;
  final List<DisplayRun> runs;
  final String plain;
}

final class CodeDisplayBlock extends DisplayBlock {
  const CodeDisplayBlock({
    required super.id,
    required this.language,
    required this.code,
    required this.lineCount,
    required this.isOpen,
    required this.isSvg,
    required this.codeStartUtf16,
    required this.codeEndUtf16,
  });

  final String language, code;
  final int lineCount, codeStartUtf16, codeEndUtf16;
  final bool isOpen, isSvg;

  bool get isRopeBacked =>
      code.isEmpty && codeEndUtf16 >= codeStartUtf16 && codeStartUtf16 > 0;
}

final class DiffDisplayBlock extends DisplayBlock {
  const DiffDisplayBlock({required super.id, required this.frame});

  final DiffDisplayFrame frame;
}

final class MermaidDisplayBlock extends DisplayBlock {
  const MermaidDisplayBlock({required super.id, required this.source});

  final String source;
}

final class SvgDisplayBlock extends DisplayBlock {
  const SvgDisplayBlock({required super.id, required this.source});

  final String source;
}

final class LatexDisplayBlock extends DisplayBlock {
  const LatexDisplayBlock({required super.id, required this.expression});

  final String expression;
}

final class BlockQuoteDisplayBlock extends DisplayBlock {
  const BlockQuoteDisplayBlock({
    required super.id,
    this.callout,
    required this.blocks,
  });

  final CalloutKind? callout;
  final List<DisplayBlock> blocks;
}

final class DetailsDisplayBlock extends DisplayBlock {
  const DetailsDisplayBlock({
    required super.id,
    required this.summary,
    required this.blocks,
  });

  final String summary;
  final List<DisplayBlock> blocks;
}

final class ListDisplayBlock extends DisplayBlock {
  const ListDisplayBlock({
    required super.id,
    required this.ordered,
    required this.start,
    required this.items,
  });

  final bool ordered;
  final int start;
  final List<DisplayListItem> items;
}

final class TableDisplayBlock extends DisplayBlock {
  const TableDisplayBlock({
    required super.id,
    required this.alignments,
    required this.header,
    required this.rows,
    required this.csv,
    required this.markdown,
  });

  final List<TextAlign> alignments;
  final List<DisplayTableCell> header;
  final List<List<DisplayTableCell>> rows;
  final String csv, markdown;
}

final class DividerDisplayBlock extends DisplayBlock {
  const DividerDisplayBlock({required super.id});
}

/// Complete projected display frame returned by Rust.
final class DisplayFrame {
  const DisplayFrame({
    required this.frameSeq,
    this.contentDir,
    required this.blocks,
  });

  static const DisplayFrame empty = DisplayFrame(
    frameSeq: 0,
    blocks: <DisplayBlock>[],
  );

  final int frameSeq;
  final TextDirection? contentDir;
  final List<DisplayBlock> blocks;
}

sealed class DisplayFrameOp {
  const DisplayFrameOp();
}

final class AppendDisplayOp extends DisplayFrameOp {
  const AppendDisplayOp(this.block);
  final DisplayBlock block;
}

final class PatchDisplayOp extends DisplayFrameOp {
  const PatchDisplayOp(this.id, this.block);
  final String id;
  final DisplayBlock block;
}

final class ReplaceDisplayOp extends DisplayFrameOp {
  const ReplaceDisplayOp(this.blocks);
  final List<DisplayBlock> blocks;
}

final class TruncateDisplayOp extends DisplayFrameOp {
  const TruncateDisplayOp(this.keepCount);
  final int keepCount;
}

final class DisplayFrameDelta {
  const DisplayFrameDelta({
    required this.frameSeq,
    this.contentDir,
    required this.ops,
    required this.committedCount,
    required this.committedUtf16Offset,
    required this.tailSliceLen,
  });

  final int frameSeq, committedCount, committedUtf16Offset, tailSliceLen;
  final TextDirection? contentDir;
  final List<DisplayFrameOp> ops;
}
