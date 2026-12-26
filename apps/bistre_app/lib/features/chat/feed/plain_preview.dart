import 'dart:collection' show LinkedHashMap;

import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show projectMarkdownPlainTextOrNull;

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

/// Flattens Markdown to plain text via Rust (`bistre_protocol::project_markdown_plain_text`),
/// with a lightweight regex fallback only when running without the native library.
String markdownToPlainText(String markdown) {
  if (markdown.trim().isEmpty) return '';
  final projected = projectMarkdownPlainTextOrNull(markdown);
  if (projected != null) return projected;
  return _fallbackStrip(markdown);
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
