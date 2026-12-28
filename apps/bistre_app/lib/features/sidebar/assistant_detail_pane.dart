import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/label_control_layout.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../assistants/assistant_editor_helpers.dart';
import '../shell/controller/folio_controller.dart';

/// Wide-desktop persona inspector paired beside [AssistantDirectoryPane].
///
/// Renders flush hairline-separated persona identity, model route, capability
/// overrides, and system instructions with aligned action controls.
class AssistantDetailPane extends StatelessWidget {
  const AssistantDetailPane({
    super.key,
    required this.controller,
    required this.assistant,
    required this.canDelete,
    required this.onEdit,
    this.onDelete,
  });

  final FolioController controller;
  final EngineAssistant assistant;
  final bool canDelete;
  final VoidCallback onEdit;
  final VoidCallback? onDelete;

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return Stack(
      children: [
        BistreSpacing.steb(16, 12, 16, 12).pad(
          LabelControlLayout(
            label: bistreColumn(
              [
                InkText(
                  assistant.name,
                  role: InkTextRole.titleMedium,
                  color: theme.inkPrimary,
                  singleLine: true,
                ),
                if (assistant.roleSubtitle.trim().isNotEmpty)
                  InkText.compact(
                    assistant.roleSubtitle.trim(),
                    color: theme.inkSecondary,
                    singleLine: true,
                  ),
              ],
              spacing: 2,
              start: true,
            ),
            control: bistreWrap(
              [
                AdaptiveTapTarget(
                  child: EngravedButton(
                    key: ValueKey<String>(
                      'assistant_detail_edit_${assistant.id}',
                    ),
                    label: l10n.t(L10nKey.chatActionEdit),
                    compact: true,
                    icon: BistreUiIcon.edit,
                    onPressed: onEdit,
                  ),
                ),
                if (canDelete && onDelete != null)
                  AdaptiveTapTarget(
                    child: EngravedButton(
                      key: ValueKey<String>(
                        'assistant_detail_delete_${assistant.id}',
                      ),
                      label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
                      compact: true,
                      destructive: true,
                      icon: BistreUiIcon.trash,
                      onPressed: onDelete,
                    ),
                  ),
              ],
              spacing: BistreSpacing.s8,
              runSpacing: BistreSpacing.s4,
              alignment: WrapAlignment.end,
            ),
            gap: BistreSpacing.s12,
            alignStackedControlEnd: true,
          ),
        ),
        PositionedDirectional(
          key: ValueKey<String>('assistant_detail_rail_${assistant.id}'),
          start: 0,
          top: 8,
          bottom: 8,
          width: 2.5,
          child: ColoredBox(color: railColor),
        ),
      ],
    );
  }

  Widget _metaRow(
    BistreThemeData theme,
    String label,
    String value, {
    bool ltr = false,
  }) => LabelControlLayout(
    label: InkText.caption(label, color: theme.inkMuted, singleLine: true),
    control: ltr
        ? Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              value,
              color: theme.inkPrimary,
              fontWeight: FontWeight.w500,
              tabularFigures: true,
              singleLine: true,
              textAlign: TextAlign.end,
            ),
          )
        : InkText.caption(
            value,
            color: theme.inkPrimary,
            fontWeight: FontWeight.w500,
            singleLine: true,
            textAlign: TextAlign.end,
          ),
    gap: BistreSpacing.s12,
    stackGap: 2,
    minLabelWidth: 96,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tools = controller.assistantCatalogController.assistantToolsFor(
      assistant.id,
    );
    final overrideCount =
        tools.toolPermissions.length + (tools.trustPreset != null ? 1 : 0);
    final modelText = assistant.defaultModelId.trim().isEmpty
        ? l10n.t(L10nKey.settingsAssistantsUseGlobalDefault)
        : assistant.defaultModelId.trim();
    final createdText = assistant.createdAtMs > 0
        ? formatAssistantCreatedTimestamp(assistant.createdAtMs, l10n: l10n)
        : '';
    final prompt = assistant.systemPrompt.trim();
    final promptFill = theme.reducedEffects
        ? theme.bgElevated
        : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.045);

    return KeyedSubtree(
      key: const Key('assistant_detail_pane'),
      child: SingleChildScrollView(
        child: bistreColumn([
          _buildHeader(theme, l10n),
          const FolioDivider(),
          BistreSpacing.xy(16, 12).pad(
            bistreColumn([
              _metaRow(
                theme,
                l10n.t(L10nKey.settingsAssistantsDefaultModel),
                modelText,
                ltr: assistant.defaultModelId.trim().isNotEmpty,
              ),
              if (overrideCount > 0)
                _metaRow(
                  theme,
                  l10n.t(L10nKey.settingsAssistantsCapabilitiesSection),
                  l10n.t(L10nKey.settingsAssistantsCapabilitiesOverridesCount, {
                    'count': overrideCount,
                  }),
                  ltr: true,
                ),
              if (createdText.isNotEmpty)
                _metaRow(
                  theme,
                  l10n.t(L10nKey.settingsAssistantsCreatedAt, {'time': ''}),
                  createdText,
                  ltr: true,
                ),
            ], spacing: BistreSpacing.s8),
          ),
          if (prompt.isNotEmpty) ...[
            const FolioDivider(),
            BistreSpacing.xy(16, 12).pad(
              bistreColumn([
                InkText(
                  l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkMuted,
                  singleLine: true,
                ),
                DecoratedBox(
                  decoration: bistreBox(
                    color: promptFill,
                    radius: BistreRadius.control,
                    borderColor: theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline,
                  ),
                  child: BistreSpacing.xy(
                    12,
                    10,
                  ).pad(InkText.compact(prompt, color: theme.inkSecondary)),
                ),
              ], spacing: BistreSpacing.s8),
            ),
          ],
        ]),
      ),
    );
  }
}
