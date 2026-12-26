import 'dart:collection' show LinkedHashMap;
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show parseMarkdownAstJsonOrNull;

/// [text] cut to at most [max] characters, then "…". A character is what a reader sees
/// (an emoji, an accented letter), so a cut never splits one.
String clipText(String text, int max) {
  final chars = text.characters;
  return chars.length <= max ? text : '${chars.take(max)}…';
}

/// [n] moved one unit on when `text.substring(0, n)` would end in half of a surrogate pair
/// (most emoji), so a cut by length never shows a broken character.
int wholeUnits(String text, int n) {
  if (n <= 0 || n >= text.length) return n;
  final unit = text.codeUnitAt(n - 1);
  return unit >= 0xD800 && unit <= 0xDBFF ? n + 1 : n;
}

/// Flattens Markdown to plain text using the Rust `pulldown-cmark` AST when available,
/// with a lightweight regex fallback when running without the native library.
String markdownToPlainText(String markdown) {
  if (markdown.trim().isEmpty) return '';
  final jsonStr = parseMarkdownAstJsonOrNull(markdown);
  if (jsonStr != null) {
    try {
      final decoded = jsonDecode(jsonStr);
      if (decoded is Map<String, Object?> &&
          decoded['blocks'] is List<Object?>) {
        final buf = StringBuffer();
        _flattenBlocks(decoded['blocks']! as List<Object?>, buf);
        return buf.toString().trim();
      }
    } on FormatException {
      // Fall through to lightweight text stripping below.
    }
  }
  return _fallbackStrip(markdown);
}

void _flattenBlocks(List<Object?> blocks, StringBuffer out) {
  for (final raw in blocks) {
    if (raw is! Map<String, Object?>) continue;
    final kind = raw['kind'] as String? ?? '';
    switch (kind) {
      case 'heading' || 'paragraph':
        _flattenInlines(raw['inlines'] as List<Object?>? ?? const [], out);
        out.writeln();
      case 'code_block':
        final rawCode = raw['code'] as String? ?? '';
        final code = rawCode.endsWith('\n')
            ? rawCode.substring(0, rawCode.length - 1)
            : rawCode;
        out.writeln(code);
      case 'mermaid_block' || 'svg_block':
        out.writeln(raw['source'] as String? ?? '');
      case 'latex_block':
        out.writeln(raw['expression'] as String? ?? '');
      case 'block_quote':
        _flattenBlocks(raw['blocks'] as List<Object?>? ?? const [], out);
      case 'list':
        final ordered = raw['ordered'] == true;
        final start = (raw['start'] as num?)?.toInt() ?? 1;
        final items = raw['items'] as List<Object?>? ?? const [];
        for (var i = 0; i < items.length; i++) {
          final item = items[i];
          if (item is Map<String, Object?>) {
            final itemBuf = StringBuffer();
            _flattenBlocks(
              item['blocks'] as List<Object?>? ?? const [],
              itemBuf,
            );
            final text = itemBuf.toString().trim();
            if (text.isNotEmpty) {
              out.writeln(ordered ? '${start + i}. $text' : '- $text');
            }
          }
        }
      case 'table':
        final header = raw['header'] as List<Object?>? ?? const [];
        if (header.isNotEmpty) {
          _flattenTableCells(header, out);
          out.writeln();
        }
        final rows = raw['rows'] as List<Object?>? ?? const [];
        for (final row in rows) {
          if (row is Map<String, Object?>) {
            _flattenTableCells(row['cells'] as List<Object?>? ?? const [], out);
            out.writeln();
          }
        }
    }
  }
}

void _flattenTableCells(List<Object?> cells, StringBuffer out) {
  for (var i = 0; i < cells.length; i++) {
    if (i > 0) out.write(' ');
    if (cells[i] is List<Object?>) {
      _flattenInlines(cells[i]! as List<Object?>, out);
    }
  }
}

void _flattenInlines(List<Object?> inlines, StringBuffer out) {
  for (final raw in inlines) {
    if (raw is! Map<String, Object?>) continue;
    switch (raw['kind'] as String? ?? '') {
      case 'text':
        out.write(raw['text'] as String? ?? '');
      case 'code':
        out.write(raw['code'] as String? ?? '');
      case 'latex':
        out.write(raw['expression'] as String? ?? '');
      case 'emphasis' || 'strong' || 'strikethrough' || 'link':
        _flattenInlines(raw['children'] as List<Object?>? ?? const [], out);
      case 'image':
        out.write(raw['alt'] as String? ?? '');
      case 'soft_break':
        out.write(' ');
      case 'hard_break':
        out.writeln();
    }
  }
}

String _fallbackStrip(String markdown) => markdown
    .replaceAll('\r\n', '\n')
    .replaceAll(RegExp(r'^```[^\n]*\n?|```$', multiLine: true), '')
    .replaceAll(RegExp(r'^\s*#{1,6}\s+', multiLine: true), '')
    .replaceAll(RegExp(r'^\s*(>\s?)+', multiLine: true), '')
    .replaceAll(RegExp(r'\[([^\]]+)\]\([^)]+\)'), r'$1')
    .replaceAll(RegExp(r'[*_`~]'), '')
    .trim();

/// Maximum cached entries held by [plainPreview].
const int kPlainPreviewCacheCapacity = 256;

final LinkedHashMap<(String, int), String> _plainPreviewCache =
    LinkedHashMap<(String, int), String>();
int _plainPreviewComputeCount = 0;

@visibleForTesting
int get debugPlainPreviewCacheLength => _plainPreviewCache.length;

@visibleForTesting
int get debugPlainPreviewComputeCount => _plainPreviewComputeCount;

@visibleForTesting
void resetPlainPreviewCacheForTest() {
  _plainPreviewCache.clear();
  _plainPreviewComputeCount = 0;
}

/// One line of a message as plain words, for previews (the conversation tree).
String plainPreview(String markdown, {int maxChars = 108}) {
  final source = markdown.length > 4096
      ? markdown.substring(0, 4096)
      : markdown;
  final key = (source, maxChars);
  final cached = _plainPreviewCache.remove(key);
  if (cached != null) {
    _plainPreviewCache[key] = cached;
    return cached;
  }
  _plainPreviewComputeCount++;
  final single = markdownToPlainText(source)
      .split('\n')
      .map((l) => l.trim().replaceFirst(RegExp(r'^([-*+]|\d+[.)])\s+'), ''))
      .where((l) => l.isNotEmpty)
      .join(' ')
      .replaceAll(RegExp(r'\s+'), ' ');
  final preview = clipText(single, maxChars);
  if (_plainPreviewCache.length >= kPlainPreviewCacheCapacity) {
    _plainPreviewCache.remove(_plainPreviewCache.keys.first);
  }
  _plainPreviewCache[key] = preview;
  return preview;
}
