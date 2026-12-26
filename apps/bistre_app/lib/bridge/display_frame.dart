import 'dart:convert' show jsonDecode;
import 'dart:ui' show TextAlign, TextDirection;

import 'api.dart'
    show projectDiffFrameJsonOrNull, projectDisplayFrameJsonOrNull;

typedef _J = Map<String, Object?>;

const int kRunStyleBold = 1 << 0;
const int kRunStyleItalic = 1 << 1;
const int kRunStyleStrike = 1 << 2;

TextDirection? decodeTextDir(Object? raw) => switch (raw) {
  'rtl' => TextDirection.rtl,
  'ltr' => TextDirection.ltr,
  _ => null,
};

TextAlign decodeTableAlignment(Object? raw) => switch (raw) {
  'center' => TextAlign.center,
  'right' => TextAlign.end,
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

  final String kind, text;
  final int style;
  final String? url, title;

  bool get isBold => (style & kRunStyleBold) != 0;
  bool get isItalic => (style & kRunStyleItalic) != 0;
  bool get isStrike => (style & kRunStyleStrike) != 0;

  factory DisplayRun.fromJson(_J j) => DisplayRun(
    kind: j['kind'] as String? ?? 'text',
    text: j['text'] as String? ?? '',
    style: (j['style'] as num?)?.toInt() ?? 0,
    url: j['url'] as String?,
    title: j['title'] as String?,
  );
}

final class DisplayTableCell {
  const DisplayTableCell({required this.runs, required this.plain, this.dir});

  final List<DisplayRun> runs;
  final String plain;
  final TextDirection? dir;

  factory DisplayTableCell.fromJson(_J j) => DisplayTableCell(
    runs: _decodeRuns(j['runs']),
    plain: j['plain'] as String? ?? '',
    dir: decodeTextDir(j['dir']),
  );
}

final class DisplayListItem {
  const DisplayListItem({this.checked, required this.blocks});

  final bool? checked;
  final List<DisplayBlock> blocks;

  factory DisplayListItem.fromJson(_J j) => DisplayListItem(
    checked: j['checked'] as bool?,
    blocks: decodeDisplayBlocks(j['blocks']),
  );
}

final class ProjectedDiffLine {
  const ProjectedDiffLine({required this.kind, required this.text});

  final String kind, text;

  factory ProjectedDiffLine.fromJson(_J j) => ProjectedDiffLine(
    kind: j['kind'] as String? ?? 'context',
    text: j['text'] as String? ?? '',
  );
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
  final String leftKind, rightKind;
  final bool isHeader;

  factory ProjectedSplitDiffRow.fromJson(_J j) => ProjectedSplitDiffRow(
    left: j['left'] as String?,
    right: j['right'] as String?,
    leftKind: j['left_kind'] as String? ?? 'context',
    rightKind: j['right_kind'] as String? ?? 'context',
    isHeader: j['is_header'] as bool? ?? false,
  );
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

  factory DiffDisplayFrame.fromJson(_J j) => DiffDisplayFrame(
    added: (j['added'] as num?)?.toInt() ?? 0,
    removed: (j['removed'] as num?)?.toInt() ?? 0,
    lineRange: j['line_range'] as String?,
    lines: <ProjectedDiffLine>[
      for (final item in j['lines'] as List<Object?>? ?? const <Object?>[])
        if (item is Map<String, Object?>) ProjectedDiffLine.fromJson(item),
    ],
    splitRows: <ProjectedSplitDiffRow>[
      for (final item in j['split_rows'] as List<Object?>? ?? const <Object?>[])
        if (item is Map<String, Object?>) ProjectedSplitDiffRow.fromJson(item),
    ],
  );
}

/// Typed display block projected by Rust (`bistre_protocol::DisplayBlock`).
sealed class DisplayBlock {
  const DisplayBlock({required this.id});

  final String id;

