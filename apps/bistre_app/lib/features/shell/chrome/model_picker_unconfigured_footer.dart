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
    child: BistreSpacing.xy(10, vPad).pad(child),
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
  child: BistreSpacing.xy(
    5,
    1,
  ).pad(InkText.caption(label, color: color, singleLine: true)),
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
  final showName =
      showProviderBadge &&
      provider.customIconPath.trim().isEmpty &&
      LabIconCatalog.resolve(
            iconSlug: provider.iconSlug,
            dialect: provider.dialect,
            providerName: provider.name,
          ) ==
          null;
  final badges = [
    if (showName) _modelBadge(provider.name, theme.inkSecondary),
    if (provider.isLocal)
      _modelBadge(l10n.t(L10nKey.chatModelLocal), theme.statusOk),
    if (storesReplies)
      _modelBadge(l10n.t(L10nKey.chatModelStored), theme.statusWarn),
  ];
  final hasBadges = badges.isNotEmpty;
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
      crossAxisAlignment: hasBadges
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      spacing: 8,
      children: [
        BistreSpacing.only(t: hasBadges ? 2.5 : 0)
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
            if (hasBadges)
              BistreSpacing.only(t: 3)
                  .pad(Wrap(spacing: 5, runSpacing: 4, children: badges)),
          ],
        ).exp,
        if (selected)
          BistreSpacing.only(t: hasBadges ? 3.5 : 0)
              .pad(const BistreIcon.accent(BistreUiIcon.check, size: 13)),
      ],
    ),
    selected: selected,
    vPad: 7,
  );
}
