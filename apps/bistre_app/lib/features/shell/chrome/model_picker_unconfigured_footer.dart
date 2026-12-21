import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Collapsed footer disclosure in [ModelPickerPopover] listing unconfigured (`!p.isReady`) providers.
class ModelPickerUnconfiguredFooter extends StatelessWidget {
  const ModelPickerUnconfiguredFooter({
    super.key,
    required this.providers,
    required this.open,
    required this.onToggle,
    required this.onSelectProvider,
  });

  final List<EngineProvider> providers;
  final bool open;
  final VoidCallback onToggle;
  final ValueChanged<EngineProvider> onSelectProvider;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(
      L10nKey.chatModelUnconfiguredDisclosure,
      <String, Object?>{'count': providers.length},
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BistreInteractive(
          key: const Key('model_picker_unconfigured_toggle'),
          semanticsLabel: label,
          expanded: open,
          onTap: onToggle,
          builder: (_, hovered, _) => DecoratedBox(
            decoration: BoxDecoration(
              color: hovered ? theme.hoverTint : null,
              borderRadius: BistreRadius.control,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 10,
                vertical: 7,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkText(
                      label,
                      role: InkTextRole.captionMeta,
                      color: hovered ? theme.inkPrimary : theme.inkMuted,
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
          ),
        ),
        DisclosureReveal(
          open: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(top: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final p in providers) _buildRow(theme, p)],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRow(BistreThemeData theme, EngineProvider p) {
    return BistreInteractive(
      key: ValueKey<String>('model_picker_unconfigured_${p.id}'),
      semanticsLabel: p.name,
      onTap: () => onSelectProvider(p),
      builder: (_, hovered, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: hovered ? theme.hoverTint : null,
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 6,
          ),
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
      ),
    );
  }
}

/// Selectable model row inside [ModelPickerPopover].
class ModelPickerOptionRow extends StatelessWidget {
  const ModelPickerOptionRow({
    super.key,
    required this.provider,
    required this.modelId,
    required this.selected,
    required this.showProviderBadge,
    required this.storesReplies,
    required this.onSelect,
  });

  final EngineProvider provider;
  final String modelId;
  final bool selected;
  final bool showProviderBadge;
  final bool storesReplies;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final p = provider;
    final iconNamesProvider =
        p.customIconPath.trim().isNotEmpty ||
        LabIconCatalog.resolve(
              iconSlug: p.iconSlug,
              dialect: p.dialect,
              providerName: p.name,
            ) !=
            null;
    final showProviderName = showProviderBadge && !iconNamesProvider;
    final hasBadges = showProviderName || p.isLocal || storesReplies;
    return BistreInteractive(
      selected: selected,
      semanticsLabel: showProviderBadge
          ? l10n.t(L10nKey.shellModelOnProvider, <String, Object?>{
              'model': l10n.isolate(modelId),
              'provider': l10n.isolate(p.name),
            })
          : modelId,
      onTap: onSelect,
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
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 7,
          ),
          child: _buildRowBody(
            theme,
            l10n,
            hasBadges: hasBadges,
            showProviderName: showProviderName,
          ),
        ),
      ),
    );
  }

  Widget _buildRowBody(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool hasBadges,
    required bool showProviderName,
  }) => Row(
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
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 3),
                child: _buildBadges(
                  theme,
                  l10n,
                  showProviderName: showProviderName,
                ),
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
  );

  Widget _buildBadges(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool showProviderName,
  }) => Wrap(
    spacing: 5,
    runSpacing: 4,
    children: [
      if (showProviderName)
        _ModelBadge(label: provider.name, color: theme.inkSecondary),
      if (provider.isLocal)
        _ModelBadge(
          label: l10n.t(L10nKey.chatModelLocal),
          color: theme.statusOk,
        ),
      if (storesReplies)
        _ModelBadge(
          label: l10n.t(L10nKey.chatModelStored),
          color: theme.statusWarn,
        ),
    ],
  );
}

class _ModelBadge extends StatelessWidget {
  const _ModelBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.11),
        borderRadius: BistreRadius.chip,
        border: Border.all(color: color),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 5,
          vertical: 1,
        ),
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
  }
}
