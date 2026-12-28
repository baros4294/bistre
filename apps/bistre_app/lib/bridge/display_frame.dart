import 'dart:typed_data' show Uint8List;
import 'dart:ui' show TextAlign, TextDirection;

import 'api.dart' show projectDiffFrameBinOrNull, projectDisplayFrameBinOrNull;
import 'bin_reader.dart';

const int kRunStyleBold = 1 << 0;
const int kRunStyleItalic = 1 << 1;
const int kRunStyleStrike = 1 << 2;
const int _kBinWireVersion = 1;

TextDirection? _readTextDir(BinReader r) => switch (r.readU8()) {
  1 => TextDirection.ltr,
  2 => TextDirection.rtl,
  _ => null,
};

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

CalloutKind? _readCallout(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => CalloutKind.note,
  2 => CalloutKind.tip,
  3 => CalloutKind.important,
  4 => CalloutKind.warning,
  5 => CalloutKind.caution,
  _ => CalloutKind.unknown,
};

DisplayRunKind _readRunKind(BinReader r) => switch (r.readU8()) {
  0 => DisplayRunKind.text,
  1 => DisplayRunKind.code,
  2 => DisplayRunKind.latex,
  3 => DisplayRunKind.link,
  4 => DisplayRunKind.image,
  5 => DisplayRunKind.softBreak,
  6 => DisplayRunKind.hardBreak,
  _ => DisplayRunKind.unknown,
};

DiffLineKind _readDiffKind(BinReader r) => switch (r.readU8()) {
  0 => DiffLineKind.header,
  1 => DiffLineKind.hunk,
  2 => DiffLineKind.added,
  3 => DiffLineKind.removed,
  4 => DiffLineKind.context,
  _ => DiffLineKind.unknown,
};

TextAlign _readAlign(BinReader r) => switch (r.readU8()) {
  2 => TextAlign.center,
  3 => TextAlign.end,
  _ => TextAlign.start,
};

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

List<DisplayRun> _readRuns(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <DisplayRun>[];
  return List<DisplayRun>.generate(
    n,
    (_) => DisplayRun(
      kind: _readRunKind(r),
      style: r.readU8(),
      text: r.readString(),
      url: r.readOptString(),
      title: r.readOptString(),
    ),
    growable: false,
  );
}

DisplayTableCell _readTableCell(BinReader r) => DisplayTableCell(
  dir: _readTextDir(r),
  plain: r.readString(),
  runs: _readRuns(r),
);

DiffDisplayFrame _readDiffBody(BinReader r) {
  r.readU32(); // schema_version
  final added = r.readU32();
  final removed = r.readU32();
  final lineRange = r.readOptString();
  final lineCount = r.readLen();
  final lines = lineCount == 0
      ? const <ProjectedDiffLine>[]
      : List<ProjectedDiffLine>.generate(
          lineCount,
          (_) =>
              ProjectedDiffLine(kind: _readDiffKind(r), text: r.readString()),
          growable: false,
        );
  final rowCount = r.readLen();
  final splitRows = rowCount == 0
      ? const <ProjectedSplitDiffRow>[]
      : List<ProjectedSplitDiffRow>.generate(
          rowCount,
          (_) => ProjectedSplitDiffRow(
            left: r.readOptString(),
            right: r.readOptString(),
            leftKind: _readDiffKind(r),
            rightKind: _readDiffKind(r),
            isHeader: r.readBool(),
          ),
          growable: false,
        );
  return DiffDisplayFrame(
    added: added,
    removed: removed,
    lineRange: lineRange,
    lines: lines,
    splitRows: splitRows,
  );
}

ListDisplayBlock _readListBlock(String id, BinReader r) {
  final ordered = r.readBool();
  final start = r.readU64();
  final n = r.readLen();
  final items = n == 0
      ? const <DisplayListItem>[]
      : List<DisplayListItem>.generate(n, (_) {
          final checked = switch (r.readU8()) {
            0 => null,
            1 => false,
            2 => true,
            _ => throw const FormatException('display_list_checked_tag'),
          };
          return DisplayListItem(checked: checked, blocks: _readBlocks(r));
        }, growable: false);
  return ListDisplayBlock(id: id, ordered: ordered, start: start, items: items);
}

TableDisplayBlock _readTableBlock(String id, BinReader r) {
  final alignCount = r.readLen();
  final alignments = List<TextAlign>.generate(
    alignCount,
    (_) => _readAlign(r),
    growable: false,
  );
  final headerCount = r.readLen();
  final header = List<DisplayTableCell>.generate(
    headerCount,
    (_) => _readTableCell(r),
    growable: false,
  );
  final rowCount = r.readLen();
  final rows = List<List<DisplayTableCell>>.generate(rowCount, (_) {
    final cellCount = r.readLen();
    return List<DisplayTableCell>.generate(
      cellCount,
      (_) => _readTableCell(r),
      growable: false,
    );
  }, growable: false);
  return TableDisplayBlock(
    id: id,
    alignments: alignments,
    header: header,
    rows: rows,
    csv: r.readString(),
    markdown: r.readString(),
  );
}

