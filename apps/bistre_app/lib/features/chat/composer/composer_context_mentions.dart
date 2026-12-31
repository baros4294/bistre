import '../../../bridge/bistre_engine.dart';

final RegExp _kMentionTokenRe = RegExp(
  r'(?:^|\s)@(file|diff|memory|thread|mcp)(?::(?:"((?:\\.|[^"\\])*)"|([^\s",;:!?()\[\]{}]+)))?(?=$|\s|[,;:!?()\[\]{}.])',
  caseSensitive: false,
);

final RegExp _kNeedsQuotedFileMentionRe = RegExp(r'[\s",;:!?()\[\]{}]|\.$');
final RegExp _kQuotedEscapeRe = RegExp(r'\\(.)');

String _escapeQuotedMentionTarget(String value) =>
    value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');

String _unescapeQuotedMentionTarget(String value) =>
    value.replaceAllMapped(_kQuotedEscapeRe, (m) => m.group(1)!);

/// Encodes a workspace [path] as a `@file` mention token paired with the caret
/// offset after insertion. Paths containing spaces, quotes, brackets, braces,
/// parentheses, delimiters, or a trailing dot use `@file:"..."` quoting.
/// Directory insertions keep the caret at or inside the trailing slash.
({String token, int cursorOffset}) encodeComposerFileMention(
  String path, {
  bool isDirectory = false,
}) {
  final normalized = isDirectory && !path.endsWith('/') ? '$path/' : path;
  final quoted = _kNeedsQuotedFileMentionRe.hasMatch(normalized);
  if (quoted) {
    final escaped = _escapeQuotedMentionTarget(normalized);
    if (isDirectory) {
      final token = '@file:"$escaped"';
      return (token: token, cursorOffset: token.length - 1);
    }
    final token = '@file:"$escaped" ';
    return (token: token, cursorOffset: token.length);
  }
  final token = isDirectory ? '@file:$normalized' : '@file:$normalized ';
  return (token: token, cursorOffset: token.length);
}

/// Formats a workspace [path] as a `@file` mention token using the shared codec.
String formatComposerFileMentionToken(
  String path, {
  bool isDirectory = false,
}) => encodeComposerFileMention(path, isDirectory: isDirectory).token;

/// Extracts deduplicated `@file`, `@diff`, `@memory`, `@thread`, and `@mcp`
/// mention requests from outgoing composer [text] in order of appearance.
List<EngineContextMentionRequest> parseComposerContextMentions(String text) {
  final out = <EngineContextMentionRequest>[];
  final seen = <EngineContextMentionRequest>{};
  for (final match in _kMentionTokenRe.allMatches(text)) {
    final kind = (match.group(1) ?? '').toLowerCase();
    final quotedTarget = match.group(2);
    final rawTarget = quotedTarget != null
        ? _unescapeQuotedMentionTarget(quotedTarget)
        : (match.group(3) ?? '').trim().replaceFirst(RegExp(r'\.+$'), '');
    final target = quotedTarget != null && rawTarget.trim().isEmpty
        ? ''
        : rawTarget;
    // `@file`, `@thread`, and `@mcp` require a target after `:` to resolve.
    if ((kind == 'file' || kind == 'thread' || kind == 'mcp') &&
        target.isEmpty) {
      continue;
    }
    final req = EngineContextMentionRequest(kind: kind, target: target);
    if (seen.add(req)) out.add(req);
  }
  return List<EngineContextMentionRequest>.unmodifiable(out);
}

/// Separates resolved `@` context items into attachable payloads and failed/empty items.
({
  List<EngineResolvedContextItem> attached,
  List<EngineResolvedContextItem> failed,
})
partitionResolvedContextItems(List<EngineResolvedContextItem> items) {
  final attached = <EngineResolvedContextItem>[];
  final failed = <EngineResolvedContextItem>[];
  for (final item in items) {
    if (item.ok && item.content.trim().isNotEmpty) {
      attached.add(item);
    } else {
      failed.add(item);
    }
  }
  return (
    attached: List<EngineResolvedContextItem>.unmodifiable(attached),
    failed: List<EngineResolvedContextItem>.unmodifiable(failed),
  );
}

/// Formats a concise inline warning listing every unresolved or empty `@` mention and reason.
String formatFailedContextMentionsNotice(
  List<EngineResolvedContextItem> failed,
) {
  final parts = <String>[];
  for (final item in failed) {
    final label = _mentionLabel(item);
    final rawReason = (item.errorDetail ?? '').trim();
    final reason = rawReason.isEmpty
        ? (item.ok ? 'empty content' : 'unresolved')
        : rawReason.replaceAll('_', ' ');
    parts.add('$label ($reason)');
  }
  return parts.join(', ');
}

String _mentionLabel(EngineResolvedContextItem item) {
  final target = item.target.trim();
  if (target.isNotEmpty) return '@${item.kind}:$target';
  final label = item.label.trim();
  return label.isNotEmpty ? label : '@${item.kind}';
}
