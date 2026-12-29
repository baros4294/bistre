import 'dart:typed_data' show Uint8List;
import 'dart:ui' show TextAlign, TextDirection;

import 'api.dart' show projectDiffFrameBinOrNull, projectDisplayFrameBinOrNull;
import 'bin_reader.dart';
import 'display_frame.dart';

const int _kBinWireVersion = 1;

TextDirection? _readTextDir(BinReader r) => switch (r.readU8()) {
  1 => TextDirection.ltr,
  2 => TextDirection.rtl,
  _ => null,
};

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

List<T> _readList<T>(BinReader r, T Function() readItem) {
  final n = r.readLen();
  if (n == 0) return List<T>.empty();
  return List<T>.generate(n, (_) => readItem(), growable: false);
}

List<DisplayRun> _readRuns(BinReader r) => _readList(
  r,
  () => DisplayRun(
    kind: _readRunKind(r),
    style: r.readU8(),
    text: r.readString(),
    url: r.readOptString(),
    title: r.readOptString(),
  ),
);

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
  final lines = _readList(
    r,
    () => ProjectedDiffLine(kind: _readDiffKind(r), text: r.readString()),
  );
  final splitRows = _readList(
    r,
    () => ProjectedSplitDiffRow(
      left: r.readOptString(),
      right: r.readOptString(),
      leftKind: _readDiffKind(r),
      rightKind: _readDiffKind(r),
      isHeader: r.readBool(),
    ),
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
  final items = _readList(r, () {
    final checked = switch (r.readU8()) {
      0 => null,
      1 => false,
      2 => true,
      _ => throw const FormatException('display_list_checked_tag'),
    };
    return DisplayListItem(checked: checked, blocks: _readBlocks(r));
  });
  return ListDisplayBlock(id: id, ordered: ordered, start: start, items: items);
}

TableDisplayBlock _readTableBlock(String id, BinReader r) => TableDisplayBlock(
  id: id,
  alignments: _readList(r, () => _readAlign(r)),
  header: _readList(r, () => _readTableCell(r)),
  rows: _readList(r, () => _readList(r, () => _readTableCell(r))),
  csv: r.readString(),
  markdown: r.readString(),
);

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
  return <DisplayBlock>[for (var i = 0; i < n; i++) ?_readBlock(r)];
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
        if (_readBlock(r) case final b?) ops.add(AppendDisplayOp(b));
      case 1:
        final id = r.readString();
        if (_readBlock(r) case final b?) ops.add(PatchDisplayOp(id, b));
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