DisplayBlock? _readBlock(BinReader r) {
  final id = r.readString();
  return switch (r.readU8()) {
    0 => HeadingDisplayBlock(
      id: id,
      level: r.readU8().clamp(1, 6),
      dir: _readTextDir(r),
      plain: r.readString(),
      runs: _readRuns(r),
    ),
    1 => ParagraphDisplayBlock(
      id: id,
      dir: _readTextDir(r),
      plain: r.readString(),
      runs: _readRuns(r),
    ),
    2 => CodeDisplayBlock(
      id: id,
      language: r.readString(),
      code: r.readString(),
      lineCount: r.readU32(),
      isOpen: r.readBool(),
      isSvg: r.readBool(),
      codeStartUtf16: r.readU32(),
      codeEndUtf16: r.readU32(),
    ),
    3 => DiffDisplayBlock(id: id, frame: _readDiffBody(r)),
    4 => MermaidDisplayBlock(id: id, source: r.readString()),
    5 => SvgDisplayBlock(id: id, source: r.readString()),
    6 => LatexDisplayBlock(id: id, expression: r.readString()),
    7 => BlockQuoteDisplayBlock(
      id: id,
      callout: _readCallout(r),
      blocks: _readBlocks(r),
    ),
    8 => DetailsDisplayBlock(
      id: id,
      summary: r.readString(),
      blocks: _readBlocks(r),
    ),
    9 => _readListBlock(id, r),
    10 => _readTableBlock(id, r),
    11 => DividerDisplayBlock(id: id),
    12 => null,
    _ => throw const FormatException('display_block_kind_tag'),
  };
}

List<DisplayBlock> _readBlocks(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <DisplayBlock>[];
  final out = <DisplayBlock>[];
  for (var i = 0; i < n; i++) {
    final block = _readBlock(r);
    if (block != null) out.add(block);
  }
  return out;
}

/// Decodes a compact binary [DisplayFrame] emitted by Rust FFI.
DisplayFrame decodeDisplayFrameBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kBinWireVersion);
  r.readU32(); // schema_version
  final frameSeq = r.readU64();
  final contentDir = _readTextDir(r);
  final blocks = _readBlocks(r);
  r.finish();
  return DisplayFrame(
    frameSeq: frameSeq,
    contentDir: contentDir,
    blocks: blocks,
  );
}

/// Decodes a compact binary [DiffDisplayFrame] emitted by Rust FFI.
DiffDisplayFrame decodeDiffDisplayFrameBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kBinWireVersion);
  final frame = _readDiffBody(r);
  r.finish();
  return frame;
}

/// Decodes a compact binary [DisplayFrameDelta] emitted by Rust FFI.
DisplayFrameDelta decodeDisplayFrameDeltaBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kBinWireVersion);
  r.readU32(); // schema_version
  final frameSeq = r.readU64();
  final contentDir = _readTextDir(r);
  final committedCount = r.readU32();
  final committedUtf16Offset = r.readU32();
  final tailSliceLen = r.readU32();
  final opCount = r.readLen();
  final ops = <DisplayFrameOp>[];
  for (var i = 0; i < opCount; i++) {
    switch (r.readU8()) {
      case 0:
        final b = _readBlock(r);
        if (b != null) ops.add(AppendDisplayOp(b));
      case 1:
        final id = r.readString();
        final b = _readBlock(r);
        if (b != null) ops.add(PatchDisplayOp(id, b));
      case 2:
        ops.add(ReplaceDisplayOp(_readBlocks(r)));
      case 3:
        ops.add(TruncateDisplayOp(r.readU32()));
      case 4:
        break;
      default:
        throw const FormatException('display_delta_op_tag');
    }
  }
  r.finish();
  return DisplayFrameDelta(
    frameSeq: frameSeq,
    contentDir: contentDir,
    ops: ops,
    committedCount: committedCount,
    committedUtf16Offset: committedUtf16Offset,
    tailSliceLen: tailSliceLen,
  );
}

/// Projects Markdown into a typed [DisplayFrame] via Rust FFI binary wire, or
/// falls back to a single plain paragraph only when running without the native library.
DisplayFrame projectDisplayFrame(String markdown, {bool isStreaming = false}) {
  if (markdown.isEmpty) return DisplayFrame.empty;
  final rawBytes = projectDisplayFrameBinOrNull(
    markdown,
    isStreaming: isStreaming,
  );
  if (rawBytes != null && rawBytes.isNotEmpty) {
    try {
      return decodeDisplayFrameBin(rawBytes);
    } on FormatException {
      // Fall through to safe single-paragraph fallback below.
    }
  }
  return DisplayFrame(
    frameSeq: 1,
    blocks: <DisplayBlock>[
      ParagraphDisplayBlock(
        id: 'b:0',
        runs: <DisplayRun>[
          DisplayRun(kind: DisplayRunKind.text, text: markdown),
        ],
        plain: markdown,
      ),
    ],
  );
}

/// Projects unified diff text into a [DiffDisplayFrame] via Rust FFI binary wire.
DiffDisplayFrame? projectDiffFrameOrNull(String diffText) {
  final rawBytes = projectDiffFrameBinOrNull(diffText);
  if (rawBytes == null || rawBytes.isEmpty) return null;
  try {
    return decodeDiffDisplayFrameBin(rawBytes);
  } on FormatException {
    return null;
  }
}
