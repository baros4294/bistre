import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_dropdown.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';

/// Curated assistant icon choice backed by Bistre's offline `.vec` icon set.
class AssistantIconOption {
  const AssistantIconOption(
    this.slug,
    this.icon,
    this.label, [
    this.searchTerms = const <String>[],
  ]);

  final String slug;
  final BistreUiIcon icon;
  final String label;
  final List<String> searchTerms;
}

/// Curated vertical catalog of assistant icons with fuzzy search terms.
const List<AssistantIconOption> kAssistantIconOptions = <AssistantIconOption>[
  AssistantIconOption('assistant', BistreUiIcon.assistant, 'Assistant', [
    'default',
    'spark',
    'general',
  ]),
  AssistantIconOption('code', BistreUiIcon.code, 'Code', [
    'developer',
    'programming',
    'engineer',
  ]),
  AssistantIconOption('terminal', BistreUiIcon.terminal, 'Terminal', [
    'shell',
    'cli',
    'devops',
  ]),
  AssistantIconOption('book_open', BistreUiIcon.bookOpen, 'Research', [
    'book',
    'study',
    'reading',
  ]),
  AssistantIconOption('document', BistreUiIcon.document, 'Document', [
    'notes',
    'summary',
    'docs',
  ]),
  AssistantIconOption('edit', BistreUiIcon.edit, 'Writing', [
    'draft',
    'editor',
    'copy',
  ]),
  AssistantIconOption('search', BistreUiIcon.search, 'Search', [
    'find',
    'lookup',
    'investigate',
  ]),
  AssistantIconOption('globe', BistreUiIcon.globe, 'Web', [
    'internet',
    'translate',
    'world',
  ]),
  AssistantIconOption('think', BistreUiIcon.think, 'Reasoning', [
    'logic',
    'analysis',
    'idea',
  ]),
  AssistantIconOption('shield', BistreUiIcon.shield, 'Security', [
    'audit',
    'safety',
    'review',
  ]),
  AssistantIconOption('sliders', BistreUiIcon.sliders, 'Tools', [
    'controls',
    'config',
    'utility',
  ]),
  AssistantIconOption('palette', BistreUiIcon.palette, 'Design', [
    'art',
    'visual',
    'theme',
  ]),
  AssistantIconOption('server', BistreUiIcon.server, 'Systems', [
    'backend',
    'infra',
    'database',
  ]),
  AssistantIconOption('folder', BistreUiIcon.folder, 'Workspace', [
    'files',
    'project',
    'repo',
  ]),
  AssistantIconOption('diagram', BistreUiIcon.diagram, 'Architecture', [
    'chart',
    'plan',
    'graph',
  ]),
  AssistantIconOption('table_grid', BistreUiIcon.tableGrid, 'Data', [
    'spreadsheet',
    'table',
    'sql',
  ]),
  AssistantIconOption('memory', BistreUiIcon.memory, 'Memory', [
    'knowledge',
    'facts',
    'archive',
  ]),
  AssistantIconOption('branch_tree', BistreUiIcon.branchTree, 'Workflow', [
    'git',
    'branch',
    'pipeline',
  ]),
  AssistantIconOption('mcp_plug', BistreUiIcon.mcpPlug, 'Integrations', [
    'mcp',
    'plugin',
    'api',
  ]),
  AssistantIconOption('mic', BistreUiIcon.mic, 'Voice', [
    'audio',
    'speech',
    'talk',
  ]),
  AssistantIconOption('user', BistreUiIcon.user, 'Persona', [
    'profile',
    'coach',
    'tutor',
  ]),
];

final Map<String, BistreUiIcon> _kIconBySlug = <String, BistreUiIcon>{
  for (final opt in kAssistantIconOptions) opt.slug: opt.icon,
};

/// Normalizes a raw assistant icon slug for persistence and UI selection.
String normalizeAssistantIconSlug(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return 'assistant';
  if (trimmed.startsWith('emoji:')) {
    final emoji = trimmed.substring('emoji:'.length).trim();
    return emoji.isEmpty ? 'assistant' : 'emoji:$emoji';
  }
  final lower = trimmed.toLowerCase();
  return _kIconBySlug.containsKey(lower) ? lower : 'assistant';
}

/// Resolves [iconSlug] to its matching [BistreUiIcon], defaulting to [BistreUiIcon.assistant].
BistreUiIcon resolveAssistantIcon(String? iconSlug) {
  final trimmed = iconSlug?.trim().toLowerCase() ?? '';
  return _kIconBySlug[trimmed] ?? BistreUiIcon.assistant;
}

/// Renders an assistant's icon glyph, supporting both `emoji:` prefixes and curated `.vec` slugs.
Widget buildAssistantIconGlyph(
  BuildContext context,
  String? iconSlug, {
  double size = 15,
  Color? color,
}) {
  final slug = iconSlug?.trim() ?? '';
  if (slug.startsWith('emoji:')) {
    final emoji = slug.substring('emoji:'.length).trim();
    if (emoji.isNotEmpty) {
      return SizedBox(
        width: (size + 3) * iconScaleOf(context),
        child: InkText.compact(emoji, singleLine: true).centered,
      );
    }
  }
  return resolveAssistantIcon(slug).glyph(size, color);
}

/// Compact vertical searchable dropdown for choosing an assistant icon.
Widget buildAssistantIconDropdown({
  required BuildContext context,
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required String selectedSlug,
  required bool reduceMotionOverride,
  required ValueChanged<String> onSelected,
}) {
  final normalized = normalizeAssistantIconSlug(selectedSlug);
  final options = <BistreDropdownOption<String>>[
    if (normalized.startsWith('emoji:'))
      BistreDropdownOption<String>(
        value: normalized,
        label: normalized.substring('emoji:'.length),
        leading: buildAssistantIconGlyph(
          context,
          normalized,
          size: 14,
          color: theme.inkSecondary,
        ),
      ),
    for (final opt in kAssistantIconOptions)
      BistreDropdownOption<String>(
        value: opt.slug,
        label: opt.label,
        searchTerms: <String>[opt.slug, ...opt.searchTerms],
        leading: opt.icon.glyph(14, theme.inkSecondary),
      ),
  ];
  return BistreDropdown<String>(
    key: const Key('assistant_editor_icon_dropdown'),
    selected: normalized,
    options: options,
    onSelected: onSelected,
    semanticsLabel: l10n.t(L10nKey.providerIconLabel),
    searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchIcons),
    searchFieldKey: const Key('assistant_editor_icon_search'),
    searchable: true,
    formField: true,
    expand: true,
    minMenuWidth: 220,
    reduceMotionOverride: reduceMotionOverride,
  );
}
