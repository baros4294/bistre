import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shell/settings_helpers.dart';

/// Expandable icon and custom emoji picker row for [AssistantsSettingsView].
class AssistantIconPickerRow extends StatelessWidget {
  const AssistantIconPickerRow({
    super.key,
    required this.iconSlug,
    required this.open,
    required this.emojiController,
    required this.emojiFocusNode,
    required this.onToggleOpen,
    required this.onSelectPreset,
    required this.onEmojiChanged,
  });

  final String iconSlug;
  final bool open;
  final TextEditingController emojiController;
  final FocusNode emojiFocusNode;
  final VoidCallback onToggleOpen;
  final ValueChanged<String> onSelectPreset;
  final ValueChanged<String> onEmojiChanged;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSettingRow(
      anchorKey: 'assistants.icon',
      label: l10n.t(L10nKey.settingsAssistantsIconLabel),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AssistantIcon(iconSlug: iconSlug, size: 18, color: theme.accentBrass),
          const SizedBox(width: BistreSpacing.s8),
          BistreIconButton(
            icon: open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
            expanded: open,
            semanticsLabel: l10n.t(L10nKey.settingsAssistantsIconLabel),
            onPressed: onToggleOpen,
          ),
        ],
      ),
      bottom: open ? _buildPicker(context, theme, l10n) : null,
    );
  }

  Widget _tile(
    BistreThemeData theme, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
  }) => TapTargetExpander(
    minSize: minTapTarget,
    child: SettingsHoverTile(
      label: label,
      selected: selected,
      onTap: onTap,
      builder: (_, hovered) => SizedBox.square(
        dimension: 36,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.bgSurface
                : (hovered ? theme.hoverTint : theme.bgCanvas),
            borderRadius: BistreRadius.control,
            border: Border.all(
              color: selected ? theme.accentBrass : theme.borderHairline,
              width: selected ? 1.5 : 1.0,
            ),
          ),
          child: Center(child: child),
        ),
      ),
    ),
  );

  Widget _buildPicker(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: EngravedButton(
          label: l10n.t(L10nKey.settingsAssistantsParamsDefault),
          compact: true,
          onPressed: iconSlug.isEmpty ? null : () => onSelectPreset(''),
        ),
      ),
      const SizedBox(height: BistreSpacing.s8),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final preset in AssistantPresetIcon.values)
            _tile(
              theme,
              label: l10n.t(preset.labelKey),
              selected: iconSlug == preset.storedSlug,
              onTap: () => onSelectPreset(preset.storedSlug),
              child: AssistantIcon(
                iconSlug: preset.storedSlug,
                size: 18,
                color: iconSlug == preset.storedSlug
                    ? theme.accentBrass
                    : theme.inkPrimary,
              ),
            ),
          for (final entry in LabIconCatalog.all.take(12))
            _tile(
              theme,
              label: entry.displayName,
              selected: iconSlug == entry.slug,
              onTap: () => onSelectPreset(entry.slug),
              child: LabIcon(iconSlug: entry.slug, size: 18),
            ),
        ],
      ),
      const SizedBox(height: BistreSpacing.s12),
      InkText(
        l10n.t(L10nKey.settingsAssistantCustomEmoji),
        role: InkTextRole.captionMeta,
      ),
      const SizedBox(height: 6),
      ConstrainedBox(
        constraints: BoxConstraints(maxWidth: textScaledWidth(context, 220)),
        child: QuillInput(
          controller: emojiController,
          focusNode: emojiFocusNode,
          placeholder: l10n.t(L10nKey.settingsAssistantCustomEmojiPlaceholder),
          semanticsLabel: l10n.t(L10nKey.settingsAssistantCustomEmoji),
          maxLines: 1,
          compact: true,
          submitOnEnter: false,
          onChanged: onEmojiChanged,
          onSubmitted: () {},
        ),
      ),
    ],
  );
}
