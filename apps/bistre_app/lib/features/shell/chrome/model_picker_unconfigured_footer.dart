import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shell/settings_helpers.dart' show providerLabIcon;
import 'model_picker_metadata.dart';

Widget _tile(
  BistreThemeData theme,
  String label,
  VoidCallback onTap,
  Widget child, {
  Key? key,
  bool selected = false,
  bool? expanded,
  double vPad = 6,
}) => BistreInteractive(
  key: key,
  selected: selected,
  semanticsLabel: label,
  expanded: expanded,
  onTap: onTap,
  builder: (_, hovered, _) => bistrePanel(
    selected
        ? theme.accentBrass.withValues(alpha: 0.12)
        : (hovered ? theme.hoverTint : null),
    radius: BistreRadius.control,
    padding: BistreSpacing.xy(10, vPad),
    child: child,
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
        theme,
        label,
        onToggle,
        Row(
          children: [
            InkText.caption(label, color: theme.inkMuted, singleLine: true).exp,
            (open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown).glyph(
              11,
              theme.inkMuted,
            ),
          ],
        ),
        key: const Key('model_picker_unconfigured_toggle'),
        expanded: open,
        vPad: 7,
      ),
      DisclosureReveal(
        open: open,
        child: BistreSpacing.only(t: 4).pad(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final p in providers)
                _tile(
                  theme,
                  p.name,
                  () => onSelectProvider(p),
                  Row(
                    spacing: 8,
                    children: [
                      providerLabIcon(p, size: 14),
                      InkText.compact(
                        p.name,
                        color: theme.inkSecondary,
                        singleLine: true,
                      ).exp,
                      BistreUiIcon.chevronEnd.glyph(12, theme.inkMuted),
                    ],
                  ),
                  key: ValueKey('model_picker_unconfigured_${p.id}'),
                ),
            ],
          ),
        ),
      ),
    ],
  );
}

Widget _modelBadge(String label, Color color) => bistrePanel(
  color.withValues(alpha: 0.11),
  radius: BistreRadius.chip,
  border: color,
  padding: BistreSpacing.xy(5, 1),
  child: InkText.caption(label, color: color, singleLine: true),
);

/// Compact section header (`Favorites`, `Recent`, `All models`) inside [ModelPickerPopover].
Widget buildModelPickerSectionHeader(
  BistreThemeData theme,
  String title, {
  Key? key,
}) => Padding(
  key: key,
  padding: BistreSpacing.only(s: 6, e: 6, t: 6, b: 2),
  child: InkText.caption(title, color: theme.inkMuted, singleLine: true),
);

List<Widget> _optionBadges(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineProvider provider,
  required bool showProviderBadge,
  required bool storesReplies,
  required EngineModelCatalogInfo? catalog,
}) {
  final showName =
      showProviderBadge &&
      provider.customIconPath.trim().isEmpty &&
      LabIconCatalog.resolve(
            iconSlug: provider.iconSlug,
            dialect: provider.dialect,
            providerName: provider.name,
          ) ==
          null;
  return [
    if (showName) _modelBadge(provider.name, theme.inkSecondary),
    if (provider.isLocal)
      _modelBadge(l10n.t(L10nKey.chatModelLocal), theme.statusOk),
    if (storesReplies)
      _modelBadge(l10n.t(L10nKey.chatModelStored), theme.statusWarn),
    ...buildModelCapabilityBadges(theme, l10n, catalog, _modelBadge),
  ];
}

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
  EngineModelCatalogInfo? catalog,
  bool isFavorite = false,
  VoidCallback? onToggleFavorite,
}) {
  final metaParts = <String>[
    ?formatModelContextWindow(catalog?.contextWindow),
    ?formatModelTokenPricing(catalog, isLocal: provider.isLocal),
  ];
  final metaText = metaParts.isEmpty ? null : metaParts.join(' · ');
  final badges = _optionBadges(
    theme,
    l10n,
    provider: provider,
    showProviderBadge: showProviderBadge,
    storesReplies: storesReplies,
    catalog: catalog,
  );
  final hasSecondLine = metaText != null || badges.isNotEmpty;
  final label = showProviderBadge
      ? l10n.t(L10nKey.shellModelOnProvider, {
          'model': l10n.isolate(modelId),
          'provider': l10n.isolate(provider.name),
        })
      : modelId;
  return _tile(
    theme,
    label,
    onSelect,
    Row(
      crossAxisAlignment: hasSecondLine
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      spacing: 8,
      children: [
        BistreSpacing.only(t: hasSecondLine ? 2.5 : 0)
            .pad(providerLabIcon(provider, modelId: modelId, size: 15)),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkText.compact(
              modelId,
              color: selected ? theme.accentBrass : theme.inkPrimary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            if (metaText != null)
              BistreSpacing.only(t: 2).pad(
                InkText.caption(
                  metaText,
                  color: theme.inkMuted,
                  singleLine: true,
                ),
              ),
            if (badges.isNotEmpty)
              BistreSpacing.only(t: 3)
                  .pad(Wrap(spacing: 5, runSpacing: 4, children: badges)),
          ],
        ).exp,
        if (selected)
          BistreSpacing.only(t: hasSecondLine ? 3.5 : 0)
              .pad(const BistreIcon.accent(BistreUiIcon.check, size: 13)),
        if (onToggleFavorite != null)
          BistreIconButton(
            key: ValueKey('model_picker_pin_${provider.id}_$modelId'),
            icon: isFavorite ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            size: 13,
            dimension: 26,
            color: isFavorite ? theme.accentBrass : theme.inkMuted,
            semanticsLabel: l10n.t(
              isFavorite ? L10nKey.chatModelUnpin : L10nKey.chatModelPin,
              {'model': l10n.isolate(modelId)},
            ),
            onPressed: onToggleFavorite,
          ),
      ],
    ),
    selected: selected,
    vPad: 7,
  );
}
