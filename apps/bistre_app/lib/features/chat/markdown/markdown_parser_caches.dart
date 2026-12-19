import 'dart:ui' show TextAlign;

import 'markdown_block_parser.dart' show MdBlock;
import 'markdown_line_scanner.dart';
import 'markdown_table_parser.dart'
    show
        computeTableDelimiterAlignments,
        fastSplitTablePipeRow,
        hasTableSpecialChars;

export 'markdown_line_scanner.dart';

/// High-level structural kind tracked by the incremental Markdown block parser.
enum MdSpanKind {
  heading,
  hr,
  fencedCode,
  indentedCode,
  mathBlock,
  htmlBlock,
  blockquote,
  list,
  table,
  paragraph,
}

/// Immutable block content deduplicated by `(kind, raw, meta)` across streaming updates.
final class MdBlockContent {
  const MdBlockContent({
    required this.kind,
    required this.raw,
    required this.meta,
    required this.block,
    required this.inlineFlags,
    required this.closed,
  });

  final MdSpanKind kind;
  final String raw;
  final Object? meta;
  final MdBlock? block;
  final MdInlineFlags inlineFlags;
  final bool closed;
}

/// Offset-anchored Markdown block span referencing reusable [MdBlockContent].
final class MdSpanBlock {
  const MdSpanBlock({
    required this.start,
    required this.end,
    required this.content,
  });

  final int start;
  final int end;
  final MdBlockContent content;
}

/// Bounded per-session memoization tables for incremental Markdown parsing (evicted on cap/reset).
final class MdParserCaches {
  static const int maxContentEntries = 512;
  static const int maxBlockEntries = 512;
  static const int maxInlineFlagEntries = 512;
  static const int maxTableRowEntries = 256;
  static const int maxTableDelimiterEntries = 128;
  static const int maxChildBlockEntries = 128;

  final Map<(MdSpanKind, String, Object?), MdBlockContent> _content =
      <(MdSpanKind, String, Object?), MdBlockContent>{};
  final Map<(int, int, MdBlockContent), MdSpanBlock> _blocks =
      <(int, int, MdBlockContent), MdSpanBlock>{};
  final Map<String, MdInlineFlags> _inlineFlags = <String, MdInlineFlags>{};
  final Map<String, List<String>> _tableRows = <String, List<String>>{};
  final Map<String, List<TextAlign>?> _tableDelimiters =
      <String, List<TextAlign>?>{};
  final Map<(String, int), List<MdSpanBlock>> _childBlocks =
      <(String, int), List<MdSpanBlock>>{};

  int get totalEntries =>
      _content.length +
      _blocks.length +
      _inlineFlags.length +
      _tableRows.length +
      _tableDelimiters.length +
      _childBlocks.length;

  MdBlockContent internContent(
    MdSpanKind kind,
    String raw,
    Object? meta,
    MdBlockContent Function() build,
  ) {
    final key = (kind, raw, meta);
    final hit = _lruGet(_content, key);
    if (hit != null) return hit;
    final built = build();
    _lruPut(_content, key, built, maxContentEntries);
    return built;
  }

  MdSpanBlock internSpanBlock(int start, int end, MdBlockContent content) {
    final key = (start, end, content);
    final hit = _lruGet(_blocks, key);
    if (hit != null) return hit;
    final built = MdSpanBlock(start: start, end: end, content: content);
    _lruPut(_blocks, key, built, maxBlockEntries);
    return built;
  }

  MdInlineFlags inlineFlagsFor(String raw) {
    final hit = _lruGet(_inlineFlags, raw);
    if (hit != null) return hit;
    final computed = scanInlineFlags(raw);
    _lruPut(_inlineFlags, raw, computed, maxInlineFlagEntries);
    return computed;
  }

  List<String> splitTableRow(
    String line,
    List<String> Function(String) slowSplit,
  ) {
    final hit = _lruGet(_tableRows, line);
    if (hit != null) return hit;
    final parsed = hasTableSpecialChars(line)
        ? slowSplit(line)
        : fastSplitTablePipeRow(line);
    _lruPut(_tableRows, line, parsed, maxTableRowEntries);
    return parsed;
  }

  List<TextAlign>? parseTableDelimiter(
    String line,
    List<String> Function(String) slowSplit,
  ) {
    if (_tableDelimiters.containsKey(line)) {
      final hit = _tableDelimiters.remove(line);
      _tableDelimiters[line] = hit;
      return hit;
    }
    final parsed = computeTableDelimiterAlignments(line, slowSplit);
    _lruPut(_tableDelimiters, line, parsed, maxTableDelimiterEntries);
    return parsed;
  }

  List<MdSpanBlock>? getChildBlocks(String inner, int depth) =>
      _lruGet(_childBlocks, (inner, depth));

  void putChildBlocks(String inner, int depth, List<MdSpanBlock> blocks) =>
      _lruPut(_childBlocks, (inner, depth), blocks, maxChildBlockEntries);

  void clear() {
    _content.clear();
    _blocks.clear();
    _inlineFlags.clear();
    _tableRows.clear();
    _tableDelimiters.clear();
    _childBlocks.clear();
  }
}

V? _lruGet<K, V>(Map<K, V> map, K key) {
  final v = map.remove(key);
  if (v != null) map[key] = v;
  return v;
}

void _lruPut<K, V>(Map<K, V> map, K key, V value, int maxEntries) {
  map.remove(key);
  while (map.length >= maxEntries) {
    map.remove(map.keys.first);
  }
  map[key] = value;
}
