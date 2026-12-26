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

/// Splits legacy prepended `<context ...>...</context>` blocks from older stored user messages
/// so feed rendering, inline editing, and copy actions stay limited to clean user prose.
({List<EngineContextChip> chips, String cleanText}) splitLegacyContextPrefix(
  String content,
) {
  var rest = content;
  final chips = <EngineContextChip>[];
  while (true) {
    final trimmed = rest.trimLeft();
    if (!trimmed.startsWith('<context ')) break;
    final tagEnd = trimmed.indexOf('>');
    if (tagEnd < 0) break;
    final attrs = trimmed.substring('<context '.length, tagEnd);
    final bodyStart = trimmed.substring(tagEnd + 1);
    final closeIdx = bodyStart.indexOf('</context>');
    if (closeIdx < 0) break;
    final chip = _parseLegacyChip(attrs);
    if (chip != null) chips.add(chip);
    rest = bodyStart.substring(closeIdx + '</context>'.length);
  }
  if (chips.isEmpty) {
    return (chips: const <EngineContextChip>[], cleanText: content);
  }
  return (
    chips: List<EngineContextChip>.unmodifiable(chips),
    cleanText: rest.replaceFirst(RegExp(r'^[\r\n]+'), ''),
  );
}

EngineContextChip? _parseLegacyChip(String attrs) {
  final kind = _extractXmlAttr(attrs, 'kind')?.trim().toLowerCase();
  if (kind == null || kind.isEmpty) return null;
  final target = _extractXmlAttr(attrs, 'target')?.trim() ?? '';
  final rawLabel = _extractXmlAttr(attrs, 'label')?.trim() ?? '';
  final label = rawLabel.isNotEmpty
      ? rawLabel
      : (target.isEmpty ? '@$kind' : '@$kind:$target');
  final truncated = _extractXmlAttr(attrs, 'truncated') == 'true';
  return EngineContextChip(
    kind: kind,
    target: target,
    label: label,
    truncated: truncated,
  );
}

String? _extractXmlAttr(String attrs, String name) {
  final needle = '$name="';
  final start = attrs.indexOf(needle);
  if (start < 0) return null;
  final valStart = start + needle.length;
  final end = attrs.indexOf('"', valStart);
  if (end < 0) return null;
  return attrs
      .substring(valStart, end)
      .replaceAll('&quot;', '"')
      .replaceAll('&amp;', '&');
}
