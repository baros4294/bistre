import '../../../bridge/bistre_engine.dart';

final RegExp _kMentionTokenRe = RegExp(
  r'(?:^|\s)@(file|diff|memory|thread|mcp)(?::([^\s,;:!?()\[\]{}]+))?(?=$|\s|[,;:!?()\[\]{}])',
  caseSensitive: false,
);

/// Extracts deduplicated `@file`, `@diff`, `@memory`, `@thread`, and `@mcp`
/// mention requests from outgoing composer [text] in order of appearance.
List<EngineContextMentionRequest> parseComposerContextMentions(String text) {
  final out = <EngineContextMentionRequest>[];
  final seen = <EngineContextMentionRequest>{};
  for (final match in _kMentionTokenRe.allMatches(text)) {
    final kind = (match.group(1) ?? '').toLowerCase();
    final target = (match.group(2) ?? '').trim().replaceFirst(
      RegExp(r'\.+$'),
      '',
    );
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

/// Formats successfully resolved `@` context items into structured context
/// blocks prepended to the outgoing turn prompt.
String formatResolvedContextBlocks(List<EngineResolvedContextItem> items) {
  final blocks = <String>[];
  for (final item in items) {
    final content = item.content.trim();
    if (!item.ok || content.isEmpty) continue;
    final label = item.label.trim().isEmpty ? item.target : item.label.trim();
    final targetAttr = item.target.trim().isEmpty
        ? ''
        : ' target="${_escapeAttr(item.target.trim())}"';
    final labelAttr = label.isEmpty ? '' : ' label="${_escapeAttr(label)}"';
    final truncAttr = item.truncated ? ' truncated="true"' : '';
    blocks.add(
      '<context kind="${_escapeAttr(item.kind)}"$targetAttr$labelAttr$truncAttr>\n'
      '$content\n'
      '</context>',
    );
  }
  return blocks.join('\n\n');
}

String _escapeAttr(String raw) =>
    raw.replaceAll('&', '&amp;').replaceAll('"', '&quot;');
