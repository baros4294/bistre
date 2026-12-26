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
