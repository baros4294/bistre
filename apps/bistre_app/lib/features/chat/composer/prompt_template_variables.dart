import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_trigger_menu.dart';

/// Token prefix used by prompt templates in [ComposerTriggerMenu].
const String kPromptTriggerTokenPrefix = '/prompt:';
const int _kMaxPromptSlashResults = 20;
final RegExp _kPlaceholderRe = RegExp(
  r'\{\{\s*([^{}|]+?)(?:\|([^{}]*))?\s*\}\}',
);

/// One unique `{{name}}` or `{{name|default}}` placeholder in a prompt template.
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
  final defaults = <String, String>{};
  for (final m in _kPlaceholderRe.allMatches(body)) {
    final name = (m.group(1) ?? '').trim();
    if (name.isEmpty) continue;
    final defVal = (m.group(2) ?? '').trim();
    if (!defaults.containsKey(name) ||
        (defaults[name]!.isEmpty && defVal.isNotEmpty)) {
      defaults[name] = defVal;
    }
  }
  return List<PromptVariableSpec>.unmodifiable([
    for (final e in defaults.entries)
      PromptVariableSpec(name: e.key, defaultValue: e.value),
  ]);
}

/// Substitutes every `{{name}}` and `{{name|default}}` placeholder in [body] using [values].
String renderPromptTemplate(String body, Map<String, String> values) =>
    body.replaceAllMapped(_kPlaceholderRe, (m) {
      final name = (m.group(1) ?? '').trim();
      if (name.isEmpty) return m.group(0) ?? '';
      final supplied = values[name];
      return supplied != null && supplied.isNotEmpty
          ? supplied
          : (m.group(2) ?? '').trim();
    });

/// Whether [prompt] matches a case-insensitive keyword [query] across title, tags, or body.
bool promptMatchesQuery(EnginePromptTemplate prompt, String query) {
  final q = query.trim().toLowerCase();
  return q.isEmpty ||
      prompt.title.toLowerCase().contains(q) ||
      prompt.tags.any((t) => t.toLowerCase().contains(q)) ||
      prompt.body.toLowerCase().contains(q);
}

int _promptMatchScore(EnginePromptTemplate p, String q) {
  if (q.isEmpty) return 0;
  final title = p.title.toLowerCase();
  if (title == q) return 0;
  if (title.startsWith(q)) return 1;
  if (p.tags.any((t) => t.toLowerCase() == q)) return 2;
  if (title.contains(q)) return 3;
  return p.tags.any((t) => t.toLowerCase().contains(q)) ? 4 : 5;
}

/// Builds ranked [ComposerTriggerItem] entries for visible user prompt templates matching [query].
List<ComposerTriggerItem> buildPromptTriggerItems({
  required String query,
  required BistreLocalizationController l10n,
  required List<EnginePromptTemplate> prompts,
}) {
  final q = query.trim().toLowerCase();
  final matched =
      [
        for (final p in prompts)
          if (p.isUserScope && !p.isHidden && promptMatchesQuery(p, q)) p,
      ]..sort((a, b) {
        final s = _promptMatchScore(a, q).compareTo(_promptMatchScore(b, q));
        if (s != 0) return s;
        final u = b.usageCount.compareTo(a.usageCount);
        return u != 0 ? u : b.updatedAtMs.compareTo(a.updatedAtMs);
      });
  final defaultBadge = l10n.t(L10nKey.composerPromptsBadge);
  return [
    for (final p in matched.take(_kMaxPromptSlashResults))
      ComposerTriggerItem(
        token: '$kPromptTriggerTokenPrefix${p.id}',
        label: p.title,
        description: _previewLine(p),
        icon: BistreUiIcon.bookOpen,
        badge: p.tags.isNotEmpty ? p.tags.first : defaultBadge,
      ),
  ];
}

String _previewLine(EnginePromptTemplate p) {
  final line = p.body.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (p.tags.isEmpty) return line;
  final tags = p.tags.map((t) => '#$t').join(' ');
  return line.isEmpty ? tags : '$tags · $line';
}
