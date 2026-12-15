import 'package:flutter/widgets.dart';

import '../markdown/markdown_block_parser.dart';
import '../markdown/markdown_inline_parser.dart';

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

/// A message as plain text with its line breaks, for Copy as plain text: heading, quote,
/// emphasis, and code marks and link targets are dropped; code block lines and list
/// markers are kept as written.
String markdownToPlainText(String markdown) {
  final out = <String>[];
  var fenceChar = '';
  var fenceLen = 0;
  final normalized = markdown.contains('\r')
      ? markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n')
      : markdown;

  for (final raw in normalized.split('\n')) {
    if (fenceChar.isNotEmpty) {
      if (isClosingFenceLine(raw, fenceChar, fenceLen)) {
        fenceChar = '';
        fenceLen = 0;
        continue;
      }
      out.add(raw);
      continue;
    }
    final t = raw.trimLeft();
    if (raw.length - t.length <= 3) {
      final fm = RegExp(r'^(`{3,}|~{3,})(.*)$').firstMatch(t);
      if (fm != null) {
        final marker = fm.group(1)!;
        final info = fm.group(2)!;
        if (!(marker.startsWith('`') && info.contains('`'))) {
          fenceChar = marker[0];
          fenceLen = marker.length;
          continue;
        }
      }
    }
    final stripped = raw
        .replaceFirst(RegExp(r'^\s*#{1,6}\s+'), '')
        .replaceFirst(RegExp(r'^\s*(>\s?)+'), '');
    final inlines = parseMarkdownInlines(stripped, renderMath: false);
    out.add(_flattenInlines(inlines));
  }
  return out.join('\n').trim();
}

String _flattenInlines(List<MdInline> inlines) {
  final buf = StringBuffer();
  for (final node in inlines) {
    switch (node) {
      case MdText(:final text):
        buf.write(text);
      case MdLineBreak():
        buf.write('\n');
      case MdCodeSpan(:final code):
        buf.write(code);
      case MdEmphasis(:final children):
      case MdStrong(:final children):
      case MdStrikethrough(:final children):
      case MdLink(:final children):
        buf.write(_flattenInlines(children));
      case MdImage(:final alt):
        buf.write(alt);
      case MdInlineMath(:final raw):
        buf.write(raw);
      case MdSubscript(:final text):
      case MdSuperscript(:final text):
        buf.write(text);
    }
  }
  return buf.toString();
}

/// One line of a message as plain words, for previews (the conversation tree): the marks
/// [markdownToPlainText] drops plus list bullets, with runs of space folded to one, so an
/// identifier keeps its underscores. Bounded: at most [maxChars] characters, then "…".
String plainPreview(String markdown, {int maxChars = 108}) {
  final source = markdown.length > 4096
      ? markdown.substring(0, 4096)
      : markdown;
  final single = markdownToPlainText(source)
      .split('\n')
      .map((l) => l.trim().replaceFirst(RegExp(r'^([-*+]|\d+[.)])\s+'), ''))
      .where((l) => l.isNotEmpty)
      .join(' ')
      .replaceAll(RegExp(r'\s+'), ' ');
  return clipText(single, maxChars);
}
