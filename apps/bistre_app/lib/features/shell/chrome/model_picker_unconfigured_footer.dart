import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

Widget _tile({
  required BistreThemeData theme,
  Key? key,
  required String label,
  required VoidCallback onTap,
  required Widget child,
  bool selected = false,
  bool? expanded,
  double verticalPadding = 6,
}) => BistreInteractive(
  key: key,
  selected: selected,
  semanticsLabel: label,
  expanded: expanded,
  onTap: onTap,
  builder: (_, hovered, _) => DecoratedBox(
    decoration: BoxDecoration(
      color: selected
          ? theme.accentBrass.withValues(alpha: 0.12)
          : hovered
          ? theme.hoverTint
          : null,
      borderRadius: BistreRadius.control,
    ),
    child: Padding(
      padding: EdgeInsetsDirectional.symmetric(
        horizontal: 10,
        vertical: verticalPadding,
      ),
      child: child,
    ),
  ),
);

/// Collapsed footer disclosure in [ModelPickerPopover] listing unconfigured (`!p.isReady`) providers.
Widget buildModelPickerUnconfiguredFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProvider> providers,
  required bool open,
  required VoidCallback onToggle,
  required ValueChanged<EngineProvider> onSelectProvider,
}) {
  final label = l10n.t(L10nKey.chatModelUnconfiguredDisclosure, {
    'count': providers.length,
  });
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _tile(
        theme: theme,
        key: const Key('model_picker_unconfigured_toggle'),
        label: label,
        expanded: open,
        verticalPadding: 7,
        onTap: onToggle,
        child: Row(
          children: [
            Expanded(
              child: InkText(
                label,
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            BistreIcon(
              open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
              size: 11,
              color: theme.inkMuted,
            ),
          ],
        ),
      ),
      DisclosureReveal(
        open: open,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final p in providers)
                _tile(
                  theme: theme,
                  key: ValueKey<String>('model_picker_unconfigured_${p.id}'),
                  label: p.name,
                  onTap: () => onSelectProvider(p),
                  child: Row(
                    children: [
                      LabIcon(
                        iconSlug: p.iconSlug,
                        customIconPath: p.customIconPath,
                        dialect: p.dialect,
                        providerName: p.name,
                        size: 14,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: InkText(
                          p.name,
                          role: InkTextRole.bodyCompact,
                          color: theme.inkSecondary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      BistreIcon(
                        BistreUiIcon.chevronEnd,
                        size: 12,
                        color: theme.inkMuted,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );
}

Widget _modelBadge(String label, Color color) => DecoratedBox(
  decoration: BoxDecoration(
    color: color.withValues(alpha: 0.11),
    borderRadius: BistreRadius.chip,
    border: Border.all(color: color),
  ),
  child: Padding(
    padding: const EdgeInsetsDirectional.symmetric(horizontal: 5, vertical: 1),
    child: InkText(
      label,
      role: InkTextRole.captionMeta,
      color: color,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
    ),
  ),
);

Widget _modelBadges(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineProvider p,
  bool showProviderName,
  bool storesReplies,
) => Padding(
  padding: const EdgeInsetsDirectional.only(top: 3),
  child: Wrap(
    spacing: 5,
    runSpacing: 4,
    children: [
      if (showProviderName) _modelBadge(p.name, theme.inkSecondary),
      if (p.isLocal)
        _modelBadge(l10n.t(L10nKey.chatModelLocal), theme.statusOk),
      if (storesReplies)
        _modelBadge(l10n.t(L10nKey.chatModelStored), theme.statusWarn),
    ],
  ),
);

/// Selectable ready-model row inside [ModelPickerPopover].
Widget buildModelPickerOptionRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineProvider provider,
  required String modelId,
  required bool selected,
  required bool showProviderBadge,
  required bool storesReplies,
  required VoidCallback onSelect,
}) {
  final iconNamesProvider =
      provider.customIconPath.trim().isNotEmpty ||
      LabIconCatalog.resolve(
            iconSlug: provider.iconSlug,
            dialect: provider.dialect,
            providerName: provider.name,
          ) !=
          null;
  final showProviderName = showProviderBadge && !iconNamesProvider;
  final hasBadges = showProviderName || provider.isLocal || storesReplies;
  return _tile(
    theme: theme,
    selected: selected,
    verticalPadding: 7,
    label: showProviderBadge
        ? l10n.t(L10nKey.shellModelOnProvider, {
            'model': l10n.isolate(modelId),
            'provider': l10n.isolate(provider.name),
          })
        : modelId,
    onTap: onSelect,
    child: Row(
      crossAxisAlignment: hasBadges
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.only(top: hasBadges ? 2.5 : 0),
          child: LabIcon(
            iconSlug: provider.iconSlug,
            customIconPath: provider.customIconPath,
            dialect: provider.dialect,
            providerName: provider.name,
            modelId: modelId,
            size: 15,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              InkText(
                modelId,
                role: InkTextRole.bodyCompact,
                color: selected ? theme.accentBrass : theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              if (hasBadges)
                _modelBadges(
                  theme,
                  l10n,
                  provider,
                  showProviderName,
                  storesReplies,
                ),
            ],
          ),
        ),
        if (selected) ...[
          const SizedBox(width: 6),
          Padding(
            padding: EdgeInsetsDirectional.only(top: hasBadges ? 3.5 : 0),
            child: BistreIcon(
              BistreUiIcon.check,
              size: 13,
              color: theme.accentBrass,
            ),
          ),
        ],
      ],
    ),
  );
}
