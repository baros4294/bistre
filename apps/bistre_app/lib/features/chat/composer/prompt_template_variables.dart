import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_trigger_menu.dart';

/// Token prefix used by prompt templates in [ComposerTriggerMenu] so selections
/// never collide with built-in slash commands or skill names.
const String kPromptTriggerTokenPrefix = '/prompt:';

const int _kMaxPromptSlashResults = 20;

final RegExp _kPlaceholderRe = RegExp(
  r'\{\{\s*([^{}|]+?)(?:\|([^{}]*))?\s*\}\}',
);

/// One unique `{{name}}` or `{{name|default}}` placeholder discovered in a prompt template.
@immutable
class PromptVariableSpec {
  const PromptVariableSpec({required this.name, this.defaultValue = ''});

  final String name;
  final String defaultValue;

  @override
  bool operator ==(Object other) =>
      other is PromptVariableSpec &&
      other.name == name &&
      other.defaultValue == defaultValue;

  @override
  int get hashCode => Object.hash(name, defaultValue);
}

/// Extracts unique `{{name}}` / `{{name|default}}` placeholders in order of first appearance.
List<PromptVariableSpec> extractPromptVariables(String body) {
  final order = <String>[];
  final defaults = <String, String>{};
  for (final match in _kPlaceholderRe.allMatches(body)) {
    final name = (match.group(1) ?? '').trim();
    if (name.isEmpty) continue;
    final defVal = (match.group(2) ?? '').trim();
    if (!defaults.containsKey(name)) {
      order.add(name);
      defaults[name] = defVal;
    } else if (defaults[name]!.isEmpty && defVal.isNotEmpty) {
      defaults[name] = defVal;
    }
  }
  return List<PromptVariableSpec>.unmodifiable(<PromptVariableSpec>[
    for (final name in order)
      PromptVariableSpec(name: name, defaultValue: defaults[name] ?? ''),
  ]);
}

/// Substitutes every `{{name}}` and `{{name|default}}` placeholder in [body] using [values].
String renderPromptTemplate(String body, Map<String, String> values) =>
    body.replaceAllMapped(_kPlaceholderRe, (match) {
      final name = (match.group(1) ?? '').trim();
      if (name.isEmpty) return match.group(0) ?? '';
      final defVal = (match.group(2) ?? '').trim();
      final supplied = values[name];
      if (supplied != null && supplied.isNotEmpty) return supplied;
      return defVal;
    });

/// Whether [prompt] matches a case-insensitive keyword [query] across title, tags, or body.
bool promptMatchesQuery(EnginePromptTemplate prompt, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  if (prompt.title.toLowerCase().contains(q)) return true;
  if (prompt.tags.any((t) => t.toLowerCase().contains(q))) return true;
  return prompt.body.toLowerCase().contains(q);
}

int _promptMatchScore(EnginePromptTemplate prompt, String q) {
  if (q.isEmpty) return 0;
  final title = prompt.title.toLowerCase();
  if (title == q) return 0;
  if (title.startsWith(q)) return 1;
  if (prompt.tags.any((t) => t.toLowerCase() == q)) return 2;
  if (title.contains(q)) return 3;
  if (prompt.tags.any((t) => t.toLowerCase().contains(q))) return 4;
  return 5;
}

String _promptPreviewLine(EnginePromptTemplate prompt) {
  final line = prompt.body.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (prompt.tags.isEmpty) return line;
  final tagPrefix = prompt.tags.map((t) => '#$t').join(' ');
  return line.isEmpty ? tagPrefix : '$tagPrefix · $line';
}

/// Builds ranked [ComposerTriggerItem] entries for visible user prompt templates matching [query].
List<ComposerTriggerItem> buildPromptTriggerItems({
  required String query,
  required BistreLocalizationController l10n,
  required List<EnginePromptTemplate> prompts,
}) {
  final q = query.trim().toLowerCase();
  final matched = <EnginePromptTemplate>[
    for (final p in prompts)
      if (p.isUserScope && !p.isHidden && promptMatchesQuery(p, q)) p,
  ];
  matched.sort((a, b) {
    final scoreCmp = _promptMatchScore(a, q).compareTo(_promptMatchScore(b, q));
    if (scoreCmp != 0) return scoreCmp;
    final usageCmp = b.usageCount.compareTo(a.usageCount);
    if (usageCmp != 0) return usageCmp;
    return b.updatedAtMs.compareTo(a.updatedAtMs);
  });
  final defaultBadge = l10n.t(L10nKey.composerPromptsBadge);
  return <ComposerTriggerItem>[
    for (final p in matched.take(_kMaxPromptSlashResults))
      ComposerTriggerItem(
        token: '$kPromptTriggerTokenPrefix${p.id}',
        label: p.title,
        description: _promptPreviewLine(p),
        icon: BistreUiIcon.bookOpen,
        badge: p.tags.isNotEmpty ? p.tags.first : defaultBadge,
      ),
  ];
}