  static DisplayBlock? fromJson(_J j) {
    final id = j['id'] as String? ?? '';
    return switch (j['kind'] as String? ?? '') {
      'heading' => HeadingDisplayBlock(
        id: id,
        level: ((j['level'] as num?)?.toInt() ?? 1).clamp(1, 6),
        dir: decodeTextDir(j['dir']),
        runs: _decodeRuns(j['runs']),
        plain: j['plain'] as String? ?? '',
      ),
      'paragraph' => ParagraphDisplayBlock(
        id: id,
        dir: decodeTextDir(j['dir']),
        runs: _decodeRuns(j['runs']),
        plain: j['plain'] as String? ?? '',
      ),
      'code_block' => CodeDisplayBlock(
        id: id,
        language: j['language'] as String? ?? '',
        code: j['code'] as String? ?? '',
        lineCount: (j['line_count'] as num?)?.toInt() ?? 1,
        isOpen: j['is_open'] as bool? ?? false,
        isSvg: j['is_svg'] as bool? ?? false,
        codeStartUtf16: (j['code_start_utf16'] as num?)?.toInt() ?? 0,
        codeEndUtf16: (j['code_end_utf16'] as num?)?.toInt() ?? 0,
      ),
      'diff_block' => DiffDisplayBlock(
        id: id,
        frame: j['frame'] is Map<String, Object?>
            ? DiffDisplayFrame.fromJson(j['frame']! as _J)
            : DiffDisplayFrame.empty,
      ),
      'mermaid' => MermaidDisplayBlock(
        id: id,
        source: j['source'] as String? ?? '',
      ),
      'svg' => SvgDisplayBlock(id: id, source: j['source'] as String? ?? ''),
      'latex' => LatexDisplayBlock(
        id: id,
        expression: j['expression'] as String? ?? '',
      ),
      'block_quote' => BlockQuoteDisplayBlock(
        id: id,
        callout: j['callout'] as String?,
        blocks: decodeDisplayBlocks(j['blocks']),
      ),
      'details' => DetailsDisplayBlock(
        id: id,
        summary: j['summary'] as String? ?? 'Details',
        blocks: decodeDisplayBlocks(j['blocks']),
      ),
      'list' => ListDisplayBlock(
        id: id,
        ordered: j['ordered'] as bool? ?? false,
        start: (j['start'] as num?)?.toInt() ?? 1,
        items: <DisplayListItem>[
          for (final item in j['items'] as List<Object?>? ?? const <Object?>[])
            if (item is Map<String, Object?>) DisplayListItem.fromJson(item),
        ],
      ),
      'table' => TableDisplayBlock(
        id: id,
        alignments: <TextAlign>[
          for (final a
              in j['alignments'] as List<Object?>? ?? const <Object?>[])
            decodeTableAlignment(a),
        ],
        header: <DisplayTableCell>[
          for (final c in j['header'] as List<Object?>? ?? const <Object?>[])
            if (c is Map<String, Object?>) DisplayTableCell.fromJson(c),
        ],
        rows: <List<DisplayTableCell>>[
          for (final row in j['rows'] as List<Object?>? ?? const <Object?>[])
            if (row is List<Object?>)
              <DisplayTableCell>[
                for (final c in row)
                  if (c is Map<String, Object?>) DisplayTableCell.fromJson(c),
              ],
        ],
        csv: j['csv'] as String? ?? '',
        markdown: j['markdown'] as String? ?? '',
      ),
      'divider' => DividerDisplayBlock(id: id),
      _ => null,
    };
  }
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

  final String? callout;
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

  factory DisplayFrame.fromJson(_J j) => DisplayFrame(
    frameSeq: (j['frame_seq'] as num?)?.toInt() ?? 0,
    contentDir: decodeTextDir(j['content_dir']),
    blocks: decodeDisplayBlocks(j['blocks']),
  );
}

sealed class DisplayFrameOp {
  const DisplayFrameOp();

  static DisplayFrameOp? fromJson(_J j) {
    switch (j['op'] as String? ?? '') {
      case 'append':
        final raw = j['block'];
        if (raw is Map<String, Object?>) {
          final b = DisplayBlock.fromJson(raw);
          if (b != null) return AppendDisplayOp(b);
        }
      case 'patch':
        final raw = j['block'];
        final id = j['id'] as String? ?? '';
        if (raw is Map<String, Object?>) {
          final b = DisplayBlock.fromJson(raw);
          if (b != null) return PatchDisplayOp(id, b);
        }
      case 'replace':
        return ReplaceDisplayOp(decodeDisplayBlocks(j['blocks']));
      case 'truncate':
        return TruncateDisplayOp((j['keep_count'] as num?)?.toInt() ?? 0);
    }
    return null;
  }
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

  factory DisplayFrameDelta.fromJson(_J j) => DisplayFrameDelta(
    frameSeq: (j['frame_seq'] as num?)?.toInt() ?? 0,
    contentDir: decodeTextDir(j['content_dir']),
    ops: <DisplayFrameOp>[
      for (final raw in j['ops'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<String, Object?>)
          if (DisplayFrameOp.fromJson(raw) case final op?) op,
    ],
    committedCount: (j['committed_count'] as num?)?.toInt() ?? 0,
    committedUtf16Offset: (j['committed_utf16_offset'] as num?)?.toInt() ?? 0,
    tailSliceLen: (j['tail_slice_len'] as num?)?.toInt() ?? 0,
  );
}

List<DisplayRun> _decodeRuns(Object? raw) => <DisplayRun>[
  for (final item in raw as List<Object?>? ?? const <Object?>[])
    if (item is Map<String, Object?>) DisplayRun.fromJson(item),
];

List<DisplayBlock> decodeDisplayBlocks(Object? raw) => <DisplayBlock>[
  for (final item in raw as List<Object?>? ?? const <Object?>[])
    if (item is Map<String, Object?>)
      if (DisplayBlock.fromJson(item) case final block?) block,
];

/// Projects Markdown into a typed [DisplayFrame] via Rust FFI, or falls back to
/// a single plain paragraph only when running without the native library.
DisplayFrame projectDisplayFrame(String markdown, {bool isStreaming = false}) {
  if (markdown.isEmpty) return DisplayFrame.empty;
  final rawJson = projectDisplayFrameJsonOrNull(
    markdown,
    isStreaming: isStreaming,
  );
  if (rawJson != null) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is Map<String, Object?>) {
        return DisplayFrame.fromJson(decoded);
      }
    } on FormatException {
      // Fall through to safe single-paragraph fallback below.
    }
  }
  return DisplayFrame(
    frameSeq: 1,
    blocks: <DisplayBlock>[
      ParagraphDisplayBlock(
        id: 'b:0',
        runs: <DisplayRun>[DisplayRun(kind: 'text', text: markdown)],
        plain: markdown,
      ),
    ],
  );
}

/// Projects unified diff text into a [DiffDisplayFrame] via Rust FFI.
DiffDisplayFrame? projectDiffFrameOrNull(String diffText) {
  final rawJson = projectDiffFrameJsonOrNull(diffText);
  if (rawJson == null) return null;
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is Map<String, Object?>) {
      return DiffDisplayFrame.fromJson(decoded);
    }
  } on FormatException {
    return null;
  }
  return null;
}
