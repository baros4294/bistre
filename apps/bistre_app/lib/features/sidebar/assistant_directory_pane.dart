import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_rows.dart';
import 'folio_sidebar_sections.dart';

/// Unlimited-item vertical Assistant directory for the sidebar Assistant tab.
///
/// Search and creation controls are hoisted into the unified [FolioSidebar]
/// bar so all three sidebar tabs share one Y-anchor, height, and counter rule.
class AssistantDirectoryPane extends StatelessWidget {
  const AssistantDirectoryPane({
    super.key,
    required this.controller,
    required this.assistants,
    required this.hasFilter,
    required this.canDelete,
    required this.onClearSearch,
    required this.onSelectAssistant,
    required this.onCreateAssistant,
    required this.onEditAssistant,
    required this.onDeleteAssistant,
  });

  final FolioController controller;
  final List<EngineAssistant> assistants;
  final bool hasFilter, canDelete;
  final VoidCallback onClearSearch, onCreateAssistant;
  final ValueChanged<EngineAssistant> onSelectAssistant;
  final ValueChanged<EngineAssistant> onEditAssistant;
  final ValueChanged<EngineAssistant> onDeleteAssistant;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    if (assistants.isEmpty) {
      return FolioEmptyState(
        key: const Key('sidebar_assistant_empty_state'),
        icon: hasFilter ? BistreUiIcon.search : BistreUiIcon.assistant,
        title: hasFilter
            ? l10n.t(L10nKey.commonNoMatches)
            : l10n.t(L10nKey.settingsAssistantsCreateAction),
        actionLabel: hasFilter
            ? l10n.t(L10nKey.settingsClearSearch)
            : l10n.t(L10nKey.settingsAssistantsCreateAction),
        actionKey: ValueKey<String>(
          hasFilter
              ? 'sidebar_assistant_clear_search'
              : 'sidebar_assistant_empty_create',
        ),
        onAction: hasFilter ? onClearSearch : onCreateAssistant,
        announce: true,
        padding: BistreSpacing.sym(12, 20),
      );
    }
    return RepaintBoundary(
      child: ListView.separated(
        key: const Key('sidebar_assistant_list'),
        padding: kSidebarListPadding,
        scrollCacheExtent: const ScrollCacheExtent.pixels(160),
        addAutomaticKeepAlives: false,
        itemCount: assistants.length,
        separatorBuilder: (_, _) =>
            BistreSpacing.xy(10, 0).pad(const FolioDivider()),
        itemBuilder: (_, index) {
          final assistant = assistants[index];
          final hasOverrides = controller.assistantCatalogController
              .assistantToolsFor(assistant.id)
              .hasCustomOverrides;
          return AssistantListTile(
            key: ValueKey<String>('assistant_tile_${assistant.id}'),
            assistant: assistant,
            isSelected: controller.activeAssistantId == assistant.id,
            hasToolOverrides: hasOverrides,
            canDelete: canDelete,
            reduceMotionOverride: controller.reduceMotionOverride,
            onTap: () => onSelectAssistant(assistant),
            onEdit: () => onEditAssistant(assistant),
            onDelete: canDelete ? () => onDeleteAssistant(assistant) : null,
          );
        },
      ),
    );
  }
}
