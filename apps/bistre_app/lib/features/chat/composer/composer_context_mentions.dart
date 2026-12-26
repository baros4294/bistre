import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../../bridge/bistre_engine.dart';

final RegExp _kMentionTokenRe = RegExp(
  r'(?:^|\s)@(file|diff|memory|thread|mcp)(?::([^\s,;:!?()\[\]{}]+))?(?=$|\s|[,;:!?()\[\]{}])',
  caseSensitive: false,
);

final RegExp _kLegacyContextBlockRe = RegExp(
  r'^<context\b([^>]*)>[\s\S]*?</context>\s*',
);

final RegExp _kLegacyLabelAttrRe = RegExp(r'label="([^"]+)"');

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

/// Splits resolved `@` context items into attachable `ok` payloads and failed/empty items.
({List<EngineResolvedContextItem> ok, List<EngineResolvedContextItem> failed})
partitionResolvedContextItems(List<EngineResolvedContextItem> items) {
  final ok = <EngineResolvedContextItem>[];
  final failed = <EngineResolvedContextItem>[];
  for (final item in items) {
    if (item.ok && item.content.trim().isNotEmpty) {
      ok.add(item);
    } else {
      failed.add(item);
    }
  }
  return (ok: ok, failed: failed);
}

/// Formats a concise inline warning for `@` mentions that could not be resolved.
String formatFailedContextMentionsWarning(
  List<EngineResolvedContextItem> failed,
) {
  if (failed.isEmpty) return '';
  final parts = <String>[
    for (final item in failed)
      () {
        final label = item.label.trim().isNotEmpty
            ? item.label.trim()
            : '@${item.kind}${item.target.isEmpty ? '' : ':${item.target}'}';
        final detail = (item.errorDetail ?? '').trim();
        return detail.isEmpty ? label : '$label ($detail)';
      }(),
  ];
  return 'Could not attach context: ${parts.join(', ')}';
}

/// Extracts compact `@` mention chip labels and clean user prose for display.
/// Supports both new structured `provider_meta_json["context_mentions"]` / `RenderRow.badges`
/// and legacy user messages prefixed with `<context ...>...</context>` blocks.
({List<String> labels, String cleanProse}) extractTurnContextPresentation(
  EngineNode node, {
  List<EngineRenderBadge> badges = const <EngineRenderBadge>[],
}) {
  final labels = <String>[];
  final seen = <String>{};
  void addLabel(String raw) {
    final clean = raw.trim();
    if (clean.isNotEmpty && seen.add(clean)) labels.add(clean);
  }

  for (final b in badges) {
    if (b.kind == 'context_mention') addLabel(b.label);
  }
  final rawMeta = node.providerMetaJson?.trim() ?? '';
  if (labels.isEmpty && rawMeta.isNotEmpty) {
    try {
      final decoded = jsonDecode(rawMeta);
      if (decoded is Map<String, Object?> &&
          decoded['context_mentions'] is List<Object?>) {
        for (final item in decoded['context_mentions']! as List<Object?>) {
          if (item is Map<String, Object?>) {
            final label = (item['label'] as String? ?? '').trim();
            final target = (item['target'] as String? ?? '').trim();
            final kind = (item['kind'] as String? ?? '').trim();
            addLabel(
              label.isNotEmpty
                  ? label
                  : (target.isEmpty ? '@$kind' : '@$kind:$target'),
            );
          }
        }
      }
    } on FormatException catch (e) {
      debugPrint('context_mentions metadata decode failed: $e');
    }
  }

  var prose = node.content;
  while (true) {
    final match = _kLegacyContextBlockRe.firstMatch(prose);
    if (match == null) break;
    final attrs = match.group(1) ?? '';
    final labelMatch = _kLegacyLabelAttrRe.firstMatch(attrs);
    if (labelMatch != null) addLabel(labelMatch.group(1) ?? '');
    prose = prose.substring(match.end);
  }
  return (labels: labels, cleanProse: prose);
}
